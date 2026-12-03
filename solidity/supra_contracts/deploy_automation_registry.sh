#!/bin/bash
set -euo pipefail

# Deploys WrappedSupra and the automation registry Diamond to an EVM chain, for local testing.
# A Supra chain does not need it: EVM genesis deploys these contracts. See usage() below.

# cd and pwd rather than realpath, which macOS ships only from version 13.
THIS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

function usage() {
    cat <<USAGE
Usage: $(basename "$0") [-h|--help]

Deploys WrappedSupra and the automation registry Diamond with script/DeployWrappedSupra.s.sol
and script/DeployDiamond.s.sol, for local testing (for example against anvil). A Supra chain does
not need this script: EVM genesis deploys these contracts.

The deployer signs with a Foundry keystore account, so its private key is never passed on a
command line, where other local users could read it (ps, /proc/<pid>/cmdline). Create the account
once, entering the key at the prompt:

    cast wallet import <name> --interactive

Environment, exported or written to ${THIS_DIR}/.env. A variable already set in the environment
takes precedence over the same name in .env. .env is read as NAME=value lines, never run as shell
code, so it cannot run commands (see script/dotenv.sh). Only the names below are read from .env;
any other name there is ignored with a message.

  RPC_URL               JSON-RPC endpoint of the target chain, e.g. http://localhost:8545
  ETH_KEYSTORE_ACCOUNT  name of the keystore account in ~/.foundry/keystores that deploys
  ETH_PASSWORD          path of a file holding that keystore's password, readable only by you
                        (chmod 600). A relative path is relative to the directory you run this
                        script from, also when it is set in .env; a leading ~/ is expanded.
                        forge's output goes to deploy.log, so it cannot prompt for the password.
  MULTI_SIG and the registry's initial parameters, which script/DeployDiamond.s.sol reads:
    TASK_DURATION_CAP_SEC REGISTRY_MAX_GAS_CAP AUTOMATION_BASE_FEE_PER_SEC FLAT_REGISTRATION_FEE
    CONGESTION_THRESHOLD_PERCENTAGE CONGESTION_BASE_FEE_PER_SEC CONGESTION_EXPONENT
    MAX_CONGESTION_EXPONENT TASK_CAPACITY CYCLE_DURATION_SEC SYS_TASK_DURATION_CAP_SEC
    SYS_REGISTRY_MAX_GAS_CAP SYS_TASK_CAPACITY AUTOMATION_ENABLED REGISTRATION_ENABLED

Writes the forge output to ${THIS_DIR}/deploy.log and the deployed addresses to
${THIS_DIR}/deployed.env.

Example, against a local anvil node:

    cast wallet import anvil0 --interactive    # paste anvil's first private key
    (umask 077; printf '%s' '<keystore password>' > ~/.anvil0.pw)
    RPC_URL=http://localhost:8545 ETH_KEYSTORE_ACCOUNT=anvil0 ETH_PASSWORD=~/.anvil0.pw \\
        ./$(basename "$0")
USAGE
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    "") ;;
    *) usage >&2; exit 1 ;;
esac

# load_dotenv: reads .env as data, never as shell code; see script/dotenv.sh.
# shellcheck source=script/dotenv.sh
source "${THIS_DIR}/script/dotenv.sh"
# The variables usage() documents; load_dotenv ignores any other name in .env.
dotenv_names=(RPC_URL ETH_KEYSTORE_ACCOUNT ETH_PASSWORD MULTI_SIG
    TASK_DURATION_CAP_SEC REGISTRY_MAX_GAS_CAP AUTOMATION_BASE_FEE_PER_SEC FLAT_REGISTRATION_FEE
    CONGESTION_THRESHOLD_PERCENTAGE CONGESTION_BASE_FEE_PER_SEC CONGESTION_EXPONENT
    MAX_CONGESTION_EXPONENT TASK_CAPACITY CYCLE_DURATION_SEC SYS_TASK_DURATION_CAP_SEC
    SYS_REGISTRY_MAX_GAS_CAP SYS_TASK_CAPACITY AUTOMATION_ENABLED REGISTRATION_ENABLED)
if [ -f "${THIS_DIR}/.env" ]; then
    load_dotenv "${THIS_DIR}/.env" "${dotenv_names[@]}"
fi

: "${RPC_URL:?RPC_URL is required; run with --help for usage}"
: "${ETH_KEYSTORE_ACCOUNT:?ETH_KEYSTORE_ACCOUNT is required: the keystore account that deploys; run with --help for usage}"
: "${ETH_PASSWORD:?ETH_PASSWORD is required: the path of the keystore password file; run with --help for usage}"
# A leading ~/ is expanded here, because a value read from .env is taken literally. A relative
# path is made absolute, because forge runs from ${THIS_DIR}, after the cd below.
case "${ETH_PASSWORD}" in
    "~/"*) ETH_PASSWORD="${HOME}/${ETH_PASSWORD#\~/}" ;;
esac
case "${ETH_PASSWORD}" in
    /*) ;;
    *) ETH_PASSWORD="$(pwd)/${ETH_PASSWORD}" ;;
esac
if ! [ -f "${ETH_PASSWORD}" ]; then
    echo "ETH_PASSWORD names no file: ${ETH_PASSWORD}" >&2
    exit 1
fi

# The forge script paths below and the output files are relative to this project.
cd "${THIS_DIR}"

DEPLOY_LOG="deploy.log"
ENV_FILE="deployed.env"

# Arguments both deployments share. The keystore password reaches forge as a file path, not as a
# command-line value.
sign_args=(--rpc-url "${RPC_URL}" --account "${ETH_KEYSTORE_ACCOUNT}" --password-file "${ETH_PASSWORD}"
    --broadcast --skip-simulation -vvvv)

# Helper for cleaner + safer extraction
extract() {
    local result
    result=$(grep -m1 "$1" "$DEPLOY_LOG" | grep -o "0x[a-fA-F0-9]\{40\}")
    echo "${result:-NOT_FOUND}"
}

# ------------------------------------------------------------
# RUN FOUNDRY DEPLOY SCRIPT
# ------------------------------------------------------------
echo ""
echo "=== Deploying contracts ==="

forge script script/DeployWrappedSupra.s.sol:DeployWrappedSupra "${sign_args[@]}" > "$DEPLOY_LOG" 2>&1

WSUPRA=$(extract "WrappedSupra deployed at: ")
if [[ "$WSUPRA" == "NOT_FOUND" ]]; then
    echo "ERROR: WSUPRA address not found"
    exit 1
fi

export WSUPRA

forge script script/DeployDiamond.s.sol:DeployDiamond "${sign_args[@]}" >> "$DEPLOY_LOG" 2>&1

echo "Deployment logs saved to $DEPLOY_LOG"

# ------------------------------------------------------------
# PARSE DEPLOYED CONTRACT ADDRESSES
# ------------------------------------------------------------
echo ""
echo "=== Extracting deployed addresses ==="

DIAMOND_OWNER=$(extract "Diamond owner:")
DIAMOND=$(extract "Diamond deployed at:")
DIAMOND_CUT_FACET=$(extract "DiamondCutFacet deployed at:")
DIAMOND_LOUPE_FACET=$(extract "DiamondLoupeFacet deployed at:")
OWNERSHIP_FACET=$(extract "OwnershipFacet deployed at:")
CONFIG_FACET=$(extract "ConfigFacet deployed at:")
REGISTRY_FACET=$(extract "RegistryFacet deployed at:")
REGISTRY_VIEW_FACET=$(extract "RegistryViewFacet deployed at:")
CORE_FACET=$(extract "CoreFacet deployed at:")
CORE_VIEW_FACET=$(extract "CoreViewFacet deployed at:")
DIAMOND_INIT=$(extract "DiamondInit deployed at:")

# ------------------------------------------------------------
# WRITE TO .env
# ------------------------------------------------------------
echo ""
echo "=== Saving contract addresses to $ENV_FILE ==="
echo ""

cat <<EOF > "$ENV_FILE"
# Auto-generated deployment output

WSUPRA=$WSUPRA

DIAMOND_OWNER=$DIAMOND_OWNER
DIAMOND=$DIAMOND
DIAMOND_CUT_FACET=$DIAMOND_CUT_FACET
DIAMOND_LOUPE_FACET=$DIAMOND_LOUPE_FACET
OWNERSHIP_FACET=$OWNERSHIP_FACET
CONFIG_FACET=$CONFIG_FACET
REGISTRY_FACET=$REGISTRY_FACET
REGISTRY_VIEW_FACET=$REGISTRY_VIEW_FACET
CORE_FACET=$CORE_FACET
CORE_VIEW_FACET=$CORE_VIEW_FACET
DIAMOND_INIT=$DIAMOND_INIT
EOF

cat "$ENV_FILE"

echo ""
echo "=== Deployment Complete ==="