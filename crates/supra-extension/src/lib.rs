//! # revm-supra-extension
//! Supra extensions of the transactions to support automation feature and block based checks

#[cfg(feature = "build-utils")]
pub mod build_utils;
pub mod contracts;
pub mod errors;
#[cfg(test)]
mod solidity_enums;
// Public for `supra_contract_bindings::precompiles`, the ABIs of the Supra precompiles; see
// that module. The lints are relaxed for the `sol!` output, which carries no docs of its own
// and does not implement `Debug` for every generated type.
#[allow(missing_docs, missing_debug_implementations)]
#[allow(elided_lifetimes_in_paths)]
pub mod supra_contract_bindings;
pub mod transactions;
pub use crate::supra_contract_bindings::supra_contracts_bindings::{
    LibCommon::{CycleDetails, CycleState, TaskState, TaskType},
    SupraContractsBindings::*,
};
