//! Gas of `BlockMeta.blockPrologue()` under this fork's revm (Entropy-Foundation/smr-moonshot#5339).
//!
//! These tests deploy `BlockMeta` from the genesis transactions `supra_extension` generates, in
//! `ExecutionMode::Genesis`, register entries, and run `blockPrologue()` as the node runs the
//! block-metadata transaction: a `BlockMetadata` built by [`BlockMetadataBuilder`], whose gas limit
//! is [`DEFAULT_BLOCK_METADATA_GAS_LIMIT`], executed in `ExecutionMode::System` through
//! `Handler::validate_caller` and then `Handler::run_system_call`, with the mainnet instruction set
//! of each spec of [`BLOCK_PROLOGUE_GAS_MEASURED_SPECS`]. In release-profile builds the contract is the shipped genesis
//! bytecode: `supra_contracts` is compiled with the `production` Foundry profile only when Cargo's
//! profile is release.
//!
//! The block prologue gas cap is `MAX_BLOCK_PROLOGUE_GAS_CAP`, and the entries' gas limits and
//! reserves fill the budget `BlockMeta`'s registration checks allow at that cap exactly. Every
//! target is a cold EIP-7702-delegated account whose delegate is cold as well, and whose code
//! spends its whole gas limit but at most 22 gas and reverts with as much return data as the rest
//! pays for, or runs out of gas when its limit is too small for that. The tests state that, for one
//! entry, a few, the most entries the cap admits, and the most whose targets return more than
//! `MAX_LOGGED_RETURN_DATA` bytes:
//! - `blockPrologue()` succeeds and emits `CallFailed` for every entry, with the first
//!   `MAX_LOGGED_RETURN_DATA` bytes of its return data at most;
//! - every entry's call receives its whole gas limit;
//! - the gas `blockPrologue()` spends outside the entries' calls is within `PROLOGUE_GAS_RESERVE`
//!   plus `ENTRY_GAS_RESERVE` per entry.
//!
//! A change to the gas costs of the instructions `blockPrologue()` runs that the reserves do not
//! cover fails them. Run with `--nocapture` to print the measured gas.

use alloy_consensus::Transaction;
use alloy_sol_types::{sol, SolCall, SolEvent};
use revm::{
    bytecode::Bytecode,
    context::{Context, ContextSetters, ContextTr, TxEnv},
    context_interface::{
        cfg::ExecutionMode,
        result::{EVMError, ExecutionResult},
    },
    database::{CacheDB, EmptyDB},
    handler::{EthFrame, Handler, MainnetContext, MainnetEvm, MainnetHandler},
    inspector::InspectorHandler,
    interpreter::{interpreter::EthInterpreter, CallInputs, CallOutcome, CallScheme},
    primitives::{
        address, hardfork::SpecId, supra_constants::VM_SIGNER, Address, Bytes, TxKind, U256,
    },
    state::AccountInfo,
    DatabaseRef, ExecuteCommitEvm, ExecuteEvm, Inspector, MainBuilder, MainContext,
};
use rstest::rstest;
use std::convert::Infallible;
use supra_extension::{
    contracts::{
        configs::GenesisTransactionGeneratorConfig, generator::GenesisTransactionGenerator,
        transaction::GenesisTransactionTags,
    },
    transactions::block_metadata::{
        BlockMetadataBuilder, BLOCK_PROLOGUE_GAS_MEASURED_SPECS, DEFAULT_BLOCK_METADATA_GAS_LIMIT,
    },
};

sol! {
    /// The part of `BlockMeta`'s API these tests use.
    interface IBlockMeta {
        event CallFailed(address indexed targetContract, bytes4 indexed selector, bytes returndata);
        event CallSucceeded(address indexed targetContract, bytes4 indexed selector);
        function updateExecutionOrder(uint256[] calldata _executions) external;
        function totalGasAllocated() external view returns (uint64);
        function maxRegistrableGasLimit() external view returns (uint64);
        function transferOwnership(address newOwner) external;
        function acceptOwnership() external;
        function MAX_BLOCK_PROLOGUE_GAS_CAP() external view returns (uint64);
        function ENTRY_GAS_RESERVE() external view returns (uint64);
        function PROLOGUE_GAS_RESERVE() external view returns (uint64);
        function MAX_LOGGED_RETURN_DATA() external view returns (uint256);
    }

    /// The part of the foundation wallet's API a governance action goes through.
    interface IMultiSignatureWallet {
        function submitTransaction(address to, uint256 value, uint64 timeoutDuration, bytes data) external payable;
        function executeTransaction(uint256 txIndex, bytes32 contentHash) external returns (bytes memory);
        function getNextTransactionIndex() external view returns (uint256);
        function hashTransactionContent(address to, uint256 value, bytes data) external pure returns (bytes32);
    }
}

/// The single owner of the foundation wallet, with a threshold of one, so that a submission by this
/// account is also the confirmation that lets it execute.
const WALLET_OWNER: Address = address!("0x2000000000000000000000000000000000000001");
/// The account the foundation wallet hands `BlockMeta`'s ownership to, which registers the entries.
const OWNER: Address = address!("0x2000000000000000000000000000000000000002");
/// First of the entries' targets, EIP-7702-delegated accounts at consecutive addresses.
const FIRST_TARGET: u64 = 0x3000_0000;
/// First of the targets' delegates, contracts at consecutive addresses.
const FIRST_DELEGATE: u64 = 0x4000_0000;
/// Selector every entry is registered with. The targets' code does not read its calldata.
const ENTRY_SELECTOR: [u8; 4] = [0x12, 0x34, 0x56, 0x78];
/// Balance of each test account; ample for the transactions they send.
const FUNDS: u128 = 1_000_000_000_000_000_000_000;
/// Gas limit of the transactions that set the chain up, which the registration of the most entries
/// the cap admits needs.
const SETUP_GAS_LIMIT: u64 = 2_000_000_000;
/// Block timestamp the tests run at.
const TIMESTAMP: u64 = 1_700_000_000;
/// Governance timeout the wallet submissions use; within the wallet's default maximum.
const SUBMISSION_TIMEOUT_SECS: u64 = 3_600;

type Db = CacheDB<EmptyDB>;
type TestEvm = MainnetEvm<MainnetContext<Db>, EntryCalls>;
type TestError = EVMError<Infallible>;

/// Records, for the block-metadata transaction, the gas of the call it makes to `BlockMeta` and of
/// each call `BlockMeta` makes to an entry.
#[derive(Debug, Default)]
struct EntryCalls {
    /// The `BlockMeta` proxy, the caller of every entry's call.
    block_meta: Address,
    /// The gas each entry's call received and the gas it spent, in the order of the calls.
    entries: Vec<(u64, u64)>,
    /// The gas the transaction's call to `BlockMeta` spent.
    prologue_spent: Option<u64>,
}

impl EntryCalls {
    fn is_entry_call(&self, inputs: &CallInputs) -> bool {
        inputs.caller == self.block_meta && inputs.scheme == CallScheme::Call
    }

    fn is_prologue_call(&self, inputs: &CallInputs) -> bool {
        inputs.caller == VM_SIGNER
            && inputs.target_address == self.block_meta
            && inputs.scheme == CallScheme::Call
    }
}

impl<CTX> Inspector<CTX, EthInterpreter> for EntryCalls {
    fn call(&mut self, _context: &mut CTX, inputs: &mut CallInputs) -> Option<CallOutcome> {
        if self.is_entry_call(inputs) {
            self.entries.push((inputs.gas_limit, 0));
        }
        None
    }

    fn call_end(&mut self, _context: &mut CTX, inputs: &CallInputs, outcome: &mut CallOutcome) {
        let spent = outcome.result.gas.total_gas_spent();
        if self.is_entry_call(inputs) {
            self.entries
                .last_mut()
                .expect("call recorded the entry's call before it ended")
                .1 = spent;
        } else if self.is_prologue_call(inputs) {
            self.prologue_spent = Some(spent);
        }
    }
}

/// Memory expansion cost of `words` words of memory.
const fn memory_cost(words: u64) -> u64 {
    3 * words + words * words / 512
}

/// Gas the target code below spends before its burn loop's first comparison: `GAS`, `PUSH0`,
/// `MSTORE` with its first word of memory, `JUMPDEST`, `PUSH4` and `GAS`.
const SPENDER_PRELUDE_GAS: u64 = 2 + 2 + 3 + 3 + 1 + 3 + 2;
/// Gas the target code below spends from a comparison that leaves the loop to its `REVERT`,
/// excluding the memory expansion `REVERT` pays: `GT`, `PUSH1`, `JUMPI`, `PUSH4` and `PUSH0`.
const SPENDER_EXIT_GAS: u64 = 3 + 3 + 10 + 3 + 2;
/// Gas one iteration of the target code's burn loop spends.
const SPENDER_LOOP_GAS: u64 = 1 + 3 + 2 + 3 + 3 + 10;

/// An entry's target code and the number of bytes of return data it reverts with.
struct Spender {
    code: Bytes,
    return_size: usize,
}

/// The code of a target that, called with `gas_limit` gas, writes the gas it has left after its
/// first instruction to the first word of memory, burns gas in a loop and reverts with as many
/// words of memory as the rest pays for, leaving at most [`SPENDER_LOOP_GAS`] gas unspent. With
/// less than [`SPENDER_PRELUDE_GAS`] + [`SPENDER_EXIT_GAS`] it runs out of gas, which spends the
/// whole limit, and returns nothing.
///
/// ```text
/// 00 GAS PUSH0 MSTORE
/// 03 JUMPDEST PUSH4 <keep> GAS GT PUSH1 03 JUMPI   ; loop while gas left > keep
/// 0e PUSH4 <size> PUSH0 REVERT                    ; revert(0, size)
/// ```
fn spender(gas_limit: u64) -> Spender {
    // A comparison that leaves the loop reads at most `keep` and more than `keep` less one
    // iteration, so `keep` covers the exit, the revert's memory and one iteration.
    let available =
        gas_limit.saturating_sub(SPENDER_PRELUDE_GAS + SPENDER_EXIT_GAS + SPENDER_LOOP_GAS);
    // The most words the revert can pay for beyond the first, which MSTORE paid.
    let mut words = 1;
    while memory_cost(words + 1) - memory_cost(1) <= available {
        words += 1;
    }
    let revert_gas = memory_cost(words) - memory_cost(1);
    let keep = u32::try_from(revert_gas + SPENDER_EXIT_GAS + SPENDER_LOOP_GAS).expect("fits PUSH4");
    let size = u32::try_from(words * 32).expect("fits PUSH4");
    let mut code = vec![0x5a, 0x5f, 0x52, 0x5b, 0x63];
    code.extend_from_slice(&keep.to_be_bytes());
    code.extend_from_slice(&[0x5a, 0x11, 0x60, 0x03, 0x57, 0x63]);
    code.extend_from_slice(&size.to_be_bytes());
    code.extend_from_slice(&[0x5f, 0xfd]);
    let reverts = gas_limit >= SPENDER_PRELUDE_GAS + SPENDER_EXIT_GAS;
    Spender {
        code: Bytes::from(code),
        return_size: if reverts { size as usize } else { 0 },
    }
}

/// The `index`-th entry's target, an EIP-7702-delegated account.
fn target(index: u64) -> Address {
    Address::left_padding_from(&(FIRST_TARGET + index).to_be_bytes())
}

/// The `index`-th entry target's delegate, a contract.
fn delegate(index: u64) -> Address {
    Address::left_padding_from(&(FIRST_DELEGATE + index).to_be_bytes())
}

/// A `BlockMeta` execution entry: `[target(160) | selector(32) | gasLimit(64)]`.
fn pack_entry(target: Address, gas_limit: u64) -> U256 {
    (U256::from_be_slice(target.as_slice()) << 96)
        | (U256::from(u32::from_be_bytes(ENTRY_SELECTOR)) << 64)
        | U256::from(gas_limit)
}

/// A chain right after genesis, with the block prologue gas cap at `MAX_BLOCK_PROLOGUE_GAS_CAP`
/// and `BlockMeta` owned by [`OWNER`].
struct Chain {
    evm: TestEvm,
    block_meta: Address,
}

impl Chain {
    fn after_genesis(spec: SpecId) -> Self {
        let mut db = Db::default();
        for account in [WALLET_OWNER, OWNER] {
            db.insert_account_info(account, AccountInfo::from_balance(U256::from(FUNDS)));
        }
        let mut evm = Context::mainnet()
            .modify_cfg_chained(|cfg| {
                cfg.set_spec_and_mainnet_gas_params(spec);
                // The setup transactions exceed EIP-7825's per-transaction cap; the
                // block-metadata transaction runs at it.
                cfg.tx_gas_limit_cap = Some(u64::MAX);
            })
            .modify_block_chained(|block| {
                block.timestamp = U256::from(TIMESTAMP);
                block.gas_limit = u64::MAX;
            })
            .with_db(db)
            .build_mainnet_with_inspector(EntryCalls::default());

        let genesis = GenesisTransactionGenerator::default()
            .prepare_genesis_transactions(GenesisTransactionGeneratorConfig {
                foundation_owners: vec![WALLET_OWNER],
                foundation_threshold: 1,
                full_set: true,
                automation_config: None,
                block_prologue_gas_cap: DEFAULT_BLOCK_METADATA_GAS_LIMIT,
            })
            .expect("genesis transactions are generated");
        // The map is ordered by deployment rank, which is the order genesis sends them in.
        for (tag, txn) in &genesis {
            evm.ctx.cfg.execution_mode = ExecutionMode::Genesis;
            let result = evm
                .transact_commit(TxEnv {
                    caller: *txn.sender(),
                    nonce: *txn.nonce(),
                    kind: *txn.kind(),
                    data: Bytes::from(txn.data().clone()),
                    gas_limit: SETUP_GAS_LIMIT,
                    ..Default::default()
                })
                .unwrap_or_else(|e| panic!("genesis transaction {tag} is valid: {e:?}"));
            assert!(
                result.is_success(),
                "genesis transaction {tag} failed: {result:?}"
            );
        }
        let deployed_at = |tag: GenesisTransactionTags| -> Address {
            genesis
                .get(&tag)
                .and_then(|txn| *txn.deploy_address())
                .unwrap_or_else(|| panic!("genesis deploys {tag}"))
        };
        let block_meta = deployed_at(GenesisTransactionTags::BlockMetadata);
        let wallet = deployed_at(GenesisTransactionTags::FoundationWallet);
        evm.inspector.block_meta = block_meta;

        let mut chain = Self { evm, block_meta };
        chain.govern(
            wallet,
            IBlockMeta::transferOwnershipCall { newOwner: OWNER }.abi_encode(),
        );
        expect_success(chain.send(
            OWNER,
            block_meta,
            IBlockMeta::acceptOwnershipCall {}.abi_encode(),
        ));
        chain
    }

    /// Sends a `User` transaction calling `to` with `data` from `caller`, with the nonce read from
    /// the committed state, commits it and returns its result.
    fn send(&mut self, caller: Address, to: Address, data: Vec<u8>) -> ExecutionResult {
        self.evm.ctx.cfg.execution_mode = ExecutionMode::User;
        let nonce = self
            .evm
            .ctx
            .db()
            .basic_ref(caller)
            .expect("in-memory read")
            .map_or(0, |info| info.nonce);
        self.evm
            .transact_commit(TxEnv {
                caller,
                nonce,
                kind: TxKind::Call(to),
                data: Bytes::from(data),
                gas_limit: SETUP_GAS_LIMIT,
                ..Default::default()
            })
            .expect("the test transactions are valid")
    }

    /// Calls a view function of `BlockMeta` and decodes its return value, without committing.
    fn view<C: SolCall>(&mut self, call: C) -> C::Return {
        self.evm.ctx.cfg.execution_mode = ExecutionMode::User;
        let tx = TxEnv {
            caller: OWNER,
            nonce: self
                .evm
                .ctx
                .db()
                .basic_ref(OWNER)
                .expect("in-memory read")
                .map_or(0, |info| info.nonce),
            kind: TxKind::Call(self.block_meta),
            data: Bytes::from(call.abi_encode()),
            gas_limit: SETUP_GAS_LIMIT,
            ..Default::default()
        };
        let result = self
            .evm
            .transact(tx)
            .expect("the view call is a valid transaction")
            .result;
        C::abi_decode_returns(&expect_success(result)).expect("view output decodes")
    }

    /// Has the foundation wallet call `BlockMeta` with `data`: [`WALLET_OWNER`] submits the action,
    /// which also confirms it, and executes it.
    fn govern(&mut self, wallet: Address, data: Vec<u8>) {
        let block_meta = self.block_meta;
        let index = self.wallet_view(
            wallet,
            IMultiSignatureWallet::getNextTransactionIndexCall {},
        );
        let content_hash = self.wallet_view(
            wallet,
            IMultiSignatureWallet::hashTransactionContentCall {
                to: block_meta,
                value: U256::ZERO,
                data: data.clone().into(),
            },
        );
        expect_success(
            self.send(
                WALLET_OWNER,
                wallet,
                IMultiSignatureWallet::submitTransactionCall {
                    to: block_meta,
                    value: U256::ZERO,
                    timeoutDuration: SUBMISSION_TIMEOUT_SECS,
                    data: data.into(),
                }
                .abi_encode(),
            ),
        );
        expect_success(
            self.send(
                WALLET_OWNER,
                wallet,
                IMultiSignatureWallet::executeTransactionCall {
                    txIndex: index,
                    contentHash: content_hash,
                }
                .abi_encode(),
            ),
        );
    }

    fn wallet_view<C: SolCall>(&mut self, wallet: Address, call: C) -> C::Return {
        let block_meta = self.block_meta;
        self.block_meta = wallet;
        let result = self.view(call);
        self.block_meta = block_meta;
        result
    }

    /// Runs `BlockMeta.blockPrologue()` as the node runs the block-metadata transaction, recording
    /// the calls in the inspector, and returns its result.
    fn run_block_prologue(&mut self) -> Result<ExecutionResult, TestError> {
        let transaction = BlockMetadataBuilder::new(self.block_meta)
            .height(1)
            .block_hash(Default::default())
            .timestamp(U256::from(TIMESTAMP))
            .chain_id(1)
            .block_gas_limit(u64::MAX)
            .base_fee_per_gas(0)
            .build()
            .expect("every builder field is set");
        // The fields `TxEnv::from_recovered_tx` takes from a block-metadata transaction in
        // smr-moonshot's `supra_evm`.
        let tx = TxEnv {
            caller: transaction.sender(),
            gas_limit: transaction.gas_limit(),
            kind: transaction.kind(),
            data: transaction.input().clone(),
            nonce: transaction.nonce(),
            chain_id: transaction.chain_id(),
            ..Default::default()
        };
        self.evm.ctx.cfg.execution_mode = ExecutionMode::System;
        self.evm.ctx.set_tx(tx);
        self.evm.inspector.entries.clear();
        self.evm.inspector.prologue_spent = None;
        let mut handler = MainnetHandler::<TestEvm, TestError, EthFrame<EthInterpreter>>::default();
        let result = handler
            .validate_caller(&self.evm)
            .and_then(|()| handler.inspect_run_system_call(&mut self.evm));
        self.evm.finalize();
        result
    }
}

/// The output of a successful call; panics with the result otherwise.
fn expect_success(result: ExecutionResult) -> Bytes {
    match result {
        ExecutionResult::Success { output, .. } => output.into_data(),
        other => panic!("expected success, got {other:?}"),
    }
}

/// How many entries a case registers.
#[derive(Clone, Copy, Debug)]
enum EntryCount {
    Exactly(u64),
    /// The most the cap admits, each with a gas limit of at least 1. Their targets run out of gas
    /// and return nothing.
    Most,
    /// The most the cap admits with gas limits at which every target returns more than
    /// `MAX_LOGGED_RETURN_DATA` bytes.
    MostReturningMoreThanLogged,
}

/// The smallest gas limit with which a target returns more than `max_logged` bytes.
fn least_gas_returning_more_than(max_logged: usize) -> u64 {
    (1..)
        .find(|gas_limit| spender(*gas_limit).return_size > max_logged)
        .expect("some gas limit pays for the return data")
}

/// Under every spec of [`BLOCK_PROLOGUE_GAS_MEASURED_SPECS`], registers entries that fill the cap's
/// budget, runs `blockPrologue()`, and checks the rules in the module documentation.
#[rstest]
fn block_prologue_gives_every_entry_its_gas_limit_and_completes(
    #[values(
        EntryCount::Exactly(1),
        EntryCount::Exactly(2),
        EntryCount::Exactly(64),
        EntryCount::Most,
        EntryCount::MostReturningMoreThanLogged
    )]
    count: EntryCount,
) {
    assert!(!BLOCK_PROLOGUE_GAS_MEASURED_SPECS.is_empty());
    for &spec in BLOCK_PROLOGUE_GAS_MEASURED_SPECS {
        run_block_prologue_filling_the_budget(spec, count);
    }
}

/// Runs one case of [`block_prologue_gives_every_entry_its_gas_limit_and_completes`] under `spec`.
fn run_block_prologue_filling_the_budget(spec: SpecId, count: EntryCount) {
    let mut chain = Chain::after_genesis(spec);

    let cap = chain.view(IBlockMeta::MAX_BLOCK_PROLOGUE_GAS_CAPCall {});
    assert_eq!(
        cap, DEFAULT_BLOCK_METADATA_GAS_LIMIT,
        "BlockMeta's largest cap is the block-metadata transaction's gas limit"
    );
    let entry_reserve = chain.view(IBlockMeta::ENTRY_GAS_RESERVECall {});
    let prologue_reserve = chain.view(IBlockMeta::PROLOGUE_GAS_RESERVECall {});
    let max_logged = usize::try_from(chain.view(IBlockMeta::MAX_LOGGED_RETURN_DATACall {}))
        .expect("a small constant");

    // The budget of `BlockMeta.entryGasBudget`, which `maxRegistrableGasLimit` leaves to a first
    // entry after its reserve.
    let budget = cap * 63 * 63 / (64 * 64) - prologue_reserve;
    assert_eq!(
        chain.view(IBlockMeta::maxRegistrableGasLimitCall {}),
        budget - entry_reserve
    );
    let return_more_than_logged = !matches!(count, EntryCount::Most);
    let count = match count {
        EntryCount::Exactly(count) => count,
        EntryCount::Most => budget / (entry_reserve + 1),
        EntryCount::MostReturningMoreThanLogged => {
            budget / (entry_reserve + least_gas_returning_more_than(max_logged))
        }
    };
    // Gas limits that sum to what the budget leaves after the entries' reserves, as evenly as
    // possible.
    let total_gas = budget - count * entry_reserve;
    let gas_limits: Vec<u64> = (0..count)
        .map(|index| total_gas / count + u64::from(index < total_gas % count))
        .collect();

    let mut entries = Vec::new();
    let mut return_sizes = Vec::new();
    for (index, gas_limit) in (0u64..).zip(&gas_limits) {
        let Spender { code, return_size } = spender(*gas_limit);
        return_sizes.push(return_size);
        let db = chain.evm.ctx.db_mut();
        db.insert_account_info(
            delegate(index),
            AccountInfo::default().with_code(Bytecode::new_raw(code)),
        );
        db.insert_account_info(
            target(index),
            AccountInfo::default().with_code(Bytecode::new_eip7702(delegate(index))),
        );
        entries.push(pack_entry(target(index), *gas_limit));
    }
    let block_meta = chain.block_meta;
    expect_success(
        chain.send(
            OWNER,
            block_meta,
            IBlockMeta::updateExecutionOrderCall {
                _executions: entries,
            }
            .abi_encode(),
        ),
    );
    assert_eq!(chain.view(IBlockMeta::totalGasAllocatedCall {}), total_gas);
    assert_eq!(
        chain.view(IBlockMeta::maxRegistrableGasLimitCall {}),
        0,
        "the entries fill the budget"
    );

    let result = chain
        .run_block_prologue()
        .expect("the block-metadata transaction executes");
    let ExecutionResult::Success { logs, .. } = result else {
        panic!("blockPrologue did not succeed: {result:?}");
    };

    let calls = &chain.evm.inspector.entries;
    assert_eq!(calls.len(), gas_limits.len(), "every entry is called");
    for (index, ((received, _), gas_limit)) in calls.iter().zip(&gas_limits).enumerate() {
        assert_eq!(
            received, gas_limit,
            "entry {index} receives its whole gas limit"
        );
    }

    assert_eq!(logs.len(), gas_limits.len(), "one event per entry");
    for (index, log) in (0u64..).zip(&logs) {
        let failed = IBlockMeta::CallFailed::decode_log(log)
            .unwrap_or_else(|e| panic!("entry {index} emits CallFailed: {e}"));
        assert_eq!(failed.targetContract, target(index));
        assert_eq!(failed.selector.0, ENTRY_SELECTOR);
        let at = usize::try_from(index).expect("a small index");
        let returndata = &failed.returndata;
        assert_eq!(
            returndata.len(),
            return_sizes[at].min(max_logged),
            "entry {index} logs the start of its return data"
        );
        if !returndata.is_empty() {
            // The target's first word of return data is the gas it had left after `GAS`.
            assert_eq!(
                U256::from_be_slice(&returndata[..32]),
                U256::from(gas_limits[at] - 2),
                "entry {index} logs the start of its return data"
            );
        }
    }
    if return_more_than_logged {
        assert!(
            return_sizes.iter().all(|size| *size > max_logged),
            "every target returns more than CallFailed logs"
        );
    }

    let prologue_spent = chain
        .evm
        .inspector
        .prologue_spent
        .expect("the transaction calls BlockMeta");
    let entries_spent: u64 = calls.iter().map(|(_, spent)| spent).sum();
    let overhead = prologue_spent - entries_spent;
    let reserved = prologue_reserve + count * entry_reserve;
    println!(
        "{spec:?}, {count} entries: blockPrologue spent {prologue_spent} gas of \
         {DEFAULT_BLOCK_METADATA_GAS_LIMIT}, {entries_spent} in the entries' calls and \
         {overhead} outside them, {} per entry; {reserved} reserved",
        overhead / count
    );
    assert!(
        overhead <= reserved,
        "blockPrologue spent {overhead} gas outside the entries' calls, above the {reserved} its \
         reserves allow for {count} entries"
    );
}
