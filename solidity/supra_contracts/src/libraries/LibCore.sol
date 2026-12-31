// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {LibAccounting} from "./LibAccounting.sol";
import {LibCommon} from "./LibCommon.sol";
import {LibUtils} from "./LibUtils.sol";
import {LibRegistry} from "./LibRegistry.sol";
import {LibEvmGasConfig} from "./LibEvmGasConfig.sol";
import {AppStorage, DataLengthCaps, LibAppStorage, RegistryState, TaskMetadata, TaskMetadataLW, TransitionState} from "./LibAppStorage.sol";
import {ICoreFacet} from "../interfaces/ICoreFacet.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

library LibCore {
    using LibUtils for address;
    using EnumerableSet for EnumerableSet.UintSet;

    // ::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::: PRIVATE FUNCTIONS :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @notice Returns the number of total tasks.
    function totalTasks() private view returns (uint256) {
        return LibAppStorage.registryState().taskIdList.length();
    }

    /// @notice Reverts unless `arr` is strictly ascending, with no sorting or mutation.
    /// @dev This contract does not sort caller-submitted task batches (dropOrChargeTasks,
    ///      onCycleSuspend) — it is the downstream caller's (the VM_SIGNER-driven
    ///      processTasks submitter's) responsibility to supply them pre-sorted, matching
    ///      the ascending order markTaskProcessed already requires positionally against
    ///      expectedTasksToBeProcessed. An unordered submission is a caller bug, not
    ///      something this contract silently corrects: it must fail loudly here rather
    ///      than mask an upstream ordering defect or pay to fix it up itself.
    /// @param arr The array to validate. Not modified.
    function requireSortedAscending(uint64[] memory arr) private pure {
        for (uint256 i = 1; i < arr.length; i++) {
            if (arr[i - 1] >= arr[i]) revert ICoreFacet.OutOfOrderTaskProcessingRequest();
        }
    }

    /// @notice Builds the ascending list of currently-alive task IDs from
    ///         RegistryState.orderedTaskIds, compacting out tombstoned (removed) entries.
    /// @dev orderedTaskIds is append-only (see LibRegistry.createAndStoreTask) and task IDs
    ///      are assigned strictly monotonically, so it stays ascending by construction —
    ///      no sort is ever needed. A removed task's slot in `tasks` is `delete`d by
    ///      LibCommon.removeTask, which zeroes `owner`; that's reused here as a free
    ///      tombstone flag. The write-back at the end compacts the array in storage, so the
    ///      next scan starts from the live list only.
    ///      The scan walks every entry, live or tombstoned, so its cost is proportional to
    ///      orderedTaskIds.length. That length is kept bounded by the registry capacity plus
    ///      one block's registrations by compactOrderedTaskIdsIfSparse, which monitorCycleEnd
    ///      runs in every block of a STARTED cycle, and by the rule that an owner cannot remove a
    ///      task in its registration block (Entropy-Foundation/smr-moonshot#4920).
    ///      `alive` is allocated once at taskIdList.length() — every removal path removes
    ///      from taskIdList and tombstones `tasks[id].owner` together (LibCommon.removeTask),
    ///      so taskIdList's count always equals the number of non-tombstoned entries here,
    ///      letting this write directly into the final-size array instead of filtering into
    ///      a scratch buffer first and copying.
    ///      When the list is as long as the live count, it is already the live list and is
    ///      returned as stored, without the per-entry `owner` reads or the write-back. The list
    ///      is strictly ascending, so it holds no duplicates, and every live ID is in it (appended
    ///      at registration; only removed tasks are ever filtered out), so a list of exactly the
    ///      live count contains no tombstone. compactOrderedTaskIdsIfSparse relies on the same fact.
    /// @return alive The ascending list of currently-alive task IDs.
    function buildAliveOrderedTaskIds() private returns (uint64[] memory alive) {
        RegistryState storage registryState = LibAppStorage.registryState();
        uint64[] storage ordered = registryState.orderedTaskIds;
        uint256 len = ordered.length;
        uint256 live = registryState.taskIdList.length();

        // Nothing to filter: see the NatSpec above.
        if (len == live) { return ordered; }

        alive = new uint64[](live);
        uint256 n;
        for (uint256 i = 0; i < len; i++) {
            uint64 id = ordered[i];
            if (registryState.tasks[id].owner != address(0)) {
                alive[n] = id;
                n++;
            }
        }
        // Invariant check, not input validation: taskIdList and orderedTaskIds' tombstone
        // flags must agree on exactly which tasks are alive (see NatSpec above). A mismatch
        // here means the two structures desynced elsewhere — fail loudly rather than
        // silently return an array with trailing zero-valued entries.
        assert(n == alive.length);

        registryState.orderedTaskIds = alive;
    }

    /// @notice Function to update the cycle locked fees, gas committed and tasks lists.
    /// @param _lockedFees Updated cycle locked fees
    /// @param _sysGasCommittedForNextCycle Updated system gas committed for next cycle 
    /// @param _gasCommittedForNextCycle Updated gas committed for next cycle
    /// @param _gasCommittedForNewCycle Updated gas committed for new cycle
    /// @param _tasksCommittedForNextCycle Updated number of USTs committed for next cycle
    /// @param _tasksCommittedForNewCycle Number of USTs committed for the new cycle, the snapshot
    ///        its fees are charged and refunded against
    /// @param _state Cycle transition state executing the update.
    /// @return activeTaskIds The new cycle's active task IDs as written to storage: the transition's
    ///         survivors for FINISHED, empty for SUSPENDED. Returned so a caller that logs them
    ///         does not read the list back from storage.
    function updateRegistryState(
        uint256 _lockedFees,
        uint128 _sysGasCommittedForNextCycle,
        uint128 _gasCommittedForNextCycle,
        uint128 _gasCommittedForNewCycle,
        uint32 _tasksCommittedForNextCycle,
        uint32 _tasksCommittedForNewCycle,
        LibCommon.CycleState _state
    ) private returns (uint64[] memory activeTaskIds) {
        RegistryState storage registryState = LibAppStorage.registryState();

        registryState.cycleLockedFees  = _lockedFees;
        // For this new cycle system tasks commitment is already known as _sysGasCommittedForNextCycle of the previous cycle.
        // On suspension every task (UST+GST) has just been removed (see onCycleSuspend), so there
        // is no carry-over commitment for the cycle about to start — force it to 0 rather than
        // rotating in the pre-wipe accumulated value.
        registryState.sysGasCommittedForThisCycle = _state == LibCommon.CycleState.SUSPENDED
            ? 0
            : registryState.sysGasCommittedForNextCycle;
        registryState.sysGasCommittedForNextCycle = _sysGasCommittedForNextCycle;
        registryState.gasCommittedForNextCycle = _gasCommittedForNextCycle;
        registryState.gasCommittedForThisCycle = _gasCommittedForNewCycle;
        registryState.tasksCommittedForNextCycle = _tasksCommittedForNextCycle;
        registryState.tasksCommittedForThisCycle = _tasksCommittedForNewCycle;

        if (_state == LibCommon.CycleState.FINISHED) {
            // transitionState.survivedTaskIds was accumulated incrementally, one
            // processTasks batch at a time, in dropOrChargeTasks — so by the time the
            // last batch finalizes here, the new cycle's active set is already fully
            // determined, ascending, and tombstone-free: registration is blocked while
            // a transition is in progress (see the CycleTransitionInProgress guard), so
            // nothing can add to taskIdList/orderedTaskIds mid-transition, meaning
            // survivedTaskIds ends up exactly equal to taskIdList's remaining contents.
            uint64[] memory survivedTaskIds = LibAppStorage.transitionState().survivedTaskIds;
            // This single assignment both clears the previous cycle's activeTaskIds (any
            // leftover tail elements are zeroed by the compiler when the new array is
            // shorter) and writes the new one, without re-scanning taskIdList or paying
            // EnumerableSet's extra _positions-mapping SSTORE.
            registryState.activeTaskIds = survivedTaskIds;
            // Eagerly re-syncs orderedTaskIds to the same list here, for free, since we
            // already have it computed — this bounds buildAliveOrderedTaskIds' next-cycle
            // filter pass to just this cycle's churn (registrations/removals since this
            // point) instead of letting tombstones accumulate across cycle boundaries.
            registryState.orderedTaskIds = survivedTaskIds;
            activeTaskIds = survivedTaskIds;
        } else {
            registryState.activeTaskIds = new uint64[](0);
            // Every task still in orderedTaskIds at this point was unconditionally
            // removed by onCycleSuspend's loop (SUSPENDED means all tasks are dropped),
            // so it's now 100% tombstones — clear it eagerly rather than letting the
            // next buildAliveOrderedTaskIds call filter through dead weight.
            registryState.orderedTaskIds = new uint64[](0);
            registryState.sysTaskIds.clear();
        }
    }

    /// @notice Function to update the registry configuration with buffered one if exists.
    function applyPendingConfig() private returns (bool, uint64) {
        AppStorage storage s = LibAppStorage.appStorage();

        if (!s.ifBufferExists) {
            return (false, 0);
        } 
        uint64 pendingCycleDuration = LibAppStorage.bufferConfig().cycleDurationSecs;
        s.configuration[LibAppStorage.ACTIVE_ENTRY] = s.configuration[LibAppStorage.BUFFER_ENTRY];
        
        s.ifBufferExists = false;
        delete s.configuration[LibAppStorage.BUFFER_ENTRY];
        
        return (true, pendingCycleDuration);        
    }

    /// @notice Applies the buffered data-length caps, if any, at a cycle boundary
    /// (`ConfigFacet.updateDataLengthCaps`, Entropy-Foundation/smr-moonshot#4755).
    /// @dev Tasks registered under the previous caps stay in the registry until the transition
    ///      that starts here processes them, so the stored-words bound records are sized with is
    ///      only raised here, never lowered: to the new caps' bound if that is larger, and
    ///      otherwise kept at the previous caps' bound until the transition finalizes
    ///      (`resetTaskStoredWordsBound`). If any cap is lower than before, `dataLengthCapsLowered`
    ///      makes the transition drop the tasks stored above the new caps (`dropOrChargeTask`).
    ///      With no task in the registry nothing was registered under the previous caps, and the
    ///      bound is that of the new caps at once.
    function applyPendingDataLengthCaps() private {
        AppStorage storage s = LibAppStorage.appStorage();
        if (!s.ifDataLengthCapsBufferExists) { return; }

        // Compared with the caps in force as the buffer applies, so the flag holds whatever wrote
        // the active caps since the buffer was written.
        if (LibCommon.lowersAnyDataLengthCap(LibAppStorage.bufferDataLengthCaps(), LibAppStorage.activeDataLengthCaps())) {
            s.dataLengthCapsLowered = true;
        }
        s.dataLengthCaps[LibAppStorage.ACTIVE_ENTRY] = s.dataLengthCaps[LibAppStorage.BUFFER_ENTRY];
        s.ifDataLengthCapsBufferExists = false;
        delete s.dataLengthCaps[LibAppStorage.BUFFER_ENTRY];

        uint32 words = LibAppStorage.activeDataLengthCaps().storedWords;
        if (totalTasks() == 0) {
            resetTaskStoredWordsBound();
        } else if (words > s.taskStoredWordsBound) {
            s.taskStoredWordsBound = words;
        }
    }

    /// @notice Applies the buffered record sizing parameters, if any, at a cycle boundary
    /// (`ConfigFacet.updateRecordSizingParameters`, Entropy-Foundation/smr-moonshot#4755).
    /// @dev Applied before the node sizes the records of the transition that starts here, so
    ///      the record size stays fixed while the transition runs.
    function applyPendingRecordSizingParameters() private {
        AppStorage storage s = LibAppStorage.appStorage();
        if (!s.ifRecordSizingParametersBufferExists) { return; }

        s.recordSizingParameters[LibAppStorage.ACTIVE_ENTRY] =
            s.recordSizingParameters[LibAppStorage.BUFFER_ENTRY];
        s.ifRecordSizingParametersBufferExists = false;
        delete s.recordSizingParameters[LibAppStorage.BUFFER_ENTRY];
    }

    /// @notice Sets the stored-words bound records are sized with to that of the caps in force,
    /// and clears `dataLengthCapsLowered`.
    /// @dev Called when every task left in the registry is known to be within the caps in force:
    ///      when a transition finalizes, since it processed every task and dropped those above
    ///      lower caps, and when the registry is empty (`applyPendingDataLengthCaps`).
    function resetTaskStoredWordsBound() private {
        AppStorage storage s = LibAppStorage.appStorage();
        s.taskStoredWordsBound = LibAppStorage.activeDataLengthCaps().storedWords;
        s.dataLengthCapsLowered = false;
    }

    /// @notice Whether the task's stored payload, predicate or auxData is above the data-length
    /// caps in force, i.e. whether the registry would refuse it if it registered now: the same
    /// LibCommon rules registration applies (`LibCommon.payloadAboveCap` and its siblings).
    /// @dev Reads the lengths from storage: one word per byte array, plus one per auxData entry
    ///      when the entry count is within its cap. Only called while `dataLengthCapsLowered`, in
    ///      the transition that applies lower caps.
    function exceedsDataLengthCaps(uint64 _taskIndex) private view returns (bool) {
        TaskMetadata storage task = LibAppStorage.registryState().tasks[_taskIndex];
        if (LibCommon.payloadAboveCap(task.payloadTx.length)) { return true; }
        if (LibCommon.predicateAboveCap(task.predicate.length)) { return true; }

        uint256 entries = task.auxData.length;
        if (LibCommon.auxDataEntriesAboveCap(entries)) { return true; }
        uint256 totalLength;
        for (uint256 i = 0; i < entries; i++) {
            totalLength += task.auxData[i].length;
        }
        return LibCommon.auxDataLengthAboveCap(totalLength);
    }

    /// @notice Zeroes the gas and task commitments of the current and the next cycle.
    /// {moveToStartedState} calls it when a cycle starts with no task registered: no task is
    /// committed to either cycle then, and the paths that start such a cycle (an empty registry at
    /// cycle end, a restart after an empty suspension) run no transition, which is where the
    /// commitments are otherwise set and the next cycle's rebuilt from the surviving tasks.
    function clearCommitments() private {
        RegistryState storage registryState = LibAppStorage.registryState();
        registryState.gasCommittedForThisCycle = 0;
        registryState.gasCommittedForNextCycle = 0;
        registryState.sysGasCommittedForThisCycle = 0;
        registryState.sysGasCommittedForNextCycle = 0;
        registryState.tasksCommittedForThisCycle = 0;
        registryState.tasksCommittedForNextCycle = 0;
    }

    /// @notice Updates the state of the cycle.
    /// @param _state Input state to update cycle state with.
    function updateCycleStateTo(LibCommon.CycleState _state) private {
        AppStorage storage s = LibAppStorage.appStorage();

        LibCommon.CycleState oldState = s.cycleState;
        s.cycleState = _state;

        emit ICoreFacet.AutomationCycleEvent (
            s.index,
            s.cycleState,
            s.startTime,
            s.durationSecs,
            oldState
        );
    }

    /// @notice Helper function to update the expected tasks of the transition state.
    /// @dev A direct storage-array assignment from `_expectedTasks` both clears any
    ///      previous contents (the compiler zeroes out any leftover tail elements if
    ///      the new list is shorter) and writes the new elements in a single pass. The
    ///      field is uint64[], so the copy writes one SSTORE per four tasks; the field is
    ///      only ever read sequentially (see the declaration).
    function updateExpectedTasks(uint64[] memory _expectedTasks) private {
        LibAppStorage.transitionState().expectedTasksToBeProcessed = _expectedTasks;
    }

    /// @notice Transitions cycle state to the READY state. 
    function moveToReadyState() private {
        // If the cycle duration updated has been identified during transition, then the transition state is kept
        // with reset values except new cycle duration to have it properly set for the next new cycle.
        // This may happen in case if cycle was ended and feature-flag has been disabled before any task has
        // been processed for the cycle transition.
        // Note that we want to have consistent data in ready state which says that the cycle pointed in the ready state
        // has been finished/summerized, and we are ready to start the next new cycle, and all the cycle information should
        // match the finalized/summerized cycle since its start, including cycle duration.

        AppStorage storage s = LibAppStorage.appStorage();
        TransitionState storage transitionState = LibAppStorage.transitionState();

        // Check if transition state exists
        if (s.ifTransitionStateExists) {
            if (transitionState.newCycleDuration == s.durationSecs) {
                // Delete transition state. Deleting the whole struct already recursively
                // clears expectedTasksToBeProcessed since it is a plain dynamic array
                delete s.transitionState[LibAppStorage.TRANSITION_STATE];
                s.ifTransitionStateExists = false;
            } else {
                // Reset all except new cycle duration
                transitionState.refundDuration = 0;
                transitionState.automationFeePerSec = 0;
                transitionState.gasCommittedForNewCycle = 0;
                transitionState.gasCommittedForNextCycle = 0;
                transitionState.sysGasCommittedForNextCycle = 0;
                transitionState.tasksCommittedForNewCycle = 0;
                transitionState.tasksCommittedForNextCycle = 0;
                transitionState.lockedFees = 0;
                transitionState.nextTaskIndexPosition = 0;
                delete transitionState.expectedTasksToBeProcessed;
                delete transitionState.survivedTaskIds;
            }
        }
        updateCycleStateTo(LibCommon.CycleState.READY);
    }

    /// @notice Updates the cycle state if the transition is identified to be finalized.
    /// As transition happens from suspended state and while transition was in progress
    ///    - if the feature was enabled back, then the transition will happen directly to STARTED state,
    ///    - otherwise the transition will be done to the READY state.
    ///
    /// In both cases config will be updated. In this case we will make sure to keep the consistency of state
    /// when transition to READY state happens through paths
    ///  - Started -> Suspended -> Ready
    ///  - or Started-> {Finished, Suspended} -> Ready
    ///  - or Started -> Finished -> {Started, Suspended}
    function updateCycleTransitionStateFromSuspended() private {
        AppStorage storage s = LibAppStorage.appStorage();

        // Check if transition state exists
        if (!s.ifTransitionStateExists) { revert ICoreFacet.InvalidRegistryState(); }
        if (!isTransitionFinalized()) {
            return; 
        }
        
        updateRegistryState(0, 0, 0, 0, 0, 0, LibCommon.CycleState.SUSPENDED);
        // Every task has been removed, so none is stored above the caps in force.
        resetTaskStoredWordsBound();

        // Check if automation is enabled
        if (s.automationEnabled) {
            // Update the config in case if transition flow is STARTED -> SUSPENDED-> STARTED.
            // to reflect new configs for the new cycle if it has been updated during SUSPENDED state processing
            updateConfigFromBuffer();
            moveToStartedState();
        } else {
            moveToReadyState();
        }
    }

    /// @notice Marks a task as processed.
    /// @param _taskIndex Index of the task to be marked as processed.
    function markTaskProcessed(uint64 _taskIndex) private {
        TransitionState storage transitionState = LibAppStorage.transitionState();

        uint64 nextTaskIndexPosition = transitionState.nextTaskIndexPosition;

        if (nextTaskIndexPosition >= transitionState.expectedTasksToBeProcessed.length) { revert ICoreFacet.InconsistentTransitionState(); }
        uint64 expectedTask = transitionState.expectedTasksToBeProcessed[nextTaskIndexPosition];

        if (expectedTask != _taskIndex) { revert ICoreFacet.OutOfOrderTaskProcessingRequest(); } 
        transitionState.nextTaskIndexPosition = nextTaskIndexPosition + 1;  
    }

    /// @notice Updates the cycle state if the transition is identified to be finalized.
    /// From FINISHED state we always move to the next cycle in STARTED state first (incrementing cycle index).
    /// If automation was disabled during the transition, we immediately initiate suspension from the new STARTED state.
    /// This ensures cycle index is always incremented before suspension, and a fresh suspension transition is set up.
    function updateCycleTransitionStateFromFinished() private {
        AppStorage storage s = LibAppStorage.appStorage();

        // Check if transition state exists
        if (!s.ifTransitionStateExists) { revert ICoreFacet.InvalidRegistryState(); }

        if (isTransitionFinalized()) {
            TransitionState storage transitionState = LibAppStorage.transitionState();
            uint64[] memory activeTasks = updateRegistryState(
                transitionState.lockedFees,
                transitionState.sysGasCommittedForNextCycle,
                transitionState.gasCommittedForNextCycle,
                transitionState.gasCommittedForNewCycle,
                transitionState.tasksCommittedForNextCycle,
                transitionState.tasksCommittedForNewCycle,
                LibCommon.CycleState.FINISHED
            );
            // The transition processed every task and dropped those above the caps in force.
            resetTaskStoredWordsBound();

            // Set current timestamp as cycle start time
            // Increment the cycle and update the state to STARTED
            moveToStartedState();

            if (activeTasks.length > 0) {
                // moveToStartedState has advanced s.index, so it is the new cycle's index.
                emit ICoreFacet.ActiveTasks(s.index, activeTasks);
            }
            if (!s.automationEnabled) {
                tryMoveToSuspendedState();
            }
        }
    }

    /// @notice Traverses all input task indexes and either drops or tries to charge automation fee if possible.
    /// @param _cycleIndex Index of the cycle the transition enters; the cycle the charged fees pay for.
    /// @param _taskIndexes Input task indexes.
    /// @return intermediateState Returns the intermediate state.
    function dropOrChargeTasks(
        uint64 _cycleIndex,
        uint64[] memory _taskIndexes
    ) private returns (LibCommon.IntermediateStateOfCycleChange memory intermediateState) {
        uint64 currentTime = uint64(block.timestamp);
        TransitionState storage transitionState = LibAppStorage.transitionState();
        uint64 currentCycleEndTime = currentTime + transitionState.newCycleDuration;

        // Task indexes must arrive pre-sorted ascending — see requireSortedAscending's
        // NatSpec for why this contract does not sort them itself.
        requireSortedAscending(_taskIndexes);
        uint64[] memory taskIndexes = _taskIndexes;

        // The EVM gas config is the same for every transaction of a block, so it is read once per
        // batch rather than once per task.
        uint64 txGasLimitCap = LibEvmGasConfig.txGasLimitCap();
        uint256 minGasPrice = LibEvmGasConfig.minGasPrice();
        // Every UST of the transition is charged against the occupancy committed to the cycle
        // being entered, fixed when the previous cycle ended; it becomes that cycle's snapshot
        // when the transition finalizes. The config buffer has been applied by then, so the
        // active configuration is the new cycle's. Read once per batch.
        LibAccounting.CycleOccupancy memory newCycleOccupancy = LibAccounting.committedOccupancy(
            transitionState.gasCommittedForNewCycle,
            transitionState.tasksCommittedForNewCycle
        );

        uint64[] memory removedBuffer = new uint64[](taskIndexes.length);
        uint256 removedCount;

        // Process each active task and calculate fee for the cycle for the tasks
        for (uint256 i = 0; i < taskIndexes.length; i++) {
            uint64 taskId = taskIndexes[i];
            LibCommon.TransitionResult memory result = dropOrChargeTask(
                _cycleIndex,
                taskId,
                currentTime,
                currentCycleEndTime,
                txGasLimitCap,
                minGasPrice,
                newCycleOccupancy
            );

            if (result.isRemoved) {
                removedBuffer[removedCount] = taskId;
                removedCount += 1;
            } else {
                // A surviving task is committed to the cycle after the one being entered when it
                // expires after this batch's time plus the new cycle's duration. That cycle starts
                // when the transition finalizes, possibly in a later block, so a task expiring
                // between the two is counted here and expires before the next transition, which
                // drops it. It is counted in that transition's occupancy snapshot and not in the
                // one after; the gas commitment is computed the same way.
                intermediateState.gasCommittedForNextCycle += result.gas;
                if (result.committedToNextCycle) {
                    intermediateState.tasksCommittedForNextCycle += 1;
                }
                intermediateState.sysGasCommittedForNextCycle += result.sysGas;
                intermediateState.cycleLockedFees += result.fees;
                // Accumulate survivors incrementally across every processTasks batch of this
                // transition, so updateRegistryState can seed the new cycle's activeTaskIds
                // by direct assignment at finalization instead of re-scanning taskIdList — see
                // TransitionState.survivedTaskIds and LibCore.updateRegistryState.
                transitionState.survivedTaskIds.push(taskId);
            }
        }

        // Shrink the buffer's length in place to the removed count. removedCount is at most the
        // length the buffer was allocated with, so the array stays within its own allocation;
        // the words past the new length are left unused.
        assembly ("memory-safe") { mstore(removedBuffer, removedCount) }
        intermediateState.removedTasks = removedBuffer;
    }

    /// @notice Drops or charges the input task.
    /// @dev Reverts if `_taskIndex` does not currently exist in the registry: every task
    ///      index submitted here is expected to come from the caller's own tracking of
    ///      `expectedTasksToBeProcessed`, so a missing task means the caller has regressed
    ///      or the registry is in an inconsistent state, and either should be surfaced
    ///      immediately rather than silently treated as a no-op.
    /// @param _cycleIndex Index of the cycle the transition enters; the cycle a charged fee pays for.
    /// @param _taskIndex Task index to be dropped or charged.
    /// @param _currentTime Current time.
    /// @param _currentCycleEndTime End time of the current cycle.
    /// @param _txGasLimitCap Per-transaction gas cap of the executing block's epoch.
    /// @param _minGasPrice Minimum gas price of the executing block's epoch.
    /// @return result Returns the TransitionResult.
    function dropOrChargeTask(
        uint64 _cycleIndex,
        uint64 _taskIndex,
        uint64 _currentTime,
        uint64 _currentCycleEndTime,
        uint64 _txGasLimitCap,
        uint256 _minGasPrice,
        LibAccounting.CycleOccupancy memory _newCycleOccupancy
    ) private returns (LibCommon.TransitionResult memory result) {
        require(LibCommon.ifTaskExists(_taskIndex), ICoreFacet.UnknownTaskToProcess(_taskIndex));
        markTaskProcessed(_taskIndex);

        TaskMetadataLW memory task = LibCommon.getTaskLW(_taskIndex);
        bool isUst = task.taskType == LibCommon.TaskType.UST;

        RegistryState storage registryState = LibAppStorage.registryState();

        // Task is cancelled or expired
        if (task.taskState == LibCommon.TaskState.CANCELLED || _currentTime >= task.expiryTime) {
            dropWithWholeDeposit(_taskIndex, task);
            result.isRemoved = true;
        } else if (!isAdmittedByGasConfig(task, _txGasLimitCap, _minGasPrice)) {
            // The EVM gas config changed at an epoch boundary since the task was registered, and
            // the chain can no longer build an admissible transaction for it. The task is dropped
            // before it is charged for the new cycle, and a UST's whole deposit is refunded. This
            // covers PENDING tasks, which the node never schedules, and ACTIVE tasks for which a
            // CONFIG_UPDATE removal had not executed when the cycle ended (#4087).
            uint128 depositRefund = dropWithWholeDeposit(_taskIndex, task);
            emitTaskRemovedByConfigUpdate(task, _txGasLimitCap, _minGasPrice, 0, depositRefund);
            result.isRemoved = true;
        } else if (dropIfAboveDataLengthCaps(_taskIndex, task)) {
            result.isRemoved = true;
        } else if (!isUst) {
            // Active GST
            // Governance submitted tasks are not charged

            if (task.expiryTime > _currentCycleEndTime) {
                result.sysGas = task.maxGasAmount;
            }
            registryState.tasks[_taskIndex].taskState = LibCommon.TaskState.ACTIVE;
        } else {
            TransitionState storage transitionState = LibAppStorage.transitionState();
            // Active UST
            uint128 fee = LibAccounting.calculateTaskFee(
                task.taskState,
                task.expiryTime,
                task.maxGasAmount,
                transitionState.newCycleDuration,
                _currentTime,
                transitionState.automationFeePerSec,
                _newCycleOccupancy
            );

            // If the task reached this phase that means it is a valid active task for the new cycle.
            // During cleanup all expired tasks has been removed from the registry but the state of the tasks is not updated.
            // As here we need to distinguish new tasks from already existing active tasks,
            // as the fee calculation for them will be different based on their active duration in the cycle.
            // For more details see calculateTaskFee function.

            registryState.tasks[_taskIndex].taskState = LibCommon.TaskState.ACTIVE;
            result = tryWithdrawTaskAutomationFee(
                _cycleIndex,
                _taskIndex,
                task.owner,
                task.maxGasAmount,
                task.expiryTime,
                task.depositFee,
                fee,
                _currentCycleEndTime,
                task.automationFeeCapForCycle,
                task.txHash
            );
        }
    }

    /// @notice Helper function to withdraw automation task fees for an active task.
    /// @dev Returns its outcome as a TransitionResult that starts zeroed: isRemoved when the task
    ///      is dropped; fees, gas and committedToNextCycle when it is charged. Returning one
    ///      struct instead of several values keeps dropOrChargeTasks, which the optimizer inlines
    ///      this into, within the EVM stack limit.
    /// @param _cycleIndex Index of the cycle the fee pays for, reported by TaskCycleFeeWithdraw.
    /// @param _taskIndex Index of the task.
    /// @param _owner Owner of the task.
    /// @param _maxGasAmount Max gas amount of the task.
    /// @param _expiryTime Expiry time of the task.
    /// @param _depositRefund Deposit refund of the task.
    /// @param _fee Fees to be charged for the task. 
    /// @param _currentCycleEndTime End time of the current cycle.
    /// @param _automationFeeCapForCycle Max automation fee for a cycle to be paid.
    /// @param _regHash Tx hash of the task.
    /// @return result The task's outcome for this transition.
    function tryWithdrawTaskAutomationFee(
        uint64 _cycleIndex,
        uint64 _taskIndex,
        address _owner,
        uint128 _maxGasAmount,
        uint64 _expiryTime,
        uint128 _depositRefund,
        uint128 _fee,
        uint64 _currentCycleEndTime,
        uint128 _automationFeeCapForCycle,
        bytes32 _regHash
    ) private returns (LibCommon.TransitionResult memory result) {
        AppStorage storage s = LibAppStorage.appStorage();

        // Remove the automation task if the cycle fee cap is exceeded.
        // It might happen that task has been expired by the time charging is being done.
        // This may be caused by the fact that bookkeeping transactions has been withheld due to cycle transition.
        
        if (_fee > _automationFeeCapForCycle) {
            LibAccounting.refundDepositAndDrop(_taskIndex, _owner, _depositRefund, _depositRefund);

            result.isRemoved = true;

            emit ICoreFacet.TaskCancelledCapacitySurpassed(
                _taskIndex,
                _owner,
                _fee,
                _automationFeeCapForCycle,
                _regHash
            );
        } else {
            address erc20Supra = s.erc20Supra;
            uint256 userBalance = IERC20(erc20Supra).balanceOf(_owner);
            uint256 allowance = IERC20(erc20Supra).allowance(_owner, address(this));
            
            if (userBalance < _fee || allowance < _fee) {
                // If the user hasn't granted enough allowance or if they don't have enough balance, remove the task.
                // DON'T refund the locked deposit, but simply unlock it and emit an event.

                LibAccounting.safeUnlockLockedDeposit(_taskIndex, _depositRefund);
                LibCommon.removeTask(_taskIndex, _owner, false, false);

                result.isRemoved = true;

                emit ICoreFacet.TaskCancelledInsufficientBalanceAllowance(
                    _taskIndex,
                    _owner,
                    _fee,
                    userBalance,
                    allowance,
                    _regHash
                );
            } else {
                if (_fee != 0)  {
                    // Charge the fee    
                    bool sent = IERC20(erc20Supra).transferFrom(_owner, address(this), _fee);
                    if (!sent) { revert ICoreFacet.TransferFailed(); }

                    result.fees = _fee;
                }
              
                // The fee pays for the cycle the transition enters: onCycleTransition's validated
                // _cycleIndex, passed down rather than derived from s.index here.
                emit ICoreFacet.TaskCycleFeeWithdraw(
                    _cycleIndex,
                    _taskIndex,
                    _owner,
                    _fee
                );

                // Calculate gas commitment for the next cycle only for valid active tasks
                if (_expiryTime > _currentCycleEndTime) {
                    result.gas = _maxGasAmount;
                    result.committedToNextCycle = true;
                }
            }
        }

    }

    // ::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::: INTERNAL FUNCTIONS :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @notice Checks if the cycle transition is finalized.
    /// @return Bool representing if the cycle transition is finalized.
    function isTransitionFinalized() internal view returns (bool) {
        TransitionState storage transitionState = LibAppStorage.transitionState();
        return transitionState.expectedTasksToBeProcessed.length == transitionState.nextTaskIndexPosition;
    }

    /// @notice Whether the current transition has processed at least one task, i.e. a
    /// processTasks batch of it has run.
    /// @dev Not to be confused with LibCommon.isCycleTransitionPending, which tells whether the
    ///      cycle is FINISHED or SUSPENDED at all.
    /// @return Bool representing if a batch of the transition has run.
    function hasTransitionProcessedTasks() internal view returns (bool) {
        return LibAppStorage.transitionState().nextTaskIndexPosition != 0;
    }

    /// @notice Traverses the list of the tasks and based on the task state and expiry information either charges or drops the task after refunding eligible fees.
    /// Tasks are checked not to be processed more than once.
    /// This function should be called only if registry is in FINISHED state, meaning a normal cycle transition is happening.
    /// After processing all input tasks, intermediate transition state is updated and transition end is checked (whether all expected tasks has been processed already).
    /// In case if transition end is detected a start of the new cycle is given (if during transition period suspension is not requested) and corresponding event is emitted.
    /// @param _cycleIndex Cycle index of the new cycle to which the transition is being done.
    /// @param _taskIndexes Array of task indexes to be processed.
    function onCycleTransition(uint64 _cycleIndex, uint64[] memory _taskIndexes) internal {
        AppStorage storage s = LibAppStorage.appStorage();

        if (s.cycleState != LibCommon.CycleState.FINISHED) { revert ICoreFacet.InvalidRegistryState(); }
        
        // Check if transition state exists
        if (!s.ifTransitionStateExists) { revert ICoreFacet.InvalidRegistryState(); }
        if (s.index + 1 != _cycleIndex) { revert ICoreFacet.InvalidInputCycleIndex(); }

        LibCommon.IntermediateStateOfCycleChange memory intermediateState = dropOrChargeTasks(_cycleIndex, _taskIndexes);
        
        TransitionState storage transitionState = LibAppStorage.transitionState();
        transitionState.lockedFees += intermediateState.cycleLockedFees;
        transitionState.gasCommittedForNextCycle += intermediateState.gasCommittedForNextCycle;        
        transitionState.sysGasCommittedForNextCycle += intermediateState.sysGasCommittedForNextCycle;
        transitionState.tasksCommittedForNextCycle += intermediateState.tasksCommittedForNextCycle;

        // The drops are logged before finalizing, so they precede this call's ActiveTasks and
        // AutomationCycleEvent logs, in the order the state changes.
        if (intermediateState.removedTasks.length > 0) {
            emit ICoreFacet.RemovedTasks(_cycleIndex, LibCommon.CycleState.FINISHED, intermediateState.removedTasks);
        }

        updateCycleTransitionStateFromFinished();
    }

    /// @notice Traverses the list of the tasks and refunds automation(if not PENDING) and deposit fees for all tasks and removes from registry.
    /// This function is called only if automation feature is disabled, i.e. cycle is in SUSPENDED state.
    /// After processing input set of tasks the end of suspension process is checked(i.e. all expected tasks have been processed).
    /// In case if end is identified, the registry state is update to READY and corresponding event is emitted.
    /// @param _cycleIndex Input cycle index of the cycle being suspended.
    /// @param _taskIndexes Array of task indexes to be processed.
    function onCycleSuspend(uint64 _cycleIndex, uint64[] memory _taskIndexes) internal {
        AppStorage storage s = LibAppStorage.appStorage();

        if (s.cycleState != LibCommon.CycleState.SUSPENDED) { revert ICoreFacet.InvalidRegistryState(); }
        if (s.index != _cycleIndex) { revert ICoreFacet.InvalidInputCycleIndex(); }
        // Check if transition state exists
        if (!s.ifTransitionStateExists) { revert ICoreFacet.InvalidRegistryState(); }

        uint64 currentTime = uint64(block.timestamp);
            
        // Task indexes must arrive pre-sorted ascending — see requireSortedAscending's
        // NatSpec for why this contract does not sort them itself.
        requireSortedAscending(_taskIndexes);

        // Every UST of the batch is refunded at the rate the current cycle was charged at and
        // against the cycle's occupancy snapshot, both read once.
        TransitionState storage transitionState = LibAppStorage.transitionState();
        uint64 refundDuration = transitionState.refundDuration;
        LibAccounting.CyclePricing memory pricing = LibAccounting.CyclePricing({
            occupancy: LibAccounting.currentCycleOccupancy(),
            automationFeePerSec: transitionState.automationFeePerSec
        });

        // Every task in the batch is removed or the call reverts, so the batch itself is the list
        // of removed tasks that RemovedTasks reports below.
        for (uint i = 0; i < _taskIndexes.length; i++) {
            uint64 taskId = _taskIndexes[i];
            // Every task index submitted here is expected to come from the caller's own
            // tracking of expectedTasksToBeProcessed, so a missing task means the caller
            // has regressed or the registry is in an inconsistent state — surface that
            // immediately rather than silently skipping it (see dropOrChargeTask).
            require(LibCommon.ifTaskExists(taskId), ICoreFacet.UnknownTaskToProcess(taskId));
            TaskMetadataLW memory task = LibCommon.getTaskLW(taskId);

            LibCommon.removeTask(taskId, task.owner, false, false);
            markTaskProcessed(taskId);

            // Nothing to refund for GST tasks
            if (task.taskType == LibCommon.TaskType.UST) {
                LibAccounting.refundTaskFees(currentTime, refundDuration, pricing, task);
            }
        }

        // processTasks returns early on an empty batch, so the guard only protects direct callers.
        // The removals are logged before finalizing, ahead of the AutomationCycleEvent that the
        // batch completing the suspension emits (READY, or STARTED if automation was re-enabled).
        if (_taskIndexes.length > 0) {
            emit ICoreFacet.RemovedTasks(_cycleIndex, LibCommon.CycleState.SUSPENDED, _taskIndexes);
        }

        updateCycleTransitionStateFromSuspended();
    }

    /// @notice Removes a registered task on the VM signer's request; see
    /// {CoreFacet.removeRegisteredTask} for the two policies.
    /// @param _taskId Task index to remove.
    /// @param _reason Why the task is removed; selects the refund policy.
    /// @param _details Human-readable description of the reason, carried in the record's call data.
    function handleTasksRemoval(
        uint64 _taskId,
        LibCommon.TaskRemovalReason _reason,
        string memory _details
    ) internal {
        // A guard: a removal is skipped for a task that does not exist (#4636), and
        // TaskRemovalSkipped records it. The node builds a removal record only for a task active
        // in the state it builds from, so its own records do not reach this case.
        if (!LibCommon.ifTaskExists(_taskId)) {
            emit ICoreFacet.TaskRemovalSkipped(_taskId, _reason, LibCommon.TaskRemovalSkipReason.TASK_NOT_FOUND);
            return;
        }

        // Everything that depends on the reason is decided by this one comparison: the admission
        // re-check, the refund policy and the event. CONFIG_UPDATE re-checks the task against the
        // current gas config, refunds in FULL and emits TaskRemovedByConfigUpdate; ERROR refunds
        // PARTIAL and emits TaskRemovedBySystem. Deriving all three from one value keeps a FULL
        // refund from being paid without the re-check that justifies it. A reason added to
        // TaskRemovalReason is refused until it is given its own handling here.
        bool isConfigUpdate = _reason == LibCommon.TaskRemovalReason.CONFIG_UPDATE;
        if (!isConfigUpdate && _reason != LibCommon.TaskRemovalReason.ERROR) {
            revert ICoreFacet.UnsupportedTaskRemovalReason();
        }
        LibCommon.RefundPolicy refundPolicy =
            isConfigUpdate ? LibCommon.RefundPolicy.FULL : LibCommon.RefundPolicy.PARTIAL;
        uint64 txGasLimitCap;
        uint256 minGasPrice;
        if (isConfigUpdate) {
            // A guard: a CONFIG_UPDATE removal is also skipped for a task the current figures
            // admit, so the whole-refund policy applies only to a task this block's EVM gas config
            // actually excludes. The node builds the record under that config, so its own records
            // do not reach this case.
            txGasLimitCap = LibEvmGasConfig.txGasLimitCap();
            minGasPrice = LibEvmGasConfig.minGasPrice();
        }

        TaskMetadataLW memory task = LibCommon.toLW(LibAppStorage.registryState().tasks[_taskId]);
        if (isConfigUpdate && isAdmittedByGasConfig(task, txGasLimitCap, minGasPrice)) {
            emit ICoreFacet.TaskRemovalSkipped(_taskId, _reason, LibCommon.TaskRemovalSkipReason.ADMITTED_BY_GAS_CONFIG);
            return;
        }
        bool isGst = task.taskType == LibCommon.TaskType.GST;

        // The refund does not decide the removal (Entropy-Foundation/smr-moonshot#5584): an
        // unlock that the locked totals do not cover is skipped with its error event rather than
        // reverting, and so is a payment the registry's balance does not cover. Each amount below
        // is what was actually paid, so TaskRemovedByConfigUpdate reports it.
        (uint128 cycleFeeRefund, uint128 depositRefund) = LibRegistry.removeTaskAndComputeRefund(
            _taskId,
            task.expiryTime,
            task.maxGasAmount,
            task.depositFee,
            task.owner,
            task.taskState,
            isGst,
            refundPolicy,
            // The pricing is used only for a UST's refund; a GST pays no fee.
            LibAccounting.currentRefundContext(true),
            LibAccounting.UnlockFailure.EMIT_ERROR_EVENT
        );

        // The cycle fee is paid before the deposit, each in its own transfer, so a balance that
        // covers only one part pays the cycle fee.
        if (!isGst) {
            cycleFeeRefund = LibAccounting.safeRefundOrZero(_taskId, task.owner, cycleFeeRefund, LibAccounting.CYCLE_FEE);
            depositRefund = LibAccounting.safeRefundOrZero(_taskId, task.owner, depositRefund, LibAccounting.DEPOSIT_CYCLE_FEE);
        }

        if (isConfigUpdate) {
            emitTaskRemovedByConfigUpdate(task, txGasLimitCap, minGasPrice, cycleFeeRefund, depositRefund);
        } else {
            emit ICoreFacet.TaskRemovedBySystem(_taskId, task.owner, task.taskType, task.txHash, _reason, _details);
        }
    }

    /// @notice Whether the EVM gas config admits the transaction the chain builds for a task.
    /// @dev The transaction carries the task's maxGasAmount as its gas limit, which the chain
    ///      refuses above the per-transaction cap, for user and system tasks alike. A UST's
    ///      transaction is priced no higher than its gasPriceCap, which the chain refuses below the
    ///      minimum gas price; a GST runs at a gas price of 0 and is exempt from the price bound.
    ///      The same two bounds {LibRegistry} applies at registration.
    function isAdmittedByGasConfig(
        TaskMetadataLW memory _task,
        uint64 _txGasLimitCap,
        uint256 _minGasPrice
    ) private pure returns (bool) {
        if (_task.maxGasAmount > _txGasLimitCap) { return false; }
        return _task.taskType != LibCommon.TaskType.UST || _task.gasPriceCap >= _minGasPrice;
    }

    /// @notice Removes a task during the cycle transition, before it is charged for the new
    /// cycle, refunding a UST's whole deposit. dropOrChargeTask uses it for a task that is
    /// cancelled or expired, and for one that the governed EVM gas configuration no longer admits.
    /// @return depositRefund The deposit paid back: the whole deposit of a UST, or 0 if it could not
    /// be transferred, which an error event of {LibAccounting.safeDepositRefund} then records; 0
    /// for a GST, which pays none.
    function dropWithWholeDeposit(uint64 _taskIndex, TaskMetadataLW memory _task) private returns (uint128 depositRefund) {
        if (_task.taskType == LibCommon.TaskType.UST) {
            bool refunded =
                LibAccounting.refundDepositAndDrop(_taskIndex, _task.owner, _task.depositFee, _task.depositFee);
            depositRefund = refunded ? _task.depositFee : 0;
        } else {
            LibCommon.removeTask(_taskIndex, _task.owner, true, false);
        }
    }

    /// @notice Drops the task if lower data-length caps applied at the start of this transition
    /// and the task stores more than they admit (Entropy-Foundation/smr-moonshot#4755). It is
    /// dropped before it is charged for the new cycle, with a UST's whole deposit refunded, as for
    /// a gas config change.
    /// @dev A separate function keeps dropOrChargeTasks' locals within the stack limit.
    /// @return dropped Whether the task was dropped.
    function dropIfAboveDataLengthCaps(uint64 _taskIndex, TaskMetadataLW memory _task) private returns (bool dropped) {
        if (!LibAppStorage.appStorage().dataLengthCapsLowered || !exceedsDataLengthCaps(_taskIndex)) {
            return false;
        }
        uint128 depositRefund = dropWithWholeDeposit(_taskIndex, _task);
        emit ICoreFacet.TaskRemovedByDataLengthCaps(
            _task.taskIndex, _task.owner, _task.taskType, depositRefund, _task.txHash
        );
        return true;
    }

    /// @notice Emits {ICoreFacet.TaskRemovedByConfigUpdate} for a removed task.
    function emitTaskRemovedByConfigUpdate(
        TaskMetadataLW memory _task,
        uint64 _txGasLimitCap,
        uint256 _minGasPrice,
        uint128 _cycleFeeRefund,
        uint128 _depositRefund
    ) private {
        emit ICoreFacet.TaskRemovedByConfigUpdate(
            _task.taskIndex,
            _task.owner,
            _task.taskType,
            _task.maxGasAmount,
            _task.gasPriceCap,
            _txGasLimitCap,
            _minGasPrice,
            _cycleFeeRefund,
            _depositRefund,
            _task.txHash
        );
    }

    /// @notice Compacts RegistryState.orderedTaskIds to the ascending list of live task IDs when
    ///         at least a quarter of its entries are tombstones, and clears it when no task is
    ///         live. Otherwise leaves it untouched.
    /// @dev Called by CoreFacet.monitorCycleEnd in every block of a STARTED cycle whose end has
    ///      not been reached (Entropy-Foundation/smr-moonshot#4920), and by the empty-registry
    ///      branches of onCycleEndInternal and tryMoveToSuspendedState, where no transition runs
    ///      to replace the list and this clears it, so that one place decides how a list with no
    ///      live task is cleared.
    ///
    ///      Bound it maintains. Let C be the registry capacity (taskCapacity + sysTaskCapacity)
    ///      and L the live task count (taskIdList.length(), at most C). After this function
    ///      returns, either the list holds exactly the L live IDs, or fewer than a quarter of
    ///      its entries are tombstones, i.e. 4 * L > 3 * length, so length < 4C/3. Registration
    ///      is accepted only while the cycle is STARTED and monitorCycleEnd runs first in every
    ///      block, so the list grows by at most one block's registrations (K) between two calls.
    ///      An owner cannot remove a task in the block it was registered in
    ///      (LibRegistry.requireRegisteredBeforeThisBlock), so K <= C, and every scan of the
    ///      list — this one, and buildAliveOrderedTaskIds at a cycle end or a suspension — walks
    ///      fewer than 4C/3 + C = 7C/3 entries, whatever the block gas budget is. The gas limit
    ///      monitorCycleEnd is registered with in BlockMeta is sized against that figure (see
    ///      crates/supra-extension/src/contracts/configs.rs and
    ///      AUTOMATION_REGISTRY_GAS_GUIDE.md).
    ///
    ///      Why a quarter: a threshold proportional to the list keeps the work amortised. A
    ///      compaction of n entries is paid for only after at least n/4 removals, so a single
    ///      removal from a full registry does not make the next block scan the whole list, and
    ///      the steady per-block cost when no compaction is due is two length reads.
    ///
    ///      Why here, and not in the owner removal paths: compacting in cancelTask/stopTask
    ///      would also bound the list, after every transaction, but the removal that crosses
    ///      the threshold would pay for the whole scan (about 1.1M gas at C = 200), and that
    ///      owner is generally not the one whose removals made the list sparse. It would also
    ///      make a removal's cost depend on other users' activity, so a gas estimate taken
    ///      earlier could be too low and the owner's transaction fail. Keeping the list compact
    ///      is the registry's own housekeeping, so the system call that already runs in every
    ///      block does it. A separate block-prologue entry for it was not added: it would need
    ///      its own BlockMeta registration and gas limit, while monitorCycleEnd's limit already
    ///      has to be sized against the list's length. The cost of this choice is that the bound
    ///      relies on monitorCycleEnd succeeding in every block (see its NatSpec), which the
    ///      registry's cycle transitions rely on already.
    ///
    ///      The order of the surviving IDs is kept (buildAliveOrderedTaskIds filters in place),
    ///      so the list stays ascending by construction and no sort is needed.
    ///      With no live task every entry is a tombstone and the list is deleted rather than
    ///      scanned: the per-entry `tasks[id].owner` reads would decide nothing.
    function compactOrderedTaskIdsIfSparse() internal {
        RegistryState storage registryState = LibAppStorage.registryState();
        uint256 live = registryState.taskIdList.length();
        uint256 len = registryState.orderedTaskIds.length;

        // Invariant check, not input validation: every live ID is in orderedTaskIds (it is
        // appended at registration and only tombstones are ever filtered out), so the list can
        // never be shorter than the live count. A shorter list means the two structures
        // desynced elsewhere; fail loudly rather than compact against a wrong count.
        assert(len >= live);

        // Nothing to drop, or fewer than a quarter of the entries are tombstones. Written in
        // integer arithmetic as 4 * live > 3 * len (live > 0.75 * len); neither product can
        // overflow, since both lengths are bounded by storage. For live > 0 the second test
        // already covers len == live; the first is kept for the empty list (len == live == 0),
        // which the second lets through and which would otherwise pay for a `delete` of a list
        // that is already empty, in every block of an empty registry.
        if (len == live || 4 * live > 3 * len) { return; }

        if (live == 0) {
            delete registryState.orderedTaskIds;
        } else {
            // The returned list is not needed here; the call is made for its write-back of
            // the compacted list to storage.
            buildAliveOrderedTaskIds();
        }
    }

    /// @notice Helper function called when cycle end is identified.
    function onCycleEndInternal() internal {
        AppStorage storage s = LibAppStorage.appStorage();

        if (!s.automationEnabled) {
            tryMoveToSuspendedState();
        } else {
            if (totalTasks() == 0) {
                // Registry is empty update config buffer and move to STARTED state directly.
                // No transition runs, so nothing else resets orderedTaskIds for the new cycle:
                // with no live task every entry left in it is a tombstone, and it is cleared
                // here so that every cycle starts with orderedTaskIds equal to the live list.
                compactOrderedTaskIdsIfSparse();
                updateConfigFromBuffer();
                moveToStartedState();
            } else {
                // buildAliveOrderedTaskIds' cost is proportional to orderedTaskIds.length,
                // which compactOrderedTaskIdsIfSparse keeps bounded block by block — see the
                // NatSpec of both.
                // Its write-back of the compacted list is kept here, although nothing reads
                // orderedTaskIds again before updateRegistryState replaces it at finalization.
                // Skipping it moves the cost rather than saving it: the assignment at
                // finalization would then overwrite the uncompacted list and clear its tail,
                // in the final processTasks batch, whose gas is reserved per task by
                // LibCommon.RECORD_FINALIZATION_GAS_PER_TASK. Measured at C = 200 with the list
                // at the churn bound (200 live, 266 removed): the cycle end drops by 377,580 gas
                // and the final batch rises by 341,284, close to that reserve's margin. The same
                // holds for tryMoveToSuspendedState.
                uint64[] memory expectedTasksToBeProcessed = buildAliveOrderedTaskIds();

                // Updates transition state
                TransitionState storage transitionState = LibAppStorage.transitionState();

                transitionState.refundDuration = 0;
                transitionState.newCycleDuration = s.durationSecs;
                transitionState.gasCommittedForNewCycle = LibAppStorage.registryState().gasCommittedForNextCycle;
                transitionState.gasCommittedForNextCycle = 0;
                transitionState.sysGasCommittedForNextCycle = 0;
                transitionState.tasksCommittedForNewCycle = LibAppStorage.registryState().tasksCommittedForNextCycle;
                transitionState.tasksCommittedForNextCycle = 0;
                transitionState.lockedFees = 0;
                transitionState.nextTaskIndexPosition = 0;
                // Must be cleared explicitly: unlike expectedTasksToBeProcessed (a full
                // reassignment below), survivedTaskIds is built up via .push() in
                // dropOrChargeTasks across this transition's batches, so any leftover
                // entries from a prior transition must not carry over.
                delete transitionState.survivedTaskIds;
                updateExpectedTasks(expectedTasksToBeProcessed);

                s.ifTransitionStateExists = true;

                // During cycle transition we update config only after transition state is created in order to have new cycle duration as transition state parameter.
                updateConfigFromBuffer();

                // Calculate automation fee per second for the new cycle only after configuration is updated.
                // As we already know the committed gas for the new cycle it is being calculated using updated fee parameters
                // and will be used to charge tasks during transition process.
                transitionState.automationFeePerSec = LibAccounting.calculateAutomationFeeMultiplierForCommittedOccupancy(
                    transitionState.gasCommittedForNewCycle,
                    transitionState.tasksCommittedForNewCycle
                );
                updateCycleStateTo(LibCommon.CycleState.FINISHED);
            }
        }
    }

    /// @notice Transition to suspended state is expected to be called
    ///   a) when cycle is active and in progress
    ///     - here we simply move to suspended state so native layer can start requesting tasks processing
    ///       which will end up in refunds and cleanup. Note that refund will be done based on total gas-committed
    ///       for the current cycle defined at the beginning for the cycle, and using current automation fee parameters
    ///   b) when cycle has just finished and there was another transaction causing feature suspension
    ///     - as this both events happen in scope of the same block, then we will simply update the state to suspended
    ///       and the native layer should identify the transition and request processing of the all available tasks.
    ///       Note that in this case automation fee refund will not be expected and suspension and cycle end matched and
    ///       no fee was yet charged to be refunded.
    ///       So the duration for refund and automation-fee-per-second for refund will be 0
    ///   c) when cycle transition was in progress and there was a feature suspension, but it could not be applied,
    ///      and postponed till the cycle transition concludes
    /// In all the cases if there are no tasks in registry the state will be updated directly to READY state.
    function tryMoveToSuspendedState() internal {
        AppStorage storage s = LibAppStorage.appStorage();
        TransitionState storage transitionState = LibAppStorage.transitionState();
        
        if (totalTasks() == 0) {
            // Registry is empty move to ready state directly. As in onCycleEndInternal's empty
            // branch, any entry left in orderedTaskIds is a tombstone and is cleared here, since
            // no transition runs to reset the list.
            compactOrderedTaskIdsIfSparse();
            updateCycleStateTo(LibCommon.CycleState.READY);
        } else if (!s.ifTransitionStateExists) {
            // Indicates that cycle was in STARTED state when suspension has been identified.
            // It is safe to assert that cycleEndTime will always be greater than current chain time as
            // the cycle end is check in the block metadata txn execution which proceeds any other transaction in the block.
            // Including the transaction which caused transition to suspended state.
            // So in case if cycleEndTime < currentTime then cycle end would have been identified
            // and we would have enterend else branch instead.
            // This holds true even if we identified suspension when moving from FINALIZED->STARTED state.
            // As in this case we will first transition to the STARTED state and only then to SUSPENDED.
            // And when transition to STARTED state we update the cycle start-time to be the current-chain-time.
            uint64 currentTime = uint64(block.timestamp); 
            uint64 cycleEndTime = LibCommon.getCycleEndTime();

            if (currentTime < s.startTime) { revert ICoreFacet.InvalidRegistryState(); }
            if (currentTime >= cycleEndTime) { revert ICoreFacet.InvalidRegistryState(); }
            if (!LibCommon.isCycleStarted()) { revert ICoreFacet.InvalidRegistryState(); }

            uint64[] memory expectedTasksToBeProcessed = buildAliveOrderedTaskIds();

            transitionState.refundDuration = cycleEndTime - currentTime;
            transitionState.newCycleDuration = s.durationSecs;
            transitionState.automationFeePerSec = LibAccounting.calculateAutomationFeeMultiplierForCurrentCycle();
            transitionState.gasCommittedForNewCycle = 0;
            transitionState.gasCommittedForNextCycle = 0;
            transitionState.sysGasCommittedForNextCycle = 0;
            transitionState.tasksCommittedForNewCycle = 0;
            transitionState.tasksCommittedForNextCycle = 0;
            transitionState.lockedFees = 0;
            transitionState.nextTaskIndexPosition = 0;
            // Defensive parity with onCycleEndInternal's setup — this branch only runs
            // when no transition is already in progress, so survivedTaskIds should
            // already be empty, but this guarantees it regardless of how the prior
            // transition (if any) concluded.
            delete transitionState.survivedTaskIds;

            updateExpectedTasks(expectedTasksToBeProcessed);
            s.ifTransitionStateExists = true;
            
            updateCycleStateTo(LibCommon.CycleState.SUSPENDED);
        } else {
            if (s.cycleState != LibCommon.CycleState.FINISHED) { revert ICoreFacet.InvalidRegistryState(); }
            if (hasTransitionProcessedTasks()) { revert ICoreFacet.InvalidRegistryState(); }
            
            // Did not manage to charge cycle fee, so automationFeePerSec will be 0 along with remaining duration
            // So the tasks sent for refund, will get only deposit refunded.  
            transitionState.refundDuration = 0;
            transitionState.automationFeePerSec = 0;
            transitionState.gasCommittedForNewCycle = 0;
            transitionState.tasksCommittedForNewCycle = 0;
            
            updateCycleStateTo(LibCommon.CycleState.SUSPENDED);
        }
    }

    /// @notice Transitions cycle state to the STARTED state. 
    function moveToStartedState() internal {
        AppStorage storage s = LibAppStorage.appStorage();
        
        s.index += 1;
        s.startTime = uint64(block.timestamp);

        // Check if the transition state exists
        if (s.ifTransitionStateExists) {
            TransitionState storage transitionState = LibAppStorage.transitionState();
            s.durationSecs = transitionState.newCycleDuration;
            s.ifTransitionStateExists = false;
            // Deleting the whole struct already recursively clears expectedTasksToBeProcessed
            // since it is a plain dynamic array — no separate reset needed.
            delete s.transitionState[LibAppStorage.TRANSITION_STATE];
        }

        if (totalTasks() == 0) {
            clearCommitments();
        }

        updateCycleStateTo(LibCommon.CycleState.STARTED);
    }

    /// @notice Function to update the registry config structure with values extracted from the buffer, if the buffer exists.
    /// @dev Also applies buffered data-length caps, which follow the config buffer's cycle
    ///      boundary (`applyPendingDataLengthCaps`).
    function updateConfigFromBuffer() internal {
        AppStorage storage s = LibAppStorage.appStorage();

        applyPendingDataLengthCaps();
        applyPendingRecordSizingParameters();

        (bool applied, uint64 cycleDuration) = applyPendingConfig();
        if (!applied) return;

        // Check if transition state exists
        if (s.ifTransitionStateExists) {
            LibAppStorage.transitionState().newCycleDuration = cycleDuration; 
        } else {
            s.durationSecs = cycleDuration;
        }    
    }
}
