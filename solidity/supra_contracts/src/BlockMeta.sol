// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {LibUtils} from "./libraries/LibUtils.sol";
import {IBlockMeta} from "./interfaces/IBlockMeta.sol";

/**
 * BlockMeta is a system-level execution scheduler — it maintains an ordered queue of (target contract, selector) pairs
 * that the Supra VM fires once per block at block-start time via blockPrologue().
 * Think of it as a deterministic cron-within-a-block for system-level hooks (oracle updates, reward distributions, etc.)
 * that must run on every block without user transactions.
 *
 * Ownership (Entropy-Foundation/smr-moonshot#4936):
 *  - The owner is the only account that can change the execution list and authorise a UUPS upgrade, so BlockMeta
 *    must always have a live owner.
 *  - Transfer is two-step (Ownable2Step): 'transferOwnership' only nominates a pending owner, who must call
 *    'acceptOwnership' to complete it. The current owner keeps full control until then and can replace or cancel
 *    the nomination, so a transfer to a wrong address is correctable.
 *  - A nomination does not expire, and it is kept across UUPS upgrades (Ownable2Step stores it in its own ERC-7201
 *    slot). An owner that no longer wants a nominated account to take over must cancel explicitly with
 *    'transferOwnership(address(0))' or replace it with a new nomination.
 *  - 'renounceOwnership' always reverts with OwnershipRenunciationDisabled, as on MultisigBeacon.
 *
 * Gas (Entropy-Foundation/smr-moonshot#5339):
 *  - The node executes the block-metadata transaction with the gas limit BLOCK_METADATA_GAS_LIMIT.
 *  - Each entry's call receives the entry's whole gas limit, and blockPrologue completes, whatever the targets do:
 *    the registration checks keep the sum of the entries' gas limits, ENTRY_GAS_RESERVE per entry and
 *    PROLOGUE_GAS_RESERVE within the share of BLOCK_METADATA_GAS_LIMIT that two forwarding steps leave callable,
 *    the proxy's DELEGATECALL to this implementation and the CALL to each entry, each of which keeps 1/64 of the gas.
 *  - blockPrologue's own cost per entry does not depend on what a target returns, and the entry list and the
 *    implementation cannot change while it runs.
 *  - The bound holds while the node's gas limit for the transaction is at least BLOCK_METADATA_GAS_LIMIT. The two
 *    are equal. A change to the limit that is not made at one block ships the node's limit first when raising it
 *    and this contract's first when lowering it.
 *  - ENTRY_GAS_RESERVE and PROLOGUE_GAS_RESERVE cover this implementation's blockPrologue under the specs listed in
 *    BLOCK_PROLOGUE_GAS_MEASURED_SPECS (crates/supra-extension/src/transactions/block_metadata.rs). An upgraded
 *    implementation keeps the registration checks, and its blockPrologue is measured with
 *    crates/ee-tests/src/block_prologue_gas.rs against its reserves before the upgrade.
 *
 * Registered hooks (Entropy-Foundation/smr-moonshot#5366):
 *  - The owner registers a hook only after testing it, and only a hook whose call reads state that the hook touches
 *    in every block, so that the state is in the validators' caches when blockPrologue runs.
 *  - BLOCK_METADATA_GAS_LIMIT then bounds the time blockPrologue adds to a block when a hook is misconfigured. The
 *    doc of DEFAULT_BLOCK_METADATA_GAS_LIMIT (crates/supra-extension/src/transactions/block_metadata.rs) gives the
 *    measured time.
 */

contract BlockMeta is Ownable2StepUpgradeable, UUPSUpgradeable, ReentrancyGuardTransient, IBlockMeta {
    using LibUtils for address;

    /// @dev Mask to extract the (target | selector) key, zeroing out the gas limit bits.
    uint256 private constant KEY_MASK = type(uint256).max << 64;

    /// @notice The gas limit the node executes the block-metadata transaction, and with it blockPrologue, with:
    ///         DEFAULT_BLOCK_METADATA_GAS_LIMIT in crates/supra-extension/src/transactions/block_metadata.rs,
    ///         EIP-7825's per-transaction gas cap of 2^24. The registration checks budget against it.
    uint64 public constant BLOCK_METADATA_GAS_LIMIT = 16_777_216;

    /// @notice Gas the registration checks reserve for each entry in addition to its gas limit, for blockPrologue's
    ///         own cost for the entry: reading it, calling its target and emitting CallSucceeded or CallFailed.
    /// @dev 10,924 gas measured for an entry whose target is a cold EIP-7702-delegated account with a cold delegate
    ///      and returns more than MAX_LOGGED_RETURN_DATA bytes, under revm's Prague and Osaka gas schedules
    ///      (crates/ee-tests/src/block_prologue_gas.rs), plus 50% rounded up to a multiple of 500.
    uint64 public constant ENTRY_GAS_RESERVE = 16_500;

    /// @notice Gas the registration checks reserve once, for the work outside the entries: the proxy's dispatch to
    ///         this implementation, the caller check, the reentrancy guard, reading the entry count, and expanding
    ///         the memory CallFailed is logged from.
    /// @dev 7,866 gas measured in the same test, plus 50% rounded up to a multiple of 500.
    uint64 public constant PROLOGUE_GAS_RESERVE = 12_000;

    /// @notice Largest number of bytes of a failed call's return data that CallFailed logs: the first
    ///         MAX_LOGGED_RETURN_DATA bytes of a longer return data are logged.
    uint256 public constant MAX_LOGGED_RETURN_DATA = 128;

    /// @dev Largest sum of the entries' gas limits and ENTRY_GAS_RESERVE per entry that the registration checks
    ///      admit. Two forwarding steps each keep 1/64 of the gas: the proxy's DELEGATECALL to this implementation
    ///      and the CALL to each entry. Of BLOCK_METADATA_GAS_LIMIT, at least 63/64 * 63/64 of it less
    ///      PROLOGUE_GAS_RESERVE is therefore available to the entries, and within this budget each entry's call
    ///      receives its whole gas limit and blockPrologue completes even when every entry spends all of it.
    uint256 private constant ENTRY_GAS_BUDGET =
        uint256(BLOCK_METADATA_GAS_LIMIT) * 63 * 63 / (64 * 64) - PROLOGUE_GAS_RESERVE;

    /**
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     *                                                                        STORAGE
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     */

    /// @notice Sum of all per-entry gas limits.
    uint64 public totalGasAllocated;


    /// @notice Ordered list of functions to be executed
    /// @dev Layout: [target[160] | selector[32] | gasLimit[64]]
    uint256[] private executions;

    /**
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     *                                                              CONSTRUCTOR AND INITIALIZER
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     */
    /// @dev Disables the initialization for the implementation contract.
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the owner.
    /// @param _initialOwner Address of the contract owner.
    function initialize(address _initialOwner) public initializer {
        __Ownable_init(_initialOwner);
        // A no-op in OZ 5.x; called so the initializer chain stays complete if Ownable2Step gains state to set up.
        __Ownable2Step_init();
    }

    /**
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     *                                                                  ADMIN FUNCTIONS
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     */

    /// @notice Registers a function selector.
    /// @dev Register only a hook that has been tested and whose call reads only state the hook touches in every
    ///      block; see "Registered hooks" in the contract's documentation.
    /// @param _targetContract The target contract address.
    /// @param _selector Function selector to be called on target contract.
    /// @param _gasLimit Gas limit for this function.
    function register(address _targetContract, bytes4 _selector, uint64 _gasLimit) external onlyOwner nonReentrant {
        _targetContract.validateContractAddress();

        require(_selector != bytes4(0), InvalidSelector());
        require(_gasLimit > 0, InvalidGasLimit());
        // The bound maxRegistrableGasLimit reports.
        (bool fits, uint256 left) = gasBudgetLeft(totalGasAllocated, executions.length + 1);
        require(fits && _gasLimit <= left, GasCapExceeded());

        uint256 executionEntry = packExecution(_targetContract, _selector);

        // Check to prevent duplicate entries, reverts if already registered
        checkDuplicate(executionEntry);

        // Add to the execution order with gas limit packed in
        executions.push(executionEntry | _gasLimit);
        totalGasAllocated += _gasLimit;

        emit SelectorRegistered(_targetContract, _selector, _gasLimit);
    }
    
    /// @notice Deregisters a function selector.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector to deregister.
    function deregister(address _targetContract, bytes4 _selector) external onlyOwner nonReentrant {
        uint256 executionEntry = packExecution(_targetContract, _selector);
        
        uint256 index = findIndex(executionEntry);
        removeAt(index);
    }

    /// @notice Deregisters a function selector.
    /// @param _index Index in the `executions` array.
    function deregisterAt(uint256 _index) external onlyOwner nonReentrant {
        require(_index < executions.length, InvalidIndex());
        removeAt(_index);
    }

    /// @notice Updates the entire execution order.
    /// @dev _executions entries must be packed as [target(160) | selector(32) | gasLimit(64)]
    ///      Every entry's target must meet the conditions under "Registered hooks" in the contract's documentation:
    ///      tested before it is registered, and its call reads only state the hook touches in every block.
    /// @param _executions An array of packed execution entries representing the new execution order.
    function updateExecutionOrder(uint256[] calldata _executions) external onlyOwner nonReentrant {
        uint256 inputCount = _executions.length;
        require(inputCount > 0, InvalidExecutionsLength());

        // Clear existing array
        delete executions;

        // Accumulated in uint256, so that large gas limits fail with GasCapExceeded rather than an arithmetic Panic.
        uint256 newTotalGas = 0;

        for (uint256 i = 0; i < inputCount; i++) {
            uint256 inputExecution = _executions[i];
            (address target, bytes4 selector) = unpackExecution(inputExecution);
            uint64 gasLimit = uint64(inputExecution);

            // Input validation
            target.validateContractAddress();
            require(selector != bytes4(0), InvalidSelector());
            require(gasLimit > 0, InvalidGasLimit());

            // Check to prevent duplicate entries, reverts if already registered
            checkDuplicate(inputExecution);

            executions.push(inputExecution);
            newTotalGas += gasLimit;
            (bool fits,) = gasBudgetLeft(newTotalGas, i + 1);
            require(fits, GasCapExceeded());
        }

        // The loop's require keeps newTotalGas within ENTRY_GAS_BUDGET, which is below the uint64 maximum.
        totalGasAllocated = uint64(newTotalGas);

        emit ExecutionOrderUpdated(_executions);
    }

    /**
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     *                                                                  OWNERSHIP FUNCTIONS
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     */
    // IBlockMeta declares the ownership API so callers can bind it from one interface. Solidity then requires each
    // function that both IBlockMeta and the OpenZeppelin base declare to name both in an override; these only
    // forward to the OpenZeppelin implementation and add no behaviour. renounceOwnership is not in IBlockMeta and
    // overrides OwnableUpgradeable alone.

    /// @inheritdoc IBlockMeta
    function owner() public view override(IBlockMeta, OwnableUpgradeable) returns (address) {
        return super.owner();
    }

    /// @inheritdoc IBlockMeta
    function pendingOwner() public view override(IBlockMeta, Ownable2StepUpgradeable) returns (address) {
        return super.pendingOwner();
    }

    /// @inheritdoc IBlockMeta
    function transferOwnership(address newOwner) public override(IBlockMeta, Ownable2StepUpgradeable) {
        // Ownable2StepUpgradeable.transferOwnership carries the onlyOwner check.
        super.transferOwnership(newOwner);
    }

    /// @inheritdoc IBlockMeta
    function acceptOwnership() public override(IBlockMeta, Ownable2StepUpgradeable) {
        super.acceptOwnership();
    }

    /// @notice Always reverts: BlockMeta must always have an owner (see the contract-level comment).
    /// @dev Kept 'onlyOwner' so that a non-owner gets the usual OwnableUnauthorizedAccount error rather than a
    ///      message about renunciation, matching MultisigBeacon. Ownership moves only through
    ///      'transferOwnership' followed by 'acceptOwnership'.
    function renounceOwnership() public view override onlyOwner {
        revert OwnershipRenunciationDisabled();
    }

    /// @notice Calls every registered entry once, in order, with the entry's gas limit and its selector as the whole
    ///         calldata, and emits CallSucceeded or CallFailed for it. A failed call does not stop the loop.
    /// @dev Copies no return data except the prefix CallFailed logs, and logs it from the same memory for every
    ///      entry, so that its cost per entry is bounded by ENTRY_GAS_RESERVE whatever a target returns.
    ///      nonReentrant makes the functions that change the entry list or the implementation revert while the loop
    ///      runs (Entropy-Foundation/smr-moonshot#5339).
    function blockPrologue() external nonReentrant {
        msg.sender.enforceIsVmSigner();     // Caller must be VM Signer

        uint256 len = executions.length;
        for (uint256 i = 0; i < len; i++) {
            uint256 entry = executions[i];
            (address target, bytes4 selector) = unpackExecution(entry);
            if (callEntry(target, selector, uint64(entry))) {
                emit CallSucceeded(target, selector);
            } else {
                emitCallFailed(target, selector);
            }
        }
    }

    /**
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     *                                                                    HELPER FUNCTIONS
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     */
    
    /// @notice Packs a target contract address and function selector into a single uint256 execution entry.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector on the target contract.
    /// @return executionEntry The uint256 representing the packed execution entry.
    function packExecution(address _targetContract, bytes4 _selector) private pure returns (uint256) {
        // Layout: [target[160] | selector[32] | 0[64] ]
        return (uint256(uint160(_targetContract)) << 96)  | (uint256(uint32(_selector)) << 64);
    }

    /// @notice Unpacks an execution entry into its target contract and function selector.
    /// @param _executionEntry The packed execution entry to unpack.
    /// @return target The target contract address.
    /// @return selector The function selector on the target contract.
    function unpackExecution(uint256 _executionEntry) private pure returns (address target, bytes4 selector) {
        target = address(uint160(_executionEntry >> 96));
        selector = bytes4(uint32(_executionEntry >> 64));
    }

    /// @notice Checks whether a given (target, selector) pair is already registered.
    /// @dev Compares only the target+selector bits, ignoring the gas limit.
    /// @param _executionEntry The packed execution entry to check (gas bits are masked out).
    function checkDuplicate(uint256 _executionEntry) private view {
        uint256 len = executions.length;
        for (uint256 i = 0; i < len; i++) {
            if ((executions[i] & KEY_MASK) == (_executionEntry & KEY_MASK)) {
                revert SelectorAlreadyRegistered();
            }
        }
    }

    /// @notice Finds the index of a given (target, selector) pair in the `executions` array.
    /// @dev Compares only the target+selector bits, ignoring the gas limit.
    /// @param _executionEntry The packed execution entry to search for (gas bits are masked out).
    /// @return index The index of the execution entry in the `executions` array.
    function findIndex(uint256 _executionEntry) private view returns (uint256) {
        uint256 len = executions.length;
        for (uint256 i = 0; i < len; i++) {
            if ((executions[i] & KEY_MASK) == (_executionEntry & KEY_MASK)) { 
                return i;
            }
        }
        revert SelectorNotRegistered();
    }

    /// @notice Helper function to remove an entry from the `executions` array.
    /// @param _index Index of the execution entry to be removed.
    function removeAt(uint256 _index) private {
        uint256 len = executions.length;
        uint256 removedEntry = executions[_index];
        uint64 gasLimit = uint64(removedEntry);
        totalGasAllocated -= gasLimit;

        for (uint256 i = _index; i < len - 1; i++) {
            executions[i] = executions[i + 1];
        }

        executions.pop();

        (address target, bytes4 selector) = unpackExecution(removedEntry);

        emit SelectorDeregistered(target, selector, gasLimit);
    }

    /// @notice Calls `_target` with `_selector` as the whole calldata and `_gasLimit` gas, copying none of the
    ///         return data.
    /// @return ok Whether the call succeeded.
    function callEntry(address _target, bytes4 _selector, uint64 _gasLimit) private returns (bool ok) {
        assembly ("memory-safe") {
            // The selector is the call's 4 bytes of calldata, written to the scratch space.
            mstore(0x00, _selector)
            ok := call(and(_gasLimit, 0xffffffffffffffff), _target, 0, 0x00, 4, 0x00, 0x00)
        }
    }

    /// @notice Emits CallFailed for the call that just returned, with the first MAX_LOGGED_RETURN_DATA bytes at most
    ///         of its return data.
    /// @dev The event's data, the ABI encoding of one 'bytes', is written after the free memory pointer, which is not
    ///      advanced, so that every failed entry writes the same memory.
    function emitCallFailed(address _target, bytes4 _selector) private {
        bytes32 topic = IBlockMeta.CallFailed.selector;
        assembly ("memory-safe") {
            let size := returndatasize()
            if gt(size, MAX_LOGGED_RETURN_DATA) { size := MAX_LOGGED_RETURN_DATA }
            let ptr := mload(0x40)
            mstore(ptr, 0x20)
            mstore(add(ptr, 0x20), size)
            // The word holding the end of the data is zeroed first, so that the encoding is padded with zeros.
            mstore(add(add(ptr, 0x40), and(size, not(31))), 0)
            returndatacopy(add(ptr, 0x40), 0, size)
            log3(
                ptr,
                add(0x40, and(add(size, 31), not(31))),
                topic,
                and(_target, 0xffffffffffffffffffffffffffffffffffffffff),
                and(_selector, shl(224, 0xffffffff))
            )
        }
    }

    /// @notice Whether `_entryCount` entries whose gas limits sum to `_totalGas` fit in ENTRY_GAS_BUDGET, and the
    ///         gas the budget leaves after them. Every check of the budget and maxRegistrableGasLimit read it.
    /// @return fits Whether the entries' gas limits and ENTRY_GAS_RESERVE per entry are within ENTRY_GAS_BUDGET.
    /// @return left The budget left after them, zero where they do not fit.
    function gasBudgetLeft(uint256 _totalGas, uint256 _entryCount) private pure returns (bool fits, uint256 left) {
        uint256 committed = _totalGas + _entryCount * ENTRY_GAS_RESERVE;
        fits = committed <= ENTRY_GAS_BUDGET;
        left = fits ? ENTRY_GAS_BUDGET - committed : 0;
    }

    /**
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     *                                                                    VIEW FUNCTIONS
     * :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::
     */

    /// @inheritdoc IBlockMeta
    function maxRegistrableGasLimit() external view returns (uint64) {
        // The bound register applies to a new entry.
        (, uint256 left) = gasBudgetLeft(totalGasAllocated, executions.length + 1);
        // The budget is below the uint64 maximum, so what it leaves fits.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(left);
    }

    /// @notice Returns all registered functions in their current execution order.
    /// @return targets An array of target contract addresses corresponding to each registered function.
    /// @return selectors An array of function selectors corresponding to each registered function.
    function getExecutions() external view returns (address[] memory targets, bytes4[] memory selectors) {
        uint256 len = executions.length;
        targets = new address[](len);
        selectors = new bytes4[](len);

        for (uint256 i = 0; i < len; i++) {
            (address target, bytes4 selector) = unpackExecution(executions[i]);

            targets[i] = target;
            selectors[i] = selector;
        }
    }

    /// @notice Returns the gas limit for a given (target, selector) pair.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector.
    /// @return gasLimit Gas limit allocated for the function.
    function getExecutionGasLimit(address _targetContract, bytes4 _selector) external view returns (uint64 gasLimit) {
        uint256 executionEntry = packExecution(_targetContract, _selector);
        uint256 index = findIndex(executionEntry);
        gasLimit = uint64(executions[index]);
    }

    /// @notice Returns all the registered target contracts.
    /// @return targetContracts Array of addresses representing all registered target contracts.
    function getTargetContracts() external view returns (address[] memory) {
        uint256 len = executions.length;
        address[] memory temp = new address[](len);
        uint256 count;

        for (uint256 i = 0; i < len; i++) {
            address targetContract = address(uint160(executions[i] >> 96));

            bool exists;
            for (uint256 j = 0; j < count; j++) {
                if (temp[j] == targetContract) {
                    exists = true;
                    break;
                }
            }

            if (!exists) {
                temp[count] = targetContract;
                count += 1;
            }
        }

        address[] memory targetContracts = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            targetContracts[i] = temp[i];
        }

        return targetContracts;
    }

    /// @notice Returns all the selectors of a target contract.
    /// @param _targetContract The target contract address.
    /// @return selectors Array of function selectors registered for the target contract.
    function getSelectors(address _targetContract) external view returns (bytes4[] memory) {
        uint256 len = executions.length;
        bytes4[] memory temp = new bytes4[](len);
        uint256 count;
    
        for (uint256 i = 0; i < len; i++) {
            (address target, bytes4 selector) = unpackExecution(executions[i]);

            if (target == _targetContract) {
                temp[count] = selector;
                count +=  1;
            }
        }
    
        bytes4[] memory selectors = new bytes4[](count);
        for (uint256 i = 0; i < count; i++) {
            selectors[i] = temp[i];
        }
    
        return selectors;
    }
    
    /// @notice Returns the target contract and selector at a given execution index.
    /// @param _index The position in the execution order array.
    /// @return target The target contract address.
    /// @return selector The function selector to be called on the target.
    function getExecutionAt(uint256 _index) external view returns (address target, bytes4 selector) {
        require(_index < executions.length, InvalidIndex());

        (target, selector) = unpackExecution(executions[_index]);
    }

    /// @notice Returns the execution index for a given target contract and selector.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector registered for the target.
    /// @return index The index in the execution order array.
    function getExecutionIndex(address _targetContract, bytes4 _selector) external view returns (uint256 index) {
        uint256 executionEntry = packExecution(_targetContract, _selector);

        return findIndex(executionEntry);
    }
    
    // ::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::: UPGRADEABILITY FUNCTIONS :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @notice Helper function that reverts when 'msg.sender' is not authorized to upgrade the contract.
    /// @dev called by 'upgradeTo' and 'upgradeToAndCall' in UUPSUpgradeable
    /// @dev must be called by 'owner'
    /// @param newImplementation address of the new implementation
    /// @dev nonReentrant: the implementation does not change while blockPrologue runs.
    function _authorizeUpgrade(address newImplementation) internal virtual override onlyOwner nonReentrant { }
}
