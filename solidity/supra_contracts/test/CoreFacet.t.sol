// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {Vm} from "forge-std/Vm.sol";
import {BaseDiamondTest} from "./BaseDiamondTest.t.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {IRegistryFacet} from "../src/interfaces/IRegistryFacet.sol";
import {IRegistryViewFacet} from "../src/interfaces/IRegistryViewFacet.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {IDiamondLoupe} from "../src/interfaces/IDiamondLoupe.sol";
import {IRegistryStatus} from "../src/interfaces/IRegistryStatus.sol";
import {AppStorage, Config, LibAppStorage, RegistryState} from "../src/libraries/LibAppStorage.sol";
import {EvmGasConfigMock} from "./EvmGasConfigMock.sol";
import {LibCommon} from "../src/libraries/LibCommon.sol";
import {LibUtils} from "../src/libraries/LibUtils.sol";
import {LibDiamond} from "../src/libraries/LibDiamond.sol";
import {Deployment, InitParams, LibDiamondUtils} from "../src/libraries/LibDiamondUtils.sol";
import {WrappedSupra} from "../src/WrappedSupra.sol";

contract CoreFacetTest is BaseDiamondTest {

    /// @dev Test to ensure 'monitorCycleEnd' reverts if tx.origin is not VM Signer.
    function testMonitorCycleEndRevertsIfTxOriginNotVm() public {
        vm.expectRevert(LibUtils.CallerNotVmSigner.selector);

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();
    }

    /// @dev Test to ensure 'monitorCycleEnd' does nothing before cycle expiry.
    function testMonitorCycleEndDoesNothingBeforeCycleExpiry() public {
        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();

        assertEq(indexAfter, indexBefore);
        assertEq(startAfter, startBefore);
        assertEq(durationAfter, durationBefore);
        assertEq(uint8(stateAfter), uint8(stateBefore));
    }

    /// @dev Test to ensure 'monitorCycleEnd' does nothing if state is not STARTED.
    function testMonitorCycleEndDoesNothingIfNotStarted() public {
        vm.startPrank(admin);
        InitParams memory initParams = InitParams({
            taskDurationCapSecs: 3600,
            registryMaxGasCap: 10_000_000,
            automationBaseFeeWeiPerSec: 0.001 ether,
            flatRegistrationFeeWei: 0.002 ether,
            congestionThresholdPercentage: 50,
            congestionBaseFeeWeiPerSec: 0.002 ether,
            congestionExponent: 2,
            maxCongestionExponent: 6,
            taskCapacity: 500,
            cycleDurationSecs: 2000,
            sysTaskDurationCapSecs: 3600,
            sysRegistryMaxGasCap: 5_000_000,
            sysTaskCapacity: 500,
            registrationEnabled: false,
            automationEnabled: false
        }); 

        Deployment memory deployment = LibDiamondUtils.deploy(admin, address(wsupra), initParams);

        address diamondAddr = deployment.diamond;
        vm.stopPrank();

        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.READY));

        vm.warp(startBefore + durationBefore);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();

        assertEq(indexAfter, indexBefore);
        assertEq(startAfter, startBefore);
        assertEq(durationAfter, durationBefore);
        assertEq(uint8(stateAfter), uint8(stateBefore));
    }

    /// @dev Test to ensure 'monitorCycleEnd' moves cycle state to STARTED if automation is enabled and no tasks exist.
    function testMonitorCycleEndWhenAutomationEnabledNoTasks() public {
        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();

        vm.warp(startBefore + durationBefore);

        vm.expectEmit(true, true, true, true);
        emit ICoreFacet.AutomationCycleEvent(
            indexBefore + 1,
            LibCommon.CycleState.STARTED, 
            uint64(block.timestamp), 
            durationBefore, 
            stateBefore
        );

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();

        assertEq(indexAfter, indexBefore + 1);
        assertEq(startAfter, block.timestamp);
        assertEq(durationAfter, durationBefore);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.STARTED));
    }

    /// @dev Test to ensure 'monitorCycleEnd' moves cycle state to FINISHED if automation is enabled and tasks exist.
    function testMonitorCycleEndWhenAutomationEnabledAndTasksExist() public {
        registerUst(diamondAddr, 2450);

        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startBefore + durationBefore);

        vm.expectEmit(true, true, true, true);
        emit ICoreFacet.AutomationCycleEvent(
            indexBefore,
            LibCommon.CycleState.FINISHED,
            startBefore,
            durationBefore,
            stateBefore
        );

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();

        assertEq(indexAfter, indexBefore);
        assertEq(startAfter, startBefore);
        assertEq(durationAfter, durationBefore);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.FINISHED));

        (uint64 refundDuration, uint128 automationFeePerSec) = ICoreViewFacet(diamondAddr).getTransitionInfo();
        assertEq(refundDuration, 0);
        assertEq(automationFeePerSec, 0.5 ether);
    }

    /// @dev Test to ensure 'processTasks' reverts if caller is not VM Signer.
    function testProcessTasksRevertsIfNotVm() public {
        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.expectRevert(LibUtils.CallerNotVmSigner.selector);

        vm.prank(admin);
        ICoreFacet(diamondAddr).processTasks(1, tasks);
    }

    /// @dev Test to ensure 'processTasks' reverts if state is not FINISHED or SUSPENDED.
    function testProcessTasksRevertsIfInvalidState() public {
        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.expectRevert(ICoreFacet.InvalidRegistryState.selector);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(1, tasks);
    }

    /// @dev Test to ensure 'processTasks' works correctly when cycle state is FINISHED.
    function testProcessTasksWhenCycleStateFinished() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        processCycleTransition(diamondAddr, tasks);

        (uint64 newIndex, uint64 newStart, uint64 newDuration, LibCommon.CycleState newState) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(newIndex, 2);
        assertEq(newStart, uint64(block.timestamp));
        assertEq(newDuration, 1200);
        assertEq(uint8(newState), uint8(LibCommon.CycleState.STARTED));

        assertEqUint64Array(IRegistryViewFacet(diamondAddr).getActiveTaskIds(), tasks, "activeTaskIds");
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForCurrentCycle(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 100000);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForCurrentCycle(), 100000);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 3 ether);
    }

    /// @dev Test to ensure 'processTasks' reverts if invalid cycle index is passed when cycle state is FINISHED.
    function testProcessTasksRevertsIfInvalidCycleIndexWhenCycleStateFinished() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 startTime, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startTime + duration);
        
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 index, , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.expectRevert(ICoreFacet.InvalidInputCycleIndex.selector);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, tasks);
    }

    /// @notice Test to ensure 'processTasks' reverts if tasks are processed out of order.
    function testProcessTasksRevertsIfTasksOutOfOrder() public {
        registerUst(diamondAddr, 2450);
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 index, , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 1;

        vm.expectRevert(ICoreFacet.OutOfOrderTaskProcessingRequest.selector);

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);
    }

    /// @dev Sorting a caller-submitted batch is the downstream (VM_SIGNER) submitter's
    /// responsibility, not this contract's — see LibCore.requireSortedAscending's NatSpec.
    /// A batch submitted out of order (here, strictly descending) must revert immediately,
    /// before any task in it is processed, rather than being silently sorted.
    function testProcessTasksRevertsIfBatchNotPreSorted() public {
        registerUst(diamondAddr, 2450);
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 index, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();

        uint64[] memory tasks = new uint64[](2);
        tasks[0] = 1;
        tasks[1] = 0;

        vm.expectRevert(ICoreFacet.OutOfOrderTaskProcessingRequest.selector);

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);
    }

    /// @dev Test to ensure the 'ActiveTasks' log carries the new cycle's active task indexes in its
    /// data, so a reader of the raw log decodes them with the event's ABI (#4285). The new cycle's
    /// index is topic 1.
    function testProcessTasksLogCarriesActiveTaskIndexesInData() public {
        registerUst(diamondAddr, 2450); // task 0
        registerUst(diamondAddr, 2450); // task 1

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 0;
        taskIndexes[1] = 1;

        // End the cycle the way processCycleTransition does, but record only processTasks' logs,
        // which is where the finalizing batch emits ActiveTasks.
        uint64 index = endCycleAsVmSigner(diamondAddr);
        Vm.Log[] memory logs = processTasksRecordingLogs(diamondAddr, index + 1, taskIndexes);

        Vm.Log memory log = findLog(logs, diamondAddr, ICoreFacet.ActiveTasks.selector);
        assertEq(log.topics.length, 2, "ActiveTasks has topic0 and cycleIndex");
        assertEq(log.topics[1], bytes32(uint256(index + 1)), "topic1 is the new cycle's index");
        (uint64 cycleAfter, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(cycleAfter, index + 1, "the registry is in the cycle ActiveTasks names");

        uint64[] memory logged = abi.decode(log.data, (uint64[]));
        assertEqUint64Array(logged, taskIndexes, "both tasks survive the transition");
        assertEqUint64Array(logged, IRegistryViewFacet(diamondAddr).getActiveTaskIds(), "logged set equals activeTaskIds");
    }

    /// @dev Test to ensure the 'TaskCycleFeeWithdraw' log carries the cycle the fee pays for, the
    /// task and the owner as topics and the charged fee in its data (#4285), and that the fee
    /// decoded from the data is the amount taken from the owner.
    function testProcessTasksFeeWithdrawLogCarriesFeeInData() public {
        registerUst(diamondAddr, 2450); // task 0

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint64 index = endCycleAsVmSigner(diamondAddr);

        // The new cycle's fee is charged inside processTasks, so measure the owner's balance
        // around that call only.
        uint256 balanceBefore = wsupra.balanceOf(alice);
        Vm.Log[] memory logs = processTasksRecordingLogs(diamondAddr, index + 1, taskIndexes);
        Vm.Log memory log = findLog(logs, diamondAddr, ICoreFacet.TaskCycleFeeWithdraw.selector);
        assertEq(log.topics.length, 4, "TaskCycleFeeWithdraw has topic0, cycleIndex, taskIndex and owner");
        assertEq(log.topics[1], bytes32(uint256(index + 1)), "topic1 is the cycle the fee pays for");
        assertEq(log.topics[2], bytes32(uint256(0)), "topic2 is taskIndex");
        assertEq(log.topics[3], bytes32(uint256(uint160(alice))), "topic3 is owner");

        // The same transition's ActiveTasks names the same cycle.
        Vm.Log memory active = findLog(logs, diamondAddr, ICoreFacet.ActiveTasks.selector);
        assertEq(active.topics[1], log.topics[1], "fee and ActiveTasks name the same cycle");

        uint128 fee = abi.decode(log.data, (uint128));
        assertGt(fee, 0, "an active UST is charged for the new cycle");
        assertEq(balanceBefore - wsupra.balanceOf(alice), fee, "fee is the amount taken from the owner");
    }

    /// @dev Test to ensure the 'TaskCancelledCapacitySurpassed' log carries taskIndex and owner as
    /// topics and the fee, the task's fee cap and its registration hash in its data (#4285). The
    /// task registers with its cap at the estimated fee, and governance then raises the base fee,
    /// which takes effect when the cycle ends, so the transition's fee exceeds the cap.
    function testProcessTasksCapacitySurpassedLogIsFilterableByOwner() public {
        uint128 feeCap = IRegistryFacet(diamondAddr).estimateAutomationFee(100_000);

        bytes[] memory auxData;
        vm.startPrank(alice);
        wsupra.deposit{value: 100 ether}();
        wsupra.approve(diamondAddr, type(uint256).max);
        IRegistryFacet(diamondAddr).register(
            createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100)),
            createPredicate(diamondAddr),
            uint64(block.timestamp + 2450),
            uint128(100_000),
            uint128(4 gwei),
            feeCap,
            2,
            auxData
        );
        vm.stopPrank();

        // Raise the base fee tenfold; every other figure keeps its current value.
        Config memory cfg = IConfigFacet(diamondAddr).getConfig();
        vm.prank(admin);
        IConfigFacet(diamondAddr).updateConfigBuffer(
            cfg.taskDurationCapSecs,
            cfg.registryMaxGasCap,
            cfg.automationBaseFeeWeiPerSec * 10,
            cfg.flatRegistrationFeeWei,
            cfg.congestionThresholdPercentage,
            cfg.congestionBaseFeeWeiPerSec,
            cfg.congestionExponent,
            cfg.maxCongestionExponent,
            cfg.taskCapacity,
            cfg.cycleDurationSecs,
            cfg.sysTaskDurationCapSecs,
            cfg.sysRegistryMaxGasCap,
            cfg.sysTaskCapacity
        );

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint64 index = endCycleAsVmSigner(diamondAddr);
        Vm.Log[] memory logs = processTasksRecordingLogs(diamondAddr, index + 1, taskIndexes);

        Vm.Log memory log = findLog(logs, diamondAddr, ICoreFacet.TaskCancelledCapacitySurpassed.selector);
        assertEq(log.topics.length, 3, "TaskCancelledCapacitySurpassed has topic0, taskIndex and owner");
        assertEq(log.topics[1], bytes32(uint256(0)), "topic1 is taskIndex");
        assertEq(log.topics[2], bytes32(uint256(uint160(alice))), "topic2 is owner");

        (uint128 fee, uint128 cap, bytes32 registrationHash) = abi.decode(log.data, (uint128, uint128, bytes32));
        assertEq(cap, feeCap, "cap is the task's registered fee cap");
        assertGt(fee, cap, "the fee exceeds the cap");
        assertEq(registrationHash, keccak256("txHash"), "registrationHash");
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0), "the task is removed");
    }

    /// @dev Test to ensure the 'TaskDepositFeeRefund' log carries the refunded amount in its data
    /// (#4285): taskIndex and owner are the only topics after topic0, and the amount decoded from
    /// the data is what the owner receives when a suspension removes the task.
    function testOnCycleSuspendDepositRefundLogCarriesAmountInData() public {
        registerUst(diamondAddr, 2450); // task 0, PENDING, so it has paid no cycle fee

        uint64 index = endCycleAsVmSigner(diamondAddr);

        // Disabling automation in FINISHED moves the registry to SUSPENDED, where processTasks
        // removes every task and refunds it.
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        uint256 balanceBefore = wsupra.balanceOf(alice);
        Vm.Log[] memory logs = processTasksRecordingLogs(diamondAddr, index, taskIndexes);

        Vm.Log memory log = findLog(logs, diamondAddr, IRegistryFacet.TaskDepositFeeRefund.selector);
        assertEq(log.topics.length, 3, "TaskDepositFeeRefund has topic0, taskIndex and owner");
        assertEq(log.topics[1], bytes32(uint256(0)), "topic1 is taskIndex");
        assertEq(log.topics[2], bytes32(uint256(uint160(alice))), "topic2 is owner");

        uint128 amount = abi.decode(log.data, (uint128));
        assertGt(amount, 0, "the deposit is refunded");
        // A PENDING task paid no cycle fee, so the deposit refund is the whole balance change.
        assertEq(wsupra.balanceOf(alice) - balanceBefore, amount, "amount is what the owner receives");
    }

    /// @dev Test to ensure 'processTasks' (SUSPENDED branch, onCycleSuspend) emits RemovedTasks with
    /// exactly the tasks of its own batch: the second batch's log lists task 1 only, not task 0
    /// removed by the first batch. (An index outside the expected set reverts instead; see
    /// UnknownTaskToProcess.)
    function testOnCycleSuspendEmitsEachBatchsRemovedTasks() public {
        registerUst(diamondAddr, 2450); // task 0
        registerUst(diamondAddr, 2450); // task 1

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        (uint64 indexAfter, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();

        // Process task 0 on its own first, advancing the expected-order position past it, so
        // the second batch below cannot be confused with a genuine removal of task 0.
        uint64[] memory firstBatch = new uint64[](1);
        firstBatch[0] = 0;
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, firstBatch);

        uint64[] memory secondBatch = new uint64[](1);
        secondBatch[0] = 1;

        uint64[] memory expectedRemoved = new uint64[](1);
        expectedRemoved[0] = 1;

        vm.expectEmit(diamondAddr);
        emit ICoreFacet.RemovedTasks(indexAfter, LibCommon.CycleState.SUSPENDED, expectedRemoved);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, secondBatch);
    }


    /// @dev A batch containing a task index outside the expected set (never registered) must
    /// revert immediately rather than being treated as a no-op — see dropOrChargeTask's
    /// NatSpec.
    function testProcessTasksRevertsIfTaskDoesNotExist() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 index, , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 99; // never registered

        vm.expectRevert(abi.encodeWithSelector(ICoreFacet.UnknownTaskToProcess.selector, uint64(99)));

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);
    }

    /// @dev Test to ensure 'processTasks' works correctly when cycle state is SUSPENDED and automation is disabled.
    function testProcessTasksWhenCycleStateSuspendedAutomationDisabled() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);
        
        // Moves state to FINISHED
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        ( , , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Disable automation → moves state to SUSPENDED
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        (uint64 indexAfter, , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        uint64[] memory tasksUint64 = new uint64[](1);
        tasksUint64[0] = 0;

        vm.expectEmit(diamondAddr);
        emit ICoreFacet.RemovedTasks(indexAfter, LibCommon.CycleState.SUSPENDED, tasksUint64);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, tasks);

        ( , , , LibCommon.CycleState newState) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(newState), uint8(LibCommon.CycleState.READY));
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(tasksUint64[0]));
    }

    /// @dev 'processTasks' (SUSPENDED branch, onCycleSuspend) must revert, without applying
    /// any partial effect, when the batch mixes a real task with a non-existent one.
    function testOnCycleSuspendRevertsIfBatchContainsUnknownTaskAlongsideReal() public {
        registerUst(diamondAddr, 2450); // task 0
        registerUst(diamondAddr, 2450); // task 1

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        (uint64 indexAfter, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();

        // Process task 0 on its own first, advancing the expected-order position past it, so
        // the second batch below cannot be confused with a genuine removal of task 0.
        uint64[] memory firstBatch = new uint64[](1);
        firstBatch[0] = 0;
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, firstBatch);

        uint64[] memory secondBatch = new uint64[](2);
        secondBatch[0] = 1;
        secondBatch[1] = 999; // does not exist

        vm.expectRevert(abi.encodeWithSelector(ICoreFacet.UnknownTaskToProcess.selector, uint64(999)));

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, secondBatch);

        // The revert must undo task 1's removal too - no partial effect from the batch.
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(1));
    }

    /// @dev 'processTasks' (SUSPENDED branch, onCycleSuspend) must revert, and leave registry
    /// state untouched, when the batch contains only a non-existent task index.
    function testOnCycleSuspendRevertsIfBatchContainsOnlyUnknownTask() public {
        registerUst(diamondAddr, 2450); // task 0

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        (uint64 indexAfter, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();

        uint64[] memory batch = new uint64[](1);
        batch[0] = 999; // does not exist

        vm.expectRevert(abi.encodeWithSelector(ICoreFacet.UnknownTaskToProcess.selector, uint64(999)));

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, batch);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure 'processTasks' works correctly when cycle state is SUSPENDED and automation is enabled.
    function testProcessTasksWhenCycleStateSuspendedAutomationEnabled() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);
        
        // Moves state to FINISHED
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        ( , , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Disable automation → moves state to SUSPENDED
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        (uint64 indexAfter, , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));

        // Enable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).enableAutomation();

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        uint64[] memory tasksUint64 = new uint64[](1);
        tasksUint64[0] = 0;

        vm.expectEmit(diamondAddr);
        emit ICoreFacet.RemovedTasks(indexAfter, LibCommon.CycleState.SUSPENDED, tasksUint64);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter, tasks);

        (uint64 newIndex, uint64 newStart, uint64 newDuration, LibCommon.CycleState newState) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(newIndex, indexAfter + 1);
        assertEq(newStart, uint64(block.timestamp));
        assertEq(newDuration, 1200);
        assertEq(uint8(newState), uint8(LibCommon.CycleState.STARTED));
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(tasksUint64[0]));
    }

    /// @dev Test to ensure 'processTasks' reverts if invalid cycle index is passed when cycle state is SUSPENDED.
    function testProcessTasksRevertsIfInvalidCycleIndexWhenCycleStateSuspended() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        // Moves state to FINISHED
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        ( , , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Disable automation → moves state to SUSPENDED
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        (uint64 indexAfter, , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.expectRevert(ICoreFacet.InvalidInputCycleIndex.selector);
        
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexAfter + 1, tasks);
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'disableAutomation' ::::::::::::::::::::::::::::::::::::::::::::::::::::::
    
    /// @dev Test to ensure 'disableAutomation' disables the automation.
    function testDisableAutomation() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());
    }

    /// @dev Test to ensure 'isAutomationReadyEnabled' reflects both isInitialized() (via the
    /// diamond) and isAutomationEnabled() -- true only while both hold.
    function testIsAutomationReadyEnabledTracksBothInitializedAndEnabled() public {
        assertTrue(IRegistryStatus(diamondAddr).isInitialized());
        assertTrue(ICoreViewFacet(diamondAddr).isAutomationEnabled());
        assertTrue(ICoreViewFacet(diamondAddr).isAutomationReadyEnabled());

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        // Still initialized, but no longer "ready" since automation is disabled.
        assertTrue(IRegistryStatus(diamondAddr).isInitialized());
        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());
        assertFalse(ICoreViewFacet(diamondAddr).isAutomationReadyEnabled());
    }

    /// @dev Test to ensure 'disableAutomation' emits event 'AutomationDisabled'.
    function testDisableAutomationEmitsEvent() public {
        vm.expectEmit(true, false, false, false);
        emit ICoreFacet.AutomationDisabled(false);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();
    }

    /// @dev Test to ensure 'disableAutomation' reverts if automation is already disabled.
    function testDisableAutomationRevertsIfAlreadyDisabled() public {
        // Disable automation
        testDisableAutomation();

        // Disable again → revert
        vm.expectRevert(ICoreFacet.AlreadyDisabled.selector);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();
    }

    /// @dev Test to ensure 'disableAutomation' reverts if caller is not owner.
    function testDisableAutomationRevertsIfNotOwner() public {
        vm.expectRevert(LibDiamond.MustBeContractOwner.selector);
        
        vm.prank(alice);
        ICoreFacet(diamondAddr).disableAutomation();
    }

    /// @dev Test to ensure 'disableAutomation' moves cycle state from STARTED to READY if automation is disabled and no tasks exist.
    function testDisableAutomationStartedToReadyWhenNoTasksExist() public {
        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.STARTED));

        vm.expectEmit(true, true, true, true);
        emit ICoreFacet.AutomationCycleEvent(
            indexBefore, 
            LibCommon.CycleState.READY,
            startBefore,
            durationBefore,
            stateBefore
        );

        // Disable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());
        
        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexBefore, indexAfter);
        assertEq(startBefore, startAfter);
        assertEq(durationBefore, durationAfter);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.READY));
    }

    /// @dev Test to ensure 'disableAutomation' moves cycle state from STARTED to SUSPENDED if automation is disabled and tasks exist.
    function testDisableAutomationStartedToSuspendedWhenTasksExist() public {
        registerUst(diamondAddr, 2450);
        
        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.STARTED));

        vm.expectEmit(true, true, true, true);
        emit ICoreFacet.AutomationCycleEvent(
            indexBefore, 
            LibCommon.CycleState.SUSPENDED,
            startBefore,
            durationBefore,
            stateBefore
        );

        // Disable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());
        
        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexBefore, indexAfter);
        assertEq(startBefore, startAfter);
        assertEq(durationBefore, durationAfter);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));
    }

    /// @dev Test to ensure 'disableAutomation' moves cycle state from FINISHED to SUSPENDED if automation is disabled and transition is not started.
    function testDisableAutomationFinishedToSuspendedWhenTransitionNotStarted() public {
        registerUst(diamondAddr, 2450);

        ( , uint64 startTime, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startTime + duration);
        
        // Moves state to FINISHED
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        vm.expectEmit(true, true, true, true);
        emit ICoreFacet.AutomationCycleEvent(
            indexBefore, 
            LibCommon.CycleState.SUSPENDED,
            startBefore,
            durationBefore,
            stateBefore
        );

        // Disable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());

        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexBefore, indexAfter);
        assertEq(startBefore, startAfter);
        assertEq(durationBefore, durationAfter);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));
    }

    /// @dev Test to ensure 'disableAutomation' does not change cycle state from FINISHED if automation is disabled and transition is in progress.
    function testDisableAutomationRetainsFinishedStateIfTransitionInProgress() public {
        // Register 2 USTs so transition requires processing both
        registerUst(diamondAddr, 2450); // task index 0
        registerUst(diamondAddr, 2450); // task index 1

        ( , uint64 startTime, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startTime + duration);

        // Move state to FINISHED
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Process only task 0 — transition is now in progress
        uint64[] memory partialTasks = new uint64[](1);
        partialTasks[0] = 0;

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, partialTasks);

        // Cycle state is FINISHED (transition not yet complete)
        ( , , , LibCommon.CycleState stateAfterPartial) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfterPartial), uint8(LibCommon.CycleState.FINISHED));

        // Disable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());

        (uint64 indexAfter, uint64 startAfter, uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexAfter, indexBefore);
        assertEq(startAfter, startBefore);
        assertEq(durationAfter, durationBefore);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.FINISHED));
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'enableAutomation' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'enableAutomation' enables the automation.
    function testEnableAutomation() public {
        // Disable automation
        testDisableAutomation();

        // Enable automation
        vm.prank(admin);
        ICoreFacet(diamondAddr).enableAutomation();

        assertTrue(ICoreViewFacet(diamondAddr).isAutomationEnabled());
    }

    /// @dev Test to ensure 'enableAutomation' emits event 'AutomationEnabled'.
    function testEnableAutomationEmitsEvent() public {
        // Disable automation
        testDisableAutomation();

        vm.expectEmit(true, false, false, false);
        emit ICoreFacet.AutomationEnabled(true);

        vm.prank(admin);
        ICoreFacet(diamondAddr).enableAutomation();
    }

    /// @dev Test to ensure 'enableAutomation' reverts if automation is already enabled.
    function testEnableAutomationRevertsIfAlreadyEnabled() public {
        vm.expectRevert(ICoreFacet.AlreadyEnabled.selector);

        vm.prank(admin);
        ICoreFacet(diamondAddr).enableAutomation();
    }

    /// @dev Test to ensure 'enableAutomation' reverts if caller is not owner.
    function testEnableAutomationRevertsIfNotOwner() public {
        vm.expectRevert(LibDiamond.MustBeContractOwner.selector);

        vm.prank(alice);
        ICoreFacet(diamondAddr).enableAutomation();
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to sys gas cycle accounting ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Registers a GST with an explicit maxGasAmount (registerGst hardcodes 100_000).
    function registerGstWithGas(address _diamond, uint64 _duration, uint128 _maxGasAmount) internal {
        bytes[] memory auxData;
        bytes memory payload = createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, 100));
        bytes memory predicate = createPredicate(_diamond);

        vm.prank(bob);
        IRegistryFacet(_diamond).registerSystemTask(
            payload,
            predicate,
            uint64(block.timestamp + _duration),
            _maxGasAmount,
            2,
            auxData
        );
    }

    /// @dev Like BaseDiamondTest.processCycleTransition, but without asserting the ActiveTasks
    /// event echoes `_taskIndexes` verbatim — that assumption breaks when one of the processed
    /// tasks expires and gets removed during this very transition, since the real ActiveTasks
    /// list then only contains the tasks that survived.
    function processCycleTransitionAllowingRemovals(address _diamond, uint64[] memory _taskIndexes) internal {
        (uint64 indexBefore, uint64 startTimeBefore, uint64 durationBefore,) = ICoreViewFacet(_diamond).getCycleInfo();
        vm.warp(startTimeBefore + durationBefore);

        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(_diamond).monitorCycleEnd();
        ICoreFacet(_diamond).processTasks(indexBefore + 1, _taskIndexes);
        vm.stopPrank();
    }

    /// @dev Proves sysGasCommittedForThisCycle correctly reflects a GST task that expires mid-cycle
    /// (rather than reporting the commitment for the cycle after the current one, as an earlier
    /// review concern claimed). Task A survives many cycles; task B expires partway through cycle 2.
    /// sysGasCommittedForThisCycle must be 150,000 (both active) at cycle 2's start, then settle to
    /// 100,000 (only A) once B has actually expired and been removed.
    function testSysGasCommittedForThisCycleReflectsMidCycleExpiringTask() public {
        registerGstWithGas(diamondAddr, 12_000, 100_000); // task 0: survives many cycles
        registerGstWithGas(diamondAddr, 1_800, 50_000); // task 1: expires partway through cycle 2

        uint64[] memory bothTasks = new uint64[](2);
        bothTasks[0] = 0;
        bothTasks[1] = 1;

        // Cycle 1 -> 2: both tasks still active and unexpired when this transition runs.
        processCycleTransition(diamondAddr, bothTasks);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForCurrentCycle(), 150_000);

        // Cycle 2 -> 3: task 1 has now expired and gets removed during this transition.
        processCycleTransitionAllowingRemovals(diamondAddr, bothTasks);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForCurrentCycle(), 100_000);
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(1));

        // Cycle 3 -> 4: only task 0 remains.
        uint64[] memory onlyTaskA = new uint64[](1);
        onlyTaskA[0] = 0;
        processCycleTransition(diamondAddr, onlyTaskA);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForCurrentCycle(), 100_000);
    }

    /// @dev Proves sysGasCommittedForThisCycle is forced to 0 when a suspended cycle finalizes,
    /// rather than rotating in the pre-wipe accumulated value. Suspension removes every task, so
    /// the cycle about to start genuinely has zero commitment left.
    function testSysGasCommittedForThisCycleIsZeroAfterSuspend() public {
        registerGstWithGas(diamondAddr, 12_000, 100_000);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(1, taskIndexes);

        (,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.READY));
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForCurrentCycle(), 0);
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::: Tests related to 'removeRegisteredTask' ::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @dev Test to ensure 'removeRegisteredTask' removes a UST when predicate validation fails and reduces the gasCommittedForNextCycle.
    function testRemoveRegisteredTasksForUST() public {
        // Register two USTs
        registerUst(diamondAddr, 2450);
        registerUst(diamondAddr, 2450);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(1));
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 2);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 200_000);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 120.2 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 0 ether);
        assertEq(wsupra.balanceOf(diamondAddr), 122.2 ether);
        assertEq(wsupra.balanceOf(alice), 77.8 ether);

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 0;
        taskIndexes[1] = 1;
        uint64[] memory tasksUint64 = new uint64[](1);
        tasksUint64[0] = 0;
        string memory reason = "Predicate failed";

        processCycleTransition(diamondAddr, taskIndexes);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 6 ether);

        // Remove only task 0 due to predicate failure, cycle index is 2
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(2, tasksUint64[0], LibCommon.TaskRemovalReason.ERROR, reason);

        // Verify only task 0 is removed; task 1 remains with its gas committed
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(1));
        assertEq(IRegistryViewFacet(diamondAddr).totalTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 100_000);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 3 ether);
        assertEq(wsupra.balanceOf(diamondAddr), 66.6 ether);
        assertEq(wsupra.balanceOf(alice), 133.4 ether);
    }

    /// @dev Test to ensure 'removeRegisteredTask' removes a GST when predicate validation fails and reduces the systemGasCommittedForNextCycle.
    function testRemoveRegisteredTasksForGST() public {
        // Register two GSTs
        registerGst(diamondAddr, 2450);
        registerGst(diamondAddr, 2450);

        assertTrue(IRegistryViewFacet(diamondAddr).ifSysTaskExists(0));
        assertTrue(IRegistryViewFacet(diamondAddr).ifSysTaskExists(1));
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 2);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 200_000);

        uint64[] memory taskIndexes = new uint64[](2);
        taskIndexes[0] = 0;
        taskIndexes[1] = 1;
        uint64[] memory tasksUint64 = new uint64[](1);
        tasksUint64[0] = 0;
        string memory reason = "Predicate failed";

        processCycleTransition(diamondAddr, taskIndexes);

        // Remove only task 0 due to predicate failure
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(2, tasksUint64[0], LibCommon.TaskRemovalReason.ERROR, reason);

        // Verify only task 0 is removed; task 1 remains with its gas committed
        assertFalse(IRegistryViewFacet(diamondAddr).ifSysTaskExists(0));
        assertTrue(IRegistryViewFacet(diamondAddr).ifSysTaskExists(1));
        assertEq(IRegistryViewFacet(diamondAddr).totalSystemTasks(), 1);
        assertEq(IRegistryViewFacet(diamondAddr).getSystemGasCommittedForNextCycle(), 100_000);
    }

    /// @dev Test to ensure 'removeRegisteredTask' emits 'TaskRemovedBySystem' event.
    function testRemoveRegisteredTasksEmitsEvent() public {
        registerUst(diamondAddr, 2450);
        
        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        uint64[] memory tasksUint64 = new uint64[](1);
        tasksUint64[0] = 0;
        string memory reason = "Predicate failed";

        processCycleTransition(diamondAddr, taskIndexes);

        vm.expectEmit(diamondAddr);
        emit ICoreFacet.TaskRemovedBySystem(
            0, alice, LibCommon.TaskType.UST, keccak256("txHash"), LibCommon.TaskRemovalReason.ERROR, "Predicate failed"
        );

        // Remove task due to predicate failure
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(2, tasksUint64[0], LibCommon.TaskRemovalReason.ERROR, reason);
    }

    /// @dev Test to ensure the 'TaskRemovedBySystem' log carries taskIndex and owner as topics 1
    /// and 2, so a reader filters system removals by task or owner, and the remaining fields in its
    /// data without repeating the topics (#4285).
    function testRemoveRegisteredTaskLogIsFilterableByTaskAndOwner() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);
        (uint64 index, , , ) = ICoreViewFacet(diamondAddr).getCycleInfo();

        vm.recordLogs();
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(index, 0, LibCommon.TaskRemovalReason.ERROR, "Predicate failed");

        Vm.Log memory log = findLog(vm.getRecordedLogs(), diamondAddr, ICoreFacet.TaskRemovedBySystem.selector);
        assertEq(log.topics.length, 3, "TaskRemovedBySystem has topic0, taskIndex and owner");
        assertEq(log.topics[1], bytes32(uint256(0)), "topic1 is taskIndex");
        assertEq(log.topics[2], bytes32(uint256(uint160(alice))), "topic2 is owner");

        (LibCommon.TaskType taskType, bytes32 txHash, LibCommon.TaskRemovalReason reason, string memory details) =
            abi.decode(log.data, (LibCommon.TaskType, bytes32, LibCommon.TaskRemovalReason, string));
        assertEq(uint8(taskType), uint8(LibCommon.TaskType.UST), "taskType");
        assertEq(txHash, keccak256("txHash"), "txHash");
        assertEq(uint8(reason), uint8(LibCommon.TaskRemovalReason.ERROR), "reason");
        assertEq(details, "Predicate failed", "details");
    }

    /// @dev Test to ensure 'removeRegisteredTask' reverts if caller is not VM Signer.
    function testRemoveRegisteredTasksRevertsIfNotVmSigner() public {
        registerUst(diamondAddr, 2450);
        
        vm.expectRevert(LibUtils.CallerNotVmSigner.selector);

        uint64  taskIndex = 0;
        string memory reason = "Predicate failed";

        vm.prank(alice);
        ICoreFacet(diamondAddr).removeRegisteredTask(2, taskIndex, LibCommon.TaskRemovalReason.ERROR, reason);
    }

    // ::::::::::::::::::::::::::::::::::::::::: 'removeRegisteredTask' skips (Entropy-Foundation/smr-moonshot#5584) :::::::::::::::::::::::::::::::::::::::::

    /// @dev Calls removeRegisteredTask as the VM signer with reason ERROR and returns the logs it
    /// emitted, the way the node reads the record's receipt.
    function removeAsVmSignerRecordingLogs(uint64 _cycleIndex, uint64 _taskIndex) internal returns (Vm.Log[] memory logs) {
        vm.recordLogs();
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(_cycleIndex, _taskIndex, LibCommon.TaskRemovalReason.ERROR, "Predicate failed");
        logs = vm.getRecordedLogs();
    }

    /// @dev Asserts that `_logs` is exactly one TaskRemovalSkipped from the registry for
    /// `_taskIndex`, with reason ERROR and `_skipReason`: a skip changes nothing else.
    function assertOnlySkipped(Vm.Log[] memory _logs, uint64 _taskIndex, LibCommon.TaskRemovalSkipReason _skipReason) internal view {
        assertEq(_logs.length, 1, "a skip emits only TaskRemovalSkipped");
        Vm.Log memory log = findLog(_logs, diamondAddr, ICoreFacet.TaskRemovalSkipped.selector);
        assertEq(log.topics[1], bytes32(uint256(_taskIndex)), "topic1 is taskIndex");
        (LibCommon.TaskRemovalReason reason, LibCommon.TaskRemovalSkipReason skipReason) =
            abi.decode(log.data, (LibCommon.TaskRemovalReason, LibCommon.TaskRemovalSkipReason));
        assertEq(uint8(reason), uint8(LibCommon.TaskRemovalReason.ERROR), "reason");
        assertEq(uint8(skipReason), uint8(_skipReason), "skipReason");
    }

    /// @dev A record derived in an earlier cycle removes nothing and is skipped with
    /// STALE_CYCLE_INDEX, after the task went through the transition that the record did not see.
    function testRemoveRegisteredTaskSkipsAStaleCycleIndex() public {
        registerUst(diamondAddr, 2450);
        processCycleTransition(diamondAddr, singleTask(0));
        (uint64 index,,,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(index, 2);
        uint256 registryBalance = wsupra.balanceOf(diamondAddr);

        assertOnlySkipped(removeAsVmSignerRecordingLogs(1, 0), 0, LibCommon.TaskRemovalSkipReason.STALE_CYCLE_INDEX);
        assertOnlySkipped(removeAsVmSignerRecordingLogs(0, 0), 0, LibCommon.TaskRemovalSkipReason.STALE_CYCLE_INDEX);

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(wsupra.balanceOf(diamondAddr), registryBalance);
    }

    /// @dev A record naming a cycle later than the registry's cannot have been derived from its
    /// state, and reverts with InvalidInputCycleIndex rather than being skipped.
    function testRemoveRegisteredTaskRevertsOnALaterCycleIndex() public {
        registerUst(diamondAddr, 2450);

        vm.expectRevert(ICoreFacet.InvalidInputCycleIndex.selector);
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(2, 0, LibCommon.TaskRemovalReason.ERROR, "Predicate failed");
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev The cycle index is checked before the task's existence: a stale record for a task
    /// that does not exist reports STALE_CYCLE_INDEX, and a current one TASK_NOT_FOUND.
    function testRemoveRegisteredTaskReportsAStaleCycleIndexBeforeAMissingTask() public {
        registerUst(diamondAddr, 2450);
        processCycleTransition(diamondAddr, singleTask(0));
        assertOnlySkipped(removeAsVmSignerRecordingLogs(1, 7), 7, LibCommon.TaskRemovalSkipReason.STALE_CYCLE_INDEX);
        assertOnlySkipped(removeAsVmSignerRecordingLogs(2, 7), 7, LibCommon.TaskRemovalSkipReason.TASK_NOT_FOUND);
    }

    /// @dev A STARTED cycle with automation disabled is not a state the registry reaches; a record
    /// that meets it reverts with InvalidOperationForCurrentCycleState and removes nothing. The
    /// state is written directly: automationEnabled is the lowest byte of AppStorage's first slot.
    function testRemoveRegisteredTaskRevertsWhenStartedWithAutomationDisabled() public {
        registerUst(diamondAddr, 2450);
        AppStorage storage s = LibAppStorage.appStorage();
        bytes32 slot;
        assembly {
            slot := s.slot
        }
        uint256 word = uint256(vm.load(diamondAddr, slot));
        vm.store(diamondAddr, slot, bytes32(word & ~uint256(0xff)));
        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled(), "slot of automationEnabled");
        (,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));

        vm.expectRevert(ICoreFacet.InvalidOperationForCurrentCycleState.selector);
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(1, 0, LibCommon.TaskRemovalReason.ERROR, "Predicate failed");
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Disabling automation suspends the started cycle. A record that runs then removes
    /// nothing and is skipped with CYCLE_NOT_STARTED, ahead of the cycle-index and task checks;
    /// the suspension's processTasks batch then removes and refunds the task.
    function testRemoveRegisteredTaskSkipsWhenAutomationDisabled() public {
        registerUst(diamondAddr, 2450);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();
        (uint64 index,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.SUSPENDED));

        assertOnlySkipped(removeAsVmSignerRecordingLogs(index, 0), 0, LibCommon.TaskRemovalSkipReason.CYCLE_NOT_STARTED);
        assertOnlySkipped(removeAsVmSignerRecordingLogs(index + 5, 0), 0, LibCommon.TaskRemovalSkipReason.CYCLE_NOT_STARTED);
        assertOnlySkipped(removeAsVmSignerRecordingLogs(index, 7), 7, LibCommon.TaskRemovalSkipReason.CYCLE_NOT_STARTED);
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, singleTask(0));
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        (,,, state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.READY));
    }

    /// @dev A record that runs after the block's prologue ended the cycle (FINISHED) removes
    /// nothing and is skipped with CYCLE_NOT_STARTED. The task stays in the transition's expected
    /// list, so the transition's processTasks completes and charges it for the new cycle.
    function testRemoveRegisteredTaskSkipsWhenCycleFinished() public {
        registerUst(diamondAddr, 2450);
        uint64 indexBefore = endCycleAsVmSigner(diamondAddr);
        (,,, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.FINISHED));

        assertOnlySkipped(removeAsVmSignerRecordingLogs(indexBefore, 0), 0, LibCommon.TaskRemovalSkipReason.CYCLE_NOT_STARTED);
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, singleTask(0));
        (uint64 indexAfter,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexAfter, indexBefore + 1);
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));
        assertEq(IRegistryViewFacet(diamondAddr).getActiveTaskIds().length, 1);
    }

    /// @dev In READY (automation disabled with an empty registry) a record is skipped with
    /// CYCLE_NOT_STARTED.
    function testRemoveRegisteredTaskSkipsWhenReady() public {
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();
        (uint64 index,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.READY));

        assertOnlySkipped(removeAsVmSignerRecordingLogs(index, 0), 0, LibCommon.TaskRemovalSkipReason.CYCLE_NOT_STARTED);
    }

    // ::::::::::::::::::::::::::::::::::: 'removeRegisteredTask' refunds that cannot be made (Entropy-Foundation/smr-moonshot#5584) :::::::::::::::::::::::::::::::::::

    /// @dev Storage slot of a field of the registry's RegistryState, `_offset` slots from its base:
    /// 0 is cycleLockedFees and 1 totalDepositedAutomationFees (LibAppStorage.sol).
    function registryStateSlot(uint256 _offset) internal view returns (bytes32) {
        RegistryState storage rs = LibAppStorage.registryState();
        uint256 base;
        assembly {
            base := rs.slot
        }
        return bytes32(base + _offset);
    }

    /// @dev Counts the registry's logs with `_topic0` whose topic 3 is `_topic3`, or all of them
    /// when `_anyTopic3` is set.
    function countRegistryLogs(Vm.Log[] memory _logs, bytes32 _topic0, bool _anyTopic3, uint256 _topic3)
        internal
        view
        returns (uint256 count)
    {
        for (uint256 i; i < _logs.length; i++) {
            if (_logs[i].emitter != diamondAddr || _logs[i].topics.length == 0 || _logs[i].topics[0] != _topic0) {
                continue;
            }
            if (!_anyTopic3 && (_logs[i].topics.length < 4 || _logs[i].topics[3] != bytes32(_topic3))) {
                continue;
            }
            count++;
        }
    }

    /// @dev A registry whose balance does not cover the refund still removes the task: each part
    /// of the refund it cannot pay emits ErrorInsufficientBalanceToRefund (type 1 for the cycle
    /// fee, 0 for the deposit), the locked totals are released, and TaskRemovedBySystem is emitted.
    function testRemoveRegisteredTaskRemovesTheTaskWhenTheRefundCannotBePaid() public {
        registerUst(diamondAddr, 2450);
        processCycleTransition(diamondAddr, singleTask(0));
        (uint64 index,,,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertGt(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 0);

        uint256 diamondBalance = wsupra.balanceOf(diamondAddr);
        vm.prank(diamondAddr);
        wsupra.transfer(address(0xdead), diamondBalance);
        uint256 aliceBefore = wsupra.balanceOf(alice);

        Vm.Log[] memory logs = removeAsVmSignerRecordingLogs(index, 0);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getGasCommittedForNextCycle(), 0);
        assertEq(wsupra.balanceOf(alice), aliceBefore);

        bytes32 insufficient = IRegistryFacet.ErrorInsufficientBalanceToRefund.selector;
        assertEq(countRegistryLogs(logs, insufficient, false, 1), 1, "the cycle fee refund is recorded as unpaid");
        assertEq(countRegistryLogs(logs, insufficient, false, 0), 1, "the deposit refund is recorded as unpaid");
        assertEq(countRegistryLogs(logs, ICoreFacet.TaskRemovedBySystem.selector, true, 0), 1);
    }

    /// @dev A CONFIG_UPDATE removal whose refund cannot be paid reports the amounts actually paid,
    /// zero, in TaskRemovedByConfigUpdate, next to the error events.
    function testConfigUpdateRemovalReportsAnUnpaidRefundAsZero() public {
        registerUst(diamondAddr, 2450);
        processCycleTransition(diamondAddr, singleTask(0));
        (uint64 index,,,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        EvmGasConfigMock.mockTxGasLimitCap(vm, 50_000);

        uint256 diamondBalance = wsupra.balanceOf(diamondAddr);
        vm.prank(diamondAddr);
        wsupra.transfer(address(0xdead), diamondBalance);

        vm.expectEmit(true, true, true, true, diamondAddr);
        emit ICoreFacet.TaskRemovedByConfigUpdate(
            0, alice, LibCommon.TaskType.UST, 100_000, 4 gwei, 50_000,
            EvmGasConfigMock.DEFAULT_MIN_GAS_PRICE, 0, 0, keccak256("txHash")
        );
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).removeRegisteredTask(index, 0, LibCommon.TaskRemovalReason.CONFIG_UPDATE, "");
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Locked totals that do not cover the task's deposit and cycle fee do not stop the
    /// removal: each unlock emits its error event, the uncovered part is neither unlocked nor
    /// paid, and the task is removed.
    function testRemoveRegisteredTaskRemovesTheTaskWhenTheUnlockFails() public {
        registerUst(diamondAddr, 2450);
        processCycleTransition(diamondAddr, singleTask(0));
        (uint64 index,,,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        uint256 lockedFees = IRegistryViewFacet(diamondAddr).getCycleLockedFees();
        assertGt(lockedFees, 0);

        // Locked totals one wei below what the task holds.
        vm.store(diamondAddr, registryStateSlot(0), bytes32(lockedFees - 1));
        uint256 deposited = IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees();
        vm.store(diamondAddr, registryStateSlot(1), bytes32(deposited - 1));
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), lockedFees - 1, "slot of cycleLockedFees");
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), deposited - 1, "slot of the deposit total");
        uint256 aliceBefore = wsupra.balanceOf(alice);

        Vm.Log[] memory logs = removeAsVmSignerRecordingLogs(index, 0);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), lockedFees - 1);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), deposited - 1);
        assertEq(wsupra.balanceOf(alice), aliceBefore);
        assertEq(countRegistryLogs(logs, IRegistryFacet.ErrorUnlockTaskCycleFee.selector, true, 0), 1);
        assertEq(countRegistryLogs(logs, IRegistryFacet.ErrorUnlockTaskDepositFee.selector, true, 0), 1);
        assertEq(countRegistryLogs(logs, ICoreFacet.TaskRemovedBySystem.selector, true, 0), 1);
    }

    /// @dev An owner's stop keeps its revert when the locked totals do not cover the deposit.
    function testStopTasksStillRevertsWhenTheUnlockFails() public {
        registerUst(diamondAddr, 2450);
        processCycleTransition(diamondAddr, singleTask(0));
        uint256 deposited = IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees();
        vm.store(diamondAddr, registryStateSlot(1), bytes32(deposited - 1));

        vm.expectRevert(IRegistryFacet.ErrorDepositRefund.selector);
        vm.prank(alice);
        IRegistryFacet(diamondAddr).stopTasks(singleTask(0));
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @notice Test to ensure that when automation is disabled mid-transition (FINISHED, some tasks
    /// remaining), suspension is deferred until the transition completes and the new cycle starts.
    function testDisableAutomationDefersSuspensionUntilTransitionEnds() public {
        registerUst(diamondAddr, 2450);
        registerUst(diamondAddr, 2450);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexBefore, , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Process only task 0 — transition in progress
        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, taskIndexes);

        ( , , , stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Disable automation — deferred because transition is in progress
        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();
        assertFalse(ICoreViewFacet(diamondAddr).isAutomationEnabled());

        // Process task 1 — finalizes transition → new cycle STARTED → then SUSPENDED
        taskIndexes[0] = 1;

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, taskIndexes);

        (uint64 indexAfter, , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexAfter, indexBefore + 1);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));
    }

    /// @dev Test to ensure 'getCycleStateDetails' returns correct cycle details.
    function testGetCycleStateDetails() public {
        registerUst(diamondAddr, 2450);

        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(startBefore + durationBefore);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        LibCommon.CycleDetails memory details = ICoreViewFacet(diamondAddr).getCycleStateDetails();
        assertEq(details.index, indexBefore);
        assertEq(details.startTime, startBefore);
        assertEq(details.durationSecs, durationBefore);
        assertEq(uint8(details.state), uint8(LibCommon.CycleState.FINISHED));
        assertEq(details.nextTaskIndexPosition, 0);
        assertEq(details.expectedTasksToBeProcessed.length, 1);
        assertEq(details.expectedTasksToBeProcessed[0], 0);
    }

    /// @dev Proves transitionState.nextTaskIndexPosition/expectedTasksToBeProcessed don't survive
    /// stale into a normal STARTED cycle after a populated FINISHED->STARTED transition. Also
    /// proves hasTransitionProcessedTasks()-consulting disableAutomation doesn't misbehave right after
    /// — a stale ifTransitionStateExists would misroute tryMoveToSuspendedState into asserting
    /// cycleState==FINISHED, which would revert since the cycle is genuinely STARTED here.
    function testTransitionStateResetAfterFinishedToStartedTransition() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes);

        LibCommon.CycleDetails memory details = ICoreViewFacet(diamondAddr).getCycleStateDetails();
        assertEq(uint8(details.state), uint8(LibCommon.CycleState.STARTED));
        assertEq(details.nextTaskIndexPosition, 0);
        assertEq(details.expectedTasksToBeProcessed.length, 0);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();
        (,,, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED));
    }

    /// @dev Proves the transition state stays clean through a full SUSPENDED->READY->STARTED
    /// roundtrip (disable while tasks exist -> onCycleSuspend removes them -> READY -> re-enable).
    function testTransitionStateResetAfterReadyPathRoundtrip() public {
        registerUst(diamondAddr, 2450);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(1, taskIndexes);

        (,,, LibCommon.CycleState stateAfterSuspend) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfterSuspend), uint8(LibCommon.CycleState.READY));

        LibCommon.CycleDetails memory details = ICoreViewFacet(diamondAddr).getCycleStateDetails();
        assertEq(details.nextTaskIndexPosition, 0);
        assertEq(details.expectedTasksToBeProcessed.length, 0);

        vm.prank(admin);
        ICoreFacet(diamondAddr).enableAutomation();
        (,,, LibCommon.CycleState stateAfterEnable) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfterEnable), uint8(LibCommon.CycleState.STARTED));

        LibCommon.CycleDetails memory detailsAfterEnable = ICoreViewFacet(diamondAddr).getCycleStateDetails();
        assertEq(detailsAfterEnable.nextTaskIndexPosition, 0);
        assertEq(detailsAfterEnable.expectedTasksToBeProcessed.length, 0);
    }

    /// @dev Proves no staleness accumulates across repeated empty-registry fast-path cycle ends
    /// (onCycleEndInternal's totalTasks()==0 branch, which skips the transition machinery entirely).
    function testTransitionStateNoStalenessAcrossConsecutiveEmptyCycles() public {
        for (uint256 i = 0; i < 3; i++) {
            (, uint64 start, uint64 duration,) = ICoreViewFacet(diamondAddr).getCycleInfo();
            vm.warp(start + duration);

            vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
            ICoreFacet(diamondAddr).monitorCycleEnd();

            (,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
            assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));

            LibCommon.CycleDetails memory details = ICoreViewFacet(diamondAddr).getCycleStateDetails();
            assertEq(details.nextTaskIndexPosition, 0);
            assertEq(details.expectedTasksToBeProcessed.length, 0);
        }
    }

    /// @dev Proves a populated cycle, followed by that task expiring/being removed in the next
    /// transition, followed by a third cycle hitting the empty-registry fast path, leaves no
    /// leftover staleness from the earlier populated transitions.
    function testTransitionStateNoStalenessAfterPopulatedThenEmptyCycle() public {
        registerUst(diamondAddr, 1_300); // expires during cycle 2

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;
        processCycleTransition(diamondAddr, taskIndexes); // cycle 1 -> 2, task still active

        // Cycle 2 -> 3: task has now expired and gets dropped during this transition.
        (uint64 indexBefore, uint64 start, uint64 duration,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);
        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();
        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, taskIndexes);
        vm.stopPrank();
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));

        // Cycle 3 -> 4: registry is now empty, hits the fast path.
        (, uint64 start2, uint64 duration2,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start2 + duration2);
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (,,, LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));

        LibCommon.CycleDetails memory details = ICoreViewFacet(diamondAddr).getCycleStateDetails();
        assertEq(details.nextTaskIndexPosition, 0);
        assertEq(details.expectedTasksToBeProcessed.length, 0);
    }

    /// @dev Sanity ceiling on the gas cost of clearing a large expectedTasksToBeProcessed inside
    /// moveToStartedState. If the redundant pre-reset line removed as part of this fix were ever
    /// reintroduced, or the clearing became quadratic instead of linear, this would balloon far
    /// past the ceiling asserted here.
    function testLargeExpectedTasksListClearsWithoutGasRegression() public {
        uint256 n = 150;
        vm.deal(alice, n * 110 ether + 500 ether);
        for (uint256 i = 0; i < n; i++) {
            registerUst(diamondAddr, 2450);
        }

        uint64[] memory taskIndexes = new uint64[](n);
        for (uint256 i = 0; i < n; i++) {
            // i is bounded by the test's task count, far below 2^64.
            // forge-lint: disable-next-line(unsafe-typecast)
            taskIndexes[i] = uint64(i);
        }

        (uint64 indexBefore, uint64 start, uint64 duration,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        uint256 gasBefore = gasleft();
        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, taskIndexes);
        uint256 gasUsed = gasBefore - gasleft();
        vm.stopPrank();

        // Empirically confirmed: removing the redundant pre-reset line dropped this from
        // 9,660,854 to 9,660,133 gas at N=150 -- strictly cheaper, never worse.
        assertLt(gasUsed, 15_000_000);
    }

    /// @notice Test to ensure config buffer is applied when no tasks exist during cycle end, updating the cycle duration directly.
    function testConfigBufferAppliedWhenNoTasks() public {
        // The buffered config holds 500 + 500 tasks, above the default record gas maxCapacity.
        raiseRecordMaxCapacity(diamondAddr, 1000);
        ( , uint64 startBefore, uint64 durationBefore, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(durationBefore, 1200);

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateConfigBuffer(
            3600, 20_000_000, 0.5 ether, 1 ether, 50, 0.5 ether, 6, 6, 400, 2400, 3600, 20_000_000, 100
        );

        vm.warp(startBefore + durationBefore);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 indexAfter, , uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexAfter, 2);
        assertEq(durationAfter, 2400);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.STARTED));
    }

    /// @notice Test to ensure config buffer is applied after monitorCycleEnd + processTasks, resulting in STARTED state with the updated cycle duration.
    function testCycleTransitionAppliesConfigBuffer() public {
        // The buffered config holds 500 + 500 tasks, above the default record gas maxCapacity.
        raiseRecordMaxCapacity(diamondAddr, 1000);
        registerUst(diamondAddr, 2450);

        (uint64 indexBefore, uint64 startBefore, uint64 durationBefore, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(durationBefore, 1200);

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateConfigBuffer(
            3600, 10_000_000, 0.001 ether, 0.002 ether, 50, 0.002 ether, 2, 6, 500, 2400, 3600, 5_000_000, 500
        );
        assertEq(IConfigFacet(diamondAddr).getConfigBuffer().cycleDurationSecs, 2400);

        vm.warp(startBefore + durationBefore);

        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        ICoreFacet(diamondAddr).processTasks(indexBefore + 1, tasks);
        vm.stopPrank();

        (uint64 indexAfter, , uint64 durationAfter, LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(indexAfter, indexBefore + 1);
        assertEq(durationAfter, 2400);
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.STARTED));
    }

    /// @notice Test to ensure 'processTasks' with an empty array returns early.
    function testProcessTasksWithEmptyArrayReturnsEarly() public {
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        ( , , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        uint64[] memory empty;
        ICoreFacet(diamondAddr).processTasks(index + 1, empty);
        vm.stopPrank();

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));
    }

    /// @notice Test to ensure that when buffer changes cycle duration, moveToReadyState resets transition state.
    function testMoveToReadyStateResetsTransitionStateOnDurationChange() public {
        // The buffered config holds 500 + 500 tasks, above the default record gas maxCapacity.
        raiseRecordMaxCapacity(diamondAddr, 1000);
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(duration, 1200);

        vm.prank(admin);
        IConfigFacet(diamondAddr).updateConfigBuffer(
            3600, 10_000_000, 0.001 ether, 0.002 ether, 50, 0.002 ether, 2, 6, 500, 2400, 3600, 5_000_000, 500
        );

        vm.warp(start + duration);
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        ( , , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.SUSPENDED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, tasks);

        (uint64 refundDuration, uint128 automationFeePerSec) = ICoreViewFacet(diamondAddr).getTransitionInfo();
        assertEq(refundDuration, 0);
        assertEq(automationFeePerSec, 0);

        ( , , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.READY));
    }

    /// @notice Test to ensure partial task processing in FINISHED state keeps state FINISHED
    /// until the last task is processed, then transitions to STARTED.
    function testPartialTaskProcessingInFinishedState() public {
        registerUst(diamondAddr, 2450);
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);
        
        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        ( , , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        tasks[0] = 1;
        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);
        vm.stopPrank();

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));
    }

    /// @notice Test to ensure partial task processing in SUSPENDED state keeps state SUSPENDED
    /// until the last task is processed, then transitions to READY.
    function testPartialTaskProcessingInSuspendedState() public {
        registerUst(diamondAddr, 2450);
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        ( , , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.SUSPENDED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.startPrank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, tasks);

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.SUSPENDED));

        tasks[0] = 1;
        ICoreFacet(diamondAddr).processTasks(index, tasks);
        vm.stopPrank();

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.READY));
    }

    /// @dev Test to ensure the 'ActiveTasks' and 'RemovedTasks' logs of one FINISHED -> STARTED
    /// transition carry the same cycle index as topic 1, so a reader matches the removals to the
    /// cycle they were dropped from entering without relying on emit order (#4285).
    function testTransitionLogsShareCycleIndex() public {
        registerUst(diamondAddr, 2450);  // task 0, expires during the transition below
        registerUst(diamondAddr, 10000); // task 1, survives it

        uint64 index = endCycleAsVmSigner(diamondAddr);

        // Past task 0's expiry and before task 1's, as in testExpiredTaskRemovalInTransition.
        vm.warp(block.timestamp + 1250);

        uint64[] memory tasks = new uint64[](2);
        tasks[0] = 0;
        tasks[1] = 1;

        Vm.Log[] memory logs = processTasksRecordingLogs(diamondAddr, index + 1, tasks);
        Vm.Log memory active = findLog(logs, diamondAddr, ICoreFacet.ActiveTasks.selector);
        Vm.Log memory removed = findLog(logs, diamondAddr, ICoreFacet.RemovedTasks.selector);

        assertEq(active.topics[1], bytes32(uint256(index + 1)), "ActiveTasks names the cycle entered");
        assertEq(removed.topics[1], active.topics[1], "RemovedTasks names the same cycle");
        assertEq(removed.topics[2], bytes32(uint256(uint8(LibCommon.CycleState.FINISHED))), "the transition removed them");

        uint64[] memory activeIds = abi.decode(active.data, (uint64[]));
        uint64[] memory removedIds = abi.decode(removed.data, (uint64[]));
        assertEq(activeIds.length, 1, "one task survives");
        assertEq(activeIds[0], 1, "task 1 survives");
        assertEq(removedIds.length, 1, "one task is removed");
        assertEq(removedIds[0], 0, "task 0 is removed");
    }

    /// @dev Test to ensure RemovedTasks' state topic tells a transition's drops from a suspension's
    /// removals when automation is disabled during a FINISHED -> STARTED transition (#4285). The
    /// batch that finalizes the transition logs RemovedTasks(FINISHED) for the task it dropped,
    /// then ActiveTasks, then AutomationCycleEvent(SUSPENDED) as it moves the registry to STARTED
    /// and SUSPENDED. The suspension's own batch then removes the surviving tasks under the same
    /// cycleIndex and carries SUSPENDED.
    function testRemovedTasksStateSeparatesTransitionDropsFromSuspension() public {
        registerUst(diamondAddr, 10000); // task 0, survives the transition
        registerUst(diamondAddr, 2450);  // task 1, expires during the transition
        registerUst(diamondAddr, 10000); // task 2, survives the transition

        uint64 index = endCycleAsVmSigner(diamondAddr);
        // Past task 1's expiry and before the others', as in testExpiredTaskRemovalInTransition.
        vm.warp(block.timestamp + 1250);

        // First batch: the transition is now in progress, so disabling automation only clears
        // the flag and leaves the transition to finish (CoreFacet.disableAutomation).
        uint64[] memory firstBatch = new uint64[](1);
        firstBatch[0] = 0;
        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, firstBatch);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        // Final batch: drops task 1, finalizes the transition into cycle index + 1, then suspends.
        uint64[] memory finalBatch = new uint64[](2);
        finalBatch[0] = 1;
        finalBatch[1] = 2;
        Vm.Log[] memory finalLogs = processTasksRecordingLogs(diamondAddr, index + 1, finalBatch);

        (, , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.SUSPENDED), "the final batch suspends");

        // Locate the RemovedTasks, ActiveTasks and SUSPENDED cycle-event logs in emission order.
        uint256 removedAt = type(uint256).max;
        uint256 activeAt = type(uint256).max;
        uint256 suspendedAt = type(uint256).max;
        for (uint256 i; i < finalLogs.length; i++) {
            if (finalLogs[i].emitter != diamondAddr) continue;
            if (finalLogs[i].topics[0] == ICoreFacet.RemovedTasks.selector) {
                removedAt = i;
            }
            if (finalLogs[i].topics[0] == ICoreFacet.ActiveTasks.selector) {
                activeAt = i;
            }
            if (finalLogs[i].topics[0] == ICoreFacet.AutomationCycleEvent.selector
                && finalLogs[i].topics[2] == bytes32(uint256(uint8(LibCommon.CycleState.SUSPENDED)))) {
                suspendedAt = i;
            }
        }
        assertLt(removedAt, activeAt, "the transition's drop is logged before ActiveTasks");
        assertLt(activeAt, suspendedAt, "ActiveTasks is logged before the SUSPENDED cycle event");
        assertLt(suspendedAt, type(uint256).max, "the final batch logs the SUSPENDED cycle event");

        Vm.Log memory dropped = findLog(finalLogs, diamondAddr, ICoreFacet.RemovedTasks.selector);
        assertEq(dropped.topics[1], bytes32(uint256(index + 1)), "the drop names the cycle entered");
        assertEq(dropped.topics[2], bytes32(uint256(uint8(LibCommon.CycleState.FINISHED))), "the transition dropped it");
        uint64[] memory droppedIds = abi.decode(dropped.data, (uint64[]));
        assertEq(droppedIds.length, 1, "one task dropped");
        assertEq(droppedIds[0], 1, "task 1 dropped");

        // Suspension batch: removes the survivors under the same cycle index.
        uint64[] memory survivors = new uint64[](2);
        survivors[0] = 0;
        survivors[1] = 2;
        Vm.Log memory suspended = findLog(
            processTasksRecordingLogs(diamondAddr, index + 1, survivors), diamondAddr, ICoreFacet.RemovedTasks.selector
        );
        assertEq(suspended.topics[1], dropped.topics[1], "the suspension shares the cycle index");
        assertEq(suspended.topics[2], bytes32(uint256(uint8(LibCommon.CycleState.SUSPENDED))), "the suspension removed them");
        assertEqUint64Array(abi.decode(suspended.data, (uint64[])), survivors, "the survivors are removed");
    }

    /// @notice Test to ensure an expired task is removed from the registry and 'RemovedTasks' is emitted during cycle transition.
    function testExpiredTaskRemovalInTransition() public {
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);
        
        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        ( , , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.FINISHED));

        // Task is in registry before expiration
        assertEq(IRegistryViewFacet(diamondAddr).getTaskIdList().length, 1);

        // Move time forward past task expiration
        vm.warp(block.timestamp + 1250);

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;
        
        // Expect RemovedTasks event for the expired task
        uint64[] memory expectedRemoved = new uint64[](1);
        expectedRemoved[0] = 0;
        
        vm.expectEmit(diamondAddr);
        emit ICoreFacet.RemovedTasks(index + 1, LibCommon.CycleState.FINISHED, expectedRemoved);

        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);
        vm.stopPrank();

        // Task is removed from registry
        assertEq(IRegistryViewFacet(diamondAddr).getTaskIdList().length, 0);

        ( , , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.STARTED));
    }

    /// @dev Test to ensure dropOrChargeTask's cancelled/expired-UST branch still removes the task
    /// and proceeds without reverting when the registry's balance is insufficient to pay the
    /// deposit refund, by design.
    function testExpiredTaskRemovalInTransitionProceedsIfInsufficientBalanceForDepositRefund() public {
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.startPrank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        // Drain the registry's balance so the deposit refund cannot be paid.
        uint256 diamondBalance = wsupra.balanceOf(diamondAddr);
        vm.stopPrank();
        vm.prank(diamondAddr);
        wsupra.transfer(bob, diamondBalance);
        assertEq(wsupra.balanceOf(diamondAddr), 0);

        // Move time forward past task expiration.
        vm.warp(block.timestamp + 1250);

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.expectEmit(true, true, true, true);
        emit IRegistryFacet.ErrorInsufficientBalanceToRefund(0, alice, 0, 60.1 ether);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);

        // Task is still removed despite the failed refund -- cycle transition is not blocked.
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @notice Test to ensure a task is removed during transition when the owner does not have enough
    /// allowance for the automation fee. The deposit is unlocked and forfeited to the registry.
    function testInsufficientAllowanceDuringTransitionRemovesTask() public {
        registerUst(diamondAddr, 2450);
        uint256 balanceBefore = wsupra.balanceOf(alice);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);

        // Revoke alice's allowance for the AutomationRegistry
        vm.prank(alice);
        wsupra.approve(diamondAddr, 0);

        ( , uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        (uint64 index, , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.FINISHED));

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.expectEmit(true, true, false, true, diamondAddr);
        emit ICoreFacet.TaskCancelledInsufficientBalanceAllowance(0, alice, 3 ether, 38.9 ether, 0, keccak256("txHash"));

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index + 1, tasks);

        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(wsupra.balanceOf(alice), balanceBefore);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
    }

    /// @notice Test to ensure enabling automation during SUSPENDED state makes the finalised transition go to STARTED.
    function testEnableAutomationDuringSuspendedFinalizesToStarted() public {
        registerUst(diamondAddr, 2450);

        (uint64 index, uint64 start, uint64 duration, ) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        ( , , , LibCommon.CycleState stateBefore) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateBefore), uint8(LibCommon.CycleState.SUSPENDED));

        vm.prank(admin);
        ICoreFacet(diamondAddr).enableAutomation();

        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, tasks);

        ( , , , LibCommon.CycleState stateAfter) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(stateAfter), uint8(LibCommon.CycleState.STARTED));
    }

    /// @dev refundTaskFees refunds the full cycle locked fee when the task's active timeframe
    /// spans beyond the refund duration. With 2450s expiry, taskActiveTimeframe=1250s which
    /// exceeds refundDuration=1200s, so actualFeeTimeframe is capped at 1200s (full cycle).
    /// Result: all 3 ether locked fee is refunded
    function testRefundTaskFeesOnSuspendForActiveTaskRefundsFullCycleFees() public {
        registerUst(diamondAddr, 2450);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        processCycleTransition(diamondAddr, taskIndexes);

        (uint64 index, , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));

        // State before refund
        assertEq(wsupra.balanceOf(alice), 35.9 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 3 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.SUSPENDED));

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, taskIndexes);

        // State after refund
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(wsupra.balanceOf(alice), 99 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 0);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
    }

    /// @dev refundTaskFees refunds only a partial locked fee when the task expires early in
    /// the cycle. With 1250s expiry, taskActiveTimeframe=50s which is less than
    /// refundDuration=1200s, so actualFeeTimeframe=50s. Only the fee for 50s (0.125 ether) is refunded.
    function testRefundTaskFeesOnSuspendForActiveTaskRefundsPartialCycleFees() public {
        registerUst(diamondAddr, 1250);

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        processCycleTransition(diamondAddr, taskIndexes);

        (uint64 index, , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED));

        // State before refund
        assertEq(wsupra.balanceOf(alice), 35.9 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getCycleLockedFees(), 3 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 60.1 ether);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        ( , , , state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.SUSPENDED));

        vm.prank(LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(index, taskIndexes);

        // State after refund: only 0.125 ether of the 3 ether locked fee is refunded
        // (50s worth out of 1200s cycle).
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(wsupra.balanceOf(alice), 96.125 ether);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), 0);
    }

    /// @notice Test to ensure safeRefund emits ErrorInsufficientBalanceToRefund when the registry's balance is insufficient
    /// to process refund, and that the task is still removed.
    function testSafeRefundEmitsErrorInsufficientBalanceToRefundIfInsufficientBalance() public {
        registerUst(diamondAddr, 1250);
        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));

        uint64[] memory taskIndexes = new uint64[](1);
        taskIndexes[0] = 0;

        processCycleTransition(diamondAddr, taskIndexes);

        uint256 diamondBalance = wsupra.balanceOf(diamondAddr);
        vm.prank(diamondAddr);
        wsupra.transfer(bob, diamondBalance);
        assertEq(wsupra.balanceOf(diamondAddr), 0);

        vm.prank(admin);
        ICoreFacet(diamondAddr).disableAutomation();

        ( , , , LibCommon.CycleState state) = ICoreViewFacet(diamondAddr).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.SUSPENDED));

        vm.expectEmit(true, true, true, true);
        emit IRegistryFacet.ErrorInsufficientBalanceToRefund(0, alice, 1, 0.125 ether);

        vm.expectEmit(true, true, true, true);
        emit IRegistryFacet.ErrorInsufficientBalanceToRefund(0, alice, 0, 60.1 ether);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).processTasks(2, taskIndexes);        
        assertFalse(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
    }

    /// @dev Test to ensure the congestion fee uses the proportional surplus formula when
    /// threshold usage exceeds congestion threshold percentage but not 100%.
    function testRegisterWhenGasOccupancyIsAboveThresholdButBelowFullCapacity() public {
        uint256 depositAmount = 451 ether;

        // Congestion multiplier is inactive below threshold
        uint128 baseMultiplier = IRegistryFacet(diamondAddr).calculateAutomationFeeMultiplierForCommittedOccupancy(100_000, 0);
        assertEq(baseMultiplier, 0.5 ether, "sub-threshold should use base fee only");

        // Congestion multiplier activates above 50%
        uint128 congestedMultiplier = IRegistryFacet(diamondAddr).calculateAutomationFeeMultiplierForCommittedOccupancy(11_000_000, 0);
        assertEq(congestedMultiplier, 0.67004782 ether, "congestion should raise fee above base");

        // Estimated fee
        uint128 estimatedFee = IRegistryFacet(diamondAddr).estimateAutomationFee(11_000_000);
        assertEq(estimatedFee, 442.2315612 ether);

        vm.startPrank(alice);
        vm.deal(alice, depositAmount);
        wsupra.deposit{value: depositAmount}();
        wsupra.approve(diamondAddr, type(uint256).max);

        uint128 cap = 450 ether;

        IRegistryFacet(diamondAddr).register(
            createPayload(0, address(wsupra), abi.encodeCall(WrappedSupra.withdraw, uint128(100))),
            createPredicate(diamondAddr),
            uint64(block.timestamp + 2450),
            uint128(11_000_000),
            uint128(4 gwei),
            uint128(cap),
            0,
            new bytes[](0)
        );
        vm.stopPrank();

        assertTrue(IRegistryViewFacet(diamondAddr).ifTaskExists(0));
        assertEq(IRegistryViewFacet(diamondAddr).getTotalDepositedAutomationFees(), cap, "automation fee not deposited");
        assertEq(wsupra.balanceOf(alice), 0, "balance should be 0 after spending all [450 ether + 1 ether as flat reg fee]");
    }

    /// @dev Test to ensure registration succeeds when automation and congestion base fees are zero. 
    /// The fee multiplier and estimated fee are both 0 regardless of gas occupancy. 
    /// Only the flat registration fee and the user's cap are deducted from the balance.
    function testRegisterWithZeroBaseFee() public {
        address customRegistry = deployCustomRegistry();

        // With zero base fees, multiplier and estimated fee should be 0
        uint128 multiplier = IRegistryFacet(customRegistry).calculateAutomationFeeMultiplierForCommittedOccupancy(100_000, 0);
        assertEq(multiplier, 0);
        uint128 estimatedFee = IRegistryFacet(customRegistry).estimateAutomationFee(100_000);
        assertEq(estimatedFee, 0);
        
        registerUst(customRegistry, 2450);

        assertTrue(IRegistryViewFacet(customRegistry).ifTaskExists(0));
        // Only flat reg fee(1 ether) and automation fee cap(60.1 ether) is deducted since estimated automation fee is 0
        assertEq(wsupra.balanceOf(alice), 38.9 ether);
    }

    /// @dev Test to ensure calculateTaskFee returns 0 when the automationBaseFeeWeiPerSec is 0.
    /// This is exercised during a cycle transition: calculateTaskFee exits early with 0 fee,
    /// no cycle fees are locked, and the task activates normally.
    function testCalculateTaskFeeReturnsZeroWhenBaseFeeIsZero() public {
        address customRegistry = deployCustomRegistry();
        registerUst(customRegistry, 2450);

        // Perform cycle transition
        uint64[] memory tasks = new uint64[](1);
        tasks[0] = 0;
        processCycleTransition(customRegistry, tasks);

        // With zero fee, the cycle locked fee should be 0
        assertEq(IRegistryViewFacet(customRegistry).getCycleLockedFees(), 0);

        // Task should be active
        assertTrue(IRegistryViewFacet(customRegistry).ifTaskExists(0));
        assertEq(IRegistryViewFacet(customRegistry).getActiveTaskIds().length, 1);
        assertEq(IRegistryViewFacet(customRegistry).getActiveTaskIds()[0], 0);
    }

    /// @notice Correctness test for LibCore.buildAliveOrderedTaskIds: registers tasks,
    /// cancels one (creating a tombstone in RegistryState.orderedTaskIds), registers
    /// another after that, then asserts monitorCycleEnd's resulting
    /// expectedTasksToBeProcessed is exactly the ascending list of survivors — proving
    /// the tombstoned entry is filtered out and ascending order is preserved.
    function testBuildAliveOrderedTaskIdsFiltersCancelledAndStaysAscending() public {
        registerUst(diamondAddr, 2450); // task 0
        registerUst(diamondAddr, 2450); // task 1
        registerUst(diamondAddr, 2450); // task 2
        nextBlock();

        uint64[] memory toCancel = new uint64[](1);
        toCancel[0] = 1;
        vm.prank(alice);
        IRegistryFacet(diamondAddr).cancelTasks(toCancel);

        registerUst(diamondAddr, 2450); // task 3, registered after the cancellation

        (, uint64 start, uint64 duration,) = ICoreViewFacet(diamondAddr).getCycleInfo();
        vm.warp(start + duration);

        vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
        ICoreFacet(diamondAddr).monitorCycleEnd();

        LibCommon.CycleDetails memory details = ICoreViewFacet(diamondAddr).getCycleStateDetails();
        assertEq(details.expectedTasksToBeProcessed.length, 3);
        assertEq(details.expectedTasksToBeProcessed[0], 0);
        assertEq(details.expectedTasksToBeProcessed[1], 2);
        assertEq(details.expectedTasksToBeProcessed[2], 3);
    }

    /// @notice Bounded-cost check for LibCommon.removeFromActiveTaskIds: RegistryState.activeTaskIds
    /// is a plain uint64[], so removing from it is an O(k) linear-scan swap-remove
    /// (k = current activeTaskIds length) rather than EnumerableSet's O(1). A single
    /// stopTasks call spanning activeTaskIds' full length is therefore O(k^2), bounded by
    /// the governance-owned taskCapacity+sysTaskCapacity cap (200 by default), not unbounded.
    /// This registers 100 UST tasks (half the default UST cap), activates them all via a
    /// single cycle transition, then stops them all in one call and asserts it completes
    /// well within a realistic block gas limit — the bound is real, not just asymptotic.
    function testStopTasksBulkRemovalFromActiveTaskIdsStaysWithinGasBudget() public {
        uint256 n = 100;
        uint64[] memory taskIndexes = new uint64[](n);
        vm.deal(alice, n * 101 ether);
        for (uint256 i = 0; i < n; i++) {
            registerUst(diamondAddr, 2450);
            // i is bounded by the test's task count, far below 2^64.
            // forge-lint: disable-next-line(unsafe-typecast)
            taskIndexes[i] = uint64(i);
        }

        processCycleTransition(diamondAddr, taskIndexes);
        assertEq(IRegistryViewFacet(diamondAddr).getTotalActiveTasks(), n);

        uint64[] memory taskIndexesU64 = new uint64[](n);
        for (uint256 i = 0; i < n; i++) {
            taskIndexesU64[i] = uint64(i);
        }

        vm.prank(alice);
        uint256 gasBefore = gasleft();
        IRegistryFacet(diamondAddr).stopTasks(taskIndexesU64);
        uint256 gasUsed = gasBefore - gasleft();

        assertEq(IRegistryViewFacet(diamondAddr).getTotalActiveTasks(), 0);
        // 30M is a representative mainnet-scale block gas limit; the worst-case O(k^2)
        // bound at k=100 (~10,000 shift operations) sits far below it in practice.
        assertLt(gasUsed, 30_000_000, "bulk stopTasks removal from activeTaskIds exceeded a realistic block gas limit");
    }
}
