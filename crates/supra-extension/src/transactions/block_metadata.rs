//! Definition of the block metadata transaction which will be executed for every block
//! to aid block based checks to assist chain regular operations

use crate::blockPrologueCall;
use crate::errors::SupraExtensionError;
use crate::transactions::{fixed_price_effective_tip, vm_signer_tx_env};
use crate::value_or_error;
use alloy::primitives::{Address, Bytes, ChainId, B256, U256};
use alloy_consensus::transaction::Transaction;
use alloy_eips::eip2718::Typed2718;
use alloy_sol_types::SolCall;
use context::transaction::{AccessList, SignedAuthorization};
use context::{TransactionType, TxEnv};
use primitives::eip7825::TX_GAS_LIMIT_CAP;
use primitives::hardfork::SpecId;
use primitives::TxKind;

/// Gas limit of every block-metadata transaction, [`Transaction::gas_limit`] of [`BlockMetadata`]: EIP-7825's
/// per-transaction gas cap, 2^24.
///
/// `BlockMeta`'s registration checks budget against it (`BlockMeta.BLOCK_METADATA_GAS_LIMIT`), keeping the entries'
/// gas limits and `blockPrologue()`'s own cost within it, so that `blockPrologue()` completes within this limit
/// (Entropy-Foundation/smr-moonshot#5339).
///
/// That holds while this limit is at least `BlockMeta.BLOCK_METADATA_GAS_LIMIT`. The two are equal. A change to the
/// limit that is not made at one block ships this constant first when raising it and `BlockMeta`'s when lowering it,
/// and replay of earlier blocks selects this constant by height, feature flag or EVM spec.
///
/// The limit bounds the time `blockPrologue()` adds to a block when a registered hook is misconfigured. A hook that
/// reads only state it touches in every block and spends the whole single-entry budget, 16,228,524 gas, took at most
/// about 0.76 s, whatever operations or precompiles it spent the gas on: the medians of smr-moonshot's
/// `consensus/execution/benches/block_prologue_time.rs` on an Intel Xeon Platinum 8358 with 16 vCPUs, release build,
/// Osaka, on 2026-12-02 (Entropy-Foundation/smr-moonshot#5366).
/// `BlockMeta`'s owner registers only hooks that are tested and that read only state they touch in every block
/// (`BlockMeta.register`), and a slowdown of 2 to 3 s per block while a misconfigured hook is corrected is
/// tolerated, so the limit is not derived from a per-block time budget.
pub const DEFAULT_BLOCK_METADATA_GAS_LIMIT: u64 = TX_GAS_LIMIT_CAP;

/// The EVM specs under whose gas schedules `BlockMeta.ENTRY_GAS_RESERVE` and
/// `BlockMeta.PROLOGUE_GAS_RESERVE` were measured, and which `crates/ee-tests/src/block_prologue_gas.rs`
/// runs `blockPrologue()` under. The reserves bound `blockPrologue()`'s own gas only under these
/// specs (Entropy-Foundation/smr-moonshot#5339).
///
/// Adding a spec to this list is re-measuring under it: run that test with the spec added, and
/// raise the reserves in `BlockMeta` if its figures no longer fit them. smr-moonshot checks that
/// every spec its on-chain spec codes admit is on this list.
pub const BLOCK_PROLOGUE_GAS_MEASURED_SPECS: &[SpecId] = &[SpecId::PRAGUE, SpecId::OSAKA];

/// Call data of every block-metadata transaction: that of `BlockMeta.blockPrologue()`, which takes
/// no arguments, so it is the function's selector.
static BLOCK_PROLOGUE_CALL_DATA: Bytes = Bytes::from_static(&blockPrologueCall::SELECTOR);

/// EVM system transaction generated based on the block sent for execution.
/// Will trigger `BlockMeta::block_prologue` supra-evm SC API execution to meet
/// other `supra-evm` SC checks requiring per-block execution.
///
/// It carries only what differs between blocks. Its sender is always
/// [`VM_SIGNER`](primitives::supra_constants::VM_SIGNER) and its call data always that of
/// `blockPrologue()`. The block's timestamp is not a field: `block_hash` identifies the block, and
/// the `TIMESTAMP` opcode returns the timestamp of the block environment.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
#[cfg_attr(feature = "serde", serde(rename_all = "camelCase"))]
pub struct BlockMetadata {
    /// A height of the block based on which this transaction is created
    #[cfg_attr(feature = "serde", serde(with = "alloy_serde::quantity"))]
    height: u64,
    /// Hash of the block being executed
    block_hash: B256,
    /// The 160-bit address of the message call’s recipient
    #[cfg_attr(feature = "serde", serde(default))]
    to: Address,
    /// Gas limit of the block, the value the `GASLIMIT` opcode returns while the block executes.
    #[cfg_attr(feature = "serde", serde(with = "alloy_serde::quantity"))]
    block_gas_limit: u64,
    /// Base fee per gas of the block, the value the `BASEFEE` opcode returns while the block
    /// executes and the lowest gas price its EVM transactions pay.
    #[cfg_attr(feature = "serde", serde(with = "alloy_serde::quantity"))]
    base_fee_per_gas: u64,
}

/// Read access to the fields of the transaction.
impl BlockMetadata {
    /// Address the transaction calls. [`Transaction::kind`] reports it as [`TxKind::Call`], and
    /// [`Transaction::to`] as `Some`.
    #[inline]
    pub const fn target(&self) -> Address {
        self.to
    }

    /// Height of the block the transaction was built for. [`Transaction::nonce`] reports the same
    /// value.
    #[inline]
    pub const fn height(&self) -> u64 {
        self.height
    }

    /// Hash of the block the transaction was built for.
    #[inline]
    pub const fn block_hash(&self) -> B256 {
        self.block_hash
    }

    /// Gas limit of the block, the value the `GASLIMIT` opcode returns while the block executes.
    #[inline]
    pub const fn block_gas_limit(&self) -> u64 {
        self.block_gas_limit
    }

    /// Base fee per gas of the block, the value the `BASEFEE` opcode returns while the block
    /// executes.
    #[inline]
    pub const fn base_fee_per_gas(&self) -> u64 {
        self.base_fee_per_gas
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
}

impl Transaction for BlockMetadata {
    /// `None`: the transaction does not carry a chain id. The executor supplies its own; see
    /// [`Self::tx_env`].
    #[inline]
    fn chain_id(&self) -> Option<ChainId> {
        None
    }

    #[inline]
    fn nonce(&self) -> u64 {
        self.height
    }

    /// [`DEFAULT_BLOCK_METADATA_GAS_LIMIT`] for every block-metadata transaction.
    #[inline]
    fn gas_limit(&self) -> u64 {
        DEFAULT_BLOCK_METADATA_GAS_LIMIT
    }

    /// `Some(0)`: a block-metadata transaction is a gasless system transaction with a fixed price of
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

    /// The call data of `BlockMeta.blockPrologue()` for every block-metadata transaction.
    #[inline]
    fn input(&self) -> &Bytes {
        &BLOCK_PROLOGUE_CALL_DATA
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
impl Typed2718 for BlockMetadata {
    /// EIP-2930, the fixed-price type; see [`Transaction::gas_price`] on this type.
    fn ty(&self) -> u8 {
        TransactionType::Eip2930 as u8
    }
}

/// Builder for [`BlockMetadata`] transaction.
/// All properties are mandatory.
#[derive(Clone, Debug, Default)]
pub struct BlockMetadataBuilder {
    to: Address,
    height: Option<u64>,
    block_hash: Option<B256>,
    block_gas_limit: Option<u64>,
    base_fee_per_gas: Option<u64>,
}

#[allow(missing_docs)]
impl BlockMetadataBuilder {
    pub const fn new(to: Address) -> Self {
        Self {
            to,
            height: None,
            block_hash: None,
            block_gas_limit: None,
            base_fee_per_gas: None,
        }
    }

    /// Address this transaction was built to target, i.e. the `BlockMeta` contract address.
    pub const fn to(&self) -> Address {
        self.to
    }

    pub const fn height(mut self, height: u64) -> Self {
        self.height = Some(height);
        self
    }

    pub const fn block_hash(mut self, block_hash: B256) -> Self {
        self.block_hash = Some(block_hash);
        self
    }

    pub const fn block_gas_limit(mut self, block_gas_limit: u64) -> Self {
        self.block_gas_limit = Some(block_gas_limit);
        self
    }

    pub const fn base_fee_per_gas(mut self, base_fee_per_gas: u64) -> Self {
        self.base_fee_per_gas = Some(base_fee_per_gas);
        self
    }

    pub fn build(self) -> Result<BlockMetadata, SupraExtensionError> {
        let Self {
            to,
            height,
            block_hash,
            block_gas_limit,
            base_fee_per_gas,
        } = self;
        let height = value_or_error!(BlockMetadataBuilder, "height", height);
        let block_hash = value_or_error!(BlockMetadataBuilder, "block_hash", block_hash);
        let block_gas_limit =
            value_or_error!(BlockMetadataBuilder, "block_gas_limit", block_gas_limit);
        let base_fee_per_gas =
            value_or_error!(BlockMetadataBuilder, "base_fee_per_gas", base_fee_per_gas);

        Ok(BlockMetadata {
            height,
            block_hash,
            to,
            block_gas_limit,
            base_fee_per_gas,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::errors::SupraExtensionError;
    use alloy::primitives::{address, b256, Address, B256, U256};
    use alloy_consensus::transaction::Transaction;
    use alloy_eips::eip2718::Typed2718;
    use primitives::supra_constants::VM_SIGNER;

    const REGISTRY: Address = address!("1111111111111111111111111111111111111111");
    const CHAIN_ID: u64 = 6;
    const HEIGHT: u64 = 42;
    const BLOCK_HASH: B256 =
        b256!("abababababababababababababababababababababababababababababababab");
    const TX_HASH: B256 = b256!("cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd");
    const BLOCK_GAS_LIMIT: u64 = 500_000_000;
    const BASE_FEE_PER_GAS: u64 = 100_000_000_000;

    fn full_builder() -> BlockMetadataBuilder {
        BlockMetadataBuilder::new(REGISTRY)
            .height(HEIGHT)
            .block_hash(BLOCK_HASH)
            .block_gas_limit(BLOCK_GAS_LIMIT)
            .base_fee_per_gas(BASE_FEE_PER_GAS)
    }

    // ── Builder: successful build ─────────────────────────────────────────────

    #[test]
    fn build_sets_all_fields_correctly() {
        let meta = full_builder().build().unwrap();

        assert_eq!(meta.height(), HEIGHT);
        assert_eq!(meta.block_hash(), BLOCK_HASH);
        assert_eq!(meta.target(), REGISTRY);
        assert_eq!(meta.gas_limit(), DEFAULT_BLOCK_METADATA_GAS_LIMIT);
        assert_eq!(meta.block_gas_limit(), BLOCK_GAS_LIMIT);
        assert_eq!(meta.base_fee_per_gas(), BASE_FEE_PER_GAS);
    }

    #[test]
    fn builder_to_returns_target_address() {
        assert_eq!(BlockMetadataBuilder::new(REGISTRY).to(), REGISTRY);
    }

    #[test]
    fn input_matches_block_prologue_abi_encoding() {
        let meta = full_builder().build().unwrap();
        assert_eq!(
            meta.input().as_ref(),
            blockPrologueCall.abi_encode().as_slice()
        );
    }

    // ── Builder: missing mandatory field errors ───────────────────────────────

    #[test]
    fn build_missing_mandatory_field_returns_error() {
        let without = |field: &str| {
            let mut builder = full_builder();
            match field {
                "height" => builder.height = None,
                "block_hash" => builder.block_hash = None,
                "block_gas_limit" => builder.block_gas_limit = None,
                "base_fee_per_gas" => builder.base_fee_per_gas = None,
                other => panic!("no mandatory field {other}"),
            }
            builder.build()
        };
        for field in [
            "height",
            "block_hash",
            "block_gas_limit",
            "base_fee_per_gas",
        ] {
            let err = without(field).unwrap_err();
            assert!(
                matches!(err, SupraExtensionError::MissingBuilderValue(_, ref f) if f == field),
                "{field}: {err:?}"
            );
        }
    }

    /// Fixes the serde forms of a fully populated [`BlockMetadata`]. smr-moonshot hashes the
    /// transaction over its BCS serialization through serde. BCS is not a dependency of this crate,
    /// so this test fixes two other serde forms:
    /// - JSON, a human-readable form, which fixes the field names and order and the hex forms of the
    ///   numeric fields;
    /// - bincode, a non-human-readable form as BCS is. `alloy_serde::quantity` serializes differently
    ///   for the two kinds of serializer, and `alloy_serde` leaves its non-human-readable form
    ///   unspecified.
    ///
    /// The test fails when a dependency upgrade (the revm 43 sync, smr-moonshot#4046, or a later
    /// one) changes either form, and with it possibly the bytes the transaction's hash covers.
    #[cfg(feature = "serde")]
    #[test]
    fn serde_forms_are_fixed() {
        let meta = full_builder().build().unwrap();

        let json = concat!(
            r#"{"height":"0x2a","#,
            r#""blockHash":"0xabababababababababababababababababababababababababababababababab","#,
            r#""to":"0x1111111111111111111111111111111111111111","#,
            r#""blockGasLimit":"0x1dcd6500","#,
            r#""baseFeePerGas":"0x174876e800"}"#,
        );
        assert_eq!(serde_json::to_string(&meta).unwrap(), json);
        assert_eq!(serde_json::from_str::<BlockMetadata>(json).unwrap(), meta);

        let config = bincode::config::standard();
        let binary = bincode::serde::encode_to_vec(&meta, config).unwrap();
        let expected_binary = concat!(
            "08000000000000002a",
            "20abababababababababababababababababababababababababababababababab",
            "141111111111111111111111111111111111111111",
            "08000000001dcd6500",
            "08000000174876e800",
        );
        assert_eq!(alloy::hex::encode(&binary), expected_binary);
        let (decoded, _) =
            bincode::serde::decode_from_slice::<BlockMetadata, _>(&binary, config).unwrap();
        assert_eq!(decoded, meta);
    }

    // ── Transaction trait impl ────────────────────────────────────────────────

    #[test]
    fn transaction_trait_field_accessors() {
        let meta = full_builder().build().unwrap();

        assert_eq!(meta.chain_id(), None);
        assert_eq!(meta.nonce(), HEIGHT); // nonce == height
        assert_eq!(meta.gas_limit(), DEFAULT_BLOCK_METADATA_GAS_LIMIT);
        assert_eq!(meta.gas_price(), Some(0));
        assert_eq!(meta.max_fee_per_gas(), 0);
        assert_eq!(meta.max_priority_fee_per_gas(), None);
        // Runs at any base fee, so the tip is zero rather than `None`.
        assert_eq!(meta.effective_tip_per_gas(0), Some(0));
        assert_eq!(meta.effective_tip_per_gas(9_999), Some(0));
        assert_eq!(meta.max_fee_per_blob_gas(), None);
        assert_eq!(meta.priority_fee_or_price(), 0);
        assert_eq!(meta.effective_gas_price(None), 0);
        assert_eq!(meta.effective_gas_price(Some(9_999)), 0);
        assert!(!meta.is_dynamic_fee());
        assert_eq!(meta.kind(), TxKind::Call(REGISTRY));
        assert!(!meta.is_create());
        assert_eq!(meta.value(), U256::ZERO);
        assert_eq!(meta.access_list(), None);
        assert_eq!(meta.blob_versioned_hashes(), None);
        assert_eq!(meta.authorization_list(), None);
        assert_eq!(meta.ty(), TransactionType::Eip2930 as u8);
    }

    // ── Execution environment ─────────────────────────────────────────────────

    /// The environment is a gasless call of `blockPrologue()` on the target by the VM signer, on
    /// the chain the executor names.
    #[test]
    fn tx_env_calls_block_prologue_from_the_vm_signer() {
        let env = full_builder().build().unwrap().tx_env(CHAIN_ID, TX_HASH);

        let expected = TxEnv {
            tx_type: TransactionType::Eip2930 as u8,
            caller: VM_SIGNER,
            gas_limit: DEFAULT_BLOCK_METADATA_GAS_LIMIT,
            gas_price: 0,
            kind: TxKind::Call(REGISTRY),
            value: U256::ZERO,
            data: Bytes::from(blockPrologueCall.abi_encode()),
            nonce: HEIGHT,
            chain_id: Some(CHAIN_ID),
            gas_priority_fee: None,
            tx_hash: TX_HASH,
            ..Default::default()
        };
        assert_eq!(env, expected);
    }
}
