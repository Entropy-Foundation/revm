// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {BlockMeta} from "../src/BlockMeta.sol";
import {MultiSignatureWallet} from "../src/MultiSignatureWallet.sol";
import {MultisigBeacon} from "../src/MultisigBeacon.sol";
import {IBlockMeta} from "../src/interfaces/IBlockMeta.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {IERC173} from "../src/interfaces/IERC173.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {AUTOMATION_TASK_OWNER_INTERFACE_ID} from "../src/interfaces/IAutomationTaskOwner.sol";
import {IERC165} from "../src/interfaces/IERC165.sol";
import {Counter} from "./Counter.sol";
import {
    InitializeCycleMonitoring,
    AuthorizeAccount,
    EnableDisableAutomation,
    ExecuteTxn
} from "../script/GovActions.s.sol";

// The scripts read their inputs from environment variables in setUp(). vm.setEnv changes the
// environment of the whole test process, and forge runs test functions in parallel, so tests
// that each set different values could read one another's. The harnesses below set the scripts'
// inputs directly instead, and a single test (test_setUpReadsTheDocumentedEnvironmentNames) is
// the only one that touches the environment.

contract InitializeCycleMonitoringHarness is InitializeCycleMonitoring {
    function configure(address payable _wallet, address _blockMeta, address _registry, uint64 _gasLimit) external {
        multisigWalletAddr = _wallet;
        blockMetadata = _blockMeta;
        registry = _registry;
        selector = ICoreFacet.monitorCycleEnd.selector;
        selectorGasLimit = _gasLimit;
        timeout = 1 hours;
    }

    function inputs() external view returns (address, address, address, bytes4, uint64, uint64) {
        return (multisigWalletAddr, blockMetadata, registry, selector, selectorGasLimit, timeout);
    }
}

contract AuthorizeAccountHarness is AuthorizeAccount {
    function configure(address payable _wallet, address _registry, address _account) external {
        multisigWalletAddr = _wallet;
        automationRegistry = _registry;
        account = _account;
        timeout = 1 hours;
    }

    function inputs() external view returns (address, address, address, uint64) {
        return (multisigWalletAddr, automationRegistry, account, timeout);
    }
}

contract EnableDisableAutomationHarness is EnableDisableAutomation {
    function configure(address payable _wallet, address _registry, bool _enable) external {
        multisigWalletAddr = _wallet;
        automationRegistry = _registry;
        timeout = 1 hours;
        enable = _enable;
    }

    function inputs() external view returns (address, address, uint64, bool) {
        return (multisigWalletAddr, automationRegistry, timeout, enable);
    }
}

contract ExecuteTxnHarness is ExecuteTxn {
    function configure(address payable _wallet, uint256 _txIndex, bytes32 _contentHash) external {
        multisigWalletAddr = _wallet;
        txIndex = _txIndex;
        contentHash = _contentHash;
    }
}

/// @dev Declares `IAutomationTaskOwner` through ERC-165, as a task owner contract built on
/// `AutomationTaskOwnerBase` does.
contract DeclaredTaskOwner {
    function supportsInterface(bytes4 _interfaceId) external pure returns (bool) {
        return _interfaceId == type(IERC165).interfaceId || _interfaceId == AUTOMATION_TASK_OWNER_INTERFACE_ID;
    }
}

/// @dev Owned by the wallet like a real BlockMeta, but getExecutionIndex reverts with an error
/// other than SelectorNotRegistered, as a contract that is not a BlockMeta, or a failing call,
/// would.
contract UnexpectedRevertBlockMeta {
    error UnexpectedFailure(uint256 code);

    address public owner;

    constructor(address _owner) {
        owner = _owner;
    }

    function getExecutionIndex(address, bytes4) external pure returns (uint256) {
        revert UnexpectedFailure(42);
    }
}

contract GovActionsTest is Test {
    /// @dev BlockMeta.maxRegistrableGasLimit() with no entries: 63/64 * 63/64 of BLOCK_METADATA_GAS_LIMIT, less
    ///      PROLOGUE_GAS_RESERVE and the entry's ENTRY_GAS_RESERVE.
    uint64 constant FIRST_ENTRY_LIMIT = 16_228_524;
    uint64 constant SELECTOR_GAS_LIMIT = 9_000_000;

    MultiSignatureWallet wallet;
    BlockMeta blockMeta;
    // Stands in for the automation registry. BlockMeta.register only requires the target to have
    // code; the registry views the action scripts read (owner, isAutomationEnabled,
    // isAuthorizedSubmitter) are mocked per test.
    address registry;
    address secondOwner = address(0xB0B);

    function setUp() public {
        // The scripts broadcast without naming a sender, which signs as forge-std's
        // DEFAULT_SENDER, so it is one of the wallet's owners here. Two confirmations are
        // required: the submission counts as the submitter's, and secondOwner adds the other.
        address[] memory owners = new address[](2);
        owners[0] = DEFAULT_SENDER;
        owners[1] = secondOwner;

        MultisigBeacon beacon = new MultisigBeacon(address(new MultiSignatureWallet()), address(this));
        BeaconProxy walletProxy =
            new BeaconProxy(address(beacon), abi.encodeCall(MultiSignatureWallet.initialize, (owners, 2)));
        wallet = MultiSignatureWallet(payable(walletProxy));

        // Owned by the wallet, as genesis deploys it.
        ERC1967Proxy blockMetaProxy = new ERC1967Proxy(
            address(new BlockMeta()), abi.encodeCall(BlockMeta.initialize, (address(wallet)))
        );
        blockMeta = BlockMeta(address(blockMetaProxy));

        registry = address(new Counter());
        // Owned by the wallet, as genesis deploys the registry Diamond. A test that needs another
        // owner mocks it again; the latest mock for the same call wins.
        vm.mockCall(registry, abi.encodeCall(IERC173.owner, ()), abi.encode(address(wallet)));
    }

    function cycleMonitoring(uint64 gasLimit) internal returns (InitializeCycleMonitoringHarness script) {
        script = new InitializeCycleMonitoringHarness();
        script.configure(payable(address(wallet)), address(blockMeta), registry, gasLimit);
    }

    function registrationData(uint64 gasLimit) internal view returns (bytes memory) {
        return abi.encodeCall(IBlockMeta.register, (registry, ICoreFacet.monitorCycleEnd.selector, gasLimit));
    }

    /// @dev Registers an entry directly as the wallet, the way an earlier governance action would
    /// have, so a test can start from a BlockMeta that already has entries.
    function registerAsWallet(address target, bytes4 selector, uint64 gasLimit) internal {
        vm.prank(address(wallet));
        blockMeta.register(target, selector, gasLimit);
    }

    function test_submitsTheRegistrationToTheWallet() public {
        cycleMonitoring(SELECTOR_GAS_LIMIT).run();

        assertEq(wallet.txCount(), 1);
        (address to, uint256 value, uint24 confirmations,, bytes memory data) = wallet.getTransaction(0);
        assertEq(to, address(blockMeta));
        assertEq(value, 0);
        assertEq(confirmations, 1, "submission is the submitter's confirmation");
        assertEq(data, registrationData(SELECTOR_GAS_LIMIT));
        assertEq(
            wallet.getTransactionContentHash(0),
            wallet.hashTransactionContent(address(blockMeta), 0, registrationData(SELECTOR_GAS_LIMIT))
        );
    }

    /// @dev Submit with the script, confirm as the second owner, execute with ExecuteTxn: the
    /// sequence submit_governance_action.sh runs. The entry is registered at the requested limit.
    function test_submittedRegistrationExecutesThroughTheWallet() public {
        cycleMonitoring(SELECTOR_GAS_LIMIT).run();
        bytes32 contentHash = wallet.getTransactionContentHash(0);

        vm.prank(secondOwner);
        wallet.confirmTransaction(0, contentHash);

        ExecuteTxnHarness execute = new ExecuteTxnHarness();
        execute.configure(payable(address(wallet)), 0, contentHash);
        execute.run();

        assertEq(blockMeta.getExecutionGasLimit(registry, ICoreFacet.monitorCycleEnd.selector), SELECTOR_GAS_LIMIT);
        assertEq(blockMeta.totalGasAllocated(), SELECTOR_GAS_LIMIT);
        (address[] memory targets, bytes4[] memory selectors) = blockMeta.getExecutions();
        assertEq(targets.length, 1);
        assertEq(targets[0], registry);
        assertEq(selectors[0], ICoreFacet.monitorCycleEnd.selector);
    }

    /// @dev digest() hashes the call run() submits, for each action: it is what the wallet stores
    /// for that submission. submit_governance_action.sh compares it with the stored hash before
    /// resuming a pending transaction.
    function test_digestIsTheContentHashOfTheSubmittedCall() public {
        InitializeCycleMonitoringHarness monitoring = cycleMonitoring(SELECTOR_GAS_LIMIT);
        monitoring.run();
        assertEq(monitoring.digest(), wallet.getTransactionContentHash(0), "InitializeCycleMonitoring");

        address account = makeAddr("account");
        vm.mockCall(
            registry, abi.encodeCall(IRegistryFacet.isAuthorizedSubmitter, (account)), abi.encode(false)
        );
        AuthorizeAccountHarness authorize = new AuthorizeAccountHarness();
        authorize.configure(payable(address(wallet)), registry, account);
        authorize.run();
        assertEq(authorize.digest(), wallet.getTransactionContentHash(1), "AuthorizeAccount");

        vm.mockCall(registry, abi.encodeCall(ICoreViewFacet.isAutomationEnabled, ()), abi.encode(true));
        EnableDisableAutomationHarness disable = new EnableDisableAutomationHarness();
        disable.configure(payable(address(wallet)), registry, false);
        disable.run();
        assertEq(disable.digest(), wallet.getTransactionContentHash(2), "EnableDisableAutomation");
    }

    /// @dev Different actions, and the same action with different inputs, have different digests,
    /// so a resume that names an action other than the pending one is refused.
    function test_digestDiffersBetweenActionsAndInputs() public {
        bytes32 monitoring = cycleMonitoring(SELECTOR_GAS_LIMIT).digest();
        bytes32 monitoringOtherLimit = cycleMonitoring(SELECTOR_GAS_LIMIT - 1).digest();

        EnableDisableAutomationHarness enable = new EnableDisableAutomationHarness();
        enable.configure(payable(address(wallet)), registry, true);
        EnableDisableAutomationHarness disable = new EnableDisableAutomationHarness();
        disable.configure(payable(address(wallet)), registry, false);

        AuthorizeAccountHarness authorize = new AuthorizeAccountHarness();
        authorize.configure(payable(address(wallet)), registry, makeAddr("account"));

        bytes32[5] memory digests =
            [monitoring, monitoringOtherLimit, enable.digest(), disable.digest(), authorize.digest()];
        for (uint256 i; i < digests.length; i++) {
            for (uint256 j = i + 1; j < digests.length; j++) {
                assertNotEq(digests[i], digests[j]);
            }
        }
    }

    function test_acceptsTheLargestLimitBlockMetaAccepts() public {
        assertEq(blockMeta.maxRegistrableGasLimit(), FIRST_ENTRY_LIMIT);
        cycleMonitoring(FIRST_ENTRY_LIMIT).run();
        assertEq(wallet.txCount(), 1);
    }

    function test_refusesALimitAboveTheLargestBlockMetaAccepts() public {
        InitializeCycleMonitoringHarness script = cycleMonitoring(FIRST_ENTRY_LIMIT + 1);
        vm.expectRevert(bytes("SelectorGasLimit exceeds BlockMeta.maxRegistrableGasLimit()"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    /// @dev The bound covers every registered entry, its gas limit and its reserve, not only this one:
    /// a limit that fits the cap on its own is refused when another entry already holds part of it.
    function test_refusesALimitThatOtherEntriesLeaveNoRoomFor() public {
        uint64 otherEntry = FIRST_ENTRY_LIMIT - blockMeta.ENTRY_GAS_RESERVE() - SELECTOR_GAS_LIMIT + 1;
        registerAsWallet(registry, Counter.increment.selector, otherEntry);

        InitializeCycleMonitoringHarness script = cycleMonitoring(SELECTOR_GAS_LIMIT);
        vm.expectRevert(bytes("SelectorGasLimit exceeds BlockMeta.maxRegistrableGasLimit()"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    function test_acceptsALimitThatFitsBesideOtherEntries() public {
        uint64 otherEntry = FIRST_ENTRY_LIMIT - blockMeta.ENTRY_GAS_RESERVE() - SELECTOR_GAS_LIMIT;
        registerAsWallet(registry, Counter.increment.selector, otherEntry);

        cycleMonitoring(SELECTOR_GAS_LIMIT).run();
        assertEq(wallet.txCount(), 1);
    }

    function test_refusesWhenMonitorCycleEndIsAlreadyRegistered() public {
        registerAsWallet(registry, ICoreFacet.monitorCycleEnd.selector, SELECTOR_GAS_LIMIT);

        InitializeCycleMonitoringHarness script = cycleMonitoring(SELECTOR_GAS_LIMIT);
        vm.expectRevert(bytes("monitorCycleEnd is already registered in BlockMetadata"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    function test_refusesAZeroLimit() public {
        InitializeCycleMonitoringHarness script = cycleMonitoring(0);
        vm.expectRevert(bytes("SelectorGasLimit must be greater than zero"));
        script.run();
    }

    function test_refusesARegistryAddressWithoutCode() public {
        InitializeCycleMonitoringHarness script = new InitializeCycleMonitoringHarness();
        script.configure(payable(address(wallet)), address(blockMeta), address(0xDEAD), SELECTOR_GAS_LIMIT);
        vm.expectRevert(bytes("AutomationRegistry has no code at the given address"));
        script.run();
    }

    /// @dev A getExecutionIndex revert other than SelectorNotRegistered is passed through
    /// unchanged, not read as "not registered" (which would go on to submit) nor as "already
    /// registered".
    function test_passesThroughARevertThatIsNotSelectorNotRegistered() public {
        UnexpectedRevertBlockMeta stub = new UnexpectedRevertBlockMeta(address(wallet));
        InitializeCycleMonitoringHarness script = new InitializeCycleMonitoringHarness();
        script.configure(payable(address(wallet)), address(stub), registry, SELECTOR_GAS_LIMIT);

        vm.expectRevert(abi.encodeWithSelector(UnexpectedRevertBlockMeta.UnexpectedFailure.selector, 42));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    /// @dev BlockMeta.register is owner-only: a BlockMeta the wallet does not own would refuse the
    /// registration at execution.
    function test_refusesABlockMetaTheWalletDoesNotOwn() public {
        ERC1967Proxy otherProxy =
            new ERC1967Proxy(address(new BlockMeta()), abi.encodeCall(BlockMeta.initialize, (address(this))));
        InitializeCycleMonitoringHarness script = new InitializeCycleMonitoringHarness();
        script.configure(payable(address(wallet)), address(otherProxy), registry, SELECTOR_GAS_LIMIT);

        vm.expectRevert(bytes("BlockMetadata is not owned by FoundationWallet"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    function test_refusesABlockMetaAddressWithoutCode() public {
        InitializeCycleMonitoringHarness script = new InitializeCycleMonitoringHarness();
        script.configure(payable(address(wallet)), address(0xDEAD), registry, SELECTOR_GAS_LIMIT);
        vm.expectRevert(bytes("BlockMetadata has no code at the given address"));
        script.run();
    }

    function authorizeAccount(address account) internal returns (AuthorizeAccountHarness script) {
        script = new AuthorizeAccountHarness();
        script.configure(payable(address(wallet)), registry, account);
    }

    function test_authorizationIsSubmittedForANewAccount() public {
        address account = address(0xACC);
        vm.mockCall(registry, abi.encodeCall(IRegistryFacet.isAuthorizedSubmitter, (account)), abi.encode(false));

        authorizeAccount(account).run();

        (address to,,,, bytes memory data) = wallet.getTransaction(0);
        assertEq(to, registry);
        assertEq(data, abi.encodeCall(IConfigFacet.grantAuthorization, (account)));
    }

    /// @dev grantAuthorization reverts with AddressAlreadyExists for an authorized account.
    function test_refusesToAuthorizeAnAlreadyAuthorizedAccount() public {
        address account = address(0xACC);
        vm.mockCall(registry, abi.encodeCall(IRegistryFacet.isAuthorizedSubmitter, (account)), abi.encode(true));

        AuthorizeAccountHarness script = authorizeAccount(account);
        vm.expectRevert(bytes("AccountToAuthorize is already authorized"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    /// @dev The registry refuses the foundation wallet as a task owner, so an authorization of it
    /// could never be used to register a system task.
    function test_refusesToAuthorizeTheFoundationWallet() public {
        vm.mockCall(
            registry, abi.encodeCall(IRegistryFacet.isAuthorizedSubmitter, (address(wallet))), abi.encode(false)
        );

        AuthorizeAccountHarness script = authorizeAccount(address(wallet));
        vm.expectRevert(
            bytes(
                "AccountToAuthorize has code but does not declare IAutomationTaskOwner, so the registry refuses it as a task owner"
            )
        );
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    /// @dev A contract that declares `IAutomationTaskOwner`, such as a task owner the wallet
    /// administers, is authorized.
    function test_authorizationIsSubmittedForADeclaredTaskOwner() public {
        address account = address(new DeclaredTaskOwner());
        vm.mockCall(registry, abi.encodeCall(IRegistryFacet.isAuthorizedSubmitter, (account)), abi.encode(false));

        authorizeAccount(account).run();

        (address to,,,, bytes memory data) = wallet.getTransaction(0);
        assertEq(to, registry);
        assertEq(data, abi.encodeCall(IConfigFacet.grantAuthorization, (account)));
    }

    function test_refusesToAuthorizeTheZeroAddress() public {
        AuthorizeAccountHarness script = authorizeAccount(address(0));
        vm.expectRevert(bytes("AccountToAuthorize must not be the zero address"));
        script.run();
    }

    function test_refusesToAuthorizeOnARegistryTheWalletDoesNotOwn() public {
        vm.mockCall(registry, abi.encodeCall(IERC173.owner, ()), abi.encode(address(this)));

        AuthorizeAccountHarness script = authorizeAccount(address(0xACC));
        vm.expectRevert(bytes("AutomationRegistry is not owned by FoundationWallet"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    function test_enableIsSubmittedWhenAutomationIsDisabled() public {
        vm.mockCall(registry, abi.encodeCall(ICoreViewFacet.isAutomationEnabled, ()), abi.encode(false));
        EnableDisableAutomationHarness script = new EnableDisableAutomationHarness();
        script.configure(payable(address(wallet)), registry, true);

        script.run();

        (address to,,,, bytes memory data) = wallet.getTransaction(0);
        assertEq(to, registry);
        assertEq(data, abi.encodeCall(ICoreFacet.enableAutomation, ()));
    }

    function test_disableIsSubmittedWhenAutomationIsEnabled() public {
        vm.mockCall(registry, abi.encodeCall(ICoreViewFacet.isAutomationEnabled, ()), abi.encode(true));
        EnableDisableAutomationHarness script = new EnableDisableAutomationHarness();
        script.configure(payable(address(wallet)), registry, false);

        script.run();

        (,,,, bytes memory data) = wallet.getTransaction(0);
        assertEq(data, abi.encodeCall(ICoreFacet.disableAutomation, ()));
    }

    function test_refusesToEnableOnARegistryTheWalletDoesNotOwn() public {
        vm.mockCall(registry, abi.encodeCall(IERC173.owner, ()), abi.encode(address(this)));
        vm.mockCall(registry, abi.encodeCall(ICoreViewFacet.isAutomationEnabled, ()), abi.encode(false));
        EnableDisableAutomationHarness script = new EnableDisableAutomationHarness();
        script.configure(payable(address(wallet)), registry, true);

        vm.expectRevert(bytes("AutomationRegistry is not owned by FoundationWallet"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    function test_refusesToRequestTheStateAutomationIsAlreadyIn() public {
        vm.mockCall(registry, abi.encodeCall(ICoreViewFacet.isAutomationEnabled, ()), abi.encode(true));
        EnableDisableAutomationHarness script = new EnableDisableAutomationHarness();
        script.configure(payable(address(wallet)), registry, true);

        vm.expectRevert(bytes("Automation is already in the requested state"));
        script.run();
        assertEq(wallet.txCount(), 0);
    }

    /// @dev The only test that sets environment variables (see the note at the top of this file).
    /// The names are the keys of the on-chain EvmContractsDetails resource plus the action inputs,
    /// and are what submit_governance_action.sh and the README document.
    function test_setUpReadsTheDocumentedEnvironmentNames() public {
        vm.setEnv("FoundationWallet", vm.toString(address(wallet)));
        vm.setEnv("BlockMetadata", vm.toString(address(blockMeta)));
        vm.setEnv("AutomationRegistry", vm.toString(registry));
        vm.setEnv("SelectorGasLimit", "9000000");
        vm.setEnv("Timeout", "360");
        vm.setEnv("EnableAutomation", "true");
        vm.setEnv("AccountToAuthorize", vm.toString(address(0xACC)));

        InitializeCycleMonitoringHarness monitoring = new InitializeCycleMonitoringHarness();
        monitoring.setUp();
        (address w, address bm, address reg, bytes4 sel, uint64 gasLimit, uint64 timeout) = monitoring.inputs();
        assertEq(w, address(wallet));
        assertEq(bm, address(blockMeta));
        assertEq(reg, registry);
        assertEq(sel, bytes4(keccak256("monitorCycleEnd()")));
        assertEq(gasLimit, 9_000_000);
        assertEq(timeout, 360);

        EnableDisableAutomationHarness automation = new EnableDisableAutomationHarness();
        automation.setUp();
        (address w2, address reg2, uint64 timeout2, bool enable) = automation.inputs();
        assertEq(w2, address(wallet));
        assertEq(reg2, registry);
        assertEq(timeout2, 360);
        assertTrue(enable);

        AuthorizeAccountHarness authorization = new AuthorizeAccountHarness();
        authorization.setUp();
        (address w3, address reg3, address account, uint64 timeout3) = authorization.inputs();
        assertEq(w3, address(wallet));
        assertEq(reg3, registry);
        assertEq(account, address(0xACC));
        assertEq(timeout3, 360);
    }
}
