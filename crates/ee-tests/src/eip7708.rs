//! EIP-7708 at the specs SupraEVM runs: every non-zero value transfer to a different account
//! emits a transfer log. These tests run each transaction through the handler at `PRAGUE` and
//! `OSAKA` and check the logs of its `ExecutionResult` against the log the EIP specifies:
//! emitter `0xff…fe`, topics the ERC-20 `Transfer(address,address,uint256)` signature and the
//! sender and recipient left-padded to 32 bytes, and the amount as a big-endian `uint256`.
//!
//! The EVM is built with the precompile provider of the `reserved_addresses` tests, which adds
//! value-accepting precompiles at Supra reserved addresses to the Prague precompile set: one that
//! succeeds, one that reverts and one that halts.

use crate::reserved_addresses::{
    precompiles, TestPrecompiles, RESERVED_HALTING_PRECOMPILE, RESERVED_PRECOMPILE,
    RESERVED_REVERTING_PRECOMPILE,
};
use revm::{
    bytecode::{opcode, Bytecode},
    context::{CfgEnv, ContextTr, TxEnv},
    context_interface::result::ExecutionResult,
    database::{CacheDB, EmptyDB},
    handler::EthPrecompiles,
    primitives::{
        address, hardfork::SpecId, keccak256, Address, Bytes, Log, LogData, TxKind, B256, U256,
    },
    state::{AccountInfo, EvmState},
    Context, ExecuteEvm, MainBuilder, MainContext,
};
use rstest::rstest;

/// The emitter of every transfer log.
const EMITTER: Address = address!("0xfffffffffffffffffffffffffffffffffffffffe");

/// Sender of every transaction.
const CALLER: Address = address!("0x1000000000000000000000000000000000000001");
/// The contract a test's transaction calls. It holds [`FUNDS`] and nonce [`ENTRY_NONCE`].
const ENTRY: Address = address!("0x1000000000000000000000000000000000000002");
/// An account that never holds code or balance before a test runs.
const RECIPIENT: Address = address!("0x1000000000000000000000000000000000000003");
/// A contract whose code reverts.
const REVERTER: Address = address!("0x1000000000000000000000000000000000000004");
/// A contract whose code sends [`MIDDLE_VALUE`] to [`RECIPIENT`] and then reverts.
const MIDDLE: Address = address!("0x1000000000000000000000000000000000000005");
/// The block beneficiary.
const BENEFICIARY: Address = address!("0x1000000000000000000000000000000000000006");

/// Balance of [`CALLER`] and [`ENTRY`].
const FUNDS: u128 = 1_000_000_000_000_000_000;
/// The nonce of [`ENTRY`], which its first `CREATE` uses.
const ENTRY_NONCE: u64 = 1;
/// The value a test's transaction sends.
const VALUE: u128 = 0x1234;
/// The value [`ENTRY`]'s code sends with each `CALL`, `CREATE` or `CREATE2`.
const INNER_VALUE: u128 = 0x56;
/// The value [`MIDDLE`] sends to [`RECIPIENT`] before it reverts.
const MIDDLE_VALUE: u128 = 0x7;
/// The topic of the `LOG1` that [`ENTRY`]'s code emits in some tests.
const OWN_TOPIC: B256 = B256::with_last_byte(0xaa);
/// The gas limit of every transaction.
const TX_GAS_LIMIT: u64 = 1_000_000;

/// The transfer log the EIP specifies for `amount` moved from `from` to `to`.
fn transfer_log(from: Address, to: Address, amount: u128) -> Log {
    let topics = vec![
        keccak256("Transfer(address,address,uint256)"),
        from.into_word(),
        to.into_word(),
    ];
    let data = Bytes::copy_from_slice(&U256::from(amount).to_be_bytes::<32>());
    Log {
        address: EMITTER,
        data: LogData::new(topics, data).expect("three topics are valid"),
    }
}

/// The log of [`own_log`], emitted by [`ENTRY`].
fn entry_own_log() -> Log {
    Log {
        address: ENTRY,
        data: LogData::new(vec![OWN_TOPIC], Bytes::new()).expect("one topic is valid"),
    }
}

/// Code that `op`s (`CALL` or `CALLCODE`) `target` with `value` and discards the success flag.
fn value_call(op: u8, target: Address, value: u128) -> Vec<u8> {
    let mut code = vec![
        opcode::PUSH1,
        0, // retSize
        opcode::PUSH1,
        0, // retOffset
        opcode::PUSH1,
        0, // argsSize
        opcode::PUSH1,
        0, // argsOffset
        opcode::PUSH32,
    ];
    code.extend_from_slice(&U256::from(value).to_be_bytes::<32>());
    code.push(opcode::PUSH20);
    code.extend_from_slice(target.as_slice());
    code.extend_from_slice(&[opcode::GAS, op, opcode::POP]);
    code
}

/// Code that `CALL`s `target` with `value`.
fn call(target: Address, value: u128) -> Vec<u8> {
    value_call(opcode::CALL, target, value)
}

/// Code that `CREATE`s an account with empty initcode, endowing it with `value`.
fn create(value: u128) -> Vec<u8> {
    let mut code = vec![
        opcode::PUSH1,
        0, // size
        opcode::PUSH1,
        0, // offset
        opcode::PUSH32,
    ];
    code.extend_from_slice(&U256::from(value).to_be_bytes::<32>());
    code.extend_from_slice(&[opcode::CREATE, opcode::POP]);
    code
}

/// Code that `CREATE2`s an account with empty initcode and salt zero, endowing it with `value`.
fn create2(value: u128) -> Vec<u8> {
    let mut code = vec![
        opcode::PUSH1,
        0, // salt
        opcode::PUSH1,
        0, // size
        opcode::PUSH1,
        0, // offset
        opcode::PUSH32,
    ];
    code.extend_from_slice(&U256::from(value).to_be_bytes::<32>());
    code.extend_from_slice(&[opcode::CREATE2, opcode::POP]);
    code
}

/// Code that emits a `LOG1` with [`OWN_TOPIC`] and no data.
fn own_log() -> Vec<u8> {
    let mut code = vec![opcode::PUSH32];
    code.extend_from_slice(OWN_TOPIC.as_slice());
    code.extend_from_slice(&[
        opcode::PUSH1,
        0, // size
        opcode::PUSH1,
        0, // offset
        opcode::LOG1,
    ]);
    code
}

/// Code that self-destructs to `beneficiary`.
fn selfdestruct_to(beneficiary: Address) -> Vec<u8> {
    let mut code = vec![opcode::PUSH20];
    code.extend_from_slice(beneficiary.as_slice());
    code.push(opcode::SELFDESTRUCT);
    code
}

/// Code that reverts with no output.
fn revert() -> Vec<u8> {
    vec![opcode::PUSH1, 0, opcode::PUSH1, 0, opcode::REVERT]
}

/// The address of the account [`create`] creates as [`ENTRY`]'s first `CREATE`.
fn created_by_entry() -> Address {
    ENTRY.create(ENTRY_NONCE)
}

/// The address of the account [`create2`] creates from [`ENTRY`].
fn created2_by_entry() -> Address {
    ENTRY.create2_from_code(B256::ZERO, [])
}

/// The address a creating transaction from [`CALLER`] with nonce 0 deploys to.
fn deployed() -> Address {
    CALLER.create(0)
}

/// A call transaction from [`CALLER`] to `to` with `value`.
fn tx(to: Address, value: u128) -> TxEnv {
    TxEnv {
        caller: CALLER,
        kind: TxKind::Call(to),
        value: U256::from(value),
        gas_limit: TX_GAS_LIMIT,
        ..Default::default()
    }
}

/// A creating transaction from [`CALLER`] with `initcode` and `value`.
fn deploy(initcode: Vec<u8>, value: u128) -> TxEnv {
    TxEnv {
        caller: CALLER,
        kind: TxKind::Create,
        value: U256::from(value),
        data: initcode.into(),
        gas_limit: TX_GAS_LIMIT,
        ..Default::default()
    }
}

fn code_account(code: Vec<u8>, balance: u128, nonce: u64) -> AccountInfo {
    let code = Bytecode::new_raw(code.into());
    AccountInfo {
        balance: U256::from(balance),
        nonce,
        code_hash: code.hash_slow(),
        code: Some(code),
        ..Default::default()
    }
}

/// The result of one transaction and the journal's state after it.
struct Outcome {
    result: ExecutionResult,
    state: EvmState,
}

impl Outcome {
    /// The logs of a successful transaction, panicking if it did not succeed.
    fn success_logs(&self) -> &[Log] {
        assert!(
            self.result.is_success(),
            "expected success, got {:?}",
            self.result
        );
        self.result.logs()
    }

    /// The balance of `address` in the journal's state, which holds every account the
    /// transaction loaded.
    fn balance(&self, address: Address) -> U256 {
        self.state
            .get(&address)
            .map(|account| account.info.balance)
            .unwrap_or_default()
    }
}

/// Runs `tx` at `spec` with [`ENTRY`] running `entry_code`, with the configuration changed by
/// `configure` after the spec is set, and with block base fee `basefee`.
fn run_with(
    spec: SpecId,
    configure: impl FnOnce(&mut CfgEnv),
    basefee: u64,
    entry_code: Vec<u8>,
    tx: TxEnv,
) -> Outcome {
    let mut db = CacheDB::new(EmptyDB::new());
    db.insert_account_info(
        CALLER,
        AccountInfo {
            balance: U256::from(FUNDS),
            ..Default::default()
        },
    );
    db.insert_account_info(ENTRY, code_account(entry_code, FUNDS, ENTRY_NONCE));
    db.insert_account_info(REVERTER, code_account(revert(), 0, 1));
    let mut middle_code = call(RECIPIENT, MIDDLE_VALUE);
    middle_code.extend(revert());
    db.insert_account_info(MIDDLE, code_account(middle_code, 0, 1));

    let mut evm = Context::mainnet()
        .with_db(db)
        .modify_cfg_chained(|cfg| {
            cfg.set_spec_and_mainnet_gas_params(spec);
            configure(cfg);
        })
        .modify_block_chained(|block| {
            block.basefee = basefee;
            block.beneficiary = BENEFICIARY;
        })
        .build_mainnet()
        .with_precompiles(TestPrecompiles(EthPrecompiles {
            precompiles: precompiles(),
            spec,
        }));
    let result = evm.transact_one(tx).expect("the transaction is valid");
    Outcome {
        result,
        state: evm.ctx.journal_mut().state.clone(),
    }
}

/// Runs `tx` at `spec` with the default configuration, no base fee, and [`ENTRY`] running
/// `entry_code`.
fn run(spec: SpecId, entry_code: Vec<u8>, tx: TxEnv) -> Outcome {
    run_with(spec, |_| {}, 0, entry_code, tx)
}

/// Sets `amsterdam_eip7708_disabled`.
fn disable_eip7708(cfg: &mut CfgEnv) {
    cfg.amsterdam_eip7708_disabled = true;
}

/// A transaction's value sent to an account without code emits one log.
#[rstest]
fn transaction_value_emits_one_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(spec, vec![], tx(RECIPIENT, VALUE));

    assert_eq!(
        outcome.success_logs(),
        [transfer_log(CALLER, RECIPIENT, VALUE)]
    );
}

/// A creating transaction's value emits one log, to the deployed account.
#[rstest]
fn creating_transaction_value_emits_one_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(spec, vec![], deploy(vec![], VALUE));

    assert_eq!(outcome.result.created_address(), Some(deployed()));
    assert_eq!(
        outcome.success_logs(),
        [transfer_log(CALLER, deployed(), VALUE)]
    );
}

/// A `CALL` with value emits one log.
#[rstest]
fn call_with_value_emits_one_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(spec, call(RECIPIENT, INNER_VALUE), tx(ENTRY, 0));

    assert_eq!(
        outcome.success_logs(),
        [transfer_log(ENTRY, RECIPIENT, INNER_VALUE)]
    );
}

/// A `CREATE` with an endowment emits one log, to the created account.
#[rstest]
fn create_endowment_emits_one_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(spec, create(INNER_VALUE), tx(ENTRY, 0));

    assert_eq!(
        outcome.success_logs(),
        [transfer_log(ENTRY, created_by_entry(), INNER_VALUE)]
    );
    assert_eq!(outcome.balance(created_by_entry()), U256::from(INNER_VALUE));
}

/// A `CREATE2` with an endowment emits one log, to the created account.
#[rstest]
fn create2_endowment_emits_one_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(spec, create2(INNER_VALUE), tx(ENTRY, 0));

    assert_eq!(
        outcome.success_logs(),
        [transfer_log(ENTRY, created2_by_entry(), INNER_VALUE)]
    );
    assert_eq!(
        outcome.balance(created2_by_entry()),
        U256::from(INNER_VALUE)
    );
}

/// A `SELFDESTRUCT` of a contract created in an earlier transaction to another account emits
/// one log, of the contract's whole balance.
#[rstest]
fn selfdestruct_to_another_account_emits_one_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let outcome = run(spec, selfdestruct_to(RECIPIENT), tx(ENTRY, 0));

    assert_eq!(
        outcome.success_logs(),
        [transfer_log(ENTRY, RECIPIENT, FUNDS)]
    );
}

/// A contract that self-destructs to its creator in the transaction that created it emits the
/// log of its endowment and then the log of the balance it returns.
#[rstest]
fn selfdestruct_in_the_creating_transaction_emits_one_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let outcome = run(
        spec,
        vec![],
        deploy(vec![opcode::CALLER, opcode::SELFDESTRUCT], VALUE),
    );

    assert_eq!(
        outcome.success_logs(),
        [
            transfer_log(CALLER, deployed(), VALUE),
            transfer_log(deployed(), CALLER, VALUE),
        ]
    );
}

/// The transaction's value log precedes every log of its execution, and the logs of the
/// execution keep their order: the contract's own log, then the log of its `CALL`.
#[rstest]
fn transaction_value_log_precedes_execution_logs(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let mut code = own_log();
    code.extend(call(RECIPIENT, INNER_VALUE));
    let outcome = run(spec, code, tx(ENTRY, VALUE));

    assert_eq!(
        outcome.success_logs(),
        [
            transfer_log(CALLER, ENTRY, VALUE),
            entry_own_log(),
            transfer_log(ENTRY, RECIPIENT, INNER_VALUE),
        ]
    );
}

/// Every kind of transfer in one transaction is logged, in execution order.
#[rstest]
fn every_transfer_in_a_transaction_is_logged_in_order(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let mut code = own_log();
    code.extend(call(RECIPIENT, INNER_VALUE));
    code.extend(create(INNER_VALUE));
    code.extend(create2(INNER_VALUE));
    code.extend(selfdestruct_to(RECIPIENT));
    let outcome = run(spec, code, tx(ENTRY, VALUE));

    let remaining = FUNDS + VALUE - 3 * INNER_VALUE;
    assert_eq!(
        outcome.success_logs(),
        [
            transfer_log(CALLER, ENTRY, VALUE),
            entry_own_log(),
            transfer_log(ENTRY, RECIPIENT, INNER_VALUE),
            transfer_log(ENTRY, created_by_entry(), INNER_VALUE),
            transfer_log(ENTRY, created2_by_entry(), INNER_VALUE),
            transfer_log(ENTRY, RECIPIENT, remaining),
        ]
    );
}

/// A zero value moved by a transaction, a `CALL`, a `CREATE` or a `CREATE2` emits no log.
#[rstest]
fn zero_value_emits_no_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(spec, vec![], tx(RECIPIENT, 0));
    assert_eq!(outcome.success_logs(), []);

    let mut code = call(RECIPIENT, 0);
    code.extend(create(0));
    code.extend(create2(0));
    let outcome = run(spec, code, tx(ENTRY, 0));
    assert_eq!(outcome.success_logs(), []);
    assert!(outcome.state.contains_key(&created_by_entry()));
    assert!(outcome.state.contains_key(&created2_by_entry()));
}

/// A value moved to the account it comes from emits no log: a transaction from the caller to
/// itself, and a `CALLCODE` with value, which credits the executing account.
#[rstest]
fn transfer_to_the_same_account_emits_no_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let outcome = run(spec, vec![], tx(CALLER, VALUE));
    assert_eq!(outcome.success_logs(), []);

    let outcome = run(
        spec,
        value_call(opcode::CALLCODE, RECIPIENT, INNER_VALUE),
        tx(ENTRY, 0),
    );
    assert_eq!(outcome.success_logs(), []);
    assert_eq!(outcome.balance(ENTRY), U256::from(FUNDS));
}

/// A `CALL` with value whose callee reverts emits no log, and neither does a successful `CALL`
/// with value made by a frame that then reverts. The transaction itself succeeds.
#[rstest]
fn reverted_inner_call_emits_no_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
    #[values(REVERTER, MIDDLE)] callee: Address,
) {
    let outcome = run(spec, call(callee, INNER_VALUE), tx(ENTRY, 0));

    assert_eq!(outcome.success_logs(), []);
    assert_eq!(outcome.balance(callee), U256::ZERO);
    assert_eq!(outcome.balance(RECIPIENT), U256::ZERO);
    assert_eq!(outcome.balance(ENTRY), U256::from(FUNDS));
}

/// A transaction that reverts, or halts after a `CALL` with value, emits no log, and its value
/// stays with the caller.
#[rstest]
fn failed_transaction_emits_no_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
    #[values(false, true)] halts: bool,
) {
    let (code, to) = if halts {
        let mut code = call(RECIPIENT, INNER_VALUE);
        code.push(opcode::INVALID);
        (code, ENTRY)
    } else {
        (vec![], REVERTER)
    };
    let outcome = run(spec, code, tx(to, VALUE));

    if halts {
        assert!(
            matches!(outcome.result, ExecutionResult::Halt { .. }),
            "expected a halt, got {:?}",
            outcome.result
        );
    } else {
        assert!(
            matches!(outcome.result, ExecutionResult::Revert { .. }),
            "expected a revert, got {:?}",
            outcome.result
        );
    }
    assert_eq!(outcome.result.logs(), []);
    assert_eq!(outcome.balance(CALLER), U256::from(FUNDS));
    assert_eq!(outcome.balance(RECIPIENT), U256::ZERO);
}

/// A `SELFDESTRUCT` to the executing account emits no log, whether the account was created in
/// the same transaction, where EIP-8246 keeps its balance, or in an earlier one, where its
/// balance is unchanged. A contract created with value logs only its endowment.
#[rstest]
fn selfdestruct_to_self_emits_no_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let outcome = run(
        spec,
        vec![],
        deploy(vec![opcode::ADDRESS, opcode::SELFDESTRUCT], VALUE),
    );
    assert_eq!(
        outcome.success_logs(),
        [transfer_log(CALLER, deployed(), VALUE)]
    );
    assert_eq!(outcome.balance(deployed()), U256::from(VALUE));

    let outcome = run(
        spec,
        vec![opcode::ADDRESS, opcode::SELFDESTRUCT],
        tx(ENTRY, 0),
    );
    assert_eq!(outcome.success_logs(), []);
    assert_eq!(outcome.balance(ENTRY), U256::from(FUNDS));
}

/// A value sent to a precompile at a Supra reserved address whose provider declares it
/// value-accepting emits one log, whether the transaction sends it or a contract `CALL`s the
/// precompile.
#[rstest]
fn value_to_a_value_accepting_precompile_emits_one_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let outcome = run(spec, vec![], tx(RESERVED_PRECOMPILE, VALUE));
    assert_eq!(
        outcome.success_logs(),
        [transfer_log(CALLER, RESERVED_PRECOMPILE, VALUE)]
    );

    let outcome = run(spec, call(RESERVED_PRECOMPILE, INNER_VALUE), tx(ENTRY, 0));
    assert_eq!(
        outcome.success_logs(),
        [transfer_log(ENTRY, RESERVED_PRECOMPILE, INNER_VALUE)]
    );
    assert_eq!(
        outcome.balance(RESERVED_PRECOMPILE),
        U256::from(INNER_VALUE)
    );
}

/// A transaction with a non-zero gas price emits only its value log: the fee deducted from the
/// caller, the refund of unused gas and the beneficiary's reward emit none.
#[rstest]
fn fees_emit_no_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    const BASEFEE: u64 = 7;
    const GAS_PRICE: u128 = 10;
    let outcome = run_with(
        spec,
        |_| {},
        BASEFEE,
        vec![],
        TxEnv {
            gas_price: GAS_PRICE,
            ..tx(RECIPIENT, VALUE)
        },
    );

    assert_eq!(
        outcome.success_logs(),
        [transfer_log(CALLER, RECIPIENT, VALUE)]
    );
    let gas_used = u128::from(outcome.result.tx_gas_used());
    assert_eq!(
        outcome.balance(CALLER),
        U256::from(FUNDS - VALUE - gas_used * GAS_PRICE)
    );
    assert_eq!(
        outcome.balance(BENEFICIARY),
        U256::from(gas_used * (GAS_PRICE - u128::from(BASEFEE)))
    );
}

/// With `amsterdam_eip7708_disabled` set, no transfer is logged; the contract's own log is
/// kept.
#[rstest]
fn disabled_flag_emits_no_transfer_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let mut code = own_log();
    code.extend(call(RECIPIENT, INNER_VALUE));
    code.extend(create(INNER_VALUE));
    code.extend(create2(INNER_VALUE));
    code.extend(call(RESERVED_PRECOMPILE, INNER_VALUE));
    code.extend(selfdestruct_to(RECIPIENT));
    let outcome = run_with(spec, disable_eip7708, 0, code, tx(ENTRY, VALUE));
    assert_eq!(outcome.success_logs(), [entry_own_log()]);

    let outcome = run_with(
        spec,
        disable_eip7708,
        0,
        vec![],
        deploy(vec![opcode::CALLER, opcode::SELFDESTRUCT], VALUE),
    );
    assert_eq!(outcome.success_logs(), []);
}

/// With only `amsterdam_eip8246_disabled` set, EIP-8246 does not apply, so no transfer is
/// logged; the contract's own log is kept.
#[rstest]
fn eip8246_disabled_emits_no_transfer_log(#[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId) {
    let mut code = own_log();
    code.extend(call(RECIPIENT, INNER_VALUE));
    code.extend(create(INNER_VALUE));
    code.extend(create2(INNER_VALUE));
    code.extend(selfdestruct_to(RECIPIENT));
    let outcome = run_with(
        spec,
        |cfg| cfg.amsterdam_eip8246_disabled = true,
        0,
        code,
        tx(ENTRY, VALUE),
    );

    assert_eq!(outcome.success_logs(), [entry_own_log()]);
}

/// A value sent to a value-accepting precompile that reverts or halts emits no log, and the
/// value stays with the sender, whether the transaction sends it, which then fails, or a
/// contract `CALL`s the precompile, whose transaction succeeds. Gas is free, so the sender's
/// balance is unchanged.
#[rstest]
fn value_to_a_failing_precompile_emits_no_log(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
    #[values(RESERVED_REVERTING_PRECOMPILE, RESERVED_HALTING_PRECOMPILE)] precompile: Address,
) {
    let outcome = run(spec, vec![], tx(precompile, VALUE));
    if precompile == RESERVED_REVERTING_PRECOMPILE {
        assert!(
            matches!(outcome.result, ExecutionResult::Revert { .. }),
            "expected a revert, got {:?}",
            outcome.result
        );
    } else {
        assert!(
            matches!(outcome.result, ExecutionResult::Halt { .. }),
            "expected a halt, got {:?}",
            outcome.result
        );
    }
    assert_eq!(outcome.result.logs(), []);
    assert_eq!(outcome.balance(CALLER), U256::from(FUNDS));
    assert_eq!(outcome.balance(precompile), U256::ZERO);

    let outcome = run(spec, call(precompile, INNER_VALUE), tx(ENTRY, 0));
    assert_eq!(outcome.success_logs(), []);
    assert_eq!(outcome.balance(ENTRY), U256::from(FUNDS));
    assert_eq!(outcome.balance(precompile), U256::ZERO);
}

/// Transfer logs are emitted from Cancun, the first spec at which EIP-8246 applies.
#[rstest]
#[case::shanghai(SpecId::SHANGHAI, false)]
#[case::cancun(SpecId::CANCUN, true)]
fn transfer_logs_start_at_cancun(#[case] spec: SpecId, #[case] logged: bool) {
    let outcome = run(spec, vec![], tx(RECIPIENT, VALUE));

    let expected = if logged {
        vec![transfer_log(CALLER, RECIPIENT, VALUE)]
    } else {
        vec![]
    };
    assert_eq!(outcome.success_logs(), expected);
}
