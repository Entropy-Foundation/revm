//! Pins the ABIs of the Supra precompile bindings in
//! `revm_supra_extension::supra_contract_bindings::precompiles` to literal values.
//!
//! The bindings are generated from the compiled JSON ABIs of the interfaces in
//! `solidity/supra_contracts/src/interfaces/`, and the node implementing the precompiles takes
//! its selectors and event signatures from them (Entropy-Foundation/smr-moonshot#4924). The
//! values each precompile answers with are frozen once contracts call it, so these tests fail
//! when an interface edit changes one of them:
//!
//! * every function and custom-error selector equals the value `solc --hashes` prints for the
//!   interface, and equals the first four bytes of the keccak-256 hash of its signature;
//! * every event's topic equals the value `solc --hashes` prints, and the keccak-256 hash of its
//!   signature;
//! * each interface declares exactly the functions and errors listed here, no more, and the two
//!   interfaces that declare events declare exactly the events listed here;
//! * each event puts in its topics exactly the parameters the Solidity source declares
//!   `indexed`, in declaration order, and the remaining parameters in its data.
//!
//! The tests reach the bindings through their public path, the path a consumer of this crate
//! uses.

use alloy::primitives::{address, b256, keccak256, Address, B256, U256};
use alloy::sol_types::{SolCall, SolError, SolEvent};
use revm_supra_extension::supra_contract_bindings::precompiles::{
    ISupraBlockTimestamp, ISupraEvmGasConfig, ISupraNativeCrossing, ISupraRandomness,
};

/// Asserts that call `C` has the Solidity signature `signature` and the selector `selector`,
/// and that the selector is the first four bytes of the keccak-256 hash of the signature, the
/// derivation the Solidity ABI specification gives. The literal `selector` is what
/// `solc --hashes` prints for the interface, so the check does not rest on `sol!` alone.
fn assert_call<C: SolCall>(signature: &str, selector: [u8; 4]) {
    assert_eq!(C::SIGNATURE, signature, "signature of {signature}");
    assert_eq!(C::SELECTOR, selector, "selector of {signature}");
    assert_eq!(
        keccak256(signature.as_bytes())[..4],
        selector,
        "selector of {signature} is the keccak-256 prefix of its signature"
    );
}

/// Asserts that custom error `E` has the Solidity signature `signature` and the selector
/// `selector`, derived as for a function (see [`assert_call`]).
fn assert_error<E: SolError>(signature: &str, selector: [u8; 4]) {
    assert_eq!(E::SIGNATURE, signature, "signature of {signature}");
    assert_eq!(E::SELECTOR, selector, "selector of {signature}");
    assert_eq!(
        keccak256(signature.as_bytes())[..4],
        selector,
        "selector of {signature} is the keccak-256 prefix of its signature"
    );
}

/// Asserts that event `E` has the Solidity signature `signature` and the topic `topic`, that
/// the topic is the keccak-256 hash of the signature, and that the event is not anonymous, so
/// the topic is the first entry of every log of it.
fn assert_event<E: SolEvent>(signature: &str, topic: B256) {
    assert_eq!(E::SIGNATURE, signature, "signature of {signature}");
    assert_eq!(E::SIGNATURE_HASH, topic, "topic of {signature}");
    assert_eq!(
        keccak256(signature.as_bytes()),
        topic,
        "topic of {signature} is the keccak-256 hash of its signature"
    );
    assert!(!E::ANONYMOUS, "{signature} is not anonymous");
}

/// Asserts that `actual`, a list of the selectors an interface declares, holds exactly the
/// selectors in `expected`, in any order. `sol!` lists them in its own order (sorted), and
/// the order carries no meaning here.
fn assert_same_set<T: Ord + Copy + std::fmt::Debug>(actual: &[T], expected: &[T], what: &str) {
    let mut actual = actual.to_vec();
    let mut expected = expected.to_vec();
    actual.sort_unstable();
    expected.sort_unstable();
    assert_eq!(actual, expected, "{what}");
}

/// Signature and selector of `UnknownSelector()`, which all four interfaces declare: each
/// precompile reverts with it for call data that names none of its entry points. The same
/// signature gives the same selector in every interface.
const UNKNOWN_SELECTOR: (&str, [u8; 4]) = ("UnknownSelector()", [0xdc, 0x66, 0xf6, 0x73]);
/// Signature and selector of `MalformedInput()`, which all four interfaces declare: each
/// precompile reverts with it for call data of the wrong shape for the entry point it names.
const MALFORMED_INPUT: (&str, [u8; 4]) = ("MalformedInput()", [0xec, 0xab, 0xd0, 0xec]);

#[test]
fn block_timestamp_abi_matches_the_solidity_interface() {
    use ISupraBlockTimestamp::{
        microsecondsCall, ISupraBlockTimestampCalls, ISupraBlockTimestampErrors, MalformedInput,
        TimestampUnavailable, UnknownSelector,
    };

    assert_call::<microsecondsCall>("microseconds()", [0x1a, 0x3c, 0xdd, 0x2c]);
    assert_same_set(
        ISupraBlockTimestampCalls::SELECTORS,
        &[microsecondsCall::SELECTOR],
        "the functions of ISupraBlockTimestamp",
    );

    assert_error::<UnknownSelector>(UNKNOWN_SELECTOR.0, UNKNOWN_SELECTOR.1);
    assert_error::<MalformedInput>(MALFORMED_INPUT.0, MALFORMED_INPUT.1);
    assert_error::<TimestampUnavailable>("TimestampUnavailable()", [0x39, 0x39, 0xc4, 0xe3]);
    assert_same_set(
        ISupraBlockTimestampErrors::SELECTORS,
        &[
            UnknownSelector::SELECTOR,
            MalformedInput::SELECTOR,
            TimestampUnavailable::SELECTOR,
        ],
        "the errors of ISupraBlockTimestamp",
    );
}

#[test]
fn evm_gas_config_abi_matches_the_solidity_interface() {
    use ISupraEvmGasConfig::{
        crossingGasCostCall, minGasPriceCall, txGasLimitCapCall, ISupraEvmGasConfigCalls,
        ISupraEvmGasConfigErrors, MalformedInput, UnknownSelector,
    };

    assert_call::<txGasLimitCapCall>("txGasLimitCap()", [0x91, 0xac, 0xc9, 0xf5]);
    assert_call::<minGasPriceCall>("minGasPrice()", [0xd9, 0x6e, 0xd5, 0x05]);
    assert_call::<crossingGasCostCall>("crossingGasCost()", [0x86, 0x78, 0x6b, 0xf8]);
    assert_same_set(
        ISupraEvmGasConfigCalls::SELECTORS,
        &[
            txGasLimitCapCall::SELECTOR,
            minGasPriceCall::SELECTOR,
            crossingGasCostCall::SELECTOR,
        ],
        "the functions of ISupraEvmGasConfig",
    );

    assert_error::<UnknownSelector>(UNKNOWN_SELECTOR.0, UNKNOWN_SELECTOR.1);
    assert_error::<MalformedInput>(MALFORMED_INPUT.0, MALFORMED_INPUT.1);
    assert_same_set(
        ISupraEvmGasConfigErrors::SELECTORS,
        &[UnknownSelector::SELECTOR, MalformedInput::SELECTOR],
        "the errors of ISupraEvmGasConfig",
    );
}

#[test]
fn randomness_abi_matches_the_solidity_interface() {
    use ISupraRandomness::{
        nextCall, seedAtCall, CallerNotTransactionRoot, ExecutionModeNotPermitted,
        HeightOutOfWindow, ISupraRandomnessCalls, ISupraRandomnessErrors, ISupraRandomnessEvents,
        MalformedInput, OriginHasCode, SeedBiasable, SeedUnavailable, UndoneReadCharged,
        UnknownSelector,
    };

    assert_call::<nextCall>("next()", [0x4c, 0x8f, 0xe5, 0x26]);
    assert_call::<seedAtCall>("seedAt(uint64)", [0x9e, 0x00, 0x84, 0x10]);
    assert_same_set(
        ISupraRandomnessCalls::SELECTORS,
        &[nextCall::SELECTOR, seedAtCall::SELECTOR],
        "the functions of ISupraRandomness",
    );

    assert_error::<UnknownSelector>(UNKNOWN_SELECTOR.0, UNKNOWN_SELECTOR.1);
    assert_error::<MalformedInput>(MALFORMED_INPUT.0, MALFORMED_INPUT.1);
    assert_error::<SeedUnavailable>("SeedUnavailable()", [0x92, 0xc3, 0xa5, 0x8a]);
    assert_error::<SeedBiasable>("SeedBiasable()", [0xbc, 0x4f, 0xa0, 0xe6]);
    assert_error::<CallerNotTransactionRoot>(
        "CallerNotTransactionRoot()",
        [0xf6, 0x57, 0xda, 0x2c],
    );
    assert_error::<OriginHasCode>("OriginHasCode()", [0xa7, 0x2e, 0x07, 0x3e]);
    assert_error::<ExecutionModeNotPermitted>(
        "ExecutionModeNotPermitted()",
        [0xa4, 0xfb, 0x9c, 0xf1],
    );
    assert_error::<HeightOutOfWindow>("HeightOutOfWindow()", [0x3e, 0x2f, 0xc8, 0xaf]);
    assert_same_set(
        ISupraRandomnessErrors::SELECTORS,
        &[
            UnknownSelector::SELECTOR,
            MalformedInput::SELECTOR,
            SeedUnavailable::SELECTOR,
            SeedBiasable::SELECTOR,
            CallerNotTransactionRoot::SELECTOR,
            OriginHasCode::SELECTOR,
            ExecutionModeNotPermitted::SELECTOR,
            HeightOutOfWindow::SELECTOR,
        ],
        "the errors of ISupraRandomness",
    );

    assert_event::<UndoneReadCharged>(
        "UndoneReadCharged(uint256,uint256)",
        b256!("0x21dfb5bae0bd961c3d1ce3462f25e42b47ed4d06d334c1ef450783c69d0202b1"),
    );
    assert_same_set(
        ISupraRandomnessEvents::SELECTORS,
        &[UndoneReadCharged::SIGNATURE_HASH.0],
        "the events of ISupraRandomness",
    );
}

#[test]
fn native_crossing_abi_matches_the_solidity_interface() {
    use ISupraNativeCrossing::{
        crossToMoveCall, AmountTooLarge, BacklogFull, BadRecipient, ISupraNativeCrossingCalls,
        ISupraNativeCrossingErrors, ISupraNativeCrossingEvents, MalformedInput,
        NativeCrossingFromMove, NativeCrossingToMove, NotACall, NotWholeQuants, SettlementDisabled,
        StaticCall, UnknownSelector,
    };

    assert_call::<crossToMoveCall>("crossToMove(bytes32)", [0xe9, 0x89, 0x21, 0x67]);
    assert_same_set(
        ISupraNativeCrossingCalls::SELECTORS,
        &[crossToMoveCall::SELECTOR],
        "the functions of ISupraNativeCrossing",
    );

    assert_error::<UnknownSelector>(UNKNOWN_SELECTOR.0, UNKNOWN_SELECTOR.1);
    assert_error::<MalformedInput>(MALFORMED_INPUT.0, MALFORMED_INPUT.1);
    assert_error::<NotACall>("NotACall()", [0x52, 0xb2, 0xe1, 0xe5]);
    assert_error::<StaticCall>("StaticCall()", [0x1d, 0x53, 0x8e, 0x3a]);
    assert_error::<NotWholeQuants>("NotWholeQuants()", [0x54, 0xfe, 0xec, 0xdd]);
    assert_error::<AmountTooLarge>("AmountTooLarge()", [0x06, 0x25, 0x04, 0x01]);
    assert_error::<BadRecipient>("BadRecipient()", [0x67, 0xa2, 0xcc, 0x26]);
    assert_error::<SettlementDisabled>("SettlementDisabled()", [0xad, 0xff, 0x81, 0xb5]);
    assert_error::<BacklogFull>("BacklogFull()", [0xbf, 0x5a, 0xef, 0xb8]);
    assert_same_set(
        ISupraNativeCrossingErrors::SELECTORS,
        &[
            UnknownSelector::SELECTOR,
            MalformedInput::SELECTOR,
            NotACall::SELECTOR,
            StaticCall::SELECTOR,
            NotWholeQuants::SELECTOR,
            AmountTooLarge::SELECTOR,
            BadRecipient::SELECTOR,
            SettlementDisabled::SELECTOR,
            BacklogFull::SELECTOR,
        ],
        "the errors of ISupraNativeCrossing",
    );

    assert_event::<NativeCrossingToMove>(
        "NativeCrossingToMove(bytes32,address,bytes32,uint256)",
        b256!("0xf54db30b56b0d1ff3aac68b7368ab780b36f8af2e1980cb0c94a355d89fc84aa"),
    );
    assert_event::<NativeCrossingFromMove>(
        "NativeCrossingFromMove(bytes32,address,uint256)",
        b256!("0xeb92f00ae1449f5ec894595973acc45046a692dc4111e9ae3282ea58fe23624d"),
    );
    assert_same_set(
        ISupraNativeCrossingEvents::SELECTORS,
        &[
            NativeCrossingToMove::SIGNATURE_HASH.0,
            NativeCrossingFromMove::SIGNATURE_HASH.0,
        ],
        "the events of ISupraNativeCrossing",
    );
}

/// Distinct, recognisable parameter values for the event-layout tests below, so that a
/// parameter landing in the wrong topic or data word cannot go unnoticed.
const SETTLEMENT_ID: B256 =
    b256!("0x1111111111111111111111111111111111111111111111111111111111111111");
const ACCOUNT: Address = address!("0x2222222222222222222222222222222222222222");
const MOVE_ADDRESS: B256 =
    b256!("0x3333333333333333333333333333333333333333333333333333333333333333");

/// `UndoneReadCharged(uint256 gasCharged, uint256 gasUsedBeforeCharge)` has no `indexed`
/// parameter: its only topic is the event's own, and both parameters are data words in
/// declaration order.
#[test]
fn undone_read_charged_carries_both_parameters_in_its_data() {
    let event = ISupraRandomness::UndoneReadCharged {
        gasCharged: U256::from(7),
        gasUsedBeforeCharge: U256::from(9),
    };
    let log = event.encode_log_data();

    assert_eq!(
        log.topics(),
        [ISupraRandomness::UndoneReadCharged::SIGNATURE_HASH]
    );
    let mut data = U256::from(7).to_be_bytes_vec();
    data.extend(U256::from(9).to_be_bytes_vec());
    assert_eq!(log.data.as_ref(), data.as_slice());

    let decoded = ISupraRandomness::UndoneReadCharged::decode_log_data(&log)
        .expect("the log decodes as the event it was encoded from");
    assert_eq!(decoded, event);
}

/// `NativeCrossingToMove(bytes32 indexed settlementId, address indexed sender, bytes32 indexed
/// recipient, uint256 amountQuants)`: the three `indexed` parameters are topics 1 to 3 in
/// declaration order, the address left-padded to a word, and `amountQuants` is the one data
/// word.
#[test]
fn native_crossing_to_move_indexes_settlement_id_sender_and_recipient() {
    let event = ISupraNativeCrossing::NativeCrossingToMove {
        settlementId: SETTLEMENT_ID,
        sender: ACCOUNT,
        recipient: MOVE_ADDRESS,
        amountQuants: U256::from(5),
    };
    let log = event.encode_log_data();

    assert_eq!(
        log.topics(),
        [
            ISupraNativeCrossing::NativeCrossingToMove::SIGNATURE_HASH,
            SETTLEMENT_ID,
            ACCOUNT.into_word(),
            MOVE_ADDRESS,
        ]
    );
    assert_eq!(
        log.data.as_ref(),
        U256::from(5).to_be_bytes_vec().as_slice()
    );

    let decoded = ISupraNativeCrossing::NativeCrossingToMove::decode_log_data(&log)
        .expect("the log decodes as the event it was encoded from");
    assert_eq!(decoded, event);
}

/// `NativeCrossingFromMove(bytes32 indexed settlementId, address indexed recipient, uint256
/// amountQuants)`: the two `indexed` parameters are topics 1 and 2 in declaration order, the
/// address left-padded to a word, and `amountQuants` is the one data word.
#[test]
fn native_crossing_from_move_indexes_settlement_id_and_recipient() {
    let event = ISupraNativeCrossing::NativeCrossingFromMove {
        settlementId: SETTLEMENT_ID,
        recipient: ACCOUNT,
        amountQuants: U256::from(5),
    };
    let log = event.encode_log_data();

    assert_eq!(
        log.topics(),
        [
            ISupraNativeCrossing::NativeCrossingFromMove::SIGNATURE_HASH,
            SETTLEMENT_ID,
            ACCOUNT.into_word(),
        ]
    );
    assert_eq!(
        log.data.as_ref(),
        U256::from(5).to_be_bytes_vec().as_slice()
    );

    let decoded = ISupraNativeCrossing::NativeCrossingFromMove::decode_log_data(&log)
        .expect("the log decodes as the event it was encoded from");
    assert_eq!(decoded, event);
}

/// The return value of each entry point decodes from one ABI word as the type the
/// interface declares, so a consumer encoding a precompile's answer by hand can check it
/// against the binding.
#[test]
fn return_values_decode_as_the_declared_types() {
    let word = |value: u64| U256::from(value).to_be_bytes_vec();

    let micros = ISupraBlockTimestamp::microsecondsCall::abi_decode_returns(&word(42))
        .expect("one word decodes as uint64");
    assert_eq!(micros, 42_u64);

    let cap = ISupraEvmGasConfig::txGasLimitCapCall::abi_decode_returns(&word(43))
        .expect("one word decodes as uint64");
    assert_eq!(cap, 43_u64);

    let price = ISupraEvmGasConfig::minGasPriceCall::abi_decode_returns(&word(44))
        .expect("one word decodes as uint256");
    assert_eq!(price, U256::from(44));

    let crossing_gas = ISupraEvmGasConfig::crossingGasCostCall::abi_decode_returns(&word(46))
        .expect("one word decodes as uint64");
    assert_eq!(crossing_gas, 46_u64);

    let quants = ISupraNativeCrossing::crossToMoveCall::abi_decode_returns(&word(45))
        .expect("one word decodes as uint64");
    assert_eq!(quants, 45_u64);

    let seed = ISupraRandomness::seedAtCall::abi_decode_returns(MOVE_ADDRESS.as_slice())
        .expect("one word decodes as bytes32");
    assert_eq!(seed, MOVE_ADDRESS);

    let value = ISupraRandomness::nextCall::abi_decode_returns(SETTLEMENT_ID.as_slice())
        .expect("one word decodes as bytes32");
    assert_eq!(value, SETTLEMENT_ID);
}
