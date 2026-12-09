//! Configuration for the EVM. Containing [`SpecId`].

pub mod gas;
pub mod gas_params;

pub use gas_params::{GasId, GasParams};

use auto_impl::auto_impl;
use core::{fmt::Debug, hash::Hash};
use primitives::{hardfork::SpecId, Address, TxKind, U256};

/// Describes execution context of the transaction.
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
#[derive(Clone, Copy, Debug, Eq, PartialEq, Default)]
pub enum ExecutionMode {
    #[default]
    /// Executing user submitted transaction.
    User,
    /// Executing automated transaction.
    Automated,
    /// Executing governance sponsored automated transaction.
    AutomatedGasless,
    /// Executing an automation task's predicate.
    ///
    /// The run is always discarded, and it fails if it leaves a lasting change to an account or
    /// to storage: a storage write, a nonce, code or non-zero balance change, an account created
    /// or self-destructed. Changes made inside a frame that reverted are undone with that frame
    /// and do not count. Transient storage writes, logs and account or storage warming are
    /// permitted; they last only until the end of the transaction, and the run discards them.
    /// See `Handler::execution_result` and `JournalTr::has_state_mutations`.
    ReadOnly,
    /// Executing governance native transaction.
    System,
    /// When transactions are executed in genesis mode.
    Genesis,
}

impl ExecutionMode {
    /// Returns true if the transaction pays for its gas.
    ///
    /// A transaction in a mode that returns false pays no fee: no fee is deducted from the
    /// caller's balance and none is reimbursed, the block beneficiary is not rewarded, and the
    /// EIP-7623 calldata floor does not apply.
    ///
    /// Run through `Handler::run`, such a transaction otherwise has its gas accounted for as in
    /// any other mode, the EIP-3529 refund cap included. Run through `Handler::run_system_call`,
    /// as a [`ExecutionMode::System`] transaction is by the Supra node, it skips post-execution,
    /// and its result reports the gas spent less the refund the execution accumulated, uncapped.
    pub const fn charges_gas(&self) -> bool {
        match self {
            ExecutionMode::User | ExecutionMode::Automated => true,
            ExecutionMode::AutomatedGasless
            | ExecutionMode::System
            | ExecutionMode::Genesis
            | ExecutionMode::ReadOnly => false,
        }
    }

    /// Returns true if the transaction's nonce is checked against its sender's nonce, and the
    /// sender's nonce is incremented.
    ///
    /// Only [`ExecutionMode::User`] and [`ExecutionMode::Genesis`] transactions are sequenced by
    /// the sender's nonce. Transactions in the other modes are built by the node, and the node
    /// selects the execution mode from the transaction's type:
    /// - [`ExecutionMode::Automated`] and [`ExecutionMode::AutomatedGasless`] run a task of the
    ///   automation registry. The node builds the task's transaction anew in every block in which
    ///   the task's predicate holds, so the same task runs repeatedly against the same sender
    ///   nonce. Each run is identified by its transaction hash, which the node computes over the
    ///   whole transaction, including the height of the block it runs in.
    /// - [`ExecutionMode::ReadOnly`] runs a task's predicate, and its changes are discarded.
    /// - [`ExecutionMode::System`] transactions are sent by `VM_SIGNER` or by the EIP-2935 system
    ///   address, and are not sequenced by the sender's nonce: the node builds them for the block
    ///   it executes. `VM_SIGNER` also deploys the genesis contracts, and its nonce advances in
    ///   [`ExecutionMode::Genesis`].
    ///
    /// Replay protection for the modes that return false is the node's responsibility: revm
    /// executes the transaction it is given in the mode it is given.
    pub const fn updates_nonce(&self) -> bool {
        matches!(self, ExecutionMode::User | ExecutionMode::Genesis)
    }

    /// Returns true if the execution context is for governance native transaction
    pub const fn is_system(&self) -> bool {
        matches!(self, ExecutionMode::System)
    }

    /// Returns true if the execution context is for governance genesis transaction
    pub const fn is_genesis(&self) -> bool {
        matches!(self, ExecutionMode::Genesis)
    }

    /// Returns true if the execution context is configured for read-only execution, which leaves
    /// no lasting change to accounts or storage. See [`ExecutionMode::ReadOnly`] for what is
    /// permitted.
    pub const fn is_read_only(&self) -> bool {
        matches!(self, ExecutionMode::ReadOnly)
    }

    /// Returns true if EIP-3607 is applied to the transaction's sender, i.e. a sender whose code is
    /// neither empty nor an EIP-7702 delegation designation is refused.
    ///
    /// EIP-3607 refuses a signed transaction whose sender has code. Only a [`ExecutionMode::User`]
    /// transaction is signed by its sender. In every other mode the node builds the transaction
    /// and its sender from chain state rather than from a signature:
    /// - [`ExecutionMode::Automated`] and [`ExecutionMode::AutomatedGasless`] run a registered
    ///   automation task with its owner as sender. The owner is the account that registered the
    ///   task, and may be a contract. The transaction is a call from the owner to the task's
    ///   target, so the owner's code runs only if that call reaches the owner.
    /// - [`ExecutionMode::ReadOnly`] runs an automation task's predicate with the same sender. Its
    ///   state changes are discarded.
    /// - [`ExecutionMode::Genesis`] deploys the genesis contracts.
    /// - [`ExecutionMode::System`] transactions are sent by the VM signer or by the EIP-2935 system
    ///   address, the only senders `Handler::validate_caller` admits there, and neither has code.
    ///
    /// The EIP-7702 delegation exemption applies in every mode. The `disable_eip3607` option of the
    /// EVM configuration, where it is compiled in, disables the rule for a `User` transaction too.
    pub const fn enforces_eip3607(&self) -> bool {
        matches!(self, ExecutionMode::User)
    }

    /// Contract creation is supported only in user and genesis execution modes.
    /// In Automation*, System mode contract deployment is not supported, as nonce update is not
    /// expected in these 2 modes.
    /// [`ExecutionMode::ReadOnly`] permits no lasting state change, and creating a contract is one.
    pub const fn supports_contract_creation(&self) -> bool {
        matches!(self, ExecutionMode::User | ExecutionMode::Genesis)
    }
}

/// Configuration for the EVM.
#[auto_impl(&, &mut, Box, Arc)]
pub trait Cfg {
    /// Specification id type, it requires to be convertible to `SpecId` so it can be used
    /// by default in mainnet.
    type Spec: Into<SpecId> + Clone;

    /// Returns the chain ID of the EVM that is compared with the transaction's chain ID.
    fn chain_id(&self) -> u64;

    /// Returns whether the transaction's chain ID check is enabled.
    fn tx_chain_id_check(&self) -> bool;

    /// Returns the gas limit cap for the transaction.
    ///
    /// Cap is introduced in [`EIP-7825: Transaction Gas Limit Cap`](https://eips.ethereum.org/EIPS/eip-7825)
    /// with initial cap of 30M gas.
    ///
    /// Value before EIP-7825 is `u64::MAX`.
    fn tx_gas_limit_cap(&self) -> u64;

    /// Specification id
    fn spec(&self) -> Self::Spec;

    /// Returns the maximum number of blobs allowed per transaction.
    /// If it is None, check for max count will be skipped.
    fn max_blobs_per_tx(&self) -> Option<u64>;

    /// Returns the maximum code size for the given spec id.
    fn max_code_size(&self) -> usize;

    /// Returns the max initcode size for the given spec id.
    fn max_initcode_size(&self) -> usize;

    /// Returns whether the EIP-3607 (account clearing) is disabled.
    fn is_eip3607_disabled(&self) -> bool;

    /// Returns whether the EIP-3541 (disallowing new contracts with 0xEF prefix) is disabled.
    fn is_eip3541_disabled(&self) -> bool;

    /// Returns whether the EIP-7623 (increased calldata cost) is disabled.
    fn is_eip7623_disabled(&self) -> bool;

    /// Returns whether the balance check is disabled.
    fn is_balance_check_disabled(&self) -> bool;

    /// Returns whether the block gas limit check is disabled.
    fn is_block_gas_limit_disabled(&self) -> bool;

    /// Returns whether the nonce check is disabled.
    fn is_nonce_check_disabled(&self) -> bool;

    /// Returns whether the base fee check is disabled.
    fn is_base_fee_check_disabled(&self) -> bool;

    /// Returns whether the priority fee check is disabled.
    fn is_priority_fee_check_disabled(&self) -> bool;

    /// Returns whether the automation mode is enabled.
    fn execution_mode(&self) -> &ExecutionMode;
    /// Returns whether the fee charge is disabled.
    fn is_fee_charge_disabled(&self) -> bool;

    /// Returns whether [EIP-7708] (value transfers emit logs) is disabled.
    ///
    /// When it returns `false`, EIP-7708 applies while [EIP-8246] applies, which is at Cancun and
    /// every later spec unless [`Self::is_eip8246_disabled`] returns `true`: every non-zero value
    /// transfer to a different account emits a log, namely the transaction's value, a `CALL` with
    /// value, the endowment of a `CREATE` or `CREATE2`, and the balance a `SELFDESTRUCT` moves to
    /// another account. Fees emit no log. When
    /// [`Self::is_eip8246_delayed_clear_disabled`] returns `true`, an account still marked
    /// self-destructed when the state is committed is deleted with its balance, and no log
    /// records that.
    ///
    /// When it returns `true`, no transfer log is emitted. Where EIP-8246 does not apply, below
    /// Cancun or with EIP-8246 disabled, EIP-7708 does not apply either, whatever this returns.
    ///
    /// [EIP-7708]: https://eips.ethereum.org/EIPS/eip-7708
    /// [EIP-8246]: https://eips.ethereum.org/EIPS/eip-8246
    fn is_eip7708_disabled(&self) -> bool;

    /// Returns whether [EIP-8246] (`SELFDESTRUCT` does not burn the balance) is disabled.
    ///
    /// When it returns `false`, EIP-8246 applies at Cancun and every later spec: a `SELFDESTRUCT`
    /// to the executing account leaves the balance unchanged, and, unless
    /// [`Self::is_eip8246_delayed_clear_disabled`] returns `true`, an account marked for
    /// self-destruction that holds a balance at the end of its transaction keeps the balance with
    /// its nonce set to `0` and its code and storage cleared. With delayed clearing disabled, the
    /// clearing is left to the embedder, and an account still marked self-destructed when the
    /// state is committed is deleted with its balance.
    ///
    /// When it returns `true`, a `SELFDESTRUCT` to the executing account in the transaction that
    /// created it zeroes the balance, and an account marked for self-destruction is deleted with
    /// any balance it holds. Below Cancun EIP-8246 does not apply, whatever this returns.
    ///
    /// [EIP-8246]: https://eips.ethereum.org/EIPS/eip-8246
    fn is_eip8246_disabled(&self) -> bool;

    /// Returns whether the EIP-8246 delayed clearing of self-destructed accounts is disabled.
    ///
    /// When enabled, revm tracks all self-destructed addresses and, at the end of the
    /// transaction, clears the code, storage and nonce of any that still have a remaining
    /// balance while preserving the balance ([EIP-8246]). This can be disabled for performance
    /// reasons as it requires storing and iterating over all self-destructed accounts. When
    /// disabled, this clearing can be done outside of revm when applying accounts to database
    /// state.
    ///
    /// When it returns `true` while EIP-8246 applies, the clearing is left to the embedder: an
    /// account that self-destructs keeps its balance and stays marked self-destructed, and an
    /// account still marked self-destructed when the state is committed is deleted with its
    /// balance.
    ///
    /// [EIP-8246]: https://eips.ethereum.org/EIPS/eip-8246
    fn is_eip8246_delayed_clear_disabled(&self) -> bool;

    /// Returns the limit in bytes for the memory buffer.
    fn memory_limit(&self) -> u64;

    /// Returns the gas params for the EVM.
    fn gas_params(&self) -> &GasParams;

    /// Returns whether EIP-8037 (Amsterdam) state creation gas cost increase is enabled.
    ///
    /// When enabled, storage creation gas is tracked separately from regular gas
    /// via the reservoir model. EIP-8037 specifies concrete gas values based on
    /// `cost_per_state_byte` and adds a hash cost for deployed bytecode.
    fn is_amsterdam_eip8037_enabled(&self) -> bool;

    /// Returns whether EIP-2780 (Amsterdam) reduced intrinsic transaction gas
    /// is enabled.
    ///
    /// When enabled, the legacy `21,000` intrinsic base is replaced with the
    /// decomposed `TX_BASE_COST + to-based + value-based` model and top-level
    /// execution charges are applied for empty recipients with value and
    /// EIP-7702-delegated recipients.
    fn is_amsterdam_eip2780_enabled(&self) -> bool;
}

/// What bytecode analysis to perform
#[derive(Clone, Default, Debug, Eq, PartialEq, Hash)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
pub enum AnalysisKind {
    /// Do not perform bytecode analysis
    Raw,
    /// Perform bytecode analysis
    #[default]
    Analyse,
}

/// Transaction destination
pub type TransactTo = TxKind;

/// Create scheme
#[derive(Clone, Copy, Default, Debug, Eq, PartialEq, Hash)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
pub enum CreateScheme {
    /// Legacy create scheme of `CREATE`
    #[default]
    Create,
    /// Create scheme of `CREATE2`
    Create2 {
        /// Salt
        salt: U256,
    },
    /// Custom scheme where we set up the original address
    Custom {
        /// Custom contract creation address.
        address: Address,
    },
}

#[cfg(test)]
mod tests {
    use super::ExecutionMode;

    /// EIP-3607 is applied to `User` transactions only (#4469).
    #[test]
    fn eip3607_is_enforced_only_in_user_mode() {
        let modes = [
            (ExecutionMode::User, true),
            (ExecutionMode::Automated, false),
            (ExecutionMode::AutomatedGasless, false),
            (ExecutionMode::ReadOnly, false),
            (ExecutionMode::System, false),
            (ExecutionMode::Genesis, false),
        ];
        for (mode, expected) in modes {
            assert_eq!(mode.enforces_eip3607(), expected, "{mode:?}");
        }
    }
}
