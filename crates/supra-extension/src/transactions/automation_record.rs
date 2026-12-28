//! Automation registry transaction record definition to assist automation bookkeeping.

use crate::errors::SupraExtensionError;
use crate::transactions::{fixed_price_effective_tip, vm_signer_tx_env};
use crate::{processTasksCall, removeRegisteredTaskCall, value_or_error};
use alloy::eips::eip2930::AccessList;
use alloy::primitives::{Address, Bytes, ChainId, TxKind, B256, U256};
use alloy_consensus::constants::SELECTOR_LEN;
use alloy_consensus::transaction::Transaction;
use alloy_eips::eip2718::Typed2718;
use alloy_sol_types::SolCall;
use context::transaction::SignedAuthorization;
use context::{TransactionType, TxEnv};
use enum_kinds::EnumKind;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
#[cfg_attr(feature = "serde", serde(rename_all = "camelCase"))]
/// Transaction representing automation transaction record which will trigger automation task processing
/// during cycle transitions assisting automation bookkeeping flow.
///
/// Its sender is always [`VM_SIGNER`](primitives::supra_constants::VM_SIGNER), so it is not a field.
pub struct AutomationRegistryRecord {
    /// Height of the block in scope of which this transaction is being executed.
    block_height: u64,
    /// Index of the automation record being executed in scope of the block.
    #[cfg_attr(feature = "serde", serde(with = "alloy_serde::quantity"))]
    nonce: u64,
    /// A scalar value equal to the maximum
    /// amount of gas that should be used in executing
    /// this transaction. Automation record execution will be gas-less, but it still will be guarded
    /// by gas limit.
    #[cfg_attr(
        feature = "serde",
        serde(with = "alloy_serde::quantity", rename = "gas", alias = "gasLimit")
    )]
    gas_limit: u64,
    /// The 160-bit address of the message call’s recipient.
    /// It will correspond to the address of the automation-registry/automation-controller SC deployed
    /// by governance.
    #[cfg_attr(feature = "serde", serde(default))]
    to: Address,
    /// Expected input data of the transaction
    /// - Selector of automation registry record executor
    /// - Index of the cycle for which automation registry record is scheduled for execution.
    /// - List of the task indexes to be processed
    input: Bytes,
}

impl AutomationRegistryRecord {
    /// Address the transaction calls. [`Transaction::kind`] reports it as [`TxKind::Call`], and
    /// [`Transaction::to`] as `Some`.
    #[inline]
    pub const fn target(&self) -> Address {
        self.to
    }

    /// Height of the block the record was built for.
    #[inline]
    pub const fn block_height(&self) -> u64 {
        self.block_height
    }

    /// The environment the EVM executes the transaction in on the chain `chain_id`, sent by
    /// [`VM_SIGNER`](primitives::supra_constants::VM_SIGNER). `tx_hash` is the hash the node gives
    /// the transaction.
    ///
    /// The transaction does not carry a chain id ([`Transaction::chain_id`] is `None`), so the
    /// executor supplies its own. revm's transaction validation refuses an EIP-2930 transaction
    /// without one while `Cfg::tx_chain_id_check` is on, so an executor that builds the [`TxEnv`]
    /// by other means sets `TxEnv::chain_id` before it runs the transaction.
    /// `Handler::run_system_call` skips that validation.
    pub fn tx_env(&self, chain_id: ChainId, tx_hash: B256) -> TxEnv {
        vm_signer_tx_env(self, chain_id, tx_hash)
    }

    /// Attempts to convert input bytes of [`AutomationRegistryRecord`] to [`AutomationRecordAction`]
    pub fn try_convert_to_action(&self) -> Result<AutomationRecordAction, SupraExtensionError> {
        if self.input.len() < SELECTOR_LEN {
            return Err(SupraExtensionError::InvalidAutomationRecord(
                "Invalid input, not enough bytes for selector".to_string(),
            ));
        };
        let selector = &self.input[..SELECTOR_LEN];
        if removeRegisteredTaskCall::SELECTOR.as_slice().eq(selector) {
            removeRegisteredTaskCall::abi_decode(&self.input)
                .map_err(|e| SupraExtensionError::RecordRemoveDecode { error: e })
                .map(AutomationRecordAction::Remove)
        } else if processTasksCall::SELECTOR.as_slice().eq(selector) {
            processTasksCall::abi_decode(&self.input)
                .map_err(|e| SupraExtensionError::RecordProcessDecode { error: e })
                .map(AutomationRecordAction::Process)
        } else {
            Err(SupraExtensionError::InvalidAutomationRecord(format!(
                "Unrecognized selector: {selector:?}"
            )))
        }
    }

    /// Attempts to deduce [`AutomationRecordActionTag`] form input bytes of [`AutomationRegistryRecord`]
    pub fn try_get_action_tag(&self) -> Result<AutomationRecordActionTag, SupraExtensionError> {
        if self.input.len() < SELECTOR_LEN {
            return Err(SupraExtensionError::InvalidAutomationRecord(
                "Invalid input, not enough bytes for selector".to_string(),
            ));
        };
        let selector = &self.input[..SELECTOR_LEN];
        if removeRegisteredTaskCall::SELECTOR.as_slice().eq(selector) {
            Ok(AutomationRecordActionTag::Remove)
        } else if processTasksCall::SELECTOR.as_slice().eq(selector) {
            Ok(AutomationRecordActionTag::Process)
        } else {
            Err(SupraExtensionError::InvalidAutomationRecord(format!(
                "Unrecognized selector: {selector:?}"
            )))
        }
    }
}

impl Transaction for AutomationRegistryRecord {
    /// `None`: the transaction does not carry a chain id. The executor supplies its own; see
    /// [`Self::tx_env`].
    #[inline]
    fn chain_id(&self) -> Option<ChainId> {
        None
    }

    #[inline]
    fn nonce(&self) -> u64 {
        self.nonce
    }

    #[inline]
    fn gas_limit(&self) -> u64 {
        self.gas_limit
    }

    /// `Some(0)`: an automation registry record is a gasless system transaction with a fixed price of
    /// zero. It is reported the way a fixed-price (EIP-2930) transaction is, which is the shape the
    /// RPC presents it in: one gas price, no priority fee, and not a dynamic-fee transaction. Its
    /// type, [`Typed2718::ty`], is EIP-2930 as well. revm skips the base-fee floor for an execution
    /// mode that charges no gas, so the zero price runs at any base fee.
    #[inline]
    fn gas_price(&self) -> Option<u128> {
        Some(0)
    }

    #[inline]
    fn max_fee_per_gas(&self) -> u128 {
        0
    }

    /// `None`: a fixed-price transaction offers no priority fee; see [`Self::gas_price`].
    #[inline]
    fn max_priority_fee_per_gas(&self) -> Option<u128> {
        None
    }

    #[inline]
    fn max_fee_per_blob_gas(&self) -> Option<u128> {
        None
    }

    #[inline]
    fn priority_fee_or_price(&self) -> u128 {
        0
    }

    fn effective_gas_price(&self, _base_fee: Option<u64>) -> u128 {
        0
    }

    /// Always `Some(0)`: the transaction runs at a price of zero at any base fee, because revm skips
    /// the base-fee floor for an execution mode that charges no gas; see
    /// [`fixed_price_effective_tip`].
    #[inline]
    fn effective_tip_per_gas(&self, base_fee: u64) -> Option<u128> {
        fixed_price_effective_tip(self.max_fee_per_gas(), base_fee)
    }

    #[inline]
    fn is_dynamic_fee(&self) -> bool {
        false
    }

    #[inline]
    fn kind(&self) -> TxKind {
        TxKind::Call(self.to)
    }

    #[inline]
    fn is_create(&self) -> bool {
        false
    }

    #[inline]
    fn value(&self) -> U256 {
        U256::from(0)
    }

    #[inline]
    fn input(&self) -> &Bytes {
        &self.input
    }

    #[inline]
    fn access_list(&self) -> Option<&AccessList> {
        None
    }

    #[inline]
    fn blob_versioned_hashes(&self) -> Option<&[B256]> {
        None
    }

    #[inline]
    fn authorization_list(&self) -> Option<&[SignedAuthorization]> {
        None
    }
}

impl Typed2718 for AutomationRegistryRecord {
    /// EIP-2930, the fixed-price type; see [`Transaction::gas_price`] on this type.
    fn ty(&self) -> u8 {
        TransactionType::Eip2930 as u8
    }
}

/// Why the runtime asks the registry to remove a task: the native counterpart of the registry's
/// `LibCommon.TaskRemovalReason`, which the ABI carries as a `uint8`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
#[repr(u8)]
pub enum AutomationTaskRemovalReason {
    /// The task failed at runtime (malformed payload or predicate, failed predicate, unexecutable
    /// gas amount). The registry refunds half of the remaining current-cycle fee and the whole
    /// deposit, or half the deposit for a pending task.
    Error = 0,
    /// A governed configuration the task depends on changed at an epoch boundary (#4327). Today
    /// that is the EVM gas config: the executing block's epoch no longer admits the task's
    /// transaction (#4087). The registry re-checks the task against that config, does nothing if
    /// it is still admitted or no longer registered, and otherwise refunds the whole remaining
    /// current-cycle fee and the whole deposit.
    ConfigUpdate = 1,
}

impl From<AutomationTaskRemovalReason> for u8 {
    fn from(value: AutomationTaskRemovalReason) -> Self {
        value as u8
    }
}

impl TryFrom<u8> for AutomationTaskRemovalReason {
    type Error = SupraExtensionError;
    fn try_from(value: u8) -> Result<Self, SupraExtensionError> {
        match value {
            0 => Ok(Self::Error),
            1 => Ok(Self::ConfigUpdate),
            _ => Err(SupraExtensionError::InvalidAutomationTaskRemovalReasonValue(value)),
        }
    }
}

/// Action to be preformed automation registry record
///
/// Each variant wraps the `sol!`-generated call struct for one public AutomationRegistry facet
/// function verbatim (`processTasksCall`/`removeRegisteredTaskCall`).
///
/// Policy: once a facet function is released, its public signature is append-only for the
/// lifetime of that function - never change an existing parameter list, type, or ordering.
/// Implement any future feature or behavior change as a new facet function with its own selector
/// (and, on this Rust side, a new variant of this enum), not as an in-place edit to an existing
/// one. This is what lets the facets be redeployed independently of every downstream integration
/// already built against a released signature, without requiring any of them to coordinate a
/// simultaneous upgrade to stay compatible.
///
/// This matters even for downstreams with no visibility into this crate at all: a consumer that
/// persists this enum via a positional, untagged encoding (e.g. BCS) can safely observe a new
/// variant being appended, but has no way to detect a field added to, removed from, or reordered
/// within an *existing* variant's wrapped struct - such a change would decode to a
/// valid-but-wrong value rather than failing loudly. Treating every released signature as
/// immutable is what makes that kind of downstream safe by construction, without it needing to
/// know or check anything about how the AutomationRegistry ABI evolves.
///
/// The policy binds from the first release that ships EVM automation. `removeRegisteredTask`
/// took its `_reason` and `_details` parameters in place before that release (#4087), when no
/// released node or persisted state carried the earlier signature. `processTasks` changed
/// `_taskIndexes` from `uint256[]` to `uint64[]` in place under the same condition (#4285);
/// state persisted with the earlier type is discarded with the devnet reset that ships it.
#[derive(Clone, Debug, PartialEq, Eq, Hash, EnumKind)]
#[enum_kind(AutomationRecordActionTag)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
pub enum AutomationRecordAction {
    /// Process the tasks during cycle transition.
    Process(processTasksCall),
    /// Remove the task with specified index for the reason provided by the runtime; the reason
    /// (an [`AutomationTaskRemovalReason`] as `u8`) selects the registry's refund policy.
    Remove(removeRegisteredTaskCall),
}

impl AutomationRecordAction {
    /// Crate process action with provided cycle index and list of task indexes to be processed.
    pub const fn process(cycle_index: u64, task_indexes: Vec<u64>) -> Self {
        Self::Process(processTasksCall {
            _cycleIndex: cycle_index,
            _taskIndexes: task_indexes,
        })
    }

    /// Creates a remove action for the task with the provided index in the provided cycle.
    ///
    /// `reason` selects the registry's refund policy (see [`AutomationTaskRemovalReason`]) and
    /// `details` is the human-readable description the registry records for an
    /// [`AutomationTaskRemovalReason::Error`] removal.
    pub fn remove(
        cycle_index: u64,
        task_index: u64,
        reason: AutomationTaskRemovalReason,
        details: String,
    ) -> Self {
        Self::Remove(removeRegisteredTaskCall {
            _cycleIndex: cycle_index,
            _taskIndex: task_index,
            _reason: reason.into(),
            _details: details,
        })
    }

    /// Converts to vector of task indexes to be handled by action.
    pub fn into_task_indexes(self) -> Vec<u64> {
        match self {
            AutomationRecordAction::Process(task) => task._taskIndexes,
            AutomationRecordAction::Remove(task) => vec![task._taskIndex],
        }
    }

    /// Number of tasks to be handled by action.
    pub const fn task_count(&self) -> usize {
        match self {
            AutomationRecordAction::Process(task) => task._taskIndexes.len(),
            AutomationRecordAction::Remove { .. } => 1,
        }
    }

    /// Flattens action to be single task if multiple tasks are configured to be processed.
    pub fn flatten(self) -> Vec<Self> {
        match self {
            AutomationRecordAction::Process(task) => {
                let cycle_index = task._cycleIndex;
                task._taskIndexes
                    .into_iter()
                    .map(|t| {
                        AutomationRecordAction::Process(processTasksCall {
                            _cycleIndex: cycle_index,
                            _taskIndexes: vec![t],
                        })
                    })
                    .collect()
            }
            AutomationRecordAction::Remove { .. } => vec![self],
        }
    }

    /// Returns minimum and maximum task indexes configured to be processed.
    pub fn task_range(&self) -> (u64, u64) {
        match self {
            AutomationRecordAction::Process(task) => (
                task._taskIndexes.iter().min().copied().unwrap_or(u64::MAX),
                task._taskIndexes.iter().max().copied().unwrap_or(u64::MAX),
            ),
            AutomationRecordAction::Remove(task) => (task._taskIndex, task._taskIndex),
        }
    }

    /// Converts into abi encoded bytes.
    pub fn into_bytes(self) -> Bytes {
        match self {
            AutomationRecordAction::Process(task) => task.abi_encode().into(),
            AutomationRecordAction::Remove(task) => task.abi_encode().into(),
        }
    }
}

/// Builder for [`AutomationRegistryRecord`]
#[derive(Clone, Debug)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
pub struct AutomationRecordBuilder {
    to: Address,
    block_height: Option<u64>,
    nonce: Option<u64>,
    gas_limit: Option<u64>,
    action: Option<AutomationRecordAction>,
}

#[allow(missing_docs)]
impl AutomationRecordBuilder {
    /// New builder with the target address as input.
    pub const fn new(to: Address) -> Self {
        Self {
            to,
            block_height: None,
            nonce: None,
            gas_limit: None,
            action: None,
        }
    }
    pub const fn with_block_height(mut self, block_height: u64) -> Self {
        self.block_height = Some(block_height);
        self
    }

    pub const fn with_nonce(mut self, nonce: u64) -> Self {
        self.nonce = Some(nonce);
        self
    }

    pub const fn with_gas_limit(mut self, gas_limit: u64) -> Self {
        self.gas_limit = Some(gas_limit);
        self
    }

    pub fn process_task_indexes(mut self, cycle_index: u64, task_indexes: Vec<u64>) -> Self {
        self.action = Some(AutomationRecordAction::process(cycle_index, task_indexes));
        self
    }

    pub fn remove_task(
        mut self,
        cycle_index: u64,
        task_index: u64,
        reason: AutomationTaskRemovalReason,
        details: String,
    ) -> Self {
        self.action = Some(AutomationRecordAction::remove(
            cycle_index,
            task_index,
            reason,
            details,
        ));
        self
    }

    /// Returns the action set on this builder so far, if any.
    pub const fn action(&self) -> &Option<AutomationRecordAction> {
        &self.action
    }

    pub fn build(self) -> Result<AutomationRegistryRecord, SupraExtensionError> {
        let Self {
            to,
            block_height,
            nonce,
            gas_limit,
            action,
        } = self;
        let block_height = value_or_error!(AutomationRecordBuilder, "block_height", block_height);
        let nonce = value_or_error!(AutomationRecordBuilder, "nonce", nonce);
        let gas_limit = value_or_error!(AutomationRecordBuilder, "gas_limit", gas_limit);
        let action = value_or_error!(AutomationRecordBuilder, "action", action);
        let input = action.into_bytes();

        Ok(AutomationRegistryRecord {
            block_height,
            nonce,
            gas_limit,
            to,
            input,
        })
    }

    pub fn task_count(&self) -> usize {
        self.action.as_ref().map(|a| a.task_count()).unwrap_or(0)
    }

    pub fn flatten(mut self) -> Vec<AutomationRecordBuilder> {
        let Some(action) = self.action.take() else {
            return vec![self];
        };
        let builder_base = self.clone();
        action
            .flatten()
            .into_iter()
            .map(|a| {
                let mut b = builder_base.clone();
                b.action = Some(a);
                b.nonce = None;
                b
            })
            .collect()
    }

    pub fn task_range(&self) -> (u64, u64) {
        self.action
            .as_ref()
            .map(|action| action.task_range())
            .unwrap_or_else(|| (u64::MAX, u64::MAX))
    }

    pub fn into_task_indexes(self) -> Vec<u64> {
        self.action
            .map(|action| action.into_task_indexes())
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy::primitives::address;
    use alloy_consensus::transaction::Transaction;
    use primitives::supra_constants::VM_SIGNER;

    /// `AutomationTaskRemovalReason` encodes `LibCommon.TaskRemovalReason` as its `uint8` value,
    /// so the two list the same variants in the same order (Entropy-Foundation/smr-moonshot#4923).
    #[test]
    fn removal_reason_mirrors_lib_common_task_removal_reason() {
        crate::solidity_enums::assert_mirrors_lib_common_enum(
            "TaskRemovalReason",
            &[
                ("ERROR", AutomationTaskRemovalReason::Error),
                ("CONFIG_UPDATE", AutomationTaskRemovalReason::ConfigUpdate),
            ],
        );
        // The encoding direction, which is what a removal record carries, agrees with decoding.
        assert_eq!(u8::from(AutomationTaskRemovalReason::Error), 0);
        assert_eq!(u8::from(AutomationTaskRemovalReason::ConfigUpdate), 1);
    }

    const REGISTRY_ADDR: Address = address!("0000000000000000000000000000000000001234");
    const CHAIN_ID: ChainId = 6;
    const BLOCK_HEIGHT: u64 = 100;
    const NONCE: u64 = 3;
    const GAS_LIMIT: u64 = 500_000;
    const CYCLE_INDEX: u64 = 42;

    fn get_process_tasks_payload(_cycle_index: u64, _task_indexes: Vec<u64>) -> Bytes {
        let process_task_call = processTasksCall {
            _cycleIndex: _cycle_index,
            _taskIndexes: _task_indexes,
        };
        Bytes::from(process_task_call.abi_encode())
    }

    /// A record carrying `input` as its calldata. [`AutomationRecordBuilder`] encodes the calldata
    /// from an [`AutomationRecordAction`], so it cannot produce the malformed inputs the decoding
    /// tests below need.
    fn record_with_input(input: Bytes) -> AutomationRegistryRecord {
        AutomationRegistryRecord {
            block_height: BLOCK_HEIGHT,
            nonce: NONCE,
            gas_limit: GAS_LIMIT,
            to: REGISTRY_ADDR,
            input,
        }
    }

    fn base_builder() -> AutomationRecordBuilder {
        AutomationRecordBuilder::new(REGISTRY_ADDR)
            .with_block_height(BLOCK_HEIGHT)
            .with_nonce(NONCE)
            .with_gas_limit(GAS_LIMIT)
    }

    // ── Builder: successful builds ────────────────────────────────────────────

    #[test]
    fn build_process_record_sets_all_fields() {
        let record = base_builder()
            .process_task_indexes(CYCLE_INDEX, vec![1, 2, 3])
            .build()
            .unwrap();

        assert_eq!(record.block_height(), BLOCK_HEIGHT);
        assert_eq!(record.nonce, NONCE);
        assert_eq!(record.gas_limit, GAS_LIMIT);
        assert_eq!(record.target(), REGISTRY_ADDR);
        assert!(!record.input.is_empty());
    }

    #[test]
    fn build_remove_record_sets_all_fields() {
        let record = base_builder()
            .remove_task(
                CYCLE_INDEX,
                7,
                AutomationTaskRemovalReason::Error,
                "expired".to_string(),
            )
            .build()
            .unwrap();

        assert_eq!(record.block_height(), BLOCK_HEIGHT);
        assert_eq!(record.nonce, NONCE);
        assert_eq!(record.gas_limit, GAS_LIMIT);
        assert_eq!(record.target(), REGISTRY_ADDR);
        assert!(!record.input.is_empty());
    }

    #[test]
    fn build_process_record_with_empty_task_list() {
        let record = base_builder()
            .process_task_indexes(CYCLE_INDEX, vec![])
            .build()
            .unwrap();
        assert!(!record.input.is_empty()); // selector + ABI-encoded empty array still produces bytes
    }

    // ── Builder: missing mandatory field errors ───────────────────────────────

    #[test]
    fn build_missing_block_height_returns_error() {
        let err = AutomationRecordBuilder::new(REGISTRY_ADDR)
            .with_nonce(NONCE)
            .with_gas_limit(GAS_LIMIT)
            .process_task_indexes(CYCLE_INDEX, vec![1])
            .build()
            .unwrap_err();
        assert!(
            matches!(err, SupraExtensionError::MissingBuilderValue(_, ref f) if f == "block_height")
        );
    }

    #[test]
    fn build_missing_nonce_returns_error() {
        let err = AutomationRecordBuilder::new(REGISTRY_ADDR)
            .with_block_height(BLOCK_HEIGHT)
            .with_gas_limit(GAS_LIMIT)
            .process_task_indexes(CYCLE_INDEX, vec![1])
            .build()
            .unwrap_err();
        assert!(matches!(err, SupraExtensionError::MissingBuilderValue(_, ref f) if f == "nonce"));
    }

    #[test]
    fn build_missing_gas_limit_returns_error() {
        let err = AutomationRecordBuilder::new(REGISTRY_ADDR)
            .with_block_height(BLOCK_HEIGHT)
            .with_nonce(NONCE)
            .process_task_indexes(CYCLE_INDEX, vec![1])
            .build()
            .unwrap_err();
        assert!(
            matches!(err, SupraExtensionError::MissingBuilderValue(_, ref f) if f == "gas_limit")
        );
    }

    #[test]
    fn build_missing_action_returns_error() {
        let err = AutomationRecordBuilder::new(REGISTRY_ADDR)
            .with_block_height(BLOCK_HEIGHT)
            .with_nonce(NONCE)
            .with_gas_limit(GAS_LIMIT)
            .build()
            .unwrap_err();
        assert!(matches!(err, SupraExtensionError::MissingBuilderValue(_, ref f) if f == "action"));
    }

    // ── Serde forms ───────────────────────────────────────────────────────────

    /// Fixes the serde forms of an [`AutomationRegistryRecord`], over which the node hashes it: the
    /// kept fields, in order, and no others. JSON fixes the names and the hex forms, and bincode
    /// the form of a serializer that is not human-readable, as BCS is.
    #[cfg(feature = "serde")]
    #[test]
    fn serde_forms_are_fixed() {
        let record = record_with_input(Bytes::from_static(&[0xde, 0xad, 0xbe, 0xef]));

        let json = concat!(
            r#"{"blockHeight":100,"#,
            r#""nonce":"0x3","#,
            r#""gas":"0x7a120","#,
            r#""to":"0x0000000000000000000000000000000000001234","#,
            r#""input":"0xdeadbeef"}"#,
        );
        assert_eq!(serde_json::to_string(&record).unwrap(), json);
        assert_eq!(
            serde_json::from_str::<AutomationRegistryRecord>(json).unwrap(),
            record
        );

        let config = bincode::config::standard();
        let binary = bincode::serde::encode_to_vec(&record, config).unwrap();
        let expected_binary = concat!(
            "64",
            "080000000000000003",
            "08000000000007a120",
            "140000000000000000000000000000000000001234",
            "04deadbeef",
        );
        assert_eq!(alloy::hex::encode(&binary), expected_binary);
        let (decoded, _) =
            bincode::serde::decode_from_slice::<AutomationRegistryRecord, _>(&binary, config)
                .unwrap();
        assert_eq!(decoded, record);
    }

    // ── Execution environment ─────────────────────────────────────────────────

    /// The environment is a gasless call of the target with the record's input by the VM signer, on
    /// the chain the executor names.
    #[test]
    fn tx_env_calls_the_registry_from_the_vm_signer() {
        let tx_hash = B256::repeat_byte(0xcd);
        let env = base_builder()
            .process_task_indexes(CYCLE_INDEX, vec![1, 2])
            .build()
            .unwrap()
            .tx_env(CHAIN_ID, tx_hash);

        let expected = TxEnv {
            tx_type: TransactionType::Eip2930 as u8,
            caller: VM_SIGNER,
            gas_limit: GAS_LIMIT,
            gas_price: 0,
            kind: TxKind::Call(REGISTRY_ADDR),
            value: U256::ZERO,
            data: get_process_tasks_payload(CYCLE_INDEX, vec![1, 2]),
            nonce: NONCE,
            chain_id: Some(CHAIN_ID),
            gas_priority_fee: None,
            tx_hash,
            ..Default::default()
        };
        assert_eq!(env, expected);
    }

    // ── Transaction trait impl ────────────────────────────────────────────────

    #[test]
    fn transaction_trait_field_accessors() {
        let record = base_builder()
            .process_task_indexes(CYCLE_INDEX, vec![5])
            .build()
            .unwrap();

        assert_eq!(record.chain_id(), None);
        assert_eq!(record.nonce(), NONCE);
        assert_eq!(record.gas_limit(), GAS_LIMIT);
        assert_eq!(record.gas_price(), Some(0));
        assert_eq!(record.max_fee_per_gas(), 0);
        assert_eq!(record.max_priority_fee_per_gas(), None);
        // Runs at any base fee, so the tip is zero rather than `None`.
        assert_eq!(record.effective_tip_per_gas(0), Some(0));
        assert_eq!(record.effective_tip_per_gas(9_999), Some(0));
        assert_eq!(record.max_fee_per_blob_gas(), None);
        assert_eq!(record.priority_fee_or_price(), 0);
        assert_eq!(record.effective_gas_price(None), 0);
        assert_eq!(record.effective_gas_price(Some(100)), 0);
        assert!(!record.is_dynamic_fee());
        assert_eq!(record.ty(), TransactionType::Eip2930 as u8);
        assert_eq!(record.kind(), TxKind::Call(REGISTRY_ADDR));
        assert!(!record.is_create());
        assert_eq!(record.value(), U256::ZERO);
        assert_eq!(record.access_list(), None);
        assert_eq!(record.blob_versioned_hashes(), None);
        assert_eq!(record.authorization_list(), None);
    }

    #[test]
    fn transaction_input_matches_built_payload() {
        let task_indexes = vec![10u64, 20];
        let record = base_builder()
            .process_task_indexes(CYCLE_INDEX, task_indexes.clone())
            .build()
            .unwrap();

        let expected = get_process_tasks_payload(CYCLE_INDEX, task_indexes);
        assert_eq!(record.input(), &expected);
    }

    // ── try_convert_to_action ─────────────────────────────────────────────────

    #[test]
    fn convert_process_input_roundtrips() {
        let task_indexes = vec![1u64, 2, 3];
        let record = base_builder()
            .process_task_indexes(CYCLE_INDEX, task_indexes.clone())
            .build()
            .unwrap();

        let action = record.try_convert_to_action().unwrap();
        let AutomationRecordAction::Process(process) = action else {
            panic!("Expected Process action, got {action:?}");
        };
        assert_eq!(process._cycleIndex, CYCLE_INDEX);
        assert_eq!(process._taskIndexes, task_indexes);
    }

    #[test]
    fn convert_remove_input_roundtrips() {
        let record = base_builder()
            .remove_task(
                CYCLE_INDEX,
                99,
                AutomationTaskRemovalReason::Error,
                "bad task".to_string(),
            )
            .build()
            .unwrap();

        let action = record.try_convert_to_action().unwrap();
        let AutomationRecordAction::Remove(remove) = action else {
            panic!("Expected Remove action, got {action:?}");
        };
        assert_eq!(remove._cycleIndex, CYCLE_INDEX);
        assert_eq!(remove._taskIndex, 99);
        assert_eq!(remove._reason, u8::from(AutomationTaskRemovalReason::Error));
        assert_eq!(remove._details, "bad task".to_string());
    }

    #[test]
    fn convert_gas_config_update_remove_input_roundtrips() {
        let record = base_builder()
            .remove_task(
                CYCLE_INDEX,
                12,
                AutomationTaskRemovalReason::ConfigUpdate,
                "max gas amount 200000 above the cap 100000".to_string(),
            )
            .build()
            .unwrap();

        let action = record.try_convert_to_action().unwrap();
        let AutomationRecordAction::Remove(remove) = action else {
            panic!("Expected Remove action, got {action:?}");
        };
        assert_eq!(remove._taskIndex, 12);
        assert_eq!(
            AutomationTaskRemovalReason::try_from(remove._reason).unwrap(),
            AutomationTaskRemovalReason::ConfigUpdate
        );
        assert_eq!(
            remove._details,
            "max gas amount 200000 above the cap 100000".to_string()
        );
        assert_eq!(
            record.try_get_action_tag().unwrap(),
            AutomationRecordActionTag::Remove
        );
    }

    /// The registry's `LibCommon.TaskRemovalReason` is a `uint8` on the wire, with `ERROR = 0` and
    /// `CONFIG_UPDATE = 1`.
    #[test]
    fn removal_reasons_match_the_registry_enum() {
        assert_eq!(u8::from(AutomationTaskRemovalReason::Error), 0);
        assert_eq!(u8::from(AutomationTaskRemovalReason::ConfigUpdate), 1);
        assert_eq!(
            AutomationTaskRemovalReason::try_from(0).unwrap(),
            AutomationTaskRemovalReason::Error
        );
        assert_eq!(
            AutomationTaskRemovalReason::try_from(1).unwrap(),
            AutomationTaskRemovalReason::ConfigUpdate
        );
    }

    #[test]
    fn an_unknown_removal_reason_value_is_refused() {
        assert!(matches!(
            AutomationTaskRemovalReason::try_from(2),
            Err(SupraExtensionError::InvalidAutomationTaskRemovalReasonValue(2))
        ));
    }

    /// The node encodes removal records with this selector, and the registry's CoreFacet test
    /// `testRemoveRegisteredTaskSelectorIsPinned` pins the same signature.
    #[test]
    fn remove_registered_task_selector_is_pinned() {
        assert_eq!(
            removeRegisteredTaskCall::SIGNATURE,
            "removeRegisteredTask(uint64,uint64,uint8,string)"
        );
        assert_eq!(removeRegisteredTaskCall::SELECTOR, [0x25, 0x6e, 0x4e, 0x4d]);
    }

    /// The node encodes cycle-transition records with this selector and decodes persisted ones
    /// by it, and the registry's test `testProcessTasksSelectorIsPinned` pins the same
    /// signature. Task indexes are uint64 (#4285). getActiveTaskIds keeps its selector; its
    /// return type is uint64[].
    #[test]
    fn process_tasks_and_get_active_task_ids_selectors_are_pinned() {
        assert_eq!(processTasksCall::SIGNATURE, "processTasks(uint64,uint64[])");
        assert_eq!(processTasksCall::SELECTOR, [0x7f, 0x69, 0xc3, 0x5c]);
        assert_eq!(crate::getActiveTaskIdsCall::SIGNATURE, "getActiveTaskIds()");
        assert_eq!(
            crate::getActiveTaskIdsCall::SELECTOR,
            [0x23, 0x21, 0xcc, 0xa3]
        );
    }

    #[test]
    fn convert_empty_input_returns_error() {
        let record = record_with_input(Bytes::default());
        assert!(matches!(
            record.try_convert_to_action(),
            Err(SupraExtensionError::InvalidAutomationRecord(_))
        ));
    }

    #[test]
    fn convert_short_input_returns_error() {
        let record = record_with_input(Bytes::from(vec![0xAB, 0xCD]));
        assert!(matches!(
            record.try_convert_to_action(),
            Err(SupraExtensionError::InvalidAutomationRecord(_))
        ));
    }

    #[test]
    fn convert_unknown_selector_returns_error() {
        let record = record_with_input(Bytes::from(vec![0xDE, 0xAD, 0xBE, 0xEF, 0x00]));
        assert!(matches!(
            record.try_convert_to_action(),
            Err(SupraExtensionError::InvalidAutomationRecord(_))
        ));
    }

    // ── try_get_action_tag ────────────────────────────────────────────────────

    #[test]
    fn get_action_tag_process() {
        let record = base_builder()
            .process_task_indexes(CYCLE_INDEX, vec![1])
            .build()
            .unwrap();
        assert_eq!(
            record.try_get_action_tag().unwrap(),
            AutomationRecordActionTag::Process
        );
    }

    #[test]
    fn get_action_tag_remove() {
        let record = base_builder()
            .remove_task(
                CYCLE_INDEX,
                5,
                AutomationTaskRemovalReason::Error,
                "reason".to_string(),
            )
            .build()
            .unwrap();
        assert_eq!(
            record.try_get_action_tag().unwrap(),
            AutomationRecordActionTag::Remove
        );
    }

    #[test]
    fn get_action_tag_empty_input_returns_error() {
        let record = record_with_input(Bytes::default());
        assert!(matches!(
            record.try_get_action_tag(),
            Err(SupraExtensionError::InvalidAutomationRecord(_))
        ));
    }

    #[test]
    fn get_action_tag_unknown_selector_returns_error() {
        let record = record_with_input(Bytes::from(vec![0xFF, 0xFF, 0xFF, 0xFF]));
        assert!(matches!(
            record.try_get_action_tag(),
            Err(SupraExtensionError::InvalidAutomationRecord(_))
        ));
    }

    // ── AutomationRecordAction methods ────────────────────────────────────────

    #[test]
    fn action_into_task_indexes_process() {
        let action = AutomationRecordAction::Process(processTasksCall {
            _cycleIndex: 0,
            _taskIndexes: vec![10, 20, 30],
        });
        assert_eq!(action.into_task_indexes(), vec![10, 20, 30]);
    }

    #[test]
    fn action_into_task_indexes_remove() {
        let action = AutomationRecordAction::Remove(removeRegisteredTaskCall {
            _taskIndex: 7,
            _reason: AutomationTaskRemovalReason::Error.into(),
            _details: String::new(),
            _cycleIndex: 8,
        });
        assert_eq!(action.into_task_indexes(), vec![7]);
    }

    #[test]
    fn action_task_count() {
        let action = AutomationRecordAction::Process(processTasksCall {
            _cycleIndex: 0,
            _taskIndexes: vec![10, 20, 30],
        });
        assert_eq!(action.task_count(), 3);

        let action = AutomationRecordAction::Process(processTasksCall {
            _cycleIndex: 0,
            _taskIndexes: vec![],
        });
        assert_eq!(action.task_count(), 0);
        assert_eq!(
            AutomationRecordAction::Remove(removeRegisteredTaskCall {
                _cycleIndex: 4,
                _taskIndex: 2,
                _reason: AutomationTaskRemovalReason::Error.into(),
                _details: "".to_string(),
            })
            .task_count(),
            1
        );
    }

    #[test]
    fn action_flatten_process_produces_single_task_actions() {
        let action = AutomationRecordAction::Process(processTasksCall {
            _cycleIndex: 2,
            _taskIndexes: vec![1, 2, 3],
        });
        let flat = action.flatten();
        assert_eq!(flat.len(), 3);
        flat.into_iter().enumerate().for_each(|(idx, item)| {
            let AutomationRecordAction::Process(process) = item else {
                panic!("Expected Process action, got {item:?}");
            };
            assert_eq!(process._cycleIndex, 2);
            assert_eq!(process._taskIndexes, vec![idx as u64 + 1]);
        });
    }

    #[test]
    fn action_flatten_remove_stays_single() {
        let action = AutomationRecordAction::Remove(removeRegisteredTaskCall {
            _taskIndex: 5,
            _reason: AutomationTaskRemovalReason::Error.into(),
            _details: "x".to_string(),
            _cycleIndex: 7,
        });
        let flat = action.clone().flatten();
        assert_eq!(flat.len(), 1);
        assert_eq!(flat[0], action);
    }

    #[test]
    fn action_task_range_process() {
        let action = AutomationRecordAction::Process(processTasksCall {
            _cycleIndex: 0,
            _taskIndexes: vec![3, 1, 4, 5],
        });
        assert_eq!(action.task_range(), (1, 5));
    }

    #[test]
    fn action_task_range_empty_process_returns_max() {
        let action = AutomationRecordAction::Process(processTasksCall {
            _cycleIndex: 0,
            _taskIndexes: vec![],
        });
        assert_eq!(action.task_range(), (u64::MAX, u64::MAX));
    }

    #[test]
    fn action_task_range_remove() {
        let action = AutomationRecordAction::Remove(removeRegisteredTaskCall {
            _taskIndex: 42,
            _reason: AutomationTaskRemovalReason::Error.into(),
            _details: String::new(),
            _cycleIndex: 3,
        });
        assert_eq!(action.task_range(), (42, 42));
    }

    // ── AutomationRecordBuilder utility methods ───────────────────────────────

    #[test]
    fn builder_task_count_no_action() {
        let builder = AutomationRecordBuilder::new(REGISTRY_ADDR);
        assert_eq!(builder.task_count(), 0);
    }

    #[test]
    fn builder_task_count_with_action() {
        let builder = base_builder().process_task_indexes(CYCLE_INDEX, vec![1, 2, 3]);
        assert_eq!(builder.task_count(), 3);
    }

    #[test]
    fn builder_task_range_no_action() {
        let builder = AutomationRecordBuilder::new(REGISTRY_ADDR);
        assert_eq!(builder.task_range(), (u64::MAX, u64::MAX));
    }

    #[test]
    fn builder_task_range_with_action() {
        let builder = base_builder().process_task_indexes(CYCLE_INDEX, vec![5, 2, 8]);
        assert_eq!(builder.task_range(), (2, 8));
    }

    #[test]
    fn builder_into_task_indexes() {
        let builder = base_builder().process_task_indexes(CYCLE_INDEX, vec![7, 8, 9]);
        assert_eq!(builder.into_task_indexes(), vec![7, 8, 9]);
    }

    #[test]
    fn builder_into_task_indexes_no_action() {
        let builder = AutomationRecordBuilder::new(REGISTRY_ADDR);
        assert_eq!(builder.into_task_indexes(), Vec::<u64>::new());
    }

    #[test]
    fn builder_flatten_clears_nonce_on_each_part() {
        let builder = base_builder().process_task_indexes(CYCLE_INDEX, vec![1, 2, 3]);
        let parts = builder.flatten();
        assert_eq!(parts.len(), 3);
        for part in &parts {
            assert!(part.action.is_some());
            assert!(part.nonce.is_none(), "nonce must be cleared after flatten");
        }
    }

    #[test]
    fn builder_flatten_remove_is_single_and_keeps_nonce_cleared() {
        let builder = base_builder().remove_task(
            CYCLE_INDEX,
            10,
            AutomationTaskRemovalReason::Error,
            "r".to_string(),
        );
        let parts = builder.flatten();
        assert_eq!(parts.len(), 1);
        assert!(parts[0].nonce.is_none());
    }

    #[test]
    fn builder_flatten_no_action_returns_self() {
        let builder = base_builder();
        let parts = builder.flatten();
        assert_eq!(parts.len(), 1);
    }
}
