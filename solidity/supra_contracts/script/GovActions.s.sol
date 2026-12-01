// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Script, console} from "forge-std/Script.sol";
import {LibTaskOwner} from "../src/libraries/LibTaskOwner.sol";
import {IMultiSignatureWallet} from "../src/interfaces/IMultiSignatureWallet.sol";
import {IBlockMeta} from "../src/interfaces/IBlockMeta.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {IERC173} from "../src/interfaces/IERC173.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";

// Governance actions on the genesis-deployed EVM system contracts, each submitted through the
// foundation MultiSignatureWallet that owns them. submit_governance_action.sh drives one action
// end to end: owner 0 submits it with the action's script below, other owners confirm it with
// VoteForTxn until the wallet's threshold is met, and owner 0 executes it with ExecuteTxn.
//
// Every script reads its addresses from environment variables named after the keys of the
// on-chain `0x1::evm_config::EvmContractsDetails` resource (FoundationWallet, BlockMetadata,
// AutomationRegistry), so the values can be exported straight from that resource.
//
// Each action script checks, before submitting, the conditions under which the call it submits
// would revert when the owners execute it: that the wallet owns the target contract, and the
// target function's own checks. The multisig makes the call only at execution, so an action that
// fails there has already cost the submitter and every confirming owner a transaction. The checks
// read the chain's committed state, so an identical action still pending in the wallet is not
// seen; submit_governance_action.sh resumes a pending action instead of submitting it again.

/// @dev Shared by the governance action scripts below: each one submits a single action to the
/// foundation multisig wallet. Factored out so the three submitters can't drift apart on how
/// they submit, and so the assigned transaction index and content digest are surfaced the same
/// way for every action.
abstract contract GovSubmitAction is Script {
    address payable multisigWalletAddr;
    uint64 timeout;

    /// @dev Reverts unless the foundation wallet owns `_target`. Both target kinds expose an
    /// ERC-173 owner(): BlockMeta through OwnableUpgradeable, the automation registry Diamond
    /// through its OwnershipFacet. Their owner-only functions revert for any other caller, so an
    /// address of a contract the wallet does not own (another network's, or a stale value) would
    /// otherwise pass every other check and fail only at execution.
    function requireOwnedByWallet(address _target, string memory _name) internal view {
        require(_target.code.length > 0, string.concat(_name, " has no code at the given address"));
        address owner = IERC173(_target).owner();
        console.log(string.concat(_name, " owner: "), owner);
        require(owner == multisigWalletAddr, string.concat(_name, " is not owned by FoundationWallet"));
    }

    /// @dev Submits a governance action and prints the digest that VoteForTxn and ExecuteTxn
    /// must be given to confirm/execute it. The transaction index this submission is assigned
    /// becomes known only from the SubmitTransaction event in this run's own broadcast receipt,
    /// once the submission has landed. Do not read it from getNextTransactionIndex: a
    /// different submission landing first would misattribute the index.
    function submit(address _to, uint256 _value, bytes memory _data) internal {
        IMultiSignatureWallet wallet = IMultiSignatureWallet(multisigWalletAddr);

        console.log("Submitting governance action:");
        console.log("  to: ", _to);
        console.log("  value: ", _value);
        console.log("  data: ");
        console.logBytes(_data);
        logContentHash(wallet.hashTransactionContent(_to, _value, _data));

        wallet.submitTransaction(_to, _value, timeout, _data);
    }

    /// @dev Broadcasts the submission of this action's call (`actionCall`) to the wallet. Each
    /// action's `run` calls it after its own checks of the chain state.
    function submitActionCall() internal {
        vm.startBroadcast();
        (address to, bytes memory data) = actionCall();
        submit(to, 0, data);
        vm.stopBroadcast();
    }

    /// @dev The call this action submits through the wallet: its target and calldata, built from
    /// the inputs setUp() read. Every action submits it with zero value. `run` submits it and
    /// `digest` hashes it, so the two cannot describe different calls.
    function actionCall() internal view virtual returns (address to, bytes memory data);

    /// @dev Prints the content hash of the call this action would submit, without checking the
    /// chain state or submitting anything. submit_governance_action.sh runs it, as
    /// `forge script GovActions.s.sol:<action> --sig "digest()"`, before resuming a pending
    /// transaction, and resumes only if the wallet holds this hash at the given index, so that
    /// the confirmations go to the action named on its command line.
    function digest() public view returns (bytes32 contentHash) {
        (address to, bytes memory data) = actionCall();
        contentHash = IMultiSignatureWallet(multisigWalletAddr).hashTransactionContent(to, 0, data);
        logContentHash(contentHash);
    }

    /// @dev Prints `_contentHash` as a single `TxnContentHash: 0x...` line, the form
    /// submit_governance_action.sh reads from stdout. The hash is derived from this run's own
    /// inputs, not read back from the chain.
    function logContentHash(bytes32 _contentHash) private pure {
        console.log(string.concat("TxnContentHash: ", vm.toString(_contentHash)));
    }
}

/// @dev Registers the automation registry's monitorCycleEnd() as a BlockMeta block-prologue
/// entry. Until it is registered, the automation cycle never leaves the state genesis put it in
/// and every registered task stays pending: genesis deploys BlockMeta with an empty entry list.
contract InitializeCycleMonitoring is GovSubmitAction {
    address blockMetadata;
    address registry;
    bytes4 selector;
    uint64 selectorGasLimit;

    function setUp() public {
        multisigWalletAddr = payable(vm.envAddress("FoundationWallet"));
        blockMetadata = vm.envAddress("BlockMetadata");
        registry = vm.envAddress("AutomationRegistry");
        selector = ICoreFacet.monitorCycleEnd.selector;
        // Gas the block prologue allots to this entry in every block. It has to cover the
        // worst-case cost of monitorCycleEnd at the registry's current task capacities (see
        // crates/supra-extension/src/AUTOMATION_REGISTRY_GAS_GUIDE.md): an entry that runs out of
        // gas fails silently, with only a CallFailed event, and the cycle stops advancing.
        selectorGasLimit = uint64(vm.envUint("SelectorGasLimit"));
        timeout = uint64(vm.envUint("Timeout"));
    }

    function run() public {
        checkRegistrable();

        submitActionCall();
    }

    function actionCall() internal view override returns (address, bytes memory) {
        return (blockMetadata, abi.encodeCall(IBlockMeta.register, (registry, selector, selectorGasLimit)));
    }

    /// @dev Reverts, with the reason BlockMeta.register would give, when the registration this
    /// script is about to submit cannot succeed against the chain's current state: register is
    /// owner-only, and it refuses a zero gas limit, a target without code, a pair that is already
    /// registered, and a total allocation over the callable share of the block prologue gas cap.
    function checkRegistrable() internal view {
        requireOwnedByWallet(blockMetadata, "BlockMetadata");
        require(selectorGasLimit > 0, "SelectorGasLimit must be greater than zero");
        require(registry.code.length > 0, "AutomationRegistry has no code at the given address");

        IBlockMeta blockMeta = IBlockMeta(blockMetadata);

        // getExecutionIndex returns for a registered pair and reverts with SelectorNotRegistered
        // for an unregistered one. Any other revert means the address is not a BlockMeta, or the
        // call itself failed, and is passed through rather than read as "not registered".
        try blockMeta.getExecutionIndex(registry, selector) returns (uint256 index) {
            console.log("monitorCycleEnd is already registered at execution index: ", index);
            revert("monitorCycleEnd is already registered in BlockMetadata");
        } catch (bytes memory reason) {
            // Truncating to the first four bytes is the point: they are the custom error's
            // selector, and a shorter reason pads with zeros, which matches no selector.
            // forge-lint: disable-next-line(unsafe-typecast)
            if (bytes4(reason) != IBlockMeta.SelectorNotRegistered.selector) {
                assembly {
                    revert(add(reason, 32), mload(reason))
                }
            }
        }

        // The same bound BlockMeta.register applies: the sum of every registered entry's gas
        // limit must stay within the share of the block prologue gas cap that the 63/64
        // forwarding rule leaves callable.
        uint64 gasCap = blockMeta.blockPrologueGasCap();
        uint64 allocated = blockMeta.totalGasAllocated();
        uint256 callableCap = (uint256(gasCap) * 63) / 64;
        console.log("Block prologue gas cap: ", gasCap);
        console.log("Gas already allocated to other entries: ", allocated);
        console.log("Selector gas limit: ", selectorGasLimit);
        console.log("Largest selector gas limit that fits: ", callableCap > allocated ? callableCap - allocated : 0);
        require(
            uint256(allocated) + selectorGasLimit <= callableCap,
            "SelectorGasLimit exceeds the callable share of the block prologue gas cap"
        );
    }
}

/// @dev Authorizes an account to register system automation tasks.
contract AuthorizeAccount is GovSubmitAction {
    address automationRegistry;
    address account;

    function setUp() public {
        multisigWalletAddr = payable(vm.envAddress("FoundationWallet"));
        automationRegistry = vm.envAddress("AutomationRegistry");
        account = vm.envAddress("AccountToAuthorize");
        timeout = uint64(vm.envUint("Timeout"));
    }

    function run() public {
        // grantAuthorization is owner-only and reverts with AddressAlreadyExists for an account
        // that is already authorized.
        requireOwnedByWallet(automationRegistry, "AutomationRegistry");
        require(account != address(0), "AccountToAuthorize must not be the zero address");
        require(
            !IRegistryFacet(automationRegistry).isAuthorizedSubmitter(account),
            "AccountToAuthorize is already authorized"
        );
        // grantAuthorization refuses an account the registry does not accept as a task owner
        // (LibTaskOwner, the same code the facet runs). The foundation wallet is such an account
        // (smr-moonshot #4922); its tasks belong to a task owner contract it administers.
        require(
            LibTaskOwner.isAccepted(account),
            "AccountToAuthorize has code but does not declare IAutomationTaskOwner, so the registry refuses it as a task owner"
        );

        submitActionCall();
    }

    function actionCall() internal view override returns (address, bytes memory) {
        return (automationRegistry, abi.encodeCall(IConfigFacet.grantAuthorization, (account)));
    }
}

/// @dev Turns the automation feature on (EnableAutomation=true) or off (EnableAutomation=false).
contract EnableDisableAutomation is GovSubmitAction {
    address automationRegistry;
    bool enable;

    function setUp() public {
        multisigWalletAddr = payable(vm.envAddress("FoundationWallet"));
        automationRegistry = vm.envAddress("AutomationRegistry");
        timeout = uint64(vm.envUint("Timeout"));
        enable = vm.envBool("EnableAutomation");
    }

    function run() public {
        // enableAutomation and disableAutomation are owner-only, and each reverts when the
        // feature is already in the requested state.
        requireOwnedByWallet(automationRegistry, "AutomationRegistry");
        bool enabled = ICoreViewFacet(automationRegistry).isAutomationEnabled();
        console.log("Automation enabled: ", enabled);
        require(enabled != enable, "Automation is already in the requested state");

        submitActionCall();
    }

    function actionCall() internal view override returns (address, bytes memory) {
        bytes memory data =
            enable ? abi.encodeCall(ICoreFacet.enableAutomation, ()) : abi.encodeCall(ICoreFacet.disableAutomation, ());
        return (automationRegistry, data);
    }
}

contract VoteForTxn is Script {
    address payable multisigWalletAddr;
    uint256 txIndex;
    bytes32 contentHash;

    function setUp() public {
        multisigWalletAddr = payable(vm.envAddress("FoundationWallet"));
        txIndex = uint256(vm.envUint("GOV_TXN_INDEX"));
        contentHash = vm.envBytes32("GOV_TXN_CONTENT_HASH");
    }

    function run() public {
        IMultiSignatureWallet wallet = IMultiSignatureWallet(multisigWalletAddr);
        console.log("Txn count", wallet.txCount());

        // getTransaction reverts if txIndex does not exist or has expired, the same conditions
        // confirmTransaction itself checks. Caught here only so the operator sees that
        // diagnosis in the log; the catch block itself aborts the run, so a missing or expired
        // transaction is never confirmed.
        try wallet.getTransaction(txIndex) returns (address to, uint256 value, uint24, uint64, bytes memory data) {
            console.log("Confirming txIndex: ", txIndex);
            console.log("  to: ", to);
            console.log("  value: ", value);
            console.log("  data: ");
            console.logBytes(data);
            console.log(string.concat("  expected content hash: ", vm.toString(contentHash)));
            console.log(
                string.concat("  on-chain content hash: ", vm.toString(wallet.getTransactionContentHash(txIndex)))
            );
        } catch {
            revert("No live transaction at this index (does not exist, or expired); refusing to confirm.");
        }

        vm.startBroadcast();
        wallet.confirmTransaction(txIndex, contentHash);
        vm.stopBroadcast();
    }
}

contract ExecuteTxn is Script {
    address payable multisigWalletAddr;
    uint256 txIndex;
    bytes32 contentHash;

    function setUp() public {
        multisigWalletAddr = payable(vm.envAddress("FoundationWallet"));
        txIndex = uint256(vm.envUint("GOV_TXN_INDEX"));
        contentHash = vm.envBytes32("GOV_TXN_CONTENT_HASH");
    }

    function run() public {
        IMultiSignatureWallet wallet = IMultiSignatureWallet(multisigWalletAddr);

        // getTransaction reverts if txIndex does not exist or has expired, the same conditions
        // executeTransaction itself checks. Caught here only so the operator sees that
        // diagnosis in the log; the catch block itself aborts the run, so a missing or expired
        // transaction is never executed.
        try wallet.getTransaction(txIndex) returns (address to, uint256 value, uint24, uint64, bytes memory data) {
            console.log("Executing txIndex: ", txIndex);
            console.log("  to: ", to);
            console.log("  value: ", value);
            console.log("  data: ");
            console.logBytes(data);
            console.log(string.concat("  expected content hash: ", vm.toString(contentHash)));
            console.log(
                string.concat("  on-chain content hash: ", vm.toString(wallet.getTransactionContentHash(txIndex)))
            );
        } catch {
            revert("No live transaction at this index (does not exist, or expired); refusing to execute.");
        }

        vm.startBroadcast();
        wallet.executeTransaction(txIndex, contentHash);
        vm.stopBroadcast();
    }
}
