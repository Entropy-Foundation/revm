//! Set of transactions introduced as part of the supra extension
pub mod automated_transaction;
pub mod automation_record;
pub mod block_metadata;
pub mod history_storage;

use alloy::primitives::{ChainId, B256};
use alloy_consensus::transaction::Transaction;
use context::TxEnv;
use primitives::supra_constants::VM_SIGNER;

/// The execution environment of `tx`, a system transaction sent by [`VM_SIGNER`], on the chain
/// `chain_id`. `tx_hash` is the hash the node gives the transaction.
///
/// The price is the one `tx` reports: its gas price, which the trait also reports as the max fee,
/// and its priority fee.
fn vm_signer_tx_env(tx: &impl Transaction, chain_id: ChainId, tx_hash: B256) -> TxEnv {
    TxEnv {
        tx_type: tx.ty(),
        caller: VM_SIGNER,
        gas_limit: tx.gas_limit(),
        gas_price: tx.max_fee_per_gas(),
        kind: tx.kind(),
        value: tx.value(),
        data: tx.input().clone(),
        nonce: tx.nonce(),
        chain_id: Some(chain_id),
        gas_priority_fee: tx.max_priority_fee_per_gas(),
        tx_hash,
        ..Default::default()
    }
}

/// The effective tip per gas of a fixed-price system transaction charged `price` at `base_fee`:
/// the part of the price above the base fee, or zero when the base fee is at or above the price.
///
/// It is always `Some`. alloy's default `Transaction::effective_tip_per_gas` returns `None` once
/// the base fee exceeds the price, which describes a transaction refused at that base fee. No Supra
/// system transaction (an automated transaction, an automation registry record, block-metadata) is
/// refused for its price: revm skips the base-fee floor for an execution mode that charges no gas,
/// so a gasless one runs at a price of zero at any base fee, and the node schedules a paid
/// automated transaction at or above the base fee.
#[inline]
pub fn fixed_price_effective_tip(price: u128, base_fee: u64) -> Option<u128> {
    Some(price.saturating_sub(u128::from(base_fee)))
}

#[cfg(test)]
mod tests {
    use super::fixed_price_effective_tip;

    #[test]
    fn fixed_price_effective_tip_is_price_above_base_fee_floored_at_zero() {
        assert_eq!(fixed_price_effective_tip(5_000, 0), Some(5_000));
        assert_eq!(fixed_price_effective_tip(5_000, 100), Some(4_900));
        assert_eq!(fixed_price_effective_tip(5_000, 5_000), Some(0));
        assert_eq!(fixed_price_effective_tip(5_000, 9_999), Some(0));
        assert_eq!(fixed_price_effective_tip(0, u64::MAX), Some(0));
        assert_eq!(fixed_price_effective_tip(u128::MAX, 0), Some(u128::MAX));
    }
}
