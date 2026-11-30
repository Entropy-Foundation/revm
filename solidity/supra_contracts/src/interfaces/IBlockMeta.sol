// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

interface IBlockMeta {
    /// @notice Thrown when the caller is not the VM signer.
    error CallerNotVmSigner();
    /// @notice Thrown when an out-of-bounds index is supplied.
    error InvalidIndex();
    /// @notice Thrown when a zero or otherwise invalid selector is supplied.
    error InvalidSelector();
    /// @notice Thrown when a (target, selector) pair is already registered.
    error SelectorAlreadyRegistered();
    /// @notice Thrown when a (target, selector) pair is not found in the execution list.
    error SelectorNotRegistered();
    /// @notice Thrown when a zero gas limit is supplied.
    error InvalidGasLimit();
    /// @notice Thrown when a gas cap is zero, above MAX_BLOCK_PROLOGUE_GAS_CAP, or too small for the registered entries'
    ///         gas limits and reserves.
    error InvalidGasCap();
    /// @notice Thrown when the entries' gas limits and reserves would not fit in the block prologue gas cap; see
    ///         'maxRegistrableGasLimit'.
    error GasCapExceeded();
    /// @notice Thrown when an empty execution array is provided to 'updateExecutionOrder'.
    error InvalidExecutionsLength();
    /// @notice Thrown by 'renounceOwnership', which is always disabled on BlockMeta: the execution list,
    ///         the gas cap and the upgrade authorisation are all owner-only, so the contract must always
    ///         have an owner. Same error name as MultisigBeacon's, so both system contracts surface it alike.
    error OwnershipRenunciationDisabled();

    /// @notice Emitted when a function selector is registered for per-block execution.
    /// @param targetContract Address of the target contract.
    /// @param selector Function selector to be called on the target contract.
    /// @param gasLimit Gas limit allocated for this function.
    event SelectorRegistered(address indexed targetContract, bytes4 indexed selector, uint64 indexed gasLimit);

    /// @notice Emitted when a function selector is removed from per-block execution.
    /// @param targetContract Address of the target contract.
    /// @param selector Deregistered function selector.
    /// @param gasLimit Gas limit that was allocated for this function.
    event SelectorDeregistered(address indexed targetContract, bytes4 indexed selector, uint64 gasLimit);

    /// @notice Emitted when the full execution order is replaced.
    /// @dev The log has no indexed parameter. executionOrder is ABI-encoded in the log data,
    ///      where a reader decodes it; an indexed array would be logged only as the keccak256 of
    ///      its encoding (Entropy-Foundation/smr-moonshot#4285).
    /// @param executionOrder Updated array of packed execution entries.
    event ExecutionOrderUpdated(uint256[] executionOrder);

    /// @notice Emitted when a per-block call to a registered function fails.
    /// @param targetContract Address of the target contract.
    /// @param selector Called function selector.
    /// @param returndata The data returned by the failed call, cut to its first MAX_LOGGED_RETURN_DATA (128) bytes.
    event CallFailed(address indexed targetContract, bytes4 indexed selector, bytes returndata);

    /// @notice Emitted when a per-block call to a registered function succeeds.
    /// @param targetContract Address of the target contract.
    /// @param selector Called function selector.
    event CallSucceeded(address indexed targetContract, bytes4 indexed selector);

    /// @notice Emitted when the block prologue gas cap is updated.
    /// @param cap The new gas cap for the entire block prologue.
    event BlockPrologueGasCapUpdated(uint64 indexed cap);

    /// @notice Registers a (target, selector) pair for per-block execution.
    /// @param _targetContract The target contract address.
    /// @param _selector Function selector to call on the target contract.
    /// @param _gasLimit Gas limit for this function.
    function register(address _targetContract, bytes4 _selector, uint64 _gasLimit) external;

    /// @notice Deregisters a (target, selector) pair by value.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector to deregister.
    function deregister(address _targetContract, bytes4 _selector) external;

    /// @notice Deregisters the entry at a given index in the execution order.
    /// @param _index Index in the executions array.
    function deregisterAt(uint256 _index) external;

    /// @notice Replaces the entire execution order with a new list of packed entries.
    /// @dev Each entry must be packed as [target(160) | selector(32) | gasLimit(64)].
    /// @param _executions Array of packed execution entries (target|selector|gasLimit) representing the new order.
    function updateExecutionOrder(uint256[] calldata _executions) external;

    /// @notice Sets the block prologue gas cap.
    /// @param _cap The new cap: greater than zero, at most MAX_BLOCK_PROLOGUE_GAS_CAP, and large enough for the
    ///        registered entries' gas limits and reserves.
    function setBlockPrologueGasCap(uint64 _cap) external;

    /// @notice Returns all registered (target, selector) pairs in execution order.
    /// @return targets Array of target contract addresses.
    /// @return selectors Array of function selectors corresponding to each target.
    function getExecutions() external view returns (address[] memory targets, bytes4[] memory selectors);

    /// @notice Returns the unique set of registered target contract addresses.
    /// @return targetContracts Deduplicated array of registered target addresses.
    function getTargetContracts() external view returns (address[] memory targetContracts);

    /// @notice Returns all selectors registered for a given target contract.
    /// @param _targetContract The target contract address.
    /// @return selectors Array of function selectors registered for the target.
    function getSelectors(address _targetContract) external view returns (bytes4[] memory selectors);

    /// @notice Returns the (target, selector) pair at a given execution index.
    /// @param _index Position in the execution order array.
    /// @return target The target contract address.
    /// @return selector The function selector to be called on the target.
    function getExecutionAt(uint256 _index) external view returns (address target, bytes4 selector);

    /// @notice Returns the execution index for a given (target, selector) pair.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector registered for the target.
    /// @return index The index in the execution order array.
    function getExecutionIndex(address _targetContract, bytes4 _selector) external view returns (uint256 index);

    /// @notice Returns the gas limit for a given (target, selector) pair.
    /// @param _targetContract The target contract address.
    /// @param _selector The function selector.
    /// @return gasLimit Gas limit allocated for calls to this function.
    function getExecutionGasLimit(address _targetContract, bytes4 _selector) external view returns (uint64 gasLimit);

    /// @notice Returns the block prologue gas cap.
    /// @return cap The gas cap.
    function blockPrologueGasCap() external view returns (uint64 cap);

    /// @notice Returns the largest gas limit 'register' accepts for a new entry under the current cap and entries, or
    ///         zero if the cap has no room for another entry.
    /// @dev The entries' gas limits, ENTRY_GAS_RESERVE (BlockMeta) for each entry, and PROLOGUE_GAS_RESERVE once must
    ///      fit in 3969/4096 (63/64 * 63/64) of the cap.
    /// @return gasLimit The largest gas limit a registration can have.
    function maxRegistrableGasLimit() external view returns (uint64 gasLimit);

    /// @notice Returns the sum of all per-entry gas limits currently registered.
    /// @return totalGas Total allocated gas.
    function totalGasAllocated() external view returns (uint64 totalGas);

    // ::::::::::::::::::::::::::::::::::::::::::::::::::::: OWNERSHIP (Ownable2Step) :::::::::::::::::::::::::::::::::::::::::::::::::::::
    // Declared here so a caller that binds only IBlockMeta (a governance script, a multisig submitter) can read the
    // owner and drive the two-step handover without importing OpenZeppelin's ABI. 'renounceOwnership' is not declared
    // here: on BlockMeta it always reverts (OwnershipRenunciationDisabled), so it is not part of the handover API.

    /// @notice Returns the current owner, the only account allowed to call the owner-only functions above.
    function owner() external view returns (address);

    /// @notice Returns the account nominated by 'transferOwnership' that has not accepted yet, or zero if none.
    function pendingOwner() external view returns (address);

    /// @notice Owner-only. Nominates `newOwner`; ownership moves only when `newOwner` calls 'acceptOwnership'.
    /// @dev Replaces any earlier nomination. Nominating the zero address cancels a pending nomination.
    function transferOwnership(address newOwner) external;

    /// @notice Completes a transfer started by 'transferOwnership'. Callable only by the pending owner.
    function acceptOwnership() external;
}