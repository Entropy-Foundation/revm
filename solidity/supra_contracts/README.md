## Supra EVM system contracts

The contracts the Supra EVM deploys at genesis (`crates/supra-extension/src/contracts/generator.rs`):

- `MultiSignatureWallet`, behind a `BeaconProxy` whose beacon is `MultisigBeacon`. Genesis deploys
  one instance, the foundation wallet (`FoundationWallet`), which owns the other system contracts.
- `WrappedSupra`.
- `BlockMeta`, behind an `ERC1967Proxy`. Runs its registered `(target, selector, gasLimit)` entries
  once per block from the `BlockMetadata` system transaction (`blockPrologue`).
- The automation registry, an EIP-2535 `Diamond` (`AutomationRegistry`) with `DiamondCutFacet`,
  `DiamondLoupeFacet`, `OwnershipFacet`, `ConfigFacet`, `RegistryFacet`, `RegistryViewFacet`,
  `CoreFacet` and `CoreViewFacet`. Ownership of the Diamond moves in two steps, as on `BlockMeta`
  and `MultisigBeacon`: `transferOwnership` nominates an account (zero cancels the nomination) and
  the transfer completes when that account calls `acceptOwnership`. A `diamondCut` Remove action
  naming an administration selector (`diamondCut`, `owner`, `transferOwnership`, `pendingOwner`,
  `acceptOwnership`) reverts. A Replace action for them is accepted, and the Diamond checks only
  that the new facet is a contract: verifying that it implements them correctly is the owner's
  responsibility.

The tooling is [Foundry](https://book.getfoundry.sh/).

## Usage

### Install dependencies

The dependencies are git submodules under `lib/`:

```shell
git submodule update --init --recursive
```

### Build

```shell
forge build
```

### Test

```shell
forge test
```

### Deploying the automation registry on a chain without it

`deploy_automation_registry.sh` deploys `WrappedSupra` and the automation registry `Diamond` with
`script/DeployWrappedSupra.s.sol` and `script/DeployDiamond.s.sol`, for local testing. It reads
`RPC_URL`, the deployer's Foundry keystore account (`ETH_KEYSTORE_ACCOUNT`, with the password file
`ETH_PASSWORD`) and the registry's initial parameters from the environment or `.env`;
`./deploy_automation_registry.sh --help` lists them and shows an example against anvil. `script/DeployBlockMeta.s.sol`
and `script/DeployMultisig.s.sol` deploy the other two system contracts the same way. A Supra
chain does not need any of these: genesis deploys all of them.

## Post-genesis governance actions

Genesis deploys `BlockMeta` and the automation registry with the foundation wallet as their owner,
and leaves `BlockMeta` with no registered entries. Until the registry's `monitorCycleEnd()` is
registered there, the automation cycle never ends and every registered task stays pending. The
registration is a governance action of the foundation wallet, as are the other owner-only calls
below.

`submit_governance_action.sh <action>` runs one action through the wallet: the first owner submits
it, the listed owners that have not confirmed it yet confirm it until the wallet's
`numConfirmationsRequired` is met, and the first owner executes it. Each step is a `forge script`
from `script/GovActions.s.sol`, signed with an owner's keystore. Before signing anything, the
driver prints the chain id and checks that every listed keystore belongs to a wallet owner.

| Action | Effect | Refused before submitting when |
|---|---|---|
| `InitializeCycleMonitoring` | `BlockMeta.register(AutomationRegistry, monitorCycleEnd.selector, SelectorGasLimit)` | `BlockMetadata` is not owned by the wallet; `AutomationRegistry` has no code; `SelectorGasLimit` is zero; `monitorCycleEnd` is already registered; `SelectorGasLimit` is above `BlockMeta.maxRegistrableGasLimit()` |
| `EnableDisableAutomation` | `CoreFacet.enableAutomation()` or `disableAutomation()`, per `EnableAutomation` | `AutomationRegistry` is not owned by the wallet; automation is already in the requested state |
| `AuthorizeAccount` | `ConfigFacet.grantAuthorization(AccountToAuthorize)`, which allows an account to register system tasks | `AutomationRegistry` is not owned by the wallet; `AccountToAuthorize` is the zero address or already authorized, or has code that is not an EIP-7702 delegation and does not declare `IAutomationTaskOwner` (the foundation wallet is such an account) |

These are the conditions under which the submitted call would revert when the owners execute it.
A refused submission costs nothing and prints the values it compared; an action that fails only at
execution has already cost the submitter and every confirming owner a transaction. The checks read
committed state, so they do not see an identical action that is still pending in the wallet: resume
that one (below) rather than submitting it again.

### Prerequisites

- `forge` and `cast`, and `forge build` run once in this directory.
- Keystores (Web3 Secret Storage JSON, as written by `cast wallet new` or `cast wallet import`) of
  at least `numConfirmationsRequired` owners of the foundation wallet, all with one password.
- An EVM balance on each signing owner. Genesis credits no EVM balance, so on a new chain the
  owners have to be funded first, by crossing SUPRA from the Move side
  (`supra move account transfer-to-evm`). 100 SUPRA per owner covers many actions.

The full sequence for bringing a newly genesised Supra chain to running automation, including the
funding, is in smr-moonshot `docs/operations/evm-automation-bring-up-runbook.md`.

### Environment

Exported, or written to a `.env` file in this directory (git ignores it). A variable already set in
the environment takes precedence over the same name in `.env`, and the driver says when it does, so
a leftover `.env` cannot redirect an explicitly configured run. `.env` lines are `NAME=value`, read
literally, without shell expansion. Only the variables in the table below are read from `.env`; the
driver ignores any other name there and says so. `GOV_TXN_INDEX` and `GOV_TXN_CONTENT_HASH`, which
resume a pending action, are read from the environment only.

| Variable | Used by | Value |
|---|---|---|
| `EVM_RPC_URL` | all | EVM JSON-RPC endpoint, e.g. `https://rpc-devnet.supra.com/rpc/v1/eth` |
| `EVM_FOUNDATION_OWNERS` | all | Signing owners' keystore paths, space separated; the first submits and executes |
| `CLI_PROFILE_PASSWORD` | all | The keystores' password; handed to Foundry as a private temporary file, never on the command line |
| `FoundationWallet` | all | Foundation wallet address |
| `Timeout` | all | Seconds the submitted action stays executable, at most the wallet's maximum (30 days unless changed) |
| `BlockMetadata` | `InitializeCycleMonitoring` | `BlockMeta` proxy address |
| `AutomationRegistry` | all three actions | Automation registry `Diamond` address |
| `SelectorGasLimit` | `InitializeCycleMonitoring` | Gas `blockPrologue` gives `monitorCycleEnd` in every block |
| `EnableAutomation` | `EnableDisableAutomation` | `true` or `false` |
| `AccountToAuthorize` | `AuthorizeAccount` | Account to authorize |

`FoundationWallet`, `BlockMetadata` and `AutomationRegistry` are the keys of the on-chain
`0x1::evm_config::EvmContractsDetails` resource, which holds the addresses genesis deployed:

```shell
curl -s <rest-url>/rpc/v3/accounts/0x1/resources/0x1%3A%3Aevm_config%3A%3AEvmContractsDetails
```

The resource drops leading zero bytes from an address, so a value shorter than 40 hex digits is
left-padded with zeros.

### Sizing `SelectorGasLimit`

- **Upper bound.** `BlockMeta.maxRegistrableGasLimit()`. The gas limits of all registered
  entries, `BlockMeta.ENTRY_GAS_RESERVE` (16,500) for each entry and
  `BlockMeta.PROLOGUE_GAS_RESERVE` (12,000) once must fit in 63/64 * 63/64 of
  `BlockMeta.BLOCK_METADATA_GAS_LIMIT()`, 16,777,216, the gas limit the node executes the
  block-metadata transaction with: the reserves cover `blockPrologue`'s own gas, and each 63/64
  is a forwarding step that keeps 1/64, the proxy's call to the implementation and the call to
  each entry. With them every entry receives its whole gas limit
  (Entropy-Foundation/smr-moonshot#5339). `BlockMeta.register` refuses a registration over it,
  and `InitializeCycleMonitoring` refuses to submit one. With no other entries the bound is
  16,228,524.
- **Lower bound.** The worst-case cost of `monitorCycleEnd` at the registry's current
  `taskCapacity + sysTaskCapacity` (C), plus headroom. Tasks removed during a cycle stay in the
  ordered task list until `monitorCycleEnd` compacts it, so the worst case is a cycle end over
  fewer than 7C/3 entries (Entropy-Foundation/smr-moonshot#4920): 3,126,023 gas at the 200-task
  cap, measured before refunds as on a chain (`test/MonitorCycleEndGas.t.sol`, churn tests;
  `crates/supra-extension/src/AUTOMATION_REGISTRY_GAS_GUIDE.md`, "Trigger calls"); for
  instance 4,000,000 at 200 tasks. An entry that runs out of gas emits `CallFailed` and
  nothing else: the cycle stops advancing without any error.
- The smr-moonshot localnet end-to-end tests register 9,000,000.

Nothing checks the registered limit when the task capacities change later. Re-check it whenever
either capacity is raised.

### Running an action

```shell
export EVM_RPC_URL=https://rpc-devnet.supra.com/rpc/v1/eth
export EVM_FOUNDATION_OWNERS="owner0.json owner1.json owner2.json"
export CLI_PROFILE_PASSWORD=...
export FoundationWallet=0x... BlockMetadata=0x... AutomationRegistry=0x...
export Timeout=1800 SelectorGasLimit=9000000

./submit_governance_action.sh InitializeCycleMonitoring
```

### Resuming a pending action

A run that stops after the submission, for example because a confirming owner has no balance or an
RPC call failed, leaves the action pending in the wallet until its `Timeout` passes. Running the
same command again would submit a second, identical action, which reverts at execution once the
first has run. Resume the pending one instead, with the index and content hash the first run
printed (`Confirming transaction <index> (content hash <hash>)`):

```shell
GOV_TXN_INDEX=<index> GOV_TXN_CONTENT_HASH=<hash> ./submit_governance_action.sh InitializeCycleMonitoring
```

The driver checks that the wallet holds a live action with that content hash at that index, skips
the owners that have already confirmed it, collects the remaining confirmations from the listed
owners and executes it. `EVM_FOUNDATION_OWNERS` may then list fewer than
`numConfirmationsRequired` keystores, as long as they cover the confirmations still missing.

### Verifying

```shell
# The registered entries, in execution order.
cast call ${BlockMetadata} "getExecutions()(address[],bytes4[])" --rpc-url ${EVM_RPC_URL}

# The gas registered for monitorCycleEnd. Reverts with SelectorNotRegistered when it is not registered.
cast call ${BlockMetadata} "getExecutionGasLimit(address,bytes4)(uint64)" \
  ${AutomationRegistry} "$(cast sig 'monitorCycleEnd()')" --rpc-url ${EVM_RPC_URL}

# The automation feature's state, and the cycle (index, start time, duration, state).
cast call ${AutomationRegistry} "isAutomationEnabled()(bool)" --rpc-url ${EVM_RPC_URL}
cast call ${AutomationRegistry} "getCycleInfo()(uint64,uint64,uint64,uint8)" --rpc-url ${EVM_RPC_URL}
```

## Automation tasks of the foundation

The foundation wallet does not own automation tasks (smr-moonshot #4922). It declares no ERC-165
interface, so the registry's `register` and `registerSystemTask` refuse it with
`UnsupportedTaskOwner`, and the `AuthorizeAccount` action refuses to authorize it.

Tasks the foundation wants registered are owned by a separate task owner contract that the wallet
administers:

1. Write the contract on `src/AutomationTaskOwnerBase.sol`, with external functions that act on
   the registry restricted to its owner. `src/SystemTaskOwner.sol` is a reference for system
   tasks: an `Ownable2Step` owner that cannot be renounced, registration, cancellation and stopping
   of system tasks, and a refusal of native SUPRA, since system tasks are charged no fees. It is
   not deployed at genesis; adapt it to the task's requirements.
2. Deploy it from the wallet with `MultiSignatureWallet.deployContract`, so that the wallet is the
   deployer and therefore the owner.
3. For system tasks, authorize the contract (not the wallet) with the `AuthorizeAccount` action.
4. Register, cancel and stop its tasks through wallet transactions to the contract.

Steps 2 and 4 have no governance action yet: the actions are written once the foundation has a
concrete task, against that task's requirements.

Rules for the task owner contract and its tasks:

- The contract is used for nothing else. It is never made the owner, pending owner, admin or role
  holder of any contract, and it is never authorized for anything except system task submission.
  It holds only the WSUPRA and native SUPRA its own tasks need.
- Confirming a registration confirms every execution of that payload until the task ends. The
  owners review the payload, the target, the predicate and its target, the expiry time and, for a
  user task, the value and gas each execution spends, as a standing instruction and not as a
  single call.
- A task that is no longer wanted is cancelled or stopped through the contract. Changing the
  wallet's owners or threshold does not end a task.

`test/ContractOwnedTasks.t.sol` covers the refusal of the wallet and the procedure above with a
`SystemTaskOwner`; `test/SystemTaskOwner.t.sol` covers the reference contract itself.
