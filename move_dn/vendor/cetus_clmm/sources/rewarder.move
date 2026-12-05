#[allow(unused_field, unused_type_parameter)]
module cetusclmm::rewarder {
    use sui::bag::{Self, Bag};
    use sui::balance::{Self, Balance};

    public struct RewarderGlobalVault has key, store {
        id: UID,
        balances: Bag,
    }

    #[test_only]
    public fun create_vault_for_testing(ctx: &mut TxContext): RewarderGlobalVault {
        RewarderGlobalVault {
            id: object::new(ctx),
            balances: bag::new(ctx),
        }
    }

    #[test_only]
    public fun add_reward_for_testing<CoinType>(
        vault: &mut RewarderGlobalVault,
        bal: Balance<CoinType>,
    ) {
        let key = std::type_name::with_defining_ids<CoinType>();
        if (bag::contains(&vault.balances, key)) {
            let existing: &mut Balance<CoinType> = bag::borrow_mut(&mut vault.balances, key);
            balance::join(existing, bal);
        } else {
            bag::add(&mut vault.balances, key, bal);
        };
    }

    public(package) fun withdraw_reward<CoinType>(
        vault: &mut RewarderGlobalVault,
        amount: u64,
    ): Balance<CoinType> {
        if (amount == 0) {
            return balance::zero<CoinType>()
        };
        let key = std::type_name::with_defining_ids<CoinType>();
        if (bag::contains(&vault.balances, key)) {
            let existing: &mut Balance<CoinType> = bag::borrow_mut(&mut vault.balances, key);
            let avail = balance::value(existing);
            let take = if (avail >= amount) { amount } else { avail };
            balance::split(existing, take)
        } else {
            balance::zero<CoinType>()
        }
    }

    #[test_only]
    public fun destroy_vault_for_testing<CoinType>(vault: RewarderGlobalVault) {
        let RewarderGlobalVault { id, mut balances } = vault;
        let key = std::type_name::with_defining_ids<CoinType>();
        if (bag::contains(&balances, key)) {
            let rem: Balance<CoinType> = bag::remove(&mut balances, key);
            balance::destroy_for_testing(rem);
        };
        bag::destroy_empty(balances);
        object::delete(id);
    }
}

