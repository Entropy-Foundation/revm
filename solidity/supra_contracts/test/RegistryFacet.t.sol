// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Vm} from "forge-std/Vm.sol";
import {BaseDiamondTest, FailingERC20} from "./BaseDiamondTest.t.sol";
import {EvmGasConfigMock} from "./EvmGasConfigMock.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";
import {IRegistryViewFacet} from "../src/interfaces/IRegistryViewFacet.sol";
import {LibCommon} from "../src/libraries/LibCommon.sol";
import {LibUtils} from "../src/libraries/LibUtils.sol";
import {DataLengthCaps, TaskMetadata} from "../src/libraries/LibAppStorage.sol";
import {WrappedSupra} from "../src/WrappedSupra.sol";

contract RegistryFacetTest is BaseDiamondTest {

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'register' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'register' reverts if automation is not enabled.
    function testRegisterRevertsIfAutomationNotEnabled() public {
        // Disable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.AutomationNotEnabled.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,                            // payload
            predicate,                          // predicate
            uint64(block.timestamp + 1250),     // expiryTime
            uint128(100_000),                   // maxGasAmount
            uint128(4 gwei),                    // gasPriceCap
            uint128(60.1 ether),                // automationFeeCapForCycle
            0,                                  // priority
            auxData                             // aux data
        );
    }

    /// @dev Test to ensure 'register' reverts if registration is disabled.
    function testRegisterRevertsIfRegistrationDisabled() public {
        // Disable registration
        vm.prank(admin);
        IConfigFacet(diamondAddr).disableRegistration();

        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.RegistrationDisabled.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,                            // payload
            predicate,                          // predicate
            uint64(block.timestamp + 1250),     // expiryTime
            uint128(100_000),                   // maxGasAmount
            uint128(4 gwei),                    // gasPriceCap
            uint128(60.1 ether),                // automationFeeCapForCycle
            0,                                  // priority
            auxData                             // aux data
        );
    }

    /// @dev Test to ensure 'register' reverts if predicate target address is zero.
    function testRegisterRevertsIfPredicateTargetZero() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        
        // Create predicate with address(0) as target 
        bytes memory predicate = createPredicate(address(0));
        
        vm.expectRevert(LibUtils.AddressCannotBeZero.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if predicate target address is EOA.
    function testRegisterRevertsIfPredicateTargetEoa() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        
        // Create predicate with EOA as target address
        bytes memory predicate = createPredicate(alice);
        
        vm.expectRevert(LibUtils.AddressCannotBeEOA.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if predicate payload is empty.
    function testRegisterRevertsIfPredicatePayloadEmpty() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 

        bytes memory predicate = abi.encode(diamondAddr, bytes(""));

        vm.expectRevert(IRegistryFacet.InvalidPayloadLength.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    } 
    
    /// @dev Test to ensure 'register' reverts if predicate payload is too short.
    function testRegisterRevertsIfPredicatePayloadTooShort() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 

        bytes memory invalidPayload = hex"1234";    // 2 bytes

        bytes memory predicate = abi.encode(diamondAddr, invalidPayload);

        vm.expectRevert(IRegistryFacet.InvalidPayloadLength.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if predicate updates state.
    function testRegisterRevertsIfPredicateUpdatesState() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);
    
        // Create predicate that updates state
        bytes memory invalidPredicate = abi.encode(
            diamondAddr, abi.encodeCall(IRegistryFacet.register, (
                payload,
                predicate,
                uint64(block.timestamp + 1250),
                uint128(100_000),
                uint128(4 gwei),
                uint128(60.1 ether),
                0,
                auxData
            ))
        );
        
        vm.expectRevert(IRegistryFacet.StaticCallToPredicateFailed.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            invalidPredicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if task capacity is reached.
    function testRegisterRevertsIfTaskCapacityReached() public {
        address diamond = deployCustomRegistry();

        registerUst(diamond, 2450);
        registerUst(diamond, 2450);
        assertEq(IRegistryViewFacet(diamond).totalTasks(), 2);
        
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamond);
        
        // Third registration should revert with TaskCapacityReached
        vm.expectRevert(IRegistryFacet.TaskCapacityReached.selector);

        vm.prank(alice);
        IRegistryFacet(diamond).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            2,
            auxData
        );
    }
    
    /// @dev Test to ensure 'register' reverts if predicate returns invalid data length.
    function testRegisterRevertsIfPredicateReturnsInvalidLength() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        
        // Create predicate that does not return 32 bytes
        bytes memory predicate = abi.encode(diamondAddr, abi.encodeCall(ICoreViewFacet.getCycleInfo, ())); 

        vm.expectRevert(IRegistryFacet.InvalidReturnLengthOfPredicate.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if predicate returns invalid return type.
    function testRegisterRevertsIfPredicateReturnsInvalidType() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        
        // Create predicate that doesn't return boolean
        bytes memory predicate = abi.encode(diamondAddr, abi.encodeCall(ICoreViewFacet.getCycleDuration, ()));

        vm.expectRevert(IRegistryFacet.InvalidReturnTypeOfPredicate.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if expiry time is equal to or less than registration time.
    function testRegisterRevertsIfInvalidExpiryTime() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);
        
        vm.expectRevert(IRegistryFacet.InvalidExpiryTime.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp),        // Invalid expiryTime
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if task duration is greater than the task duration cap.
    function testRegisterRevertsIfInvalidTaskDuration() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.InvalidTaskDuration.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + (3600 * 24 * 7) + 1),     // Invalid task duration
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if task expires before the next cycle.
    function testRegisterRevertsIfTaskExpiresBeforeNextCycle() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.TaskExpiresBeforeNextCycle.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1200),     // Task expires before next cycle
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if payload target address is zero.
    function testRegisterRevertsIfPayloadTargetZero() public {
        bytes[] memory auxData;
        // Invalid address: address(0)
        bytes memory payload = createPayload(0, address(0), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(LibUtils.AddressCannotBeZero.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if payload calldata is empty.
    function testRegisterRevertsIfPayloadCalldataEmpty() public {
        bytes[] memory auxData;

        // Create payload with empty calldata
        bytes memory payload = createPayload(0, address(wsupra), bytes("")); 

        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.InvalidPayloadLength.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if calldata length is less than 4 bytes.
    function testRegisterRevertsIfPayloadCalldataTooShort() public {
        bytes[] memory auxData;

        // Create payload with invalid calldata
        bytes memory payload = createPayload(0, address(wsupra), hex"1234"); 

        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.InvalidPayloadLength.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if payload target address is EOA.
    function testRegisterRevertsIfPayloadTargetEoa() public {
        bytes[] memory auxData;
        // Invalid address: EOA address being passed
        bytes memory payload = createPayload(0, alice, abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(LibUtils.AddressCannotBeEOA.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if 0 is passed as max gas amount.
    function testRegisterRevertsIfMaxGasAmountZero() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.InvalidMaxGasAmount.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(0),                         // maxGasAmount
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' rejects a near-zero max gas amount via the predicate
    /// gas-starvation mitigation (distinct from the maxGasAmount==0 case above, which is caught
    /// by the explicit InvalidMaxGasAmount check before validatePredicate ever runs). This proves
    /// the DoS mitigation actually works: a task can't under-fund its predicate's gas and still
    /// register, since validatePredicate's staticcall is gas-limited to maxGasAmount.
    function testRegisterRevertsIfMaxGasAmountTooLowForPredicate() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.StaticCallToPredicateFailed.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(1),                         // maxGasAmount: nonzero, but too little gas for the predicate staticcall
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if 0 is passed as gas price cap.
    function testRegisterRevertsIfGasPriceCapZero() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.InvalidGasPriceCap.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(0),                       // gasPriceCap         
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if automation fee cap is less than the estimated automation fee.
    function testRegisterRevertsIfAutomationFeeCapLessThanEstimated() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(
            abi.encodeWithSelector(
                IRegistryFacet.InsufficientFeeCapForCycle.selector,
                3 ether
            )
        );

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(0),                       // automationFeeCapForCycle
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if gas committed exceeds the registry max gas cap.
    function testRegisterRevertsIfGasCommittedExceedsMaxGasCap() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        // The registry's aggregate cap is 20M, above the default per-transaction cap, so the
        // per-transaction cap is raised to let this task reach the aggregate check it is about.
        EvmGasConfigMock.mockTxGasLimitCap(vm, 20_000_001);

        vm.expectRevert(IRegistryFacet.GasCommittedExceedsMaxGasCap.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(20_000_001),            // Gas exceeds max gas cap
            uint128(4 gwei),
            uint128(6835 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if the task's max gas amount is above the chain's
    /// per-transaction gas cap, since the chain would refuse every transaction built for it.
    function testRegisterRevertsIfMaxGasAmountExceedsChainCap() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);
        uint128 maxGasAmount = uint128(EvmGasConfigMock.DEFAULT_TX_GAS_LIMIT_CAP) + 1;

        vm.expectRevert(
            abi.encodeWithSelector(
                IRegistryFacet.MaxGasAmountExceedsChainCap.selector,
                maxGasAmount,
                EvmGasConfigMock.DEFAULT_TX_GAS_LIMIT_CAP
            )
        );

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            maxGasAmount,                     // one above the chain's per-transaction cap
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure the chain-cap check runs before the predicate is evaluated: a task over
    /// the cap whose predicate would also fail is refused for the cap, without running the predicate.
    function testRegisterChecksChainCapBeforePredicate() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        // WrappedSupra has no isRegistrationEnabled, so this predicate's staticcall reverts.
        bytes memory predicate = createPredicate(address(wsupra));
        uint128 maxGasAmount = uint128(EvmGasConfigMock.DEFAULT_TX_GAS_LIMIT_CAP) + 1;

        vm.expectRevert(
            abi.encodeWithSelector(
                IRegistryFacet.MaxGasAmountExceedsChainCap.selector,
                maxGasAmount,
                EvmGasConfigMock.DEFAULT_TX_GAS_LIMIT_CAP
            )
        );

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            maxGasAmount,
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure 'register' reverts if the UST's gas price cap is below the chain's
    /// minimum gas price, since the chain would refuse every transaction built for it.
    function testRegisterRevertsIfGasPriceCapBelowMinimum() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);
        uint128 gasPriceCap = uint128(EvmGasConfigMock.DEFAULT_MIN_GAS_PRICE) - 1;

        vm.expectRevert(
            abi.encodeWithSelector(
                IRegistryFacet.GasPriceCapBelowMinimum.selector,
                gasPriceCap,
                EvmGasConfigMock.DEFAULT_MIN_GAS_PRICE
            )
        );

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            gasPriceCap,                      // one wei below the chain's minimum gas price
            uint128(60.1 ether),
            0,
            auxData
        );
    }

    /// @dev Test to ensure both bounds are inclusive: a UST whose max gas amount is exactly the
    /// chain's cap and whose gas price cap is exactly the minimum gas price is registered.
    function testRegisterAcceptsTaskAtChainCapAndMinimumGasPrice() public {
        // registerUst registers 100,000 gas at 4 gwei, so the chain is set to exactly those figures.
        EvmGasConfigMock.mockTxGasLimitCap(vm, 100_000);
        EvmGasConfigMock.mockMinGasPrice(vm, 4 gwei);

        registerUst(diamondAddr, 1250);

        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
    }

    /// @dev Test to ensure 'register' reverts when 'transferFrom' returns false.
    function testRegisterRevertsIfTransferFromFails() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);

        vm.etch(address(wsupra), address(new FailingERC20()).code);

        vm.expectRevert(IRegistryFacet.TransferFailed.selector);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            2,
            auxData
        );
        vm.stopPrank();
    }

    /// @dev Test to ensure 'register' reverts if a cycle transition is in progress.
    function testRegisterRevertsIfCycleTransitionInProgress() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 startTime, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startTime + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.CycleTransitionInProgress.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            2,
            auxData
        );
    }

    /// @dev Test to ensure 'register' registers a UST.
    function testRegister() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);
        
        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);

        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            4,
            auxData
        );
        vm.stopPrank();

        TaskMetadata memory taskMetadata = IRegistryViewFacet(diamondAddr).getTaskDetails(0);
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);

        uint256[] memory userTasks = IRegistryViewFacet(diamondAddr).getTasksByAddress(alice);
        assertEq(userTasks.length, 1);
        assertEq(userTasks[0], 0);

        assertEq(IRegistryViewFacet(diamondAddr).getNextTaskIndex(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 100_000);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);
        assertEq(wsupra.balanceOf(diamondAddr), 61.1 ether);
        assertEq(wsupra.balanceOf(alice), 38.9 ether);

        assertEq(taskMetadata.maxGasAmount, 100_000);
        assertEq(taskMetadata.gasPriceCap, 4 gwei);
        assertEq(taskMetadata.automationFeeCapForCycle, 60.1 ether);
        assertEq(taskMetadata.depositFee, 60.1 ether);
        assertEq(taskMetadata.txHash, keccak256("txHash"));
        assertEq(taskMetadata.taskIndex, 0);
        assertEq(taskMetadata.registrationTime, uint64(block.timestamp));
        assertEq(taskMetadata.expiryTime, uint64(block.timestamp + 1250));
        assertEq(taskMetadata.priority, 0);
        assertEq(uint8(taskMetadata.taskType), 0);
        assertEq(uint8(taskMetadata.taskState), 0);
        assertEq(taskMetadata.owner, alice);
        assertEq(taskMetadata.payloadTx, payload);
        assertEq(taskMetadata.predicate, predicate);
        assertEq(taskMetadata.auxData, auxData);
    }

    /// @dev Test to ensure 'register' emits event 'TaskRegistered'.
    function testRegisterEmitsEvent() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);
        
        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);

        TaskMetadata memory taskMetadata = TaskMetadata({ 
            maxGasAmount: 100_000, 
            gasPriceCap: 4 gwei, 
            automationFeeCapForCycle: 60.1 ether, 
            depositFee: 60.1 ether, 
            txHash: keccak256("txHash"), 
            taskIndex: 0, 
            registrationTime: uint64(block.timestamp), 
            expiryTime: uint64(block.timestamp + 1250), 
            priority: 0, 
            owner: alice, 
            taskType: LibCommon.TaskType.UST, 
            taskState: LibCommon.TaskState.PENDING, 
            payloadTx: payload,
            predicate: predicate, 
            auxData: auxData
        });

        vm.expectEmit(true, true, false, true, diamondAddr);
        emit IRegistryFacet.TaskRegistered(0, alice, 1 ether, 60.1 ether, taskMetadata);

        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
        vm.stopPrank();
    }

    /// @dev Test to ensure the 'TaskRegistered' log carries the task record in its data, so a
    /// reader of the raw log decodes the task with the event's ABI (#4285). taskIndex and owner are
    /// the only topics after topic0; the fees and the TaskMetadata are ABI-encoded in the data.
    function testRegisterLogCarriesTaskMetadataInData() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);

        // Record only the registration's logs, so findLog sees exactly one TaskRegistered.
        vm.recordLogs();
        IRegistryFacet(diamondAddr).register(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(100_000),
            uint128(4 gwei),
            uint128(60.1 ether),
            0,
            auxData
        );
        vm.stopPrank();

        Vm.Log memory log = findLog(vm.getRecordedLogs(), diamondAddr, IRegistryFacet.TaskRegistered.selector);

        // Topics: the event signature, then the two value-typed indexed parameters.
        assertEq(log.topics.length, 3, "TaskRegistered has topic0, taskIndex and owner");
        assertEq(log.topics[1], bytes32(uint256(0)), "topic1 is taskIndex");
        assertEq(log.topics[2], bytes32(uint256(uint160(alice))), "topic2 is owner");

        (uint128 registrationFee, uint128 lockedDepositFee, TaskMetadata memory logged) =
            abi.decode(log.data, (uint128, uint128, TaskMetadata));
        assertEq(registrationFee, 1 ether, "registrationFee");
        assertEq(lockedDepositFee, 60.1 ether, "lockedDepositFee");

        // Named fields first, so a mismatch reports which field differs.
        assertEq(logged.taskIndex, 0, "taskIndex");
        assertEq(logged.owner, alice, "owner");
        assertEq(logged.txHash, keccak256("txHash"), "txHash");
        assertEq(logged.payloadTx, payload, "payloadTx");
        assertEq(logged.predicate, predicate, "predicate");
        assertEq(logged.auxData.length, 0, "auxData");

        // The decoded record equals the stored one in every field.
        TaskMetadata memory stored = IRegistryViewFacet(diamondAddr).getTaskDetails(0);
        assertEq(keccak256(abi.encode(logged)), keccak256(abi.encode(stored)), "logged record equals stored record");
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'updateDataLengthCaps' :::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev payloadTx's inner callData is only length-checked (>= 4 bytes) and decoded at
    /// registration time, never executed here — so zero-filled bytes are safe content, and this
    /// gives exact control over `_payloadTx.length` via the abi.encode(uint128,address,bytes,
    /// AccessListEntry[]) layout: total = 192 + ceil(callDataLen/32)*32 with an empty access list.
    function payloadOfLength(uint256 _totalLength) internal view returns (bytes memory) {
        LibCommon.AccessListEntry[] memory emptyAccessList;
        bytes memory callData = new bytes(_totalLength - 192);
        return abi.encode(uint128(0), address(wsupra), callData, emptyAccessList);
    }

    /// @dev Unlike payloadTx, the predicate's callData IS executed (via staticcall), so it must
    /// stay a valid call to `_target`. `isRegistrationEnabled()` takes no arguments, so trailing
    /// zero-padding after its 4-byte selector is harmless and gives exact control over
    /// `_predicate.length` via the abi.encode(address,bytes) layout: total = 96 + ceil(callDataLen/32)*32.
    function paddedPredicate(address _target, uint256 _totalLength) internal pure returns (bytes memory) {
        uint256 callDataLen = _totalLength - 96;
        bytes memory callData = abi.encodePacked(IConfigFacet.isRegistrationEnabled.selector, new bytes(callDataLen - 4));
        return abi.encode(_target, callData);
    }

    /// @dev Test to ensure 'updateDataLengthCaps' reverts if not called by the owner.
    function testUpdateDataLengthCapsRevertsIfNotOwner() public {
        vm.expectRevert();
        vm.prank(alice);
        IConfigFacet(diamondAddr).updateDataLengthCaps(8192, 4096, 100, 10);
    }

    /// @dev Test to ensure 'updateDataLengthCaps' buffers the caps, emits an event, and that the
    /// caps apply at the next cycle boundary (Entropy-Foundation/smr-moonshot#4755).
    function testUpdateDataLengthCapsBuffersUntilCycleBoundary() public {
        DataLengthCaps memory expected = LibCommon.newDataLengthCaps(8192, 4096, 100, 10);
        vm.expectEmit(diamondAddr);
        emit IConfigFacet.DataLengthCapsBufferUpdated(expected);

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateDataLengthCaps(8192, 4096, 100, 10);

        DataLengthCaps memory buffered = IConfigFacet(diamondAddr).getDataLengthCapsBuffer();
        assertEq(buffered.maxPayloadLength, 8192);
        assertEq(buffered.storedWords, expected.storedWords);
        // Registrations are still checked against the caps in force.
        uint16 maxPayloadLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPayloadLength;
        uint16 maxPredicateLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPredicateLength;
        uint16 maxAuxDataLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataLength;
        uint16 maxAuxDataEntries = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataEntries;
        assertEq(maxPayloadLength, 4096);
        assertEq(maxAuxDataEntries, 0);

        endCycleAsVmSigner(diamondAddr);

        maxPayloadLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPayloadLength;

        maxPredicateLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPredicateLength;

        maxAuxDataLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataLength;

        maxAuxDataEntries = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataEntries;
        assertEq(maxPayloadLength, 8192);
        assertEq(maxPredicateLength, 4096);
        assertEq(maxAuxDataLength, 100);
        assertEq(maxAuxDataEntries, 10);
        assertEq(IConfigFacet(diamondAddr).getDataLengthCapsBuffer().maxPayloadLength, 0, "buffer cleared");
    }

    /// @dev Test to ensure 'updateDataLengthCaps' rejects a payload cap that is not a multiple of 32:
    /// an ABI-encoded payloadTx is always a whole number of 32-byte words.
    function testUpdateDataLengthCapsRevertsIfPayloadCapNotWordAligned() public {
        vm.expectRevert(LibCommon.PayloadLengthCapNotWordAligned.selector);
        vm.prank(admin);
        IConfigFacet(diamondAddr).updateDataLengthCaps(2000, 2048, 0, 0);
    }

    /// @dev Test to ensure 'updateDataLengthCaps' rejects a predicate cap that is not a multiple of 32.
    function testUpdateDataLengthCapsRevertsIfPredicateCapNotWordAligned() public {
        vm.expectRevert(LibCommon.PredicateLengthCapNotWordAligned.selector);
        vm.prank(admin);
        IConfigFacet(diamondAddr).updateDataLengthCaps(4096, 2047, 0, 0);
    }

    /// @dev Test to ensure 'register' rejects a payloadTx whose length is not a whole number of
    /// 32-byte words, although abi.decode would accept its trailing byte.
    function testRegisterRevertsIfPayloadNotWordAligned() public {
        bytes[] memory auxData;
        bytes memory payload = abi.encodePacked(createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)), hex"01");

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        vm.expectRevert(IRegistryFacet.PayloadNotWordAligned.selector);
        IRegistryFacet(diamondAddr).register(
            payload, createPredicate(diamondAddr), uint64(block.timestamp + 2450), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 2, auxData
        );
        vm.stopPrank();
    }

    /// @dev Test to ensure 'register' rejects a predicate whose length is not a whole number of
    /// 32-byte words.
    function testRegisterRevertsIfPredicateNotWordAligned() public {
        bytes[] memory auxData;
        bytes memory predicate = abi.encodePacked(createPredicate(diamondAddr), hex"01");

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        vm.expectRevert(IRegistryFacet.PredicateNotWordAligned.selector);
        IRegistryFacet(diamondAddr).register(
            createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)), predicate, uint64(block.timestamp + 2450), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 2, auxData
        );
        vm.stopPrank();
    }

    /// @dev Test to ensure the auxData caps are not constrained to multiples of 32, and that the
    /// default payload and predicate caps set at deployment are multiples of 32.
    function testDataLengthCapsAlignmentAppliesToPayloadAndPredicateOnly() public {
        uint16 maxPayloadLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPayloadLength;
        uint16 maxPredicateLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPredicateLength;
        assertEq(maxPayloadLength % 32, 0, "default payload cap is word-aligned");
        assertEq(maxPredicateLength % 32, 0, "default predicate cap is word-aligned");

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateDataLengthCaps(4096, 2048, 101, 3);
        endCycleAsVmSigner(diamondAddr);
        uint16 maxAuxDataLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataLength;
        uint16 maxAuxDataEntries = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataEntries;
        assertEq(maxAuxDataLength, 101, "auxData length cap is not constrained");
        assertEq(maxAuxDataEntries, 3);
    }

    /// @dev Test to ensure the default data length caps set at init match the documented defaults.
    function testGetDataLengthCapsReturnsDefaults() public view {
        uint16 maxPayloadLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPayloadLength;
        uint16 maxPredicateLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxPredicateLength;
        uint16 maxAuxDataLength = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataLength;
        uint16 maxAuxDataEntries = IConfigFacet(diamondAddr).getDataLengthCaps().maxAuxDataEntries;
        assertEq(maxPayloadLength, 4096);
        assertEq(maxPredicateLength, 2048);
        assertEq(maxAuxDataLength, 0);
        assertEq(maxAuxDataEntries, 0);
    }

    /// @dev Test to ensure 'register' succeeds when payloadTx is exactly at the default cap.
    function testRegisterSucceedsAtPayloadLengthCap() public {
        bytes[] memory auxData;
        bytes memory payload = payloadOfLength(4096);
        assertEq(payload.length, 4096);
        bytes memory predicate = createPredicate(diamondAddr);

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
        vm.stopPrank();
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure 'register' reverts when payloadTx exceeds the default cap.
    function testRegisterRevertsIfPayloadExceedsCap() public {
        bytes[] memory auxData;
        bytes memory payload = payloadOfLength(4128);
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.PayloadTooLarge.selector);
        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
    }

    /// @dev Test to ensure 'register' succeeds when predicate is exactly at the default cap.
    function testRegisterSucceedsAtPredicateLengthCap() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = paddedPredicate(diamondAddr, 2048);
        assertEq(predicate.length, 2048);

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
        vm.stopPrank();
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure 'register' reverts when predicate exceeds the default cap.
    function testRegisterRevertsIfPredicateExceedsCap() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = paddedPredicate(diamondAddr, 2080);

        vm.expectRevert(IRegistryFacet.PredicateTooLarge.selector);
        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
    }

    /// @dev Test to ensure 'register' reverts on any non-empty auxData given the default
    /// maxAuxDataLength of 0 — nothing consumes auxData yet, so its default contribution to
    /// storage/copy cost is zero until an owner deliberately raises the cap.
    function testRegisterRevertsIfAuxDataExceedsDefaultCap() public {
        bytes[] memory auxData = new bytes[](1);
        auxData[0] = new bytes(1);
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.AuxDataTooLarge.selector);
        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
    }

    /// @dev Test to ensure 'register' bounds the number of auxData entries independently of their
    /// combined byte length.
    function testRegisterRevertsIfAuxDataEntryCountExceedsDefaultCap() public {
        bytes[] memory auxData = new bytes[](1);
        auxData[0] = new bytes(0);
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.AuxDataTooLarge.selector);
        vm.prank(alice);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
    }

    /// @dev Test to ensure a previously-rejected auxData size succeeds once the owner raises the cap.
    function testRegisterSucceedsWithAuxDataAfterOwnerRaisesCap() public {
        bytes[] memory auxData = new bytes[](2);
        auxData[0] = new bytes(50);
        auxData[1] = new bytes(50);
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateDataLengthCaps(4096, 2048, 100, 2);
        // The caps apply at the next cycle boundary.
        endCycleAsVmSigner(diamondAddr);

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
        vm.stopPrank();
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure 'register' bounds the combined byte length of the auxData entries
    /// independently of their number: two entries are within an entry-count cap of 2, and their
    /// 101 bytes are one byte above a total-length cap of 100. The 100-byte case is accepted by
    /// 'testRegisterSucceedsWithAuxDataAfterOwnerRaisesCap'.
    function testRegisterRevertsIfAuxDataTotalLengthExceedsCap() public {
        bytes[] memory auxData = new bytes[](2);
        auxData[0] = new bytes(50);
        auxData[1] = new bytes(51);
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateDataLengthCaps(4096, 2048, 100, 2);
        // The caps apply at the next cycle boundary.
        endCycleAsVmSigner(diamondAddr);

        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        vm.expectRevert(IRegistryFacet.AuxDataTooLarge.selector);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(block.timestamp + 1250), uint128(100_000), uint128(4 gwei), uint128(60.1 ether), 0, auxData
        );
        vm.stopPrank();
    }

    // ::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'registerSystemTask' :::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'registerSystemTask' reverts if caller is not authorized.
    function testRegisterSystemTaskRevertsIfUnauthorizedCaller() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.UnauthorizedAccount.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).registerSystemTask(
            payload,                            // payload
            predicate,                          // predicate
            uint64(block.timestamp + 1250),     // expiryTime
            uint128(100_000),                   // maxGasAmount
            2,                                  // priority
            auxData                             // aux data
        );
    }

    /// @dev Test to ensure 'registerSystemTask' reverts if automation is not enabled.
    function testRegisterSystemTaskRevertsIfAutomationNotEnabled() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        vm.expectRevert(IRegistryFacet.AutomationNotEnabled.selector);
        registerGst(diamondAddr, 2450);
    }

    /// @dev Test to ensure 'registerSystemTask' reverts if registration is disabled.
    function testRegisterSystemTaskRevertsIfRegistrationDisabled() public {
        vm.prank(admin);
        IConfigFacet(diamondAddr).disableRegistration();
    
        vm.expectRevert(IRegistryFacet.RegistrationDisabled.selector);
        registerGst(diamondAddr, 2450);
    }

    /// @dev Test to ensure 'registerSystemTask' reverts if system task capacity is reached.
    function testRegisterSystemTaskRevertsIfSysTaskCapacityReached() public {
        address diamond = deployCustomRegistry();

        registerGst(diamond, 2450);
        registerGst(diamond, 2450);
        assertEq(IRegistryViewFacet(diamond).totalTasks(), 2);
        assertEq(IRegistryViewFacet(diamond).totalSystemTasks(), 2);
        
        // Third registration should revert with TaskCapacityReached
        vm.expectRevert(IRegistryFacet.TaskCapacityReached.selector);
        registerGst(diamond, 2450);
    }

    /// @dev Test to ensure 'registerSystemTask' reverts if task duration is greater than system task duration cap.
    function testRegisterSystemTaskRevertsIfInvalidTaskDuration() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.expectRevert(IRegistryFacet.InvalidTaskDuration.selector);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).registerSystemTask(
            payload,
            predicate,
            uint64(block.timestamp + (3600 * 24 * 180) + 1),     // Invalid task duration
            uint128(100_000), 
            2, 
            auxData
        );   
    }
    
    /// @dev Test to ensure 'registerSystemTask' reverts if gas committed exceeds the system registry max gas cap.
    function testRegisterSystemTaskRevertsIfGasCommittedExceedsMaxGasCap() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        // As for the UST twin: the per-transaction cap is raised above the 20M aggregate cap so
        // the task reaches the aggregate check.
        EvmGasConfigMock.mockTxGasLimitCap(vm, 20_000_001);

        vm.expectRevert(IRegistryFacet.GasCommittedExceedsMaxGasCap.selector);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).registerSystemTask(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            uint128(20_000_001),                 // Gas exceeds max gas cap
            2,
            auxData
        );
    }

    /// @dev Test to ensure 'registerSystemTask' reverts if the task's max gas amount is above the
    /// chain's per-transaction gas cap: a GST's transaction is bounded by the same cap as a UST's.
    function testRegisterSystemTaskRevertsIfMaxGasAmountExceedsChainCap() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);
        uint128 maxGasAmount = uint128(EvmGasConfigMock.DEFAULT_TX_GAS_LIMIT_CAP) + 1;

        vm.expectRevert(
            abi.encodeWithSelector(
                IRegistryFacet.MaxGasAmountExceedsChainCap.selector,
                maxGasAmount,
                EvmGasConfigMock.DEFAULT_TX_GAS_LIMIT_CAP
            )
        );

        vm.prank(bob);
        IRegistryFacet(diamondAddr).registerSystemTask(
            payload,
            predicate,
            uint64(block.timestamp + 1250),
            maxGasAmount,                        // one above the chain's per-transaction cap
            2,
            auxData
        );
    }

    /// @dev Test to ensure a GST is registered at exactly the chain's cap, and is exempt from the
    /// minimum gas price: GSTs are executed at a gas price of 0, so no floor applies to them.
    function testRegisterSystemTaskAcceptsTaskAtChainCapWhateverTheMinimumGasPrice() public {
        // registerGst registers 100,000 gas, so the cap is set to exactly that, and the floor to
        // the highest figure the precompile could serve.
        EvmGasConfigMock.mockTxGasLimitCap(vm, 100_000);
        EvmGasConfigMock.mockMinGasPrice(vm, type(uint256).max);

        registerGst(diamondAddr, 1250);

        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 1);
    }

    /// @dev Test to ensure 'registerSystemTask' registers a GST.
    function testRegisterSystemTask() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).registerSystemTask(
            payload,                            // payload
            predicate,                          // predicate
            uint64(block.timestamp + 1250),     // expiryTime
            uint128(100_000),                   // maxGasAmount
            2,                                  // priority
            auxData                             // aux data
        );
        
        TaskMetadata memory taskMetadata = IRegistryViewFacet(diamondAddr).getTaskDetails(0);
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertTrue(IRegistryViewFacet(diamondAddr).ifSysTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 1);

        uint256[] memory userTasks = IRegistryViewFacet(diamondAddr).getTasksByAddress(bob);
        assertEq(userTasks.length, 1);
        assertEq(userTasks[0], 0);

        assertEq(IRegistryViewFacet(diamondAddr).getNextTaskIndex(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 100_000);

        assertEq(taskMetadata.maxGasAmount, 100_000);
        assertEq(taskMetadata.gasPriceCap, 0);
        assertEq(taskMetadata.automationFeeCapForCycle, 0);
        assertEq(taskMetadata.depositFee, 0);
        assertEq(taskMetadata.txHash, keccak256("txHash"));
        assertEq(taskMetadata.taskIndex, 0);
        assertEq(taskMetadata.registrationTime, uint64(block.timestamp));
        assertEq(taskMetadata.expiryTime, uint64(block.timestamp + 1250));
        assertEq(taskMetadata.priority, 2);
        assertEq(uint8(taskMetadata.taskType), 1);
        assertEq(uint8(taskMetadata.taskState), 0);
        assertEq(taskMetadata.owner, bob);
        assertEq(taskMetadata.payloadTx, payload);
        assertEq(taskMetadata.predicate, predicate);
        assertEq(taskMetadata.auxData, auxData);
    }

    /// @dev Test to ensure 'registerSystemTask' emits event 'SystemTaskRegistered'.
    function testRegisterSystemTaskEmitsEvent() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)); 
        bytes memory predicate = createPredicate(diamondAddr);

        TaskMetadata memory taskMetadata = TaskMetadata({ 
            maxGasAmount: 100_000, 
            gasPriceCap: 0, 
            automationFeeCapForCycle: 0, 
            depositFee: 0, 
            txHash: keccak256("txHash"), 
            taskIndex: 0, 
            registrationTime: uint64(block.timestamp), 
            expiryTime: uint64(block.timestamp + 1250), 
            priority: 2, 
            owner: bob, 
            taskType: LibCommon.TaskType.GST, 
            taskState: LibCommon.TaskState.PENDING, 
            payloadTx: payload,
            predicate: predicate, 
            auxData: auxData
        });

        vm.expectEmit(true, true, false, true);
        emit IRegistryFacet.SystemTaskRegistered(0, bob, block.timestamp, taskMetadata);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).registerSystemTask(
            payload,                            // payload
            predicate,                          // predicate
            uint64(block.timestamp + 1250),     // expiryTime
            uint128(100_000),                   // maxGasAmount
            2,                                  // priority
            auxData                             // aux data
        );
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'cancelTasks' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'cancelTasks' reverts if automation is not enabled.
    function testCancelTasksRevertsIfAutomationNotEnabled() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        vm.expectRevert(IRegistryFacet.AutomationNotEnabled.selector);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelTasks' reverts if input array is empty. 
    function testCancelTasksRevertsIfInputArrayEmpty() public {
        uint64[] memory taskIndexes;
        vm.expectRevert(IRegistryFacet.TaskIndexesCannotBeEmpty.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelTasks' does nothing if task does not exist.
    function testCancelTasksDoesNothingIfTaskDoesNotExist() public {
        testRegister();
        
        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 5;

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);

        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);
    }

    /// @dev Test to ensure 'cancelTasks' reverts if task type is not UST.
    function testCancelTasksRevertsIfTaskTypeNotUST() public {
        testRegisterSystemTask();
        vm.expectRevert(IRegistryFacet.UnsupportedTaskOperation.selector);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.prank(bob);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelTasks' reverts if caller is not the task owner.
    function testCancelTasksRevertsIfUnauthorizedCaller() public {
        testRegister();
        vm.expectRevert(IRegistryFacet.UnauthorizedAccount.selector);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.prank(bob);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelTasks' cancels a UST.
    function testCancelTasks() public {
        testRegister();
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getTasksByAddress(alice).length, 0);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
        assertEq(wsupra.balanceOf(diamondAddr), 31.05 ether);
        assertEq(wsupra.balanceOf(alice), 68.95 ether);
    }

    // :::::::::::::::::::::::::::::: Owner removal in the registration block (Entropy-Foundation/smr-moonshot#4920) ::::::::::::::::::::::::::::::

    /// @dev Expects `_call` from `_caller` to revert because task `_taskIndex` was registered in
    /// the current block, and the task to remain registered.
    function expectRemovalRefusedInRegistrationBlock(address _caller, bytes memory _call, uint64 _taskIndex) internal {
        vm.prank(_caller);
        vm.expectRevert(abi.encodeWithSelector(IRegistryFacet.TaskRemovalInRegistrationBlock.selector, _taskIndex));
        (bool ok, ) = diamondAddr.call(_call);
        // expectRevert makes a reverting call report success; the assertion guards the call itself.
        assertTrue(ok, "expected revert was matched");
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(_taskIndex), "task kept");
    }

    /// @dev An owner cannot cancel or stop a UST in the block it was registered in, and can from
    /// the next block on.
    function testUstRemovalIsRefusedInItsRegistrationBlock() public {
        registerUst(diamondAddr, 2450);
        uint64[] memory taskIndexes = new uint64[](1);

        expectRemovalRefusedInRegistrationBlock(alice, abi.encodeCall(IRegistryFacet.cancelTasks, (taskIndexes)), 0);
        expectRemovalRefusedInRegistrationBlock(alice, abi.encodeCall(IRegistryFacet.stopTasks, (taskIndexes)), 0);

        nextBlock();
        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0), "cancelled from the next block");
    }

    /// @dev The same holds for a GST and its owner's cancelSystemTasks and stopSystemTasks.
    function testGstRemovalIsRefusedInItsRegistrationBlock() public {
        registerGst(diamondAddr, 2450);
        uint64[] memory taskIndexes = new uint64[](1);

        expectRemovalRefusedInRegistrationBlock(bob, abi.encodeCall(IRegistryFacet.cancelSystemTasks, (taskIndexes)), 0);
        expectRemovalRefusedInRegistrationBlock(bob, abi.encodeCall(IRegistryFacet.stopSystemTasks, (taskIndexes)), 0);

        nextBlock();
        vm.prank(bob);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0), "stopped from the next block");
    }

    /// @dev A batch holding one task registered in the current block is refused as a whole, so
    /// no task of the batch is removed.
    function testBatchWithATaskOfTheRegistrationBlockIsRefused() public {
        registerUst(diamondAddr, 2450); // task 0
        nextBlock();
        registerUst(diamondAddr, 2450); // task 1, in the current block

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 0;
        taskIndexes[1] = 1;
        expectRemovalRefusedInRegistrationBlock(alice, abi.encodeCall(IRegistryFacet.cancelTasks, (taskIndexes)), 1);
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0), "earlier task kept with the batch");
    }

    /// @dev The registry owner's removal is not restricted: it is not open to arbitrary accounts.
    function testRegistryOwnerRemovesATaskInItsRegistrationBlock() public {
        registerUst(diamondAddr, 2450);
        uint64[] memory taskIndexes = new uint64[](1);

        vm.prank(admin);
        IConfigFacet(diamondAddr).removeTasks(taskIndexes);
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure 'cancelTasks' emits event 'TasksCancelled'.
    function testCancelTasksEmitsEvent() public {
        testRegister();
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        LibCommon.TaskCancelled[] memory cancelledTasks = new LibCommon.TaskCancelled[](1);
        cancelledTasks[0] = LibCommon.TaskCancelled(0, LibCommon.TaskType.UST, keccak256("txHash"));
        
        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksCancelled(cancelledTasks, alice);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelTasks' emits TasksCancelled containing only the tasks actually
    /// cancelled, even when the input also contains non-existent indexes.
    function testCancelTasksEmitsOnlyExistingTasks() public {
        testRegister(); // task 0
        registerUst(diamondAddr, 2450); // task 1
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 1;
        taskIndexes[1] = 999; // does not exist

        LibCommon.TaskCancelled[] memory expectedCancelledTasks = new LibCommon.TaskCancelled[](1);
        expectedCancelledTasks[0] = LibCommon.TaskCancelled(1, LibCommon.TaskType.UST, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksCancelled(expectedCancelledTasks, alice);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskIndexes);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure 'cancelTasks' on an already-ACTIVE task (post cycle-transition) only
    /// flips its state to CANCELLED and reduces the gas committed for the next cycle, rather than
    /// removing it from storage the way cancelling a PENDING task does.
    function testCancelTasksSetsStateToCancelledForActiveTask() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 100_000);

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;
        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(taskUint64);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(uint8(IRegistryViewFacet(diamondAddr).getTaskDetails(0).taskState), uint8(LibCommon.TaskState.CANCELLED));
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 0);
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'cancelSystemTasks' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'cancelSystemTasks' reverts if automation is not enabled. 
    function testCancelSystemTasksRevertsIfAutomationNotEnabled() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.AutomationNotEnabled.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelSystemTasks' reverts if input array is empty. 
    function testCancelSystemTasksRevertsIfInputArrayEmpty() public {
        uint64[] memory taskIndexes;
        vm.expectRevert(IRegistryFacet.TaskIndexesCannotBeEmpty.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelSystemTasks' does nothing if task does not exist. 
    function testCancelSystemTasksDoesNothingIfTaskDoesNotExist() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 5;

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);

        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 1);
    }

    /// @dev Test to ensure 'cancelSystemTasks' reverts if task type is not GST. 
    function testCancelSystemTasksRevertsIfTaskTypeNotGST() public {
        testRegister();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.UnsupportedTaskOperation.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelSystemTasks' reverts if caller is not the task owner. 
    function testCancelSystemTasksRevertsIfUnauthorizedCaller() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.UnauthorizedAccount.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelSystemTasks' cancels a GST. 
    function testCancelSystemTasks() public {
        testRegisterSystemTask();
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.prank(bob);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertFalse(IRegistryViewFacet(diamondAddr).ifSysTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).getTasksByAddress(bob).length, 0);
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 0);
    }

    /// @dev Test to ensure 'cancelSystemTasks' emits event 'TasksCancelled'. 
    function testCancelSystemTasksEmitsEvent() public {
        testRegisterSystemTask();
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        LibCommon.TaskCancelled[] memory cancelledTasks = new LibCommon.TaskCancelled[](1);
        cancelledTasks[0] = LibCommon.TaskCancelled(0, LibCommon.TaskType.GST, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksCancelled(cancelledTasks, bob);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelSystemTasks' emits TasksCancelled containing only the tasks
    /// actually cancelled, even when the input also contains non-existent indexes.
    function testCancelSystemTasksEmitsOnlyExistingTasks() public {
        testRegisterSystemTask(); // task 0
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 0;
        taskIndexes[1] = 999; // does not exist

        LibCommon.TaskCancelled[] memory expectedCancelledTasks = new LibCommon.TaskCancelled[](1);
        expectedCancelledTasks[0] = LibCommon.TaskCancelled(0, LibCommon.TaskType.GST, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksCancelled(expectedCancelledTasks, bob);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'cancelSystemTasks' on an already-ACTIVE GST (post cycle-transition)
    /// only flips its state to CANCELLED and reduces the sys gas committed for the next cycle,
    /// rather than removing it from storage the way cancelling a PENDING task does.
    function testCancelSystemTasksSetsStateToCancelledForActiveTask() public {
        registerGst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 100_000);

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;
        vm.prank(bob);
        IRegistryFacet(diamondAddr).cancelSystemTasks(taskUint64);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(uint8(IRegistryViewFacet(diamondAddr).getTaskDetails(0).taskState), uint8(LibCommon.TaskState.CANCELLED));
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 0);
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'stopTasks' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'stopTasks' reverts if automation is not enabled. 
    function testStopTasksRevertsIfAutomationNotEnabled() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        uint64[] memory taskIndexes;
        vm.expectRevert(IRegistryFacet.AutomationNotEnabled.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopTasks' reverts when cycle transition is in progress.
    function testStopTasksRevertsIfCycleTransitionInProgress() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        ( , uint64 startTime, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startTime + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.expectRevert(IRegistryFacet.CycleTransitionInProgress.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);
    }
    
    /// @dev Test to ensure 'stopTasks' reverts if input array is empty. 
    function testStopTasksRevertsIfInputArrayEmpty() public {
        uint64[] memory taskIndexes;
        vm.expectRevert(IRegistryFacet.TaskIndexesCannotBeEmpty.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopTasks' reverts if caller is not the task owner. 
    function testStopTasksRevertsIfUnauthorizedCaller() public {
        testRegister();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.UnauthorizedAccount.selector);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopTasks' reverts if task type is not UST. 
    function testStopTasksRevertsIfTaskTypeNotUST() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.UnsupportedTaskOperation.selector);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopTasks' does nothing if task does not exist. 
    function testStopTasksDoesNothingIfTaskDoesNotExist() public {
        testRegister();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 5;

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);

        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);
    }

    /// @dev Test to ensure 'stopTasks' stops the input UST tasks. 
    function testStopTasks() public {
        testRegister();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;

        vm.deal(alice, 200 ether);
        vm.prank(alice);
        wsupra.deposit{value: 100 ether}();

        processCycleTransition(diamondAddr, taskIndexes);

        assertEq(wsupra.balanceOf(diamondAddr), 64.1 ether);
        assertEq(wsupra.balanceOf(alice), 135.9 ether);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getTasksByAddress(alice).length, 0);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
        assertEq(wsupra.balanceOf(diamondAddr), 3.9375 ether);
        assertEq(wsupra.balanceOf(alice), 196.0625 ether);
    }

    /// @dev Test to ensure 'stopTasks' emits event 'TasksStopped'.  
    function testStopTasksEmitsEvent() public {
        testRegister();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;

        vm.deal(alice, 200 ether);
        vm.prank(alice);
        wsupra.deposit{value: 100 ether}();

        processCycleTransition(diamondAddr, taskIndexes);

        LibCommon.TaskStopped[] memory stoppedTasks = new LibCommon.TaskStopped[](1);
        stoppedTasks[0] = LibCommon.TaskStopped(0, 60.1 ether, 0.0625 ether, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksStopped(stoppedTasks, alice);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);
    }

    /// @dev Test to ensure 'stopTasks' emits TasksStopped containing only the tasks actually
    /// stopped, even when the input also contains non-existent indexes.
    function testStopTasksEmitsOnlyExistingTasks() public {
        registerUst(diamondAddr, 2450); // task 0
        registerUst(diamondAddr, 2450); // task 1
        nextBlock();

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 1;
        taskIndexes[1] = 999; // does not exist

        LibCommon.TaskStopped[] memory expectedStoppedTasks = new LibCommon.TaskStopped[](1);
        expectedStoppedTasks[0] = LibCommon.TaskStopped(1, 30.05 ether, 0, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksStopped(expectedStoppedTasks, alice);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskIndexes);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure stopping a PENDING task refunds half the deposit.
    function testStopPendingTask() public {
        registerUst(diamondAddr, 2450);
        nextBlock();

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;

        uint256 balanceBefore = wsupra.balanceOf(alice);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(wsupra.balanceOf(alice), balanceBefore + 30.05 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
    }

    /// @dev Test to ensure stopping an expired task refunds the full deposit but returns 0 cycle fee.
    function testStopExpiredTask() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        
        processCycleTransition(diamondAddr, taskIndexes);

        // Warp past expiry (task was registered with expiry time = block.timestamp + 1250)
        vm.warp(block.timestamp + 1251);

        uint256 balanceBefore = wsupra.balanceOf(alice);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 3 ether);

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;
        
        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(wsupra.balanceOf(alice), balanceBefore + 60.1 ether);  // Cycle fee refund = 0, deposit refund = 60.1 ether
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 0 ether);
    }

    /// @dev Locks in cycleLockedFees's current accounting behavior for a task stopped shortly
    /// after its first active cycle begins, left intentionally as-is.
    function testStopTasksLeavesStuckCycleLockedFeesResidualForFirstCycleShortMarginTask() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.deal(alice, 5000 ether);
        vm.startPrank(alice);
        wsupra.deposit{value: 5000 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        // Expiry is 5 seconds past cycle 1's end (1201) -- a tiny margin into cycle 2.
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(1206), uint128(5_000_000), uint128(4 gwei), uint128(1000 ether), 0, auxData
        );
        vm.stopPrank();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);

        // Charged a full cycle's fee at registration-to-active transition (PENDING branch).
        uint256 cycleLockedFeesAfterCharge = IRegistryViewFacet(diamondAddr).getCycleLockedFees();
        assertEq(cycleLockedFeesAfterCharge, 150 ether);

        // Stop the task early in cycle 2 (t=1203), well before its actual expiry (1206).
        vm.warp(1203);
        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;
        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);

        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 149.375 ether);
    }

    /// @dev Locks in that the behavior documented above persists across an empty-registry cycle
    /// boundary.
    function testStuckCycleLockedFeesPersistsThroughEmptyFastPathCycle() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.deal(alice, 5000 ether);
        vm.startPrank(alice);
        wsupra.deposit{value: 5000 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(1206), uint128(5_000_000), uint128(4 gwei), uint128(1000 ether), 0, auxData
        );
        vm.stopPrank();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);

        vm.warp(1203);
        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;
        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);

        uint256 stuckAfterStop = IRegistryViewFacet(diamondAddr).getCycleLockedFees();
        assertEq(stuckAfterStop, 149.375 ether);
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 0);

        // Advance through the next (now-empty) cycle boundary.
        (, uint64 start2, uint64 duration2,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start2 + duration2);
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));

        // Residual persists unchanged -- the empty fast path never touches cycleLockedFees.
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), stuckAfterStop);
    }

    /// @dev Locks in cycleLockedFees's accounting behavior for a task that is already active (not
    /// on its first cycle) and expires within the cycle in which it is stopped.
    function testStopTasksUnlocksCloseToChargedFeeForAlreadyActiveTaskExpiringMidCycle() public {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(diamondAddr);

        vm.deal(alice, 5000 ether);
        vm.startPrank(alice);
        wsupra.deposit{value: 5000 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        // Expires 5 seconds into cycle 3.
        IRegistryFacet(diamondAddr).register(
            payload, predicate, uint64(2406), uint128(5_000_000), uint128(4 gwei), uint128(1000 ether), 0, auxData
        );
        vm.stopPrank();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        // Cycle 1 -> 2: task's first transition, survives.
        processCycleTransition(diamondAddr, taskIndexes);
        // Cycle 2 -> 3: task is now active and charged for its final ~5 seconds.
        processCycleTransition(diamondAddr, taskIndexes);

        uint256 cycleLockedFeesAfterCharge = IRegistryViewFacet(diamondAddr).getCycleLockedFees();
        assertGt(cycleLockedFeesAfterCharge, 0);

        // Stop the task early in cycle 3 (t=2403), before its actual expiry (2406).
        vm.warp(2403);
        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;
        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(taskUint64);

        // Charge and unlock both computed min(expiry - cycle-start, cycle-duration) = 5 from the
        // same inputs, so the unlock is close to (here: exactly) the charged amount -- no stuck
        // residual, unlike the first-cycle PENDING case.
        assertApproxEqAbs(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 0, 1);
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'stopSystemTasks' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'stopSystemTasks' reverts if automation is not enabled.
    function testStopSystemTasksRevertsIfAutomationNotEnabled() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        uint64[] memory taskIndexes;
        vm.expectRevert(IRegistryFacet.AutomationNotEnabled.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopSystemTasks' reverts if input array is empty.
    function testStopSystemTasksRevertsIfInputArrayEmpty() public {
        uint64[] memory taskIndexes;
        vm.expectRevert(IRegistryFacet.TaskIndexesCannotBeEmpty.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopSystemTasks' reverts if caller is not the task owner.
    function testStopSystemTasksRevertsIfUnauthorizedCaller() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.UnauthorizedAccount.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopSystemTasks' reverts if task type is not GST.
    function testStopSystemTasksRevertsIfTaskTypeNotGST() public {
        testRegister();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        vm.expectRevert(IRegistryFacet.UnsupportedTaskOperation.selector);

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);
    }

    /// @dev Test to ensure 'stopSystemTasks' does nothing if task does not exist.
    function testStopSystemTasksDoesNothingIfTaskDoesNotExist() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 5;

        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);

        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 1);
    }

    /// @dev Test to ensure 'stopSystemTasks' stops the input GST tasks.
    function testStopSystemTasks() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;

        processCycleTransition(diamondAddr, taskIndexes);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskUint64);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertFalse(IRegistryViewFacet(diamondAddr).ifSysTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).getTasksByAddress(bob).length, 0);
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 0);
    }

    /// @dev Test to ensure 'stopSystemTasks' emits event 'TasksStopped'.
    function testStopSystemTasksEmitsEvent() public {
        testRegisterSystemTask();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint64[] memory taskUint64 = new uint64[](1);
        taskUint64[0] = 0;

        processCycleTransition(diamondAddr, taskIndexes);

        LibCommon.TaskStopped[] memory stoppedTasks = new LibCommon.TaskStopped[](1);
        stoppedTasks[0] = LibCommon.TaskStopped(0, 0, 0, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksStopped(stoppedTasks, bob);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskUint64);
    }

    /// @dev Test to ensure 'stopSystemTasks' emits TasksStopped containing only the tasks actually
    /// stopped, even when the input also contains non-existent indexes.
    function testStopSystemTasksEmitsOnlyExistingTasks() public {
        testRegisterSystemTask(); // task 0

        uint64[] memory activated = new uint64[](1);
        activated[0] = 0;
        processCycleTransition(diamondAddr, activated);

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 0;
        taskIndexes[1] = 999; // does not exist

        // A GST paid no fee, so both refunds are zero.
        LibCommon.TaskStopped[] memory expectedStoppedTasks = new LibCommon.TaskStopped[](1);
        expectedStoppedTasks[0] = LibCommon.TaskStopped(0, 0, 0, keccak256("txHash"));

        vm.expectEmit(true, false, false, true, diamondAddr);
        emit IRegistryFacet.TasksStopped(expectedStoppedTasks, bob);

        vm.prank(bob);
        IRegistryFacet(diamondAddr).stopSystemTasks(taskIndexes);
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to view functions ::::::::::::::::::::::::::::::::::::::::::::::::::::::
    //
    // Only the fee-estimating views stay here; the rest moved to test/RegistryViewFacet.t.sol
    // alongside RegistryViewFacet (Entropy-Foundation/smr-moonshot#4101).

    /// @dev Test to ensure 'calculateAutomationFeeMultiplierForCurrentCycle' returns the base fee when
    ///      usage is below the 50% threshold, and a higher fee when it exceeds the threshold.
    function testCalculateAutomationFeeMultiplierForCurrentCycle() public {
        // Scenario 1. Register a 100_000-gas task and process first cycle transition
        registerUst(diamondAddr, 1250);
        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);

        // 100_000 gas committed but below 50% threshold (10_000_000) → returns base fee
        assertEq(IRegistryFacet(diamondAddr).calculateAutomationFeeMultiplierForCurrentCycle(), 0.5 ether);


        // Scenario 2. Register a 10_500_000-gas task to push usage above the threshold
        vm.deal(alice, 800 ether);
        vm.startPrank(alice);
        wsupra.deposit{value: 800 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        bytes[] memory auxData;
        IRegistryFacet(diamondAddr).register(
            createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)),
            createPredicate(diamondAddr),
            uint64(block.timestamp) + 1250,
            uint128(10_500_000),
            uint128(4 gwei),
            uint128(400 ether),
            2,
            auxData
        );
        vm.stopPrank();

        // Process cycle transition 
        ( , uint64 startTime, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startTime + duration);

        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();
        
        (uint64 index, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        uint64[] memory taskIds = new uint64[](2);
        taskIds[0] = 0;
        taskIds[1] = 1;
        ICoreFacet(diamondAddr).processTasks(index + 1, taskIds);
        vm.stopPrank();

        // 10_500_000 gas > 50% threshold (10_000_000) → congestion fee added
        assertEq(IRegistryFacet(diamondAddr).calculateAutomationFeeMultiplierForCurrentCycle(), 0.579846705 ether);
    }

    /// @dev Test to ensure 'estimateAutomationFeeWithCommittedOccupancy' returns zero for zero occupancy,
    ///      scales linearly with task occupancy when total is below the 50% threshold, and increases
    ///      when gas usage pushes total above the threshold.
    function testEstimateAutomationFeeWithCommittedOccupancy() public view {
        // Scenario 1: Zero task occupancy → fee is zero regardless of committed occupancy
        assertEq(IRegistryFacet(diamondAddr).estimateAutomationFeeWithCommittedOccupancy(0, 0, 0), 0);
        assertEq(IRegistryFacet(diamondAddr).estimateAutomationFeeWithCommittedOccupancy(0, 10_000_000, 0), 0);

        // Scenario 2: Total committed gas below 50% threshold → linear scaling with task occupancy
        // (100_000 + 5_000_000 = 5_100_000 < 10_000_000) → 3 ether
        assertEq(IRegistryFacet(diamondAddr).estimateAutomationFeeWithCommittedOccupancy(100_000, 5_000_000, 0), 3 ether);
        // (200_000 + 5_000_000 = 5_200_000 < 10_000_000) → 6 ether (occupancy doubled)
        assertEq(IRegistryFacet(diamondAddr).estimateAutomationFeeWithCommittedOccupancy(200_000, 5_000_000, 0), 6 ether);

        // Scenario 3: Total committed gas above 50% threshold → congestion fee is added
        // (100_000 + 10_000_000 = 10_100_000 > 10_000_000)
        assertEq(IRegistryFacet(diamondAddr).estimateAutomationFeeWithCommittedOccupancy(100_000, 10_000_000, 0), 3.0911325 ether);
        // (100_000 + 15_000_000 = 15_100_000 > 10_000_000, more congestion)
        assertEq(IRegistryFacet(diamondAddr).estimateAutomationFeeWithCommittedOccupancy(100_000, 15_000_000, 0), 11.72151126 ether);
    }
}
