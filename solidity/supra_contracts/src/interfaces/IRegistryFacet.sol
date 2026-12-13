// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import {LibCommon} from "../libraries/LibCommon.sol";
import {TaskMetadata} from "../libraries/LibAppStorage.sol";

interface IRegistryFacet {
    // =============================================================
    //                          Events
    // =============================================================
    // Struct, array, string and bytes parameters, and amounts, are carried in the log data, not
    // indexed. script/check_event_indexing.sh states the rule; the forge-tests CI job runs it
    // after forge build and fails on an indexed struct, array, string or bytes parameter (#4285).

    /// @notice Emitted when a user task is registered.
    /// @dev taskIndex and owner are topics 1 and 2. registrationFee, lockedDepositFee and
    ///      taskMetadata are ABI-encoded in the log data; taskMetadata is the task record as
    ///      stored at registration, including payloadTx, predicate and auxData.
    event TaskRegistered(
        uint64 indexed taskIndex,
        address indexed owner,
        uint128 registrationFee,
        uint128 lockedDepositFee,
        TaskMetadata taskMetadata
    );

    /// @notice Emitted when a system task is registered.
    /// @dev taskIndex and owner are topics 1 and 2. timestamp and taskMetadata are ABI-encoded
    ///      in the log data; taskMetadata is the task record as stored at registration.
    event SystemTaskRegistered(
        uint64 indexed taskIndex,
        address indexed owner,
        uint256 timestamp,
        TaskMetadata taskMetadata
    );

    /// @notice Emitted when tasks are cancelled, with one entry per task actually cancelled.
    /// @dev owner is topic 1. cancelledTasks is ABI-encoded in the log data as
    ///      (uint64 taskIndex, TaskType taskType, bytes32 txHash)[].
    event TasksCancelled(
        LibCommon.TaskCancelled[] cancelledTasks,
        address indexed owner
    );

    /// @notice Emitted when tasks are stopped, with one entry per task actually stopped.
    /// @dev owner is topic 1. stoppedTasks is ABI-encoded in the log data as
    ///      (uint64 taskIndex, uint128 depositRefund, uint128 cycleFeeRefund, bytes32 txHash)[],
    ///      the refunds being the amounts paid back for that task.
    event TasksStopped(
        LibCommon.TaskStopped[] stoppedTasks,
        address indexed owner
    );

    /// @notice Emitted when an automation fee is refunded for an automation task at the end of the cycle for excessive
    /// duration paid at the beginning of the cycle due to cycle duration reduction by governance.
    /// @dev taskIndex and owner are topics 1 and 2; amount is in the log data.
    event TaskFeeRefund(
        uint64 indexed taskIndex,
        address indexed owner,
        uint128 amount
    );

    /// @notice Emitted when a deposit fee is refunded for an automation task.
    /// @dev taskIndex and owner are topics 1 and 2; amount is in the log data.
    event TaskDepositFeeRefund(uint64 indexed taskIndex, address indexed owner, uint128 amount);

    /// @notice Emitted when a task cycle fee is being refunded but locked cycle fees is less than the requested refund.
    /// @dev taskIndex is topic 1; lockedCycleFees and refund are in the log data.
    event ErrorUnlockTaskCycleFee(
        uint64 indexed taskIndex,
        uint256 lockedCycleFees,
        uint128 refund
    );

    /// @notice Emitted when a refund cannot be paid because the registry's balance does not cover
    /// it: at a cycle transition, or on the VM signer's removeRegisteredTask. The refund type is
    /// the deposit paid at registration (0) or the cycle fee for the remaining cycle time (1).
    event ErrorInsufficientBalanceToRefund(
        uint64 indexed _taskIndex,
        address indexed _owner,
        uint8 indexed _refundType,
        uint128 _amount
    );

    /// @notice Emitted when deposit fee is being refunded but total locked deposits is less than the locked deposit for the task.
    /// @dev taskIndex is topic 1; totalDepositedAutomationFees and lockedDeposit are in the
    ///      log data.
    event ErrorUnlockTaskDepositFee(
        uint64 indexed taskIndex,
        uint256 totalDepositedAutomationFees,
        uint128 lockedDeposit
    );


    // =============================================================
    //                      Custom errors
    // =============================================================
    error AlreadyCancelled();
    error AutomationNotEnabled();
    /// @notice The caller has code, is not an EIP-7702 delegated account and does not declare
    /// `IAutomationTaskOwner` through ERC-165, so it cannot own a task.
    error UnsupportedTaskOwner(address owner);
    /// @notice Registration is refused because the current cycle's end time has been reached and
    /// the cycle end has not been processed yet (Entropy-Foundation/smr-moonshot#4920). Retry
    /// after the cycle transition, once a new cycle has started.
    error CycleEndReached();
    error CycleTransitionInProgress();
    error ErrorCycleFeeRefund();
    error ErrorDepositRefund();
    error FailedToCallTxHashPrecompile();
    error GasCommittedExceedsMaxGasCap();
    error GasCommittedValueUnderflow();
    error TasksCommittedValueUnderflow();
    /// @notice Thrown when a UST's gas price cap is below the chain's minimum gas price (the base
    /// fee, read from {ISupraEvmGasConfig-minGasPrice}), so its transaction could never be admitted.
    error GasPriceCapBelowMinimum(uint128 gasPriceCap, uint256 minGasPrice);
    error InsufficientFeeCapForCycle(uint128 estimatedAutomationFeeForCycle);
    error InvalidCycleRefundFee();
    /// @notice A refund was requested under a {LibCommon.RefundPolicy} that
    /// {LibAccounting.unlockDepositAndCycleFee} gives no divisor.
    error UnsupportedRefundPolicy();
    error InvalidExpiryTime();
    error InvalidGasPriceCap();
    error InvalidMaxGasAmount();
    error InvalidPayloadLength();
    error PayloadTooLarge();
    error PredicateTooLarge();
    error PayloadNotWordAligned();
    error PredicateNotWordAligned();
    error AuxDataTooLarge();
    error InvalidReturnLengthOfPredicate();
    error InvalidReturnTypeOfPredicate();
    error InvalidRegistryState();
    error InvalidTaskDuration();
    /// @notice Thrown when a task's max gas amount is above the chain's per-transaction gas cap
    /// (read from {ISupraEvmGasConfig-txGasLimitCap}), so its transaction could never be admitted.
    error MaxGasAmountExceedsChainCap(uint128 maxGasAmount, uint64 txGasLimitCap);
    error RegistrationDisabled();
    error StaticCallToPredicateFailed();
    error TaskCapacityReached();
    error TaskExpiresBeforeNextCycle();
    error TaskIndexNotFound();
    error TaskIndexNotUnique();
    error TaskIndexesCannotBeEmpty();
    /// @notice A task cannot be cancelled or stopped by its owner in the block it was registered
    /// in (Entropy-Foundation/smr-moonshot#4920). Blocks are told apart by their timestamp, which
    /// is in whole seconds, so a later block with the same timestamp is refused too. Retry in a
    /// block with a later timestamp.
    error TaskRemovalInRegistrationBlock(uint64 taskIndex);
    error TransferFailed();
    error TxnHashLengthShouldBe32(uint64);
    error UnauthorizedAccount();
    error UnsupportedTaskOperation();

    // =============================================================
    //                      View functions
    // =============================================================
    function calculateAutomationFeeMultiplierForCommittedOccupancy(uint128 _totalCommittedMaxGas, uint32 _totalCommittedTasks) external view returns (uint128);
    function calculateAutomationFeeMultiplierForCurrentCycle() external view returns (uint128);
    function estimateAutomationFee(uint128 _taskOccupancy) external view returns (uint128);
    function estimateAutomationFeeWithCommittedOccupancy(uint128 _taskOccupancy, uint128 _committedOccupancy, uint32 _committedTasks) external view returns (uint128);
    function isAuthorizedSubmitter(address _account) external view returns (bool);

    // =============================================================
    //                  State update functions
    // =============================================================
    function register(
        bytes memory _payloadTx,
        bytes memory _predicate,
        uint64 _expiryTime,
        uint128 _maxGasAmount,
        uint128 _gasPriceCap,
        uint128 _automationFeeCapForCycle,
        uint64 _priority,
        bytes[] memory _auxData
    ) external;
    function registerSystemTask(
        bytes memory _payloadTx,
        bytes memory _predicate,
        uint64 _expiryTime,
        uint128 _maxGasAmount,
        uint64 _priority,
        bytes[] memory _auxData
    ) external;
    function cancelTasks(uint64[] memory _taskIndexes) external;
    function cancelSystemTasks(uint64[] memory _taskIndexes) external;
    function stopTasks(uint64[] memory _taskIndexes) external;
    function stopSystemTasks(uint64[] memory _taskIndexes) external;
}
