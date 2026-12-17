// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {LibAccounting} from "./LibAccounting.sol";
import {LibCommon} from "./LibCommon.sol";
import {LibEvmGasConfig} from "./LibEvmGasConfig.sol";
import {LibUtils} from "./LibUtils.sol";
import {AppStorage, Config, LibAppStorage, RegistryState, TaskMetadata, TaskMetadataLW} from "./LibAppStorage.sol";
import {IRegistryFacet} from "../interfaces/IRegistryFacet.sol";
import {LibTaskOwner} from "./LibTaskOwner.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

library LibRegistry {
    using LibUtils for address;
    using EnumerableSet for EnumerableSet.UintSet;

    /// @notice Address of the transaction hash precompile.
    address public constant TX_HASH_PRECOMPILE = 0x0000000000000000000000000000000053555001;
    
    // :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::: PRIVATE FUNCTIONS ::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::

    /// @notice Helper function to validate the task duration.
    function validateTaskDuration(
        uint64 _regTime,
        uint64 _expiryTime,    
        uint64 _taskDurationCap,
        uint64 _cycleEndTime
    ) private pure {
        if (_expiryTime <= _regTime) { revert IRegistryFacet.InvalidExpiryTime(); }
        
        uint64 taskDuration = _expiryTime - _regTime;
        if (taskDuration > _taskDurationCap) { revert IRegistryFacet.InvalidTaskDuration(); }
        
        if ( _expiryTime <= _cycleEndTime) { revert IRegistryFacet.TaskExpiresBeforeNextCycle(); }
    }

    /// @notice Helper function to validate the inputs while registering a task.
    function validateInputs(bytes memory _payloadTx, uint128 _maxGasAmount) private view {
        if (LibCommon.payloadAboveCap(_payloadTx.length)) revert IRegistryFacet.PayloadTooLarge();
        // payloadTx is the ABI encoding of (uint128, address, bytes, AccessListEntry[]), a whole
        // number of 32-byte words. abi.decode below tolerates trailing bytes, so the length is
        // checked here; this also makes the word-aligned maxPayloadLength the largest admitted
        // length (LibCommon.validateDataLengthCaps).
        if (_payloadTx.length % 32 != 0) revert IRegistryFacet.PayloadNotWordAligned();

        ( , address payloadTarget, bytes memory payload, ) = abi.decode(_payloadTx, (uint128, address, bytes, LibCommon.AccessListEntry[]));
        payloadTarget.validateContractAddress();
        if (payload.length < 4) revert IRegistryFacet.InvalidPayloadLength();

        if (_maxGasAmount == 0) { revert IRegistryFacet.InvalidMaxGasAmount(); }
    }

    /// @notice Helper function to validate the combined size of a task's auxData entries.
    function validateAuxData(bytes[] memory _auxData) private view {
        if (LibCommon.auxDataEntriesAboveCap(_auxData.length)) revert IRegistryFacet.AuxDataTooLarge();

        uint256 totalLength;
        for (uint256 i = 0; i < _auxData.length; i++) {
            totalLength += _auxData[i].length;
        }
        if (LibCommon.auxDataLengthAboveCap(totalLength)) revert IRegistryFacet.AuxDataTooLarge();
    }

    /// @notice Read tx hash via precompile. Reverts if precompile missing/fails.
    function readTxHash() private view returns (bytes32) {
        (bool ok, bytes memory out) = TX_HASH_PRECOMPILE.staticcall("");
        require(ok, IRegistryFacet.FailedToCallTxHashPrecompile());
        require(out.length == 32, IRegistryFacet.TxnHashLengthShouldBe32(uint64(out.length)));
        return abi.decode(out, (bytes32));
    }

    function validateOwnerType(
        address _owner,
        LibCommon.TaskType _taskType,
        bool _isGst
    ) private view {
        // Check if authorised
        if (msg.sender != _owner) { revert IRegistryFacet.UnauthorizedAccount(); }

        // Enforce task type
        if (_isGst) {
            if (_taskType == LibCommon.TaskType.UST) {
                revert IRegistryFacet.UnsupportedTaskOperation();
            }
        } else {
            if (_taskType == LibCommon.TaskType.GST) {
                revert IRegistryFacet.UnsupportedTaskOperation();
            }
        }
    }

    /// @notice Validates a predicate by calling it and checking the return value.
    /// @param _predicate Predicate to validate
    /// @param gasAmount Gas amount to use for the static call
    function validatePredicate(bytes memory _predicate, uint128 gasAmount) private view {
        if (LibCommon.predicateAboveCap(_predicate.length)) revert IRegistryFacet.PredicateTooLarge();
        // predicate is the ABI encoding of (address, bytes), a whole number of 32-byte words;
        // abi.decode below tolerates trailing bytes, so the length is checked here.
        if (_predicate.length % 32 != 0) revert IRegistryFacet.PredicateNotWordAligned();

        (address payloadTarget, bytes memory payload) = abi.decode(_predicate, (address, bytes));
        payloadTarget.validateContractAddress();
        if (payload.length < 4) revert IRegistryFacet.InvalidPayloadLength();

        // The predicate must succeed within the task's max-gas-amount.
        (bool success, bytes memory data) = payloadTarget.staticcall{gas: gasAmount}(payload);
        if (!success) revert IRegistryFacet.StaticCallToPredicateFailed();
        if (data.length != 32) revert IRegistryFacet.InvalidReturnLengthOfPredicate();

        uint256 val = abi.decode(data, (uint256));
        if (val > 1) revert IRegistryFacet.InvalidReturnTypeOfPredicate();
    }

    /// @notice Helper function that performs validation and updates state for a valid task.
    function updateStateForValidRegistration(
        uint256 _totalTasks, 
        uint64 _regTime,
        uint64 _expiryTime,
        bytes memory _payloadTx,
        bytes memory _predicate, 
        uint128 _maxGasAmount, 
        uint128 _gasPriceCap,
        uint128 _automationFeeCapForCycle,
        bool _isUst
    ) private {
        AppStorage storage s = LibAppStorage.appStorage();
        Config storage activeConfig = LibAppStorage.activeConfig();
        RegistryState storage registryState = LibAppStorage.registryState();

        // Check if automation and registration is enabled
        if (!s.automationEnabled) { revert IRegistryFacet.AutomationNotEnabled(); }
        if (!s.registrationEnabled) { revert IRegistryFacet.RegistrationDisabled(); }

        if (!LibCommon.isCycleStarted()) { revert IRegistryFacet.CycleTransitionInProgress(); }
        // A cycle whose end time has been reached accepts no registration, although its state is
        // still STARTED until monitorCycleEnd identifies the end. In normal operation no block
        // registers in that state: monitorCycleEnd runs first in every block and moves the cycle
        // out of STARTED in the block that reaches the end time. The check keeps
        // RegistryState.orderedTaskIds from growing in the blocks after a monitorCycleEnd call
        // that failed at the end time, where no per-block compaction runs either, so that one
        // successful call recovers (Entropy-Foundation/smr-moonshot#4920). _regTime is
        // block.timestamp (see the callers).
        if (_regTime >= LibCommon.getCycleEndTime()) { revert IRegistryFacet.CycleEndReached(); }

        // Validate inputs (including the _maxGasAmount == 0 check) before validatePredicate,
        // since validatePredicate's staticcall is gas-limited to _maxGasAmount: with
        // _maxGasAmount == 0 it would fail with StaticCallToPredicateFailed and mask the more
        // specific InvalidMaxGasAmount error.
        validateInputs(_payloadTx, _maxGasAmount);

        // A task's maxGasAmount becomes the gas limit of the transaction the chain builds for it,
        // and the chain refuses any transaction whose gas limit is over the per-transaction cap.
        // A task over the cap could therefore never execute, so it is refused here, for user and
        // system tasks alike. This sits before validatePredicate for two reasons: a refused task
        // does not spend gas running its predicate's staticcall, and since that staticcall is
        // gas-limited to _maxGasAmount, the predicate's gas is bounded by the cap too.
        uint64 chainTxGasLimitCap = LibEvmGasConfig.txGasLimitCap();
        if (_maxGasAmount > chainTxGasLimitCap) {
            revert IRegistryFacet.MaxGasAmountExceedsChainCap(_maxGasAmount, chainTxGasLimitCap);
        }

        validatePredicate(_predicate, _maxGasAmount);

        uint64 taskDurationCap;
        uint128 gasCommittedForNextCycle;
        uint128 nextCycleRegistryMaxGasCap;
        if (_isUst) {
            if (_totalTasks >= activeConfig.taskCapacity) { revert IRegistryFacet.TaskCapacityReached(); }
            // The task joins the next cycle, so it must also fit that cycle's task capacity, as its
            // gas must fit that cycle's gas cap below. The check above bounds the tasks the
            // registry holds under the active capacity; a buffered capacity below it applies from
            // the next cycle and bounds the tasks committed to that cycle. It runs before the fee
            // estimate, which prices the next cycle's occupancy with the task added.
            if (uint256(registryState.tasksCommittedForNextCycle) + 1 > registryState.nextCycleTaskCapacity) {
                revert IRegistryFacet.TaskCapacityReached();
            }
            // A zero cap is refused with its own error, ahead of the floor check below. It is not
            // made redundant by that check: the floor is a governed figure, and a cap of zero
            // means a task that is never willing to pay for its execution whatever the floor is.
            if (_gasPriceCap == 0) { revert IRegistryFacet.InvalidGasPriceCap(); }
            // A UST's transaction is built at a gas price no higher than its gasPriceCap, and the
            // chain refuses any transaction priced below the minimum gas price (the base fee). A
            // UST whose cap is below that minimum could therefore never execute, so it is refused
            // here. Clearing the floor makes a task eligible, not guaranteed to run: a task is
            // priced against the block's lowest included gas price, so one at exactly the floor
            // can be passed over in a block whose transactions all paid more. GSTs are executed
            // at a gas price of 0 and are registered with a gasPriceCap of 0, so they are exempt
            // from this check.
            uint256 chainMinGasPrice = LibEvmGasConfig.minGasPrice();
            if (_gasPriceCap < chainMinGasPrice) {
                revert IRegistryFacet.GasPriceCapBelowMinimum(_gasPriceCap, chainMinGasPrice);
            }

            gasCommittedForNextCycle = registryState.gasCommittedForNextCycle;
            uint128 estimatedAutomationFeeForCycle = LibAccounting.estimateAutomationFeeWithCommittedOccupancyInternal(
                _maxGasAmount,
                gasCommittedForNextCycle,
                registryState.tasksCommittedForNextCycle
            );
            if (_automationFeeCapForCycle < estimatedAutomationFeeForCycle) { revert IRegistryFacet.InsufficientFeeCapForCycle(estimatedAutomationFeeForCycle); }
            taskDurationCap = activeConfig.taskDurationCapSecs;
            nextCycleRegistryMaxGasCap = registryState.nextCycleRegistryMaxGasCap;
        } else {
            // The active capacity bounds the system tasks the registry holds now. A buffered
            // capacity applies from the next cycle, which every registered GST may join, so the
            // smaller of the two applies. ConfigFacet.updateConfigBuffer keeps the registered
            // count within a buffered capacity.
            if (_totalTasks >= activeConfig.sysTaskCapacity || _totalTasks >= registryState.nextCycleSysTaskCapacity) {
                revert IRegistryFacet.TaskCapacityReached();
            }

            gasCommittedForNextCycle = registryState.sysGasCommittedForNextCycle;
            taskDurationCap = activeConfig.sysTaskDurationCapSecs;
            nextCycleRegistryMaxGasCap = registryState.nextCycleSysRegistryMaxGasCap;
        }

        validateTaskDuration(_regTime, _expiryTime, taskDurationCap, s.startTime + s.durationSecs);

        uint128 gasCommitted = _maxGasAmount + gasCommittedForNextCycle;
        if (gasCommitted > nextCycleRegistryMaxGasCap) { revert IRegistryFacet.GasCommittedExceedsMaxGasCap(); }

        if (_isUst) {
            registryState.gasCommittedForNextCycle = gasCommitted;
            // validateTaskDuration above requires the task to outlive the current cycle, so it is
            // committed to the next one. The next-cycle capacity check above bounds the count.
            registryState.tasksCommittedForNextCycle += 1;
        } else {
            registryState.sysGasCommittedForNextCycle = gasCommitted;
        } 
    }

    function createAndStoreTask(
        bytes memory _payloadTx,
        bytes memory _predicate,
        uint64 _expiryTime,
        uint128 _maxGasAmount,
        uint128 _gasPriceCap,
        uint128 _automationFeeCapForCycle,
        uint64 _priority,
        LibCommon.TaskType _taskType,
        uint64 _regTime,
        bool _isUst,
        bytes[] memory _auxData
    ) private returns (uint64 taskIndex) {
        RegistryState storage registryState = LibAppStorage.registryState();

        taskIndex = registryState.currentIndex;

        uint64 taskPriority;
        if (_isUst) {
            taskPriority = taskIndex;
        } else {
            taskPriority = _priority == 0 ? taskIndex : _priority;
        }
        
        TaskMetadata memory taskMetadata = TaskMetadata({
            maxGasAmount: _maxGasAmount,
            gasPriceCap: _gasPriceCap,
            automationFeeCapForCycle: _automationFeeCapForCycle,
            depositFee: _automationFeeCapForCycle,
            txHash: readTxHash(),
            taskIndex: taskIndex,
            registrationTime: _regTime,
            expiryTime: _expiryTime,
            priority: taskPriority,
            owner: msg.sender,
            taskType: _taskType,
            taskState: LibCommon.TaskState.PENDING,
            payloadTx: _payloadTx,
            predicate: _predicate,
            auxData: _auxData
        });
    
        registryState.tasks[taskIndex] = taskMetadata;
        require(registryState.taskIdList.add(taskIndex), IRegistryFacet.TaskIndexNotUnique());
        // taskIndex is strictly monotonically increasing (registryState.currentIndex += 1 below),
        // so a plain append here keeps orderedTaskIds ascending by construction — see its
        // declaration in LibAppStorage.sol and LibCore.buildAliveOrderedTaskIds.
        registryState.orderedTaskIds.push(taskIndex);
        require(registryState.addressToTasks[msg.sender].add(taskIndex), IRegistryFacet.TaskIndexNotUnique());
    
        if (!_isUst) {
            require(registryState.sysTaskIds.add(taskIndex), IRegistryFacet.TaskIndexNotUnique());
        }
        registryState.currentIndex += 1;
    }

    /// @notice Releases a cancelled, stopped or removed task's commitment to the next cycle: its
    /// gas, and for a UST also its place in `tasksCommittedForNextCycle`. Gas and task count are
    /// released together so the two always describe the same set of tasks.
    function releaseNextCycleCommitment(bool _isGst, uint128 _maxGasAmount) private {
        RegistryState storage registryState = LibAppStorage.registryState();

        uint128 gasCommittedForNextCycle = _isGst ? registryState.sysGasCommittedForNextCycle : registryState.gasCommittedForNextCycle;        
        if (gasCommittedForNextCycle < _maxGasAmount) { revert IRegistryFacet.GasCommittedValueUnderflow(); }
       
        // Adjust the gas committed for the next cycle by subtracting the gas amount of the cancelled/stopped task
        if (_isGst) {
            registryState.sysGasCommittedForNextCycle = gasCommittedForNextCycle - _maxGasAmount;
        } else {
            registryState.gasCommittedForNextCycle = gasCommittedForNextCycle - _maxGasAmount;
            uint32 tasksCommittedForNextCycle = registryState.tasksCommittedForNextCycle;
            if (tasksCommittedForNextCycle == 0) { revert IRegistryFacet.TasksCommittedValueUnderflow(); }
            registryState.tasksCommittedForNextCycle = tasksCommittedForNextCycle - 1;
        }
    }

    // :::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::: INTERNAL FUNCTIONS ::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::::

    function registerTask(
        bytes memory _payloadTx,
        bytes memory _predicate,
        uint64 _expiryTime,
        uint128 _maxGasAmount,
        uint128 _gasPriceCap,
        uint128 _automationFeeCapForCycle,
        uint64 _priority,
        LibCommon.TaskType _taskType,
        bytes[] memory _auxData
    ) internal returns (uint64 taskIndex) {
        // The task owner rule (#4469); see LibTaskOwner.isAccepted.
        LibTaskOwner.requireAccepted(msg.sender);
        RegistryState storage registryState = LibAppStorage.registryState();

        uint64 regTime = uint64(block.timestamp);
        bool isUst = _taskType == LibCommon.TaskType.UST;
        uint256 systemTaskCount = registryState.sysTaskIds.length();
        uint256 registeredTasksCount = registryState.taskIdList.length();
        require(systemTaskCount <= registeredTasksCount, IRegistryFacet.InvalidRegistryState());
        uint256 totalTasks = isUst ? registeredTasksCount - systemTaskCount : systemTaskCount;

        validateAuxData(_auxData);
        updateStateForValidRegistration(
            totalTasks,
            regTime,
            _expiryTime,
            _payloadTx,
            _predicate,
            _maxGasAmount,
            _gasPriceCap,
            _automationFeeCapForCycle,
            isUst
        );

        taskIndex = createAndStoreTask(
            _payloadTx,
            _predicate,
            _expiryTime,
            _maxGasAmount,
            _gasPriceCap,
            _automationFeeCapForCycle,
            _priority,
            _taskType,
            regTime,
            isUst,
            _auxData
        );
    }

    /// @notice Reverts if task `_taskIndex` was registered in the current block, so that an owner
    /// can cancel or stop a task only from the block after its registration
    /// (Entropy-Foundation/smr-moonshot#4920).
    /// @dev Why: a capacity slot can then be freed within a block only by removing a task
    ///      registered in an earlier block, so one block registers at most as many tasks as the
    ///      registry's capacity (C): the free slots at its start plus the earlier tasks removed in
    ///      it. RegistryState.orderedTaskIds therefore grows by at most C per block, which together
    ///      with monitorCycleEnd's per-block compaction (LibCore.compactOrderedTaskIdsIfSparse)
    ///      bounds every scan of it by the capacity alone, whatever the block gas budget is.
    ///      Do not relax this rule (Entropy-Foundation/smr-moonshot#4920).
    ///      The block is identified by its timestamp, the registrationTime recorded at
    ///      registration. Blocks sharing a timestamp are treated as one block, which refuses
    ///      somewhat more than the rule needs and never less.
    ///      Applies to the owner paths (cancelTask, stopTask).
    ///      Takes the task's storage reference the caller already holds, so the mapping slot is not
    ///      derived a second time; registrationTime shares its storage slot with the fields the
    ///      caller's toLW has just read, so the read is warm.
    /// @param _task The task's storage entry, RegistryState.tasks[_taskIndex].
    /// @param _taskIndex Index of the task, reported in the revert.
    function requireRegisteredBeforeThisBlock(TaskMetadata storage _task, uint64 _taskIndex) private view {
        if (_task.registrationTime == block.timestamp) {
            revert IRegistryFacet.TaskRemovalInRegistrationBlock(_taskIndex);
        }
    }

    function cancelTask(
        uint64 _taskIndex,
        bool _isGst
    ) internal returns (LibCommon.TaskCancelled memory cancelledTask) {
        RegistryState storage registryState = LibAppStorage.registryState();

        TaskMetadata storage stored = registryState.tasks[_taskIndex];
        TaskMetadataLW memory task = LibCommon.toLW(stored);

        validateOwnerType(task.owner, task.taskType, _isGst);
        requireRegisteredBeforeThisBlock(stored, _taskIndex);
        if (task.taskState == LibCommon.TaskState.CANCELLED) { revert IRegistryFacet.AlreadyCancelled(); }
        if (task.taskState == LibCommon.TaskState.PENDING) {
            LibCommon.removeTask(_taskIndex, task.owner, _isGst, false);

            // Refund only for UST
            // When Pending tasks are cancelled, refund of the deposit fee is done with penalty
            if (!_isGst) {
                bool result = LibAccounting.safeDepositRefund(
                    _taskIndex,
                    task.owner,
                    task.depositFee / LibAccounting.REFUND_FACTOR,
                    task.depositFee
                );
                if (!result) revert IRegistryFacet.ErrorDepositRefund();
            }
        } else {
            // It is safe not to check the state as above, the cancelled tasks are already rejected.
            // Active tasks will be refunded the deposited amount fully at the end of the cycle.
            registryState.tasks[_taskIndex].taskState = LibCommon.TaskState.CANCELLED;
        }

        // A task expiring after the current cycle is committed to the next one; cancelling it
        // releases that commitment, its gas and, for a UST, its place in the task count.
        if (task.expiryTime > LibCommon.getCycleEndTime()) {
            releaseNextCycleCommitment(_isGst, task.maxGasAmount);
        }

        cancelledTask = LibCommon.TaskCancelled(_taskIndex, task.taskType, task.txHash);
    }

    /// @notice Checks the preconditions shared by every call that cancels, stops or removes a
    /// batch of tasks: automation is enabled, the cycle is started and the batch is not empty.
    /// @param _taskIndexes Indexes of the tasks the call acts on.
    function validateTaskIndexesInput(uint64[] memory _taskIndexes) internal view {
        if (!LibAppStorage.appStorage().automationEnabled) { revert IRegistryFacet.AutomationNotEnabled(); }
        if (!LibCommon.isCycleStarted()) revert IRegistryFacet.CycleTransitionInProgress();
        if (_taskIndexes.length == 0) revert IRegistryFacet.TaskIndexesCannotBeEmpty();
    }

    /// @notice Stops a task on its owner's request. Reverts unless the caller is the task's owner
    /// and the task's type matches `_isGst`.
    /// @param _context The current cycle's refund context ({LibAccounting.currentRefundContext}),
    /// built once by the caller for all the tasks it stops.
    function stopTask(
        uint64 _taskId,
        bool _isGst,
        LibAccounting.RefundContext memory _context
    ) internal returns (LibCommon.TaskStopped memory taskStopped, uint128 refund) {
        RegistryState storage registryState = LibAppStorage.registryState();
        TaskMetadata storage stored = registryState.tasks[_taskId];
        TaskMetadataLW memory task = LibCommon.toLW(stored);

        validateOwnerType(task.owner, task.taskType, _isGst);
        requireRegisteredBeforeThisBlock(stored, _taskId);

        (taskStopped, refund) = stopTaskUnchecked(_taskId, task, _isGst, _context);
    }

    /// @notice Removes a task, of either type, on the registry owner's request (#4636). The task
    /// is removed and refunded exactly as if its owner had stopped it; the caller is responsible
    /// for paying `refund` to `task.owner`, which is zero for a GST.
    /// @return taskStopped The task's index, refunds and transaction hash.
    /// @return refund Deposit and cycle fee refund owed to the task's owner.
    /// @return task The task as it was before removal.
    function removeTaskByGovernance(
        uint64 _taskId,
        LibAccounting.RefundContext memory _context
    ) internal returns (LibCommon.TaskStopped memory taskStopped, uint128 refund, TaskMetadataLW memory task) {
        task = LibCommon.toLW(LibAppStorage.registryState().tasks[_taskId]);
        // A GST is refunded nothing, so removeTaskAndComputeRefund does not price it and the
        // context's remaining interval and pricing are unused for it.
        (taskStopped, refund) = stopTaskUnchecked(_taskId, task, task.taskType == LibCommon.TaskType.GST, _context);
    }

    /// @notice Removes a task and computes the refund a stop pays: the whole deposit and half of
    /// the remaining current-cycle fee, or half the deposit for a PENDING task, and nothing for a
    /// GST. The owner and task-type checks are the caller's.
    function stopTaskUnchecked(
        uint64 _taskId,
        TaskMetadataLW memory _task,
        bool _isGst,
        LibAccounting.RefundContext memory _context
    ) private returns (LibCommon.TaskStopped memory taskStopped, uint128 refund) {
        (uint128 cycleFeeRefund, uint128 depositRefund) = removeTaskAndComputeRefund(
            _taskId,
            _task.expiryTime,
            _task.maxGasAmount,
            _task.depositFee,
            _task.owner,
            _task.taskState,
            _isGst,
            LibCommon.RefundPolicy.PARTIAL,
            _context,
            LibAccounting.UnlockFailure.REVERT
        );

        refund = cycleFeeRefund + depositRefund;
        taskStopped = LibCommon.TaskStopped(_taskId, depositRefund, cycleFeeRefund, _task.txHash);
    }

    /// @notice Removes a task from the registry, releases its gas commitment for the next cycle,
    /// and unlocks and computes its refund under `_policy` (nothing for a GST). Paying the refund
    /// is the caller's.
    /// @param _policy The refund share the removal pays; see {LibCommon.RefundPolicy}.
    /// @param _context The current cycle's refund context ({LibAccounting.currentRefundContext}),
    /// built once by a caller removing several tasks.
    /// @param _onUnlockFailure Whether an unlock the locked totals do not cover reverts or is
    /// skipped with its error event; see {LibAccounting.UnlockFailure}.
    function removeTaskAndComputeRefund(
        uint64 _taskId,
        uint64 _expiryTime,
        uint128 _maxGasAmount,
        uint128 _depositFee,
        address _owner,
        LibCommon.TaskState _taskState,
        bool _isGst,
        LibCommon.RefundPolicy _policy,
        LibAccounting.RefundContext memory _context,
        LibAccounting.UnlockFailure _onUnlockFailure
    ) internal returns (uint128 cycleFeeRefund, uint128 depositRefund) {
        // Remove task from the registry and active tasks
        LibCommon.removeTask(_taskId, _owner, _isGst, _taskState != LibCommon.TaskState.PENDING);

        // This check means the task was expected to be executed in the next cycle, but it has been stopped.
        // We need to remove its gas commitment from `gasCommittedForNextCycle` for this particular task.
        // Also it checks that task should not be cancelled.
        if (_taskState != LibCommon.TaskState.CANCELLED && _expiryTime > _context.cycleEndTime) {
            // Release the stopped task's commitment: its gas and, for a UST, its place in the
            // task count.
            releaseNextCycleCommitment(_isGst, _maxGasAmount);
        }

        if (!_isGst) {
            (cycleFeeRefund, depositRefund) = LibAccounting.unlockDepositAndCycleFee(
                _taskId,
                _taskState,
                _expiryTime,
                _maxGasAmount,
                _depositFee,
                _policy,
                _context,
                _onUnlockFailure
            );
        }
    }
}
