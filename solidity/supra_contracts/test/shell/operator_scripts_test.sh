#!/bin/bash
# Tests for the operator shell scripts in solidity/supra_contracts:
#   deploy_automation_registry.sh, submit_governance_action.sh and script/dotenv.sh.
#
# The scripts drive `forge` and `cast`. Each test runs a script against stub `forge` and `cast`
# executables placed first on PATH: the stubs record their arguments and print the output a test
# sets through STUB_* variables, so the tests need no chain and no keystore.
#
# Usage: test/shell/operator_scripts_test.sh
#   TEST_BASH  the bash that runs the scripts under test (default: bash). Set it to a bash 3.2
#              binary to run them as macOS's /bin/bash would.
#
# Exits non-zero if any test fails.
set -uo pipefail

PROJECT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TEST_BASH=${TEST_BASH:-bash}

# The scripts run with this harness's environment. Every variable they read, from the environment
# or from .env, is unset here first, so that a variable set in the shell running the tests cannot
# change a result: only what a test exports reaches the scripts.
unset RPC_URL ETH_KEYSTORE_ACCOUNT ETH_PASSWORD MULTI_SIG WSUPRA \
    TASK_DURATION_CAP_SEC REGISTRY_MAX_GAS_CAP AUTOMATION_BASE_FEE_PER_SEC FLAT_REGISTRATION_FEE \
    CONGESTION_THRESHOLD_PERCENTAGE CONGESTION_BASE_FEE_PER_SEC CONGESTION_EXPONENT \
    MAX_CONGESTION_EXPONENT TASK_CAPACITY CYCLE_DURATION_SEC SYS_TASK_DURATION_CAP_SEC \
    SYS_REGISTRY_MAX_GAS_CAP SYS_TASK_CAPACITY AUTOMATION_ENABLED REGISTRATION_ENABLED \
    EVM_RPC_URL EVM_FOUNDATION_OWNERS CLI_PROFILE_PASSWORD FoundationWallet Timeout \
    BlockMetadata AutomationRegistry SelectorGasLimit AccountToAuthorize EnableAutomation \
    GOV_TXN_INDEX GOV_TXN_CONTENT_HASH FOUNDRY_SENDER
failures=0
tests=0

# ---------------------------------------------------------------------------------------------
# Fixture
# ---------------------------------------------------------------------------------------------

# Creates a scratch copy of the scripts under test in $WORK, with stub forge and cast in
# $WORK/bin. A copy rather than the project directory, so that a `.env` a test writes, and the
# files the scripts write (deploy.log, deployed.env), stay out of the project.
function setup() {
    WORK=$(mktemp -d)
    mkdir -p "${WORK}/project/script" "${WORK}/bin"
    cp "${PROJECT_DIR}/deploy_automation_registry.sh" \
        "${PROJECT_DIR}/submit_governance_action.sh" \
        "${PROJECT_DIR}/read_submitted_tx_index.sh" "${WORK}/project/"
    cp "${PROJECT_DIR}/script/dotenv.sh" "${WORK}/project/script/"
    ARGV_LOG="${WORK}/argv.log"
    : > "${ARGV_LOG}"

    # forge: records its arguments; `--sig digest()` prints STUB_DIGEST as the action scripts do;
    # a deployment prints the addresses deploy_automation_registry.sh scrapes.
    cat > "${WORK}/bin/forge" <<'STUB'
#!/bin/bash
echo "forge $*" >> "${ARGV_LOG}"
# FOUNDRY_SENDER, a variable forge reads, as forge would see it; the .env tests set it.
if [ -n "${FOUNDRY_SENDER+set}" ]; then echo "forge-env FOUNDRY_SENDER=${FOUNDRY_SENDER}" >> "${ARGV_LOG}"; fi
case " $* " in
    *" digest() "*) echo "TxnContentHash: ${STUB_DIGEST}" ;;
    *DeployWrappedSupra*) echo "WrappedSupra deployed at: 0x1111111111111111111111111111111111111111" ;;
    *DeployDiamond*) echo "Diamond deployed at: 0x2222222222222222222222222222222222222222" ;;
esac
exit 0
STUB
    # cast: records its arguments and answers the calls submit_governance_action.sh makes.
    cat > "${WORK}/bin/cast" <<'STUB'
#!/bin/bash
echo "cast $*" >> "${ARGV_LOG}"
case "$*" in
    chain-id*) echo 31337 ;;
    "wallet address"*) echo "${STUB_OWNER}" ;;
    *"getOwners()"*) echo "[${STUB_OWNER}]" ;;
    *"numConfirmationsRequired()"*) echo 1 ;;
    *"getTransactionContentHash("*) echo "${STUB_STORED_HASH}" ;;
    *"hasValidNumberOfConfirmations("*) echo true ;;
    *"isConfirmed("*) echo true ;;
    *) echo "unexpected cast call: $*" >&2; exit 1 ;;
esac
STUB
    chmod +x "${WORK}/bin/forge" "${WORK}/bin/cast"
    export ARGV_LOG
}

function teardown() {
    rm -rf "${WORK}"
}

# Runs the script $1 of the scratch project with the remaining arguments, under TEST_BASH, with
# the stubs first on PATH. The script inherits this harness's environment, from which the
# variables the scripts read were unset at the start, plus what the test exports.
# Sets STATUS and OUTPUT (stdout and stderr).
function run_script() {
    local script=$1
    shift
    OUTPUT=$(cd "${WORK}" && PATH="${WORK}/bin:${PATH}" "${TEST_BASH}" "${WORK}/project/${script}" "$@" 2>&1)
    STATUS=$?
}

# ---------------------------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------------------------

function fail() {
    echo "    FAIL: $*"
    echo "    output:"
    sed 's/^/      | /' <<< "${OUTPUT:-}"
    failed=1
}

function assert_status() {
    [ "${STATUS}" -eq "$1" ] || fail "exit status ${STATUS}, expected $1"
}

function assert_nonzero_status() {
    [ "${STATUS}" -ne 0 ] || fail "exit status 0, expected a failure"
}

function assert_output_contains() {
    grep -qF -- "$1" <<< "${OUTPUT}" || fail "output does not contain: $1"
}

function assert_logged() {
    grep -qF -- "$1" "${ARGV_LOG}" || fail "no forge/cast call contains: $1"
}

function assert_not_logged() {
    if grep -qF -- "$1" "${ARGV_LOG}"; then
        fail "a forge/cast call contains: $1"
    fi
}

# Runs the test function $1 in a fresh fixture and reports it.
function run_test() {
    local name=$1
    tests=$((tests + 1))
    failed=0
    setup
    (
        # Each test exports its own variables; the subshell keeps them from leaking into the next.
        "${name}"
        exit "${failed}"
    )
    if [ $? -eq 0 ]; then
        echo "ok   ${name}"
    else
        echo "FAIL ${name}"
        failures=$((failures + 1))
    fi
    teardown
}

# ---------------------------------------------------------------------------------------------
# deploy_automation_registry.sh
# ---------------------------------------------------------------------------------------------

function deploy_env() {
    export RPC_URL=http://localhost:8545
    export ETH_KEYSTORE_ACCOUNT=deployer
    export ETH_PASSWORD="${WORK}/password"
    printf 'secret' > "${ETH_PASSWORD}"
}

function test_deploy_help_prints_usage_and_exits_zero() {
    run_script deploy_automation_registry.sh --help
    assert_status 0
    assert_output_contains "Usage: deploy_automation_registry.sh"
    assert_output_contains "cast wallet import"
    assert_output_contains "ETH_KEYSTORE_ACCOUNT"
    assert_not_logged "forge"
}

function test_deploy_rejects_an_unknown_argument() {
    run_script deploy_automation_registry.sh --bogus
    assert_status 1
    assert_output_contains "Usage:"
}

function test_deploy_signs_with_the_keystore_account_and_no_private_key() {
    deploy_env
    run_script deploy_automation_registry.sh
    assert_status 0
    assert_logged "--account deployer"
    assert_logged "--password-file ${ETH_PASSWORD}"
    assert_not_logged "--private-key"
    assert_not_logged "secret"
    grep -qF "WSUPRA=0x1111111111111111111111111111111111111111" "${WORK}/project/deployed.env" \
        || fail "deployed.env does not hold the WrappedSupra address"
}

function test_deploy_requires_a_keystore_account() {
    deploy_env
    unset ETH_KEYSTORE_ACCOUNT
    run_script deploy_automation_registry.sh
    assert_nonzero_status
    assert_output_contains "ETH_KEYSTORE_ACCOUNT is required"
    assert_not_logged "forge"
}

function test_deploy_requires_an_existing_password_file() {
    deploy_env
    export ETH_PASSWORD="${WORK}/missing"
    run_script deploy_automation_registry.sh
    assert_nonzero_status
    assert_output_contains "ETH_PASSWORD names no file"
    assert_not_logged "forge"
}

# A relative ETH_PASSWORD names a file relative to the caller's directory, not to the project the
# script changes into before running forge.
function test_deploy_resolves_a_relative_password_file_from_the_callers_directory() {
    deploy_env
    export ETH_PASSWORD=password
    run_script deploy_automation_registry.sh
    assert_status 0
    assert_logged "--password-file ${WORK}/password"
}

# A .env value is not expanded by the shell, so the script expands a leading ~/ itself.
function test_deploy_expands_a_leading_tilde_in_a_dotenv_password_file() {
    deploy_env
    unset ETH_PASSWORD
    export HOME="${WORK}/home"
    mkdir -p "${HOME}"
    printf 'secret' > "${HOME}/deployer.pw"
    echo 'ETH_PASSWORD=~/deployer.pw' > "${WORK}/project/.env"
    run_script deploy_automation_registry.sh
    assert_status 0
    assert_logged "--password-file ${WORK}/home/deployer.pw"
}

# macOS ships realpath only from version 13, and the scripts must run on older releases too.
function test_scripts_do_not_call_realpath() {
    local script
    for script in deploy_automation_registry.sh submit_governance_action.sh script/dotenv.sh; do
        if grep -nE '(^|[^[:alnum:]_])realpath[[:space:]]' "${WORK}/project/${script}" \
                | grep -v '^[0-9]*:[[:space:]]*#'; then
            fail "${script} calls realpath"
        fi
    done
}

function test_deploy_reads_dotenv_as_data_without_running_it() {
    deploy_env
    unset RPC_URL
    cat > "${WORK}/project/.env" <<EOF
RPC_URL="http://from-dotenv:8545"
INJECTED=\$(touch ${WORK}/pwned-substitution)
touch ${WORK}/pwned-command
EOF
    run_script deploy_automation_registry.sh
    assert_status 0
    assert_logged "--rpc-url http://from-dotenv:8545"
    [ ! -e "${WORK}/pwned-substitution" ] || fail ".env command substitution was run"
    [ ! -e "${WORK}/pwned-command" ] || fail ".env command line was run"
}

# .env can set only the variables the script documents: any other name, such as one forge reads,
# is ignored with a message.
function test_deploy_dotenv_ignores_names_the_script_does_not_read() {
    deploy_env
    unset RPC_URL
    printf 'RPC_URL=http://from-dotenv:8545\nFOUNDRY_SENDER=0x00000000000000000000000000000000000000ee\n' \
        > "${WORK}/project/.env"
    run_script deploy_automation_registry.sh
    assert_status 0
    assert_output_contains "Ignoring FOUNDRY_SENDER"
    assert_logged "--rpc-url http://from-dotenv:8545"
    assert_not_logged "forge-env FOUNDRY_SENDER"
}

# The resume variables are read from the environment only, so a pair left in .env does not make a
# run resume a pending transaction.
function test_submit_dotenv_ignores_the_resume_variables() {
    resume_env
    unset GOV_TXN_INDEX GOV_TXN_CONTENT_HASH
    printf 'GOV_TXN_INDEX=3\nGOV_TXN_CONTENT_HASH=%s\n' "${STORED_HASH}" > "${WORK}/project/.env"
    export STUB_DIGEST=${STORED_HASH}
    run_script submit_governance_action.sh EnableDisableAutomation
    assert_output_contains "Ignoring GOV_TXN_INDEX"
    assert_output_contains "Ignoring GOV_TXN_CONTENT_HASH"
    if grep -qF "Resuming pending transaction" <<< "${OUTPUT}"; then
        fail "a resume variable from .env was used"
    fi
}

# load_dotenv refuses to run without the list of names to read.
function test_load_dotenv_requires_the_names_to_read() {
    printf 'RPC_URL=http://from-dotenv:8545\n' > "${WORK}/project/.env"
    OUTPUT=$("${TEST_BASH}" -c 'source "$1"; load_dotenv "$2"' _ \
        "${WORK}/project/script/dotenv.sh" "${WORK}/project/.env" 2>&1)
    STATUS=$?
    assert_status 1
    assert_output_contains "no variable names given"
}

function test_dotenv_does_not_override_the_environment() {
    deploy_env
    printf 'RPC_URL=http://from-dotenv:8545\n' > "${WORK}/project/.env"
    run_script deploy_automation_registry.sh
    assert_status 0
    assert_logged "--rpc-url http://localhost:8545"
    assert_not_logged "from-dotenv"
}

# ---------------------------------------------------------------------------------------------
# submit_governance_action.sh, resume path
# ---------------------------------------------------------------------------------------------

STORED_HASH=0xabcdef0000000000000000000000000000000000000000000000000000000001
OTHER_HASH=0xabcdef0000000000000000000000000000000000000000000000000000000002

# A resume of the pending transaction at index 3, whose stored hash is STORED_HASH, with one
# listed owner and a quorum of one.
function resume_env() {
    export STUB_OWNER=0x00000000000000000000000000000000000000aa
    export STUB_STORED_HASH=${STORED_HASH}
    export EVM_RPC_URL=http://localhost:8545
    export EVM_FOUNDATION_OWNERS="${WORK}/owner.json"
    : > "${EVM_FOUNDATION_OWNERS}"
    export CLI_PROFILE_PASSWORD=secret
    export FoundationWallet=0x00000000000000000000000000000000000000bb
    export Timeout=3600
    export GOV_TXN_INDEX=3
    # Upper case, as an operator may paste it: the comparisons ignore case.
    GOV_TXN_CONTENT_HASH=$(tr '[:lower:]' '[:upper:]' <<< "${STORED_HASH}")
    export GOV_TXN_CONTENT_HASH="0x${GOV_TXN_CONTENT_HASH#0X}"
}

function test_resume_continues_when_the_named_action_is_the_pending_one() {
    resume_env
    export STUB_DIGEST=${STORED_HASH}
    run_script submit_governance_action.sh EnableDisableAutomation
    assert_status 0
    assert_logged "GovActions.s.sol:EnableDisableAutomation --sig digest()"
    assert_logged "GovActions.s.sol:ExecuteTxn"
    assert_output_contains "Resuming pending transaction 3"
    # The digest is computed without signing or broadcasting.
    grep "digest()" "${ARGV_LOG}" | grep -qE -- "--broadcast|--keystore|--password-file" \
        && fail "the digest run signs or broadcasts"
}

function test_resume_refuses_a_different_action_than_the_pending_one() {
    resume_env
    export STUB_DIGEST=${OTHER_HASH}
    run_script submit_governance_action.sh AuthorizeAccount
    assert_nonzero_status
    assert_output_contains "is not AuthorizeAccount with the"
    assert_not_logged "GovActions.s.sol:VoteForTxn"
    assert_not_logged "GovActions.s.sol:ExecuteTxn"
}

function test_resume_refuses_a_hash_that_differs_from_the_stored_one() {
    resume_env
    export STUB_DIGEST=${STORED_HASH}
    export GOV_TXN_CONTENT_HASH=${OTHER_HASH}
    run_script submit_governance_action.sh EnableDisableAutomation
    assert_nonzero_status
    assert_output_contains "has content hash ${STORED_HASH}, not ${OTHER_HASH}"
    assert_not_logged "GovActions.s.sol:ExecuteTxn"
}

function test_resume_refuses_when_no_digest_is_printed() {
    resume_env
    export STUB_DIGEST=""
    run_script submit_governance_action.sh EnableDisableAutomation
    assert_nonzero_status
    assert_output_contains "refusing to resume an unknown transaction"
    assert_not_logged "GovActions.s.sol:ExecuteTxn"
}

# ---------------------------------------------------------------------------------------------
# Static checks
# ---------------------------------------------------------------------------------------------

# bash 3.2, macOS's /bin/bash, has no case-modifying expansions (${var,,}, ${var^^}), no
# associative arrays and no mapfile/readarray; the scripts must not use them.
function test_scripts_use_no_bash4_only_constructs() {
    local script
    for script in deploy_automation_registry.sh submit_governance_action.sh script/dotenv.sh; do
        if grep -nE '\$\{[^}]*(,,?|\^\^?)\}|declare -A|local -A|mapfile|readarray' \
                "${WORK}/project/${script}" | grep -v '^[0-9]*:[[:space:]]*#'; then
            fail "${script} uses a construct bash 3.2 does not support"
        fi
    done
}

for test_name in $(declare -F | awk '{print $3}' | grep '^test_'); do
    run_test "${test_name}"
done

echo
echo "${tests} tests, ${failures} failed (scripts run with ${TEST_BASH}: $("${TEST_BASH}" -c 'echo ${BASH_VERSION}'))"
[ "${failures}" -eq 0 ]
