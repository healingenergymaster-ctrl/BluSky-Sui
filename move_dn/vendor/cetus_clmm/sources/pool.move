#[allow(unused_field, unused_type_parameter, unused_variable)]
module cetusclmm::pool {
    use sui::balance::{Self, Balance};
    use sui::clock::Clock;
    use sui::table::{Self, Table};
    use cetusclmm::config::GlobalConfig;
    use cetusclmm::position::{Self, Position};
    use cetusclmm::rewarder::{Self, RewarderGlobalVault};

    const E18: u256 = 1_000_000_000_000_000_000;
    const FEE_DENOM: u256 = 1_000_000;

    public struct Pool<phantom CoinTypeA, phantom CoinTypeB> has key, store {
        id: UID,
        bal_a: Balance<CoinTypeA>,
        bal_b: Balance<CoinTypeB>,
        fee_a: Balance<CoinTypeA>,
        fee_b: Balance<CoinTypeB>,
        current_sqrt_price: u128,
        tick_spacing: u32,
        fee_rate: u64,
        /// Mock LP ratio: raw_B per raw_A scaled by 1e18 (for realistic CLMM tests)
        /// If `single_sided_b_only == true`, add_liquidity takes 0 A and 100% B.
        lp_ratio_b_per_a_e18: u256,
        single_sided_b_only: bool,
        pos_a: Table<ID, u64>,
        pos_b: Table<ID, u64>,
        pos_reward: Table<ID, u64>,
    }

    public struct AddLiquidityReceipt<phantom CoinTypeA, phantom CoinTypeB> {
        pool_id: ID,
        amount_a: u64,
        amount_b: u64,
    }

    public struct FlashSwapReceipt<phantom CoinTypeA, phantom CoinTypeB> {
        pool_id: ID,
        a2b: bool,
        pay_amount: u64,
    }

    fun sqrt_price_to_ratio_e18(sqrt_price: u128): u256 {
        let sp = (sqrt_price as u256);
        (((sp * sp) >> 64) * E18) >> 64
    }

    public fun current_sqrt_price<CoinTypeA, CoinTypeB>(pool: &Pool<CoinTypeA, CoinTypeB>): u128 {
        pool.current_sqrt_price
    }

    public fun tick_spacing<CoinTypeA, CoinTypeB>(pool: &Pool<CoinTypeA, CoinTypeB>): u32 {
        pool.tick_spacing
    }

    public fun fee_rate<CoinTypeA, CoinTypeB>(pool: &Pool<CoinTypeA, CoinTypeB>): u64 {
        pool.fee_rate
    }

    public fun get_position_amounts_v2<CoinTypeA, CoinTypeB>(
        pool: &Pool<CoinTypeA, CoinTypeB>,
        position_id: ID,
    ): (u64, u64) {
        let a = if (table::contains(&pool.pos_a, position_id)) { *table::borrow(&pool.pos_a, position_id) } else { 0 };
        let b = if (table::contains(&pool.pos_b, position_id)) { *table::borrow(&pool.pos_b, position_id) } else { 0 };
        (a, b)
    }

    public fun get_position_fee<CoinTypeA, CoinTypeB>(
        pool: &Pool<CoinTypeA, CoinTypeB>,
        _position_id: ID,
    ): (u64, u64) {
        (balance::value(&pool.fee_a), balance::value(&pool.fee_b))
    }

    public fun open_position<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        tick_lower: u32,
        tick_upper: u32,
        ctx: &mut TxContext,
    ): Position {
        let pos = position::new_position(object::id(pool), tick_lower, tick_upper, ctx);
        let pid = object::id(&pos);
        table::add(&mut pool.pos_a, pid, 0);
        table::add(&mut pool.pos_b, pid, 0);
        table::add(&mut pool.pos_reward, pid, 0);
        pos
    }

    public fun close_position<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_nft: Position,
    ) {
        assert!(position::pool_id(&position_nft) == object::id(pool), 10);
        let pid = object::id(&position_nft);
        if (table::contains(&pool.pos_reward, pid)) {
            let rem_reward = table::remove(&mut pool.pos_reward, pid);
            assert!(rem_reward == 0, 7);
        };
        if (table::contains(&pool.pos_a, pid)) { let _ = table::remove(&mut pool.pos_a, pid); };
        if (table::contains(&pool.pos_b, pid)) { let _ = table::remove(&mut pool.pos_b, pid); };
        position::destroy_position(position_nft);
    }

    public fun add_liquidity_fix_coin<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_nft: &mut Position,
        amount: u64,
        fix_amount_a: bool,
        _clock: &Clock,
    ): AddLiquidityReceipt<CoinTypeA, CoinTypeB> {
        assert!(position::pool_id(position_nft) == object::id(pool), 11);
        let (amt_a, amt_b) = if (pool.single_sided_b_only) {
            assert!(!fix_amount_a, 12);
            (0u64, amount)
        } else if (pool.lp_ratio_b_per_a_e18 == 0) {
            assert!(fix_amount_a, 13);
            (amount, 0u64)
        } else if (fix_amount_a) {
            let b = ((((amount as u256) * pool.lp_ratio_b_per_a_e18) + E18 - 1) / E18) as u64;
            (amount, b)
        } else {
            let a = ((((amount as u256) * E18) + pool.lp_ratio_b_per_a_e18 - 1) / pool.lp_ratio_b_per_a_e18) as u64;
            (a, amount)
        };
        let delta_liq = if (amt_a >= amt_b) { (amt_a as u128) * 1000 } else { (amt_b as u128) * 1000 };
        position::add_liq(position_nft, delta_liq);
        let pid = object::id(position_nft);
        if (table::contains(&pool.pos_a, pid)) {
            let pa = table::borrow_mut(&mut pool.pos_a, pid);
            *pa = *pa + amt_a;
        } else {
            table::add(&mut pool.pos_a, pid, amt_a);
        };
        if (table::contains(&pool.pos_b, pid)) {
            let pb = table::borrow_mut(&mut pool.pos_b, pid);
            *pb = *pb + amt_b;
        } else {
            table::add(&mut pool.pos_b, pid, amt_b);
        };
        AddLiquidityReceipt<CoinTypeA, CoinTypeB> {
            pool_id: object::id(pool),
            amount_a: amt_a,
            amount_b: amt_b,
        }
    }

    public fun add_liquidity_pay_amount<CoinTypeA, CoinTypeB>(
        receipt: &AddLiquidityReceipt<CoinTypeA, CoinTypeB>,
    ): (u64, u64) {
        (receipt.amount_a, receipt.amount_b)
    }

    public fun repay_add_liquidity<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        balance_a: Balance<CoinTypeA>,
        balance_b: Balance<CoinTypeB>,
        receipt: AddLiquidityReceipt<CoinTypeA, CoinTypeB>,
    ) {
        let AddLiquidityReceipt { pool_id, amount_a, amount_b } = receipt;
        assert!(pool_id == object::id(pool), 1);
        assert!(balance::value(&balance_a) == amount_a, 14);
        assert!(balance::value(&balance_b) == amount_b, 15);
        balance::join(&mut pool.bal_a, balance_a);
        balance::join(&mut pool.bal_b, balance_b);
    }

    public fun remove_liquidity<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_nft: &mut Position,
        delta_liquidity: u128,
        _clock: &Clock,
    ): (Balance<CoinTypeA>, Balance<CoinTypeB>) {
        assert!(position::pool_id(position_nft) == object::id(pool), 16);
        let total_liq = position::liquidity(position_nft);
        assert!(total_liq >= delta_liquidity, 2);
        if (delta_liquidity == 0) {
            return (balance::zero<CoinTypeA>(), balance::zero<CoinTypeB>())
        };
        let pid = object::id(position_nft);
        let pa_ref = table::borrow_mut(&mut pool.pos_a, pid);
        let pb_ref = table::borrow_mut(&mut pool.pos_b, pid);
        let cur_a = *pa_ref;
        let cur_b = *pb_ref;
        let out_a = (((delta_liquidity as u256) * (cur_a as u256)) / (total_liq as u256)) as u64;
        let out_b = (((delta_liquidity as u256) * (cur_b as u256)) / (total_liq as u256)) as u64;
        *pa_ref = cur_a - out_a;
        *pb_ref = cur_b - out_b;
        position::sub_liq(position_nft, delta_liquidity);
        (
            balance::split(&mut pool.bal_a, out_a),
            balance::split(&mut pool.bal_b, out_b),
        )
    }

    public fun collect_fee<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_nft: &Position,
        _recalculate: bool,
    ): (Balance<CoinTypeA>, Balance<CoinTypeB>) {
        assert!(position::pool_id(position_nft) == object::id(pool), 3);
        let fa = balance::withdraw_all(&mut pool.fee_a);
        let fb = balance::withdraw_all(&mut pool.fee_b);
        (fa, fb)
    }

    public fun collect_reward<CoinTypeA, CoinTypeB, CoinTypeC>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_nft: &Position,
        vault: &mut RewarderGlobalVault,
        _recalculate: bool,
        _clock: &Clock,
    ): Balance<CoinTypeC> {
        assert!(position::pool_id(position_nft) == object::id(pool), 3);
        let pid = object::id(position_nft);
        let owed = if (table::contains(&pool.pos_reward, pid)) {
            let r_ref = table::borrow_mut(&mut pool.pos_reward, pid);
            let amt = *r_ref;
            *r_ref = 0;
            amt
        } else {
            0
        };
        rewarder::withdraw_reward<CoinTypeC>(vault, owed)
    }

    public fun flash_swap<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        a2b: bool,
        by_amount_in: bool,
        amount: u64,
        sqrt_price_limit: u128,
        _clock: &Clock,
    ): (Balance<CoinTypeA>, Balance<CoinTypeB>, FlashSwapReceipt<CoinTypeA, CoinTypeB>) {
        // Mirror Mainnet Cetus sqrt_price_limit directional guard:
        // a2b decreases sqrt_price (limit < current); !a2b increases sqrt_price (limit > current)
        if (a2b) {
            assert!(sqrt_price_limit < pool.current_sqrt_price, 26);
        } else {
            assert!(sqrt_price_limit > pool.current_sqrt_price, 26);
        };
        let ratio_e18 = sqrt_price_to_ratio_e18(pool.current_sqrt_price);
        let fee_num = FEE_DENOM - (pool.fee_rate as u256);
        if (a2b) {
            if (by_amount_in) {
                let net_a = ((amount as u256) * fee_num) / FEE_DENOM;
                let out_b = ((net_a * ratio_e18) / E18) as u64;
                (
                    balance::zero<CoinTypeA>(),
                    balance::split(&mut pool.bal_b, out_b),
                    FlashSwapReceipt { pool_id: object::id(pool), a2b: true, pay_amount: amount },
                )
            } else {
                // Exact output `amount` of CoinB, compute required CoinA
                let out_b = amount;
                let net_a = (((out_b as u256) * E18) + ratio_e18 - 1) / ratio_e18;
                let pay_a = (((net_a * FEE_DENOM) + fee_num - 1) / fee_num) as u64;
                (
                    balance::zero<CoinTypeA>(),
                    balance::split(&mut pool.bal_b, out_b),
                    FlashSwapReceipt { pool_id: object::id(pool), a2b: true, pay_amount: pay_a },
                )
            }
        } else {
            if (by_amount_in) {
                let net_b = ((amount as u256) * fee_num) / FEE_DENOM;
                let out_a = ((net_b * E18) / ratio_e18) as u64;
                (
                    balance::split(&mut pool.bal_a, out_a),
                    balance::zero<CoinTypeB>(),
                    FlashSwapReceipt { pool_id: object::id(pool), a2b: false, pay_amount: amount },
                )
            } else {
                let out_a = amount;
                let net_b = (((out_a as u256) * ratio_e18) + E18 - 1) / E18;
                let pay_b = (((net_b * FEE_DENOM) + fee_num - 1) / fee_num) as u64;
                (
                    balance::split(&mut pool.bal_a, out_a),
                    balance::zero<CoinTypeB>(),
                    FlashSwapReceipt { pool_id: object::id(pool), a2b: false, pay_amount: pay_b },
                )
            }
        }
    }

    public fun swap_pay_amount<CoinTypeA, CoinTypeB>(
        receipt: &FlashSwapReceipt<CoinTypeA, CoinTypeB>,
    ): u64 {
        receipt.pay_amount
    }

    public fun repay_flash_swap<CoinTypeA, CoinTypeB>(
        _config: &GlobalConfig,
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        balance_a: Balance<CoinTypeA>,
        balance_b: Balance<CoinTypeB>,
        receipt: FlashSwapReceipt<CoinTypeA, CoinTypeB>,
    ) {
        let FlashSwapReceipt { pool_id, a2b, pay_amount } = receipt;
        assert!(pool_id == object::id(pool), 20);
        if (a2b) {
            assert!(balance::value(&balance_a) == pay_amount, 21);
            assert!(balance::value(&balance_b) == 0, 22);
        } else {
            assert!(balance::value(&balance_b) == pay_amount, 23);
            assert!(balance::value(&balance_a) == 0, 24);
        };
        balance::join(&mut pool.bal_a, balance_a);
        balance::join(&mut pool.bal_b, balance_b);
    }

    #[test_only]
    public fun new_for_testing<CoinTypeA, CoinTypeB>(
        bal_a: Balance<CoinTypeA>,
        bal_b: Balance<CoinTypeB>,
        current_sqrt_price: u128,
        tick_spacing: u32,
        fee_rate: u64,
        ctx: &mut TxContext,
    ): Pool<CoinTypeA, CoinTypeB> {
        let ratio = sqrt_price_to_ratio_e18(current_sqrt_price);
        Pool {
            id: object::new(ctx),
            bal_a,
            bal_b,
            fee_a: balance::zero<CoinTypeA>(),
            fee_b: balance::zero<CoinTypeB>(),
            current_sqrt_price,
            tick_spacing,
            fee_rate,
            lp_ratio_b_per_a_e18: ratio,
            single_sided_b_only: false,
            pos_a: table::new<ID, u64>(ctx),
            pos_b: table::new<ID, u64>(ctx),
            pos_reward: table::new<ID, u64>(ctx),
        }
    }

    #[test_only]
    public fun set_sqrt_price_for_testing<CoinTypeA, CoinTypeB>(
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        new_sqrt_price: u128,
        sync_lp_ratio: bool,
    ) {
        pool.current_sqrt_price = new_sqrt_price;
        if (sync_lp_ratio) {
            pool.lp_ratio_b_per_a_e18 = sqrt_price_to_ratio_e18(new_sqrt_price);
            pool.single_sided_b_only = false;
        };
    }

    #[test_only]
    public fun set_lp_ratio_for_testing<CoinTypeA, CoinTypeB>(
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        lp_ratio_b_per_a_e18: u256,
        single_sided_b_only: bool,
    ) {
        pool.lp_ratio_b_per_a_e18 = lp_ratio_b_per_a_e18;
        pool.single_sided_b_only = single_sided_b_only;
    }

    #[test_only]
    public fun set_position_amounts_for_testing<CoinTypeA, CoinTypeB>(
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_id: ID,
        new_a: u64,
        new_b: u64,
    ) {
        *table::borrow_mut(&mut pool.pos_a, position_id) = new_a;
        *table::borrow_mut(&mut pool.pos_b, position_id) = new_b;
    }

    #[test_only]
    public fun add_fees_for_testing<CoinTypeA, CoinTypeB>(
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        fee_a: Balance<CoinTypeA>,
        fee_b: Balance<CoinTypeB>,
    ) {
        balance::join(&mut pool.fee_a, fee_a);
        balance::join(&mut pool.fee_b, fee_b);
    }

    #[test_only]
    public fun set_position_reward_for_testing<CoinTypeA, CoinTypeB>(
        pool: &mut Pool<CoinTypeA, CoinTypeB>,
        position_id: ID,
        reward_owed: u64,
    ) {
        if (table::contains(&pool.pos_reward, position_id)) {
            *table::borrow_mut(&mut pool.pos_reward, position_id) = reward_owed;
        } else {
            table::add(&mut pool.pos_reward, position_id, reward_owed);
        };
    }

    #[test_only]
    public fun destroy_for_testing<CoinTypeA, CoinTypeB>(pool: Pool<CoinTypeA, CoinTypeB>) {
        let Pool {
            id,
            bal_a,
            bal_b,
            fee_a,
            fee_b,
            current_sqrt_price: _,
            tick_spacing: _,
            fee_rate: _,
            lp_ratio_b_per_a_e18: _,
            single_sided_b_only: _,
            pos_a,
            pos_b,
            pos_reward,
        } = pool;
        balance::destroy_for_testing(bal_a);
        balance::destroy_for_testing(bal_b);
        balance::destroy_for_testing(fee_a);
        balance::destroy_for_testing(fee_b);
        table::drop(pos_a);
        table::drop(pos_b);
        table::drop(pos_reward);
        object::delete(id);
    }
}

