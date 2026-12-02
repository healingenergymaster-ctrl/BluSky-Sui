#[allow(unused_field, unused_variable)]
module lending_core::storage {
    use sui::table::{Self, Table};

    const RAY: u256 = 1_000_000_000_000_000_000_000_000_000;

    public struct ReserveConfig has store, copy, drop {
        oracle_id: u8,
        ltv: u256,
        liq_threshold: u256,
    }

    public struct UserKey has copy, drop, store {
        asset: u8,
        user: address,
    }

    public struct Storage has key, store {
        id: UID,
        reserves: Table<u8, ReserveConfig>,
        collateral: Table<UserKey, u256>,
        loan: Table<UserKey, u256>,
        asset_ids: vector<u8>,
    }

    public fun get_oracle_id(storage: &Storage, asset: u8): u8 {
        table::borrow(&storage.reserves, asset).oracle_id
    }

    public fun get_asset_ltv(storage: &Storage, asset: u8): u256 {
        table::borrow(&storage.reserves, asset).ltv
    }

    public fun get_user_balance(storage: &mut Storage, asset: u8, user: address): (u256, u256) {
        let key = UserKey { asset, user };
        let coll = if (table::contains(&storage.collateral, key)) {
            *table::borrow(&storage.collateral, key)
        } else {
            0
        };
        let debt = if (table::contains(&storage.loan, key)) {
            *table::borrow(&storage.loan, key)
        } else {
            0
        };
        (coll, debt)
    }

    public(package) fun get_liq_threshold(storage: &Storage, asset: u8): u256 {
        table::borrow(&storage.reserves, asset).liq_threshold
    }

    public(package) fun asset_ids(storage: &Storage): &vector<u8> {
        &storage.asset_ids
    }

    public(package) fun add_collateral(storage: &mut Storage, asset: u8, user: address, norm_amount: u256) {
        let key = UserKey { asset, user };
        if (table::contains(&storage.collateral, key)) {
            let v = table::borrow_mut(&mut storage.collateral, key);
            *v = *v + norm_amount;
        } else {
            table::add(&mut storage.collateral, key, norm_amount);
        };
    }

    public(package) fun sub_collateral(storage: &mut Storage, asset: u8, user: address, norm_amount: u256): u256 {
        let key = UserKey { asset, user };
        if (!table::contains(&storage.collateral, key)) {
            return 0
        };
        let v = table::borrow_mut(&mut storage.collateral, key);
        let actual = if (norm_amount > *v) { *v } else { norm_amount };
        *v = *v - actual;
        actual
    }

    public(package) fun add_loan(storage: &mut Storage, asset: u8, user: address, norm_amount: u256) {
        let key = UserKey { asset, user };
        if (table::contains(&storage.loan, key)) {
            let v = table::borrow_mut(&mut storage.loan, key);
            *v = *v + norm_amount;
        } else {
            table::add(&mut storage.loan, key, norm_amount);
        };
    }

    public(package) fun sub_loan(storage: &mut Storage, asset: u8, user: address, norm_amount: u256): u256 {
        let key = UserKey { asset, user };
        if (!table::contains(&storage.loan, key)) {
            return norm_amount // entire amount is excess
        };
        let v = table::borrow_mut(&mut storage.loan, key);
        if (norm_amount >= *v) {
            let excess = norm_amount - *v;
            *v = 0;
            excess
        } else {
            *v = *v - norm_amount;
            0
        }
    }

    #[test_only]
    public fun new_for_testing(ctx: &mut TxContext): Storage {
        Storage {
            id: object::new(ctx),
            reserves: table::new<u8, ReserveConfig>(ctx),
            collateral: table::new<UserKey, u256>(ctx),
            loan: table::new<UserKey, u256>(ctx),
            asset_ids: vector[],
        }
    }

    #[test_only]
    public fun register_reserve_for_testing(
        storage: &mut Storage,
        asset: u8,
        oracle_id: u8,
        ltv_bps: u64,
        liq_threshold_bps: u64,
    ) {
        let cfg = ReserveConfig {
            oracle_id,
            ltv: (ltv_bps as u256) * (RAY / 10_000),
            liq_threshold: (liq_threshold_bps as u256) * (RAY / 10_000),
        };
        if (table::contains(&storage.reserves, asset)) {
            let r = table::borrow_mut(&mut storage.reserves, asset);
            *r = cfg;
        } else {
            table::add(&mut storage.reserves, asset, cfg);
            vector::push_back(&mut storage.asset_ids, asset);
        };
    }

    #[test_only]
    public fun accrue_interest_for_testing(
        storage: &mut Storage,
        asset: u8,
        user: address,
        extra_coll_norm: u256,
        extra_loan_norm: u256,
    ) {
        if (extra_coll_norm > 0) add_collateral(storage, asset, user, extra_coll_norm);
        if (extra_loan_norm > 0) add_loan(storage, asset, user, extra_loan_norm);
    }

    #[test_only]
    public fun destroy_for_testing(storage: Storage) {
        let Storage { id, reserves, collateral, loan, asset_ids: _ } = storage;
        table::drop(reserves);
        table::drop(collateral);
        table::drop(loan);
        object::delete(id);
    }
}

