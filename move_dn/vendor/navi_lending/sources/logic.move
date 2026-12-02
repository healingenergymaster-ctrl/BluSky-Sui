module lending_core::logic {
    use sui::clock::Clock;
    use oracle::oracle::{Self, PriceOracle};
    use lending_core::storage::{Self, Storage};

    const RAY: u256 = 1_000_000_000_000_000_000_000_000_000;
    const U256_MAX: u256 = 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff;
    const EInvalidPrice: u64 = 1001;

    fun pow10(exp: u8): u256 {
        let mut r: u256 = 1;
        let mut i: u8 = 0;
        while (i < exp) {
            r = r * 10;
            i = i + 1;
        };
        r
    }

    fun calculate_value(clock: &Clock, price_oracle: &PriceOracle, norm_amount: u256, oracle_id: u8): u256 {
        let (valid, price, dec) = oracle::get_token_price(clock, price_oracle, oracle_id);
        assert!(valid && price > 0, EInvalidPrice);
        (norm_amount * price) / pow10(dec)
    }

    public fun user_collateral_balance(storage: &mut Storage, asset: u8, user: address): u256 {
        let (coll, _) = storage::get_user_balance(storage, asset, user);
        coll
    }

    public fun user_loan_balance(storage: &mut Storage, asset: u8, user: address): u256 {
        let (_, loan) = storage::get_user_balance(storage, asset, user);
        loan
    }

    public fun user_collateral_value(
        clock: &Clock,
        price_oracle: &PriceOracle,
        storage: &mut Storage,
        asset: u8,
        user: address,
    ): u256 {
        let bal = user_collateral_balance(storage, asset, user);
        if (bal == 0) return 0;
        let oracle_id = storage::get_oracle_id(storage, asset);
        calculate_value(clock, price_oracle, bal, oracle_id)
    }

    public fun user_loan_value(
        clock: &Clock,
        price_oracle: &PriceOracle,
        storage: &mut Storage,
        asset: u8,
        user: address,
    ): u256 {
        let bal = user_loan_balance(storage, asset, user);
        if (bal == 0) return 0;
        let oracle_id = storage::get_oracle_id(storage, asset);
        calculate_value(clock, price_oracle, bal, oracle_id)
    }

    /// Exact Mainnet signature: logic::user_health_factor(&Clock, &mut Storage, &PriceOracle, address) -> u256
    public fun user_health_factor(
        clock: &Clock,
        storage: &mut Storage,
        price_oracle: &PriceOracle,
        user: address,
    ): u256 {
        let assets = *storage::asset_ids(storage);
        let len = vector::length(&assets);
        let mut weighted_coll_ray: u256 = 0;
        let mut total_loan_usd: u256 = 0;
        let mut i = 0;
        while (i < len) {
            let asset = *vector::borrow(&assets, i);
            let (coll, loan) = storage::get_user_balance(storage, asset, user);
            if (coll > 0 || loan > 0) {
                let oracle_id = storage::get_oracle_id(storage, asset);
                if (coll > 0) {
                    let val = calculate_value(clock, price_oracle, coll, oracle_id);
                    let threshold = storage::get_liq_threshold(storage, asset);
                    weighted_coll_ray = weighted_coll_ray + (val * threshold);
                };
                if (loan > 0) {
                    let val = calculate_value(clock, price_oracle, loan, oracle_id);
                    total_loan_usd = total_loan_usd + val;
                };
            };
            i = i + 1;
        };
        if (total_loan_usd == 0) {
            return U256_MAX
        };
        weighted_coll_ray / total_loan_usd
    }

    public(package) fun is_healthy_for_borrow(
        clock: &Clock,
        storage: &mut Storage,
        price_oracle: &PriceOracle,
        user: address,
    ): bool {
        let assets = *storage::asset_ids(storage);
        let len = vector::length(&assets);
        let mut max_borrow_ray: u256 = 0;
        let mut total_loan_usd: u256 = 0;
        let mut i = 0;
        while (i < len) {
            let asset = *vector::borrow(&assets, i);
            let (coll, loan) = storage::get_user_balance(storage, asset, user);
            if (coll > 0 || loan > 0) {
                let oracle_id = storage::get_oracle_id(storage, asset);
                if (coll > 0) {
                    let val = calculate_value(clock, price_oracle, coll, oracle_id);
                    let ltv = storage::get_asset_ltv(storage, asset);
                    max_borrow_ray = max_borrow_ray + (val * ltv);
                };
                if (loan > 0) {
                    let val = calculate_value(clock, price_oracle, loan, oracle_id);
                    total_loan_usd = total_loan_usd + val;
                };
            };
            i = i + 1;
        };
        if (total_loan_usd == 0) return true;
        (max_borrow_ray / total_loan_usd) >= RAY
    }
}

