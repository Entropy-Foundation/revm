// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {console} from "forge-std/console.sol";
import {RecordGasTestBase} from "./RecordGasTestBase.sol";
import {EvmGasConfigMock} from "./EvmGasConfigMock.sol";
import {IConfigFacet} from "../src/interfaces/IConfigFacet.sol";
import {ICoreFacet} from "../src/interfaces/ICoreFacet.sol";
import {ICoreViewFacet} from "../src/interfaces/ICoreViewFacet.sol";
import {IRegistryViewFacet} from "../src/interfaces/IRegistryViewFacet.sol";
import {LibCommon} from "../src/libraries/LibCommon.sol";
import {LibUtils} from "../src/libraries/LibUtils.sol";

/// @notice Gas of a VM-signer removal record (CoreFacet.removeRegisteredTask) at the benchmark
///         capacity, against the record's gas limit (Entropy-Foundation/smr-moonshot#5353,
///         registry contract, item 3).
///
///         The node gives a removal record the same gas limit as a processTasks record, the
///         epoch's per-transaction cap (record_gas_limit). A registry of capacity C carries a
///         processTasks record only under a cap whose record budget covers the finalization
///         reserve, C * LibCommon.RECORD_FINALIZATION_GAS_PER_TASK, and at least one task at
///         _recordTaskGas (CoreViewFacet.getRecordMaxTaskCount). A removal record always names a
///         single task (removeRegisteredTask takes one task index), so one record removing one
///         task is measured, and a removal that needs at most that much fits under every cap the
///         registry can run its transitions with, whatever the cap is.
///
///         The removal's costs that grow with the registry or the task are all at their largest
///         here: the scan of activeTaskIds (LibCommon.removeFromActiveTaskIds) finds the task last
///         of LibCommon.RECORD_GAS_BENCHMARK_CAPACITY active tasks, the task's payload and
///         predicate are at the default data-length caps (its whole record is cleared), it is a
///         UST (its deposit and cycle fee are unlocked and paid back in two transfers), and the
///         record's details string is at the node's 256-byte limit
///         (Entropy-Foundation/smr-moonshot#5453).
///
///         Run with: forge test --match-contract RemovalRecordGasTest -vv
///
/// The suite runs in isolation mode, as CycleTransitionGas.t.sol does and for the same reason:
/// every top-level call executes as its own transaction with the earlier calls' state committed,
/// so the removal's storage clears are priced as the reset of stored values, as on a chain, and
/// not as writes to slots dirtied earlier in one test transaction.
/// forge-config: default.isolate = true
contract RemovalRecordGasTest is RecordGasTestBase {
    /// @dev Tasks per processTasks record of the unmeasured setup transition.
    uint256 constant PROCESS_BATCH_SIZE = 25;

    /// @dev Length of the details string the node puts in a removal record, at most 256 bytes
    ///      (Entropy-Foundation/smr-moonshot#5453); the test uses the longest.
    uint256 constant REMOVAL_DETAILS_LENGTH = 256;

    /// @dev Both removal reasons, each removing the last task in activeTaskIds of a registry
    ///      filled to RECORD_GAS_BENCHMARK_CAPACITY with cap-size tasks, need a gas limit within
    ///      the gas one processTasks record of that registry is sized with for its finalization
    ///      reserve and one task (see the contract's NatSpec). CONFIG_UPDATE runs first, against
    ///      all RECORD_GAS_BENCHMARK_CAPACITY active tasks, since it also reads the EVM gas config
    ///      and pays the whole refund; ERROR then removes the new last task of the remaining ones.
    function testRemovalRecordGas_BenchmarkCapacity_CapSizeTasks() public {
        uint256 capacity = LibCommon.RECORD_GAS_BENCHMARK_CAPACITY;
        uint256 ustCount = capacity * 4 / 5;
        uint256 gstCount = capacity / 5;
        address diamond = _deployRegistry(ustCount, gstCount);
        assertEq(_capacity(diamond), capacity, "the registry is at the benchmark capacity");

        // System tasks first, so that the tasks last in activeTaskIds are USTs, which pay a
        // refund.
        bytes memory payload = payloadOfExactLength(IConfigFacet(diamond).getDataLengthCaps().maxPayloadLength);
        bytes memory predicate =
            predicateOfExactLength(diamond, IConfigFacet(diamond).getDataLengthCaps().maxPredicateLength);
        _registerGstTasksWith(diamond, gstCount, payload, predicate);
        _registerUstTasksWith(diamond, ustCount, uint64(block.timestamp + 86400 * 2), payload, predicate);

        // A transition makes every task ACTIVE: the node builds removal records only for active
        // tasks, and the cycle the records name is the one the transition starts.
        uint64 cycleIndex = endCycleAsVmSigner(diamond) + 1;
        _processTransition(diamond, cycleIndex, capacity);
        (uint64 startedIndex, , , LibCommon.CycleState state) = ICoreViewFacet(diamond).getCycleInfo();
        assertEq(uint8(state), uint8(LibCommon.CycleState.STARTED), "the transition started the next cycle");
        assertEq(startedIndex, cycleIndex, "the records name the started cycle");

        // The bound is captured before the removals: the capacity and the stored-words bound it
        // reads do not change with them.
        uint256 bound = _finalizationReserve(diamond) + _recordTaskGas(diamond);

        // A cap below the tasks' maxGasAmount (100,000) excludes every task, so CONFIG_UPDATE
        // removes rather than skips. The mocked cap is what the registry reads; the record's own
        // gas limit is the bound asserted below.
        EvmGasConfigMock.mockTxGasLimitCap(vm, 50_000);
        _assertRemovalOfTheLastActiveTaskFits(
            diamond, cycleIndex, LibCommon.TaskRemovalReason.CONFIG_UPDATE, capacity, bound
        );
        EvmGasConfigMock.mockDefaults(vm);
        _assertRemovalOfTheLastActiveTaskFits(
            diamond, cycleIndex, LibCommon.TaskRemovalReason.ERROR, capacity - 1, bound
        );
    }

    /// @dev Runs the transition of `_diamond` into cycle `_cycleIndex` for its `_taskCount`
    ///      registered tasks, in processTasks records of PROCESS_BATCH_SIZE tasks. Unmeasured:
    ///      the transition only makes the tasks ACTIVE, and CycleTransitionGas.t.sol measures it.
    function _processTransition(address _diamond, uint64 _cycleIndex, uint256 _taskCount) internal {
        for (uint256 start = 0; start < _taskCount; start += PROCESS_BATCH_SIZE) {
            uint256 count = _taskCount - start < PROCESS_BATCH_SIZE ? _taskCount - start : PROCESS_BATCH_SIZE;
            vm.prank(LibUtils.VM_SIGNER, LibUtils.VM_SIGNER);
            ICoreFacet(_diamond).processTasks(_cycleIndex, _buildRangeIndexes(start, count));
        }
    }

    /// @dev Removes the last task in `_diamond`'s activeTaskIds, which holds `_activeCount`
    ///      tasks, with a `_reason` record of the longest details, and asserts that the task was
    ///      removed, that it was a UST, and that the record's required gas limit
    ///      (_requiredGasLimit) is within `_bound`. Logs the execution gas and the requirement.
    function _assertRemovalOfTheLastActiveTaskFits(
        address _diamond,
        uint64 _cycleIndex,
        LibCommon.TaskRemovalReason _reason,
        uint256 _activeCount,
        uint256 _bound
    ) internal {
        uint64[] memory active = IRegistryViewFacet(_diamond).getActiveTaskIds();
        assertEq(active.length, _activeCount, "active task count before the removal");
        uint64 taskIndex = active[active.length - 1];
        assertTrue(
            IRegistryViewFacet(_diamond).hasActiveTaskOfType(alice, taskIndex, LibCommon.TaskType.UST),
            "the last active task is one of alice's USTs"
        );

        bytes memory callData = abi.encodeCall(
            ICoreFacet.removeRegisteredTask,
            (_cycleIndex, taskIndex, _reason, string(nonZeroBytes(REMOVAL_DETAILS_LENGTH)))
        );
        uint256 executionGas = meteredVmSignerCall(_diamond, callData);
        uint256 required = _requiredGasLimit(callData, executionGas);

        assertEq(
            IRegistryViewFacet(_diamond).getActiveTaskIds().length,
            _activeCount - 1,
            "the record removed the task rather than skipping it"
        );
        string memory label = _reason == LibCommon.TaskRemovalReason.ERROR ? "ERROR" : "CONFIG_UPDATE";
        console.log(string.concat("removeRegisteredTask gas | ", label, ", execution"), executionGas);
        console.log(string.concat("removeRegisteredTask gas | ", label, ", required limit"), required);
        console.log("removeRegisteredTask gas | bound", _bound);
        assertLe(
            required,
            _bound,
            string.concat(label, " removal record exceeds the finalization reserve plus one task")
        );
    }
}
