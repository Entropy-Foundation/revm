//! EIP-8246 at the specs SupraEVM runs: `SELFDESTRUCT` burns no balance. These tests run real
//! bytecode through the handler in one journal, as Supra runs a block, commit the finalized state
//! to a `CacheDB`, and check that the sum of all balances is unchanged and that each destroyed
//! account ends as EIP-8246 specifies.
//!
//! Gas is free in every transaction, so a change in the sum of balances could only come from a
//! self-destruct.

use revm::{
    bytecode::Bytecode,
    context::{ContextTr, TxEnv},
    database::{in_memory_db::AccountState, CacheDB, EmptyDB},
    primitives::{hardfork::SpecId, Address, Bytes, TxKind, B256, KECCAK_EMPTY, U256},
    state::AccountInfo,
    Context, DatabaseCommit, ExecuteEvm, MainBuilder, MainContext,
};
use rstest::rstest;

const CALLER: Address = Address::with_last_byte(0xca);
const CALLER_FUNDS: u64 = 1_000_000;
/// Value the creating transaction sends to the contract it deploys.
const PARENT_VALUE: u8 = 0x80;
/// Value the deployed contract gives the child it creates.
const CHILD_ENDOWMENT: u8 = 0x30;
/// Value the deployed contract pays the child after creating it.
const CHILD_PAYMENT: u8 = 0x11;
/// A contract that `CREATE2`s a child running [`SELFDESTRUCT_TO_SELF`] with salt zero,
/// endowing it with the call's value.
const FACTORY: Address = Address::with_last_byte(0xfa);

/// `CALLER SELFDESTRUCT`: returns the child's balance to its creator.
const SELFDESTRUCT_TO_CREATOR: [u8; 2] = [0x33, 0xff];
/// `ADDRESS SELFDESTRUCT`: names the child itself as beneficiary.
const SELFDESTRUCT_TO_SELF: [u8; 2] = [0x30, 0xff];
/// Storage slot the child created by [`create_stored_child`] writes in its initcode.
const CHILD_SLOT: u64 = 0;
/// Value the child created by [`create_stored_child`] writes to [`CHILD_SLOT`].
const CHILD_SLOT_VALUE: u8 = 0x2a;

type Db = CacheDB<EmptyDB>;

/// Initcode that `CREATE`s a child running `child_initcode` with
/// `CHILD_ENDOWMENT`, leaving the child's address on the stack.
fn create_child(child_initcode: [u8; 2]) -> Vec<u8> {
    vec![
        0x61,
        child_initcode[0],
        child_initcode[1], // PUSH2 child initcode
        0x60,
        0x00, // PUSH1 0
        0x52, // MSTORE: the initcode is in memory bytes 30..32
        0x60,
        0x02, // PUSH1 2: size
        0x60,
        0x1e, // PUSH1 30: offset
        0x60,
        CHILD_ENDOWMENT, // PUSH1 value
        0xf0,            // CREATE
    ]
}

/// Initcode that `CREATE`s a child with `CHILD_ENDOWMENT` whose initcode stores
/// `CHILD_SLOT_VALUE` at `CHILD_SLOT` and returns `runtime` as its code, then `CALL`s the child
/// with `CHILD_PAYMENT`, which runs `runtime`. It leaves the child's address on the stack.
fn create_stored_child_then_call_it(runtime: [u8; 2]) -> Vec<u8> {
    #[rustfmt::skip]
    let child_initcode: [u8; 16] = [
        0x60, CHILD_SLOT_VALUE, // PUSH1 value
        0x60, CHILD_SLOT as u8, // PUSH1 slot
        0x55,                   // SSTORE
        0x61, runtime[0], runtime[1], // PUSH2 runtime code
        0x60, 0x00,             // PUSH1 0
        0x52,                   // MSTORE: the runtime code is in memory bytes 30..32
        0x60, 0x02,             // PUSH1 2: size
        0x60, 0x1e,             // PUSH1 30: offset
        0xf3,                   // RETURN
    ];
    let mut code = vec![0x6f]; // PUSH16 child initcode
    code.extend_from_slice(&child_initcode);
    #[rustfmt::skip]
    code.extend_from_slice(&[
        0x60, 0x00,            // PUSH1 0
        0x52,                  // MSTORE: the child initcode is in memory bytes 16..32
        0x60, 0x10,            // PUSH1 16: size
        0x60, 0x10,            // PUSH1 16: offset
        0x60, CHILD_ENDOWMENT, // PUSH1 value
        0xf0,                  // CREATE
        0x60, 0x00,            // PUSH1 0: retSize
        0x60, 0x00,            // PUSH1 0: retOffset
        0x60, 0x00,            // PUSH1 0: argsSize
        0x60, 0x00,            // PUSH1 0: argsOffset
        0x60, CHILD_PAYMENT,   // PUSH1 value
        0x85,                  // DUP6: the child's address
        0x5a,                  // GAS
        0xf1,                  // CALL
        0x50,                  // POP the call's success flag
    ]);
    code
}

/// Initcode that creates a child running `child_initcode`, then stops.
fn create_child_only(child_initcode: [u8; 2]) -> Bytes {
    let mut code = create_child(child_initcode);
    code.push(0x00); // STOP
    code.into()
}

/// Initcode that creates a child running `child_initcode`, then `CALL`s the child
/// with `CHILD_PAYMENT`, then stops.
fn create_child_then_pay_it(child_initcode: [u8; 2]) -> Bytes {
    let mut code = create_child(child_initcode);
    code.extend_from_slice(&[
        0x60,
        0x00, // PUSH1 0: retSize
        0x60,
        0x00, // PUSH1 0: retOffset
        0x60,
        0x00, // PUSH1 0: argsSize
        0x60,
        0x00, // PUSH1 0: argsOffset
        0x60,
        CHILD_PAYMENT, // PUSH1 value
        0x85,          // DUP6: the child's address
        0x5a,          // GAS
        0xf1,          // CALL
        0x50,          // POP the call's success flag
        0x50,          // POP the child's address
        0x00,          // STOP
    ]);
    code.into()
}

/// Initcode that creates a child running `child_initcode`, then self-destructs
/// with the child as beneficiary.
fn create_child_then_selfdestruct_to_it(child_initcode: [u8; 2]) -> Bytes {
    let mut code = create_child(child_initcode);
    code.push(0xff); // SELFDESTRUCT to the child's address
    code.into()
}

/// Runtime code of [`FACTORY`].
fn factory_code() -> Bytecode {
    Bytecode::new_raw(Bytes::from_static(&[
        0x61,
        SELFDESTRUCT_TO_SELF[0],
        SELFDESTRUCT_TO_SELF[1], // PUSH2 child initcode
        0x60,
        0x00, // PUSH1 0
        0x52, // MSTORE: the initcode is in memory bytes 30..32
        0x60,
        0x00, // PUSH1 0: salt
        0x60,
        0x02, // PUSH1 2: size
        0x60,
        0x1e, // PUSH1 30: offset
        0x34, // CALLVALUE: value
        0xf5, // CREATE2
        0x00, // STOP
    ]))
}

fn parent_address() -> Address {
    CALLER.create(0)
}

/// A contract's first `CREATE` uses nonce 1.
fn child_address() -> Address {
    parent_address().create(1)
}

/// The address [`FACTORY`] creates its child at, in every transaction.
fn factory_child_address() -> Address {
    FACTORY.create2_from_code(B256::ZERO, SELFDESTRUCT_TO_SELF)
}

fn deploy(initcode: Bytes) -> TxEnv {
    TxEnv {
        caller: CALLER,
        kind: TxKind::Create,
        value: U256::from(PARENT_VALUE),
        data: initcode,
        nonce: 0,
        ..Default::default()
    }
}

fn call(to: Address, value: u64, nonce: u64) -> TxEnv {
    TxEnv {
        caller: CALLER,
        kind: TxKind::Call(to),
        value: U256::from(value),
        nonce,
        ..Default::default()
    }
}

fn total_balance(db: &Db) -> U256 {
    db.cache
        .accounts
        .values()
        .fold(U256::ZERO, |sum, account| sum + account.info.balance)
}

/// Runs `txs` at `spec` in one journal, as Supra runs a block, commits the finalized state, and
/// returns the sum of all balances before the run with the database after the commit.
fn run(spec: SpecId, eip8246_disabled: bool, txs: Vec<TxEnv>) -> (U256, Db) {
    let mut db = Db::new(EmptyDB::default());
    db.insert_account_info(
        CALLER,
        AccountInfo {
            balance: U256::from(CALLER_FUNDS),
            ..Default::default()
        },
    );
    let code = factory_code();
    db.insert_account_info(
        FACTORY,
        AccountInfo {
            nonce: 1,
            code_hash: code.hash_slow(),
            code: Some(code),
            ..Default::default()
        },
    );
    let mut evm = Context::mainnet()
        .with_db(db)
        .modify_cfg_chained(|cfg| {
            cfg.set_spec_and_mainnet_gas_params(spec);
            cfg.amsterdam_eip8246_disabled = eip8246_disabled;
        })
        .build_mainnet();
    let before = total_balance(evm.ctx.db_ref());

    for tx in txs {
        let result = evm.transact_one(tx).expect("the transaction is valid");
        assert!(result.is_success(), "transaction failed: {result:?}");
    }
    let state = evm.finalize();
    evm.ctx.db_mut().commit(state);

    (before, evm.ctx.db_ref().clone())
}

/// Runs `txs` with EIP-8246 applied and asserts that the sum of all balances is unchanged.
fn run_conserving(spec: SpecId, txs: Vec<TxEnv>) -> Db {
    let (before, db) = run(spec, false, txs);
    assert_eq!(
        total_balance(&db),
        before,
        "the sum of all balances changed"
    );
    db
}

/// Asserts that `address` is committed as an account that holds `balance` and nothing else.
fn assert_balance_only(db: &Db, address: Address, balance: u64) {
    let account = db
        .cache
        .accounts
        .get(&address)
        .expect("the account is committed");
    assert_ne!(account.account_state, AccountState::NotExisting);
    assert_eq!(account.info.balance, U256::from(balance));
    assert_eq!(account.info.nonce, 0);
    assert_eq!(account.info.code_hash, KECCAK_EMPTY);
    assert!(account.storage.values().all(|value| value.is_zero()));
}

/// Asserts that `address` is committed as an account that holds `balance`, with nonce 0, no
/// code, and [`CHILD_SLOT`] as its only storage slot, holding zero.
fn assert_balance_only_with_cleared_slot(db: &Db, address: Address, balance: u64) {
    let account = db
        .cache
        .accounts
        .get(&address)
        .expect("the account is committed");
    assert_eq!(account.account_state, AccountState::StorageCleared);
    assert_eq!(account.info.balance, U256::from(balance));
    assert_eq!(account.info.nonce, 0);
    assert_eq!(account.info.code_hash, KECCAK_EMPTY);
    assert_eq!(
        account.storage.iter().collect::<Vec<_>>(),
        vec![(&U256::from(CHILD_SLOT), &U256::ZERO)]
    );
}

/// Asserts that `address` is committed as deleted.
fn assert_deleted(db: &Db, address: Address) {
    let account = db
        .cache
        .accounts
        .get(&address)
        .expect("the account is committed");
    assert_eq!(account.account_state, AccountState::NotExisting);
    assert_eq!(account.info, AccountInfo::default());
}

/// A child created in the transaction that names itself as beneficiary keeps its endowment,
/// and is left a balance-only account.
#[rstest]
fn selfdestruct_to_self_in_the_creating_transaction_keeps_the_balance(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let db = run_conserving(spec, vec![deploy(create_child_only(SELFDESTRUCT_TO_SELF))]);

    assert_balance_only(&db, child_address(), CHILD_ENDOWMENT.into());
}

/// A child whose initcode stores a non-zero value and returns runtime code that self-destructs
/// to itself is called with a value in the transaction that created it. It keeps its endowment
/// and the payment, and its nonce, code and storage are cleared.
#[rstest]
fn selfdestruct_to_self_clears_runtime_code_and_storage(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let mut code = create_stored_child_then_call_it(SELFDESTRUCT_TO_SELF);
    code.extend_from_slice(&[
        0x50, // POP the child's address
        0x00, // STOP
    ]);
    let db = run_conserving(spec, vec![deploy(code.into())]);

    assert_balance_only_with_cleared_slot(
        &db,
        child_address(),
        u64::from(CHILD_ENDOWMENT) + u64::from(CHILD_PAYMENT),
    );
}

/// As [`selfdestruct_to_self_clears_runtime_code_and_storage`], but the child self-destructs to
/// its creator, which then self-destructs with the child as beneficiary. The child keeps the
/// value paid to it after its self-destruct, its nonce, code and storage are cleared, and the
/// creator, left with no balance, is deleted.
#[rstest]
fn value_paid_after_selfdestruct_to_creator_clears_runtime_code_and_storage(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let mut code = create_stored_child_then_call_it(SELFDESTRUCT_TO_CREATOR);
    code.push(0xff); // SELFDESTRUCT to the child's address
    let db = run_conserving(spec, vec![deploy(code.into())]);

    assert_balance_only_with_cleared_slot(&db, child_address(), PARENT_VALUE.into());
    assert_deleted(&db, parent_address());
}

/// A child that returns its balance to its creator and is then paid keeps the payment.
#[rstest]
fn value_paid_to_a_selfdestructed_contract_is_kept(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let db = run_conserving(
        spec,
        vec![deploy(create_child_then_pay_it(SELFDESTRUCT_TO_CREATOR))],
    );

    assert_balance_only(&db, child_address(), CHILD_PAYMENT.into());
}

/// A child that names itself as beneficiary and is then paid keeps its endowment and the
/// payment.
#[rstest]
fn selfdestruct_to_self_then_payment_keeps_both(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let db = run_conserving(
        spec,
        vec![deploy(create_child_then_pay_it(SELFDESTRUCT_TO_SELF))],
    );

    assert_balance_only(
        &db,
        child_address(),
        u64::from(CHILD_ENDOWMENT) + u64::from(CHILD_PAYMENT),
    );
}

/// A child that returns its balance to its creator and receives nothing afterwards is deleted.
#[rstest]
fn selfdestructed_contract_with_zero_balance_is_deleted(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let db = run_conserving(
        spec,
        vec![deploy(create_child_only(SELFDESTRUCT_TO_CREATOR))],
    );

    assert_deleted(&db, child_address());
    assert_eq!(
        db.cache.accounts[&parent_address()].info.balance,
        U256::from(PARENT_VALUE)
    );
}

/// A contract that self-destructs to a beneficiary which has already self-destructed in the
/// same transaction moves its balance into that account, which keeps it. The contract itself,
/// left with no balance, is deleted.
#[rstest]
fn selfdestruct_to_a_selfdestructed_beneficiary_is_kept(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let db = run_conserving(
        spec,
        vec![deploy(create_child_then_selfdestruct_to_it(
            SELFDESTRUCT_TO_CREATOR,
        ))],
    );

    assert_balance_only(&db, child_address(), PARENT_VALUE.into());
    assert_deleted(&db, parent_address());
}

/// A later transaction in the same journal that loads a self-destructed child that kept a
/// balance leaves the balance with it.
#[rstest]
fn kept_balance_survives_a_later_transaction_that_loads_the_account(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let db = run_conserving(
        spec,
        vec![
            deploy(create_child_then_pay_it(SELFDESTRUCT_TO_CREATOR)),
            call(child_address(), 0, 1),
        ],
    );

    assert_balance_only(&db, child_address(), CHILD_PAYMENT.into());
}

/// An account destroyed by one transaction of a block is created again at the same address by
/// a later transaction, and self-destructs again while holding a balance. It keeps the balance
/// it holds at the end of the later transaction.
///
/// With `first_value` zero the first destruction leaves no balance, so the account stays
/// marked self-destructed until the later transaction loads it. Otherwise the first
/// transaction leaves a balance-only account, which the later `CREATE2` endows further.
#[rstest]
fn recreated_account_selfdestructs_again_and_keeps_the_balance(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
    #[values(0, 5)] first_value: u64,
) {
    let second_value = 9;
    let db = run_conserving(
        spec,
        vec![
            call(FACTORY, first_value, 0),
            call(FACTORY, second_value, 1),
        ],
    );

    assert_balance_only(&db, factory_child_address(), first_value + second_value);
}

/// With EIP-8246 disabled, a child created in the transaction that names itself as beneficiary
/// burns its endowment, and the payment it receives afterwards is deleted with it.
#[rstest]
fn eip8246_disabled_selfdestruct_to_self_burns_the_balance(
    #[values(SpecId::PRAGUE, SpecId::OSAKA)] spec: SpecId,
) {
    let (before, db) = run(
        spec,
        true,
        vec![deploy(create_child_then_pay_it(SELFDESTRUCT_TO_SELF))],
    );

    assert_deleted(&db, child_address());
    assert_eq!(
        before - total_balance(&db),
        U256::from(u64::from(CHILD_ENDOWMENT) + u64::from(CHILD_PAYMENT))
    );
}
