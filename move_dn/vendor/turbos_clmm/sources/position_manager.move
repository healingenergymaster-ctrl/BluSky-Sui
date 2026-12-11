#[allow(unused_field, unused_type_parameter, unused_variable)]
module turbos_clmm::position_manager {
    use sui::clock::{Self, Clock};
    use sui::coin::{Self, Coin};
    use sui::table::{Self, Table};
    use turbos_clmm::i32::{Self, I32};
    use turbos_clmm::math_liquidity;
    use turbos_clmm::math_tick;
    use turbos_clmm::pool::{Self, Pool, PoolRewardVault, Versioned};
    use turbos_clmm::position_nft::{Self, TurbosPositionNFT};

    public struct PosState has store, drop {
        pool_id: ID,
        tick_lower: I32,
        tick_upper: I32,
        liquidity: u128,
        tokens_owed_a: u64,
        tokens_owed_b: u64,
        reward_owed: u64,
    }

    public struct Positions has key, store {
        id: UID,
        states: Table<address, PosState>,
    }

    public fun get_position_info(
        positions: &Positions,
        nft_address: address,
    ): (I32, I32, u128) {
        let st = table::borrow(&positions.states, nft_address);
        (st.tick_lower, st.tick_upper, st.liquidity)
    }

    public fun mint_with_return_<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        positions: &mut Positions,
        mut coins_a: vector<Coin<CoinTypeA>>,
        mut coins_b: vector<Coin<CoinTypeB>>,
        tick_lower_index: u32,
        tick_lower_index_is_neg: bool,
        tick_upper_index: u32,
        tick_upper_index_is_neg: bool,
        amount_a_desired: u64,
        amount_b_desired: u64,
        amount_a_min: u64,
        amount_b_min: u64,
        deadline: u64,
        clock: &Clock,
        _versioned: &Versioned,
        ctx: &mut TxContext,
    ): (TurbosPositionNFT, Coin<CoinTypeA>, Coin<CoinTypeB>) {
        assert!(clock::timestamp_ms(clock) <= deadline, 8);
        assert!(vector::length(&coins_a) > 0, 4);
        assert!(vector::length(&coins_b) > 0, 4);

        let mut ca = coin::zero<CoinTypeA>(ctx);
        let mut cb = coin::zero<CoinTypeB>(ctx);
        while (!vector::is_empty(&coins_a)) { coin::join(&mut ca, vector::pop_back(&mut coins_a)); };
        while (!vector::is_empty(&coins_b)) { coin::join(&mut cb, vector::pop_back(&mut coins_b)); };
        vector::destroy_empty(coins_a);
        vector::destroy_empty(coins_b);

        let tl = i32::from_u32_neg(tick_lower_index, tick_lower_index_is_neg);
        let tu = i32::from_u32_neg(tick_upper_index, tick_upper_index_is_neg);
        let sqrt_p = pool::get_pool_sqrt_price(pool);
        let sqrt_l = math_tick::sqrt_price_from_tick_index(tl);
        let sqrt_u = math_tick::sqrt_price_from_tick_index(tu);

        let cap_a = if (coin::value(&ca) >= amount_a_desired) { amount_a_desired } else { coin::value(&ca) };
        let cap_b = if (coin::value(&cb) >= amount_b_desired) { amount_b_desired } else { coin::value(&cb) };
        let liq = math_liquidity::get_liquidity_for_amounts(sqrt_p, sqrt_l, sqrt_u, (cap_a as u128), (cap_b as u128));
        let (req_a_u128, req_b_u128) = math_liquidity::get_amount_for_liquidity(sqrt_p, sqrt_l, sqrt_u, liq);
        // Round up by 1 if non-zero (mirrors Turbos get_amount_*_delta_(round_up = true))
        let used_a = if (req_a_u128 > 0 && ((req_a_u128 as u64) + 1) <= cap_a) { (req_a_u128 as u64) + 1 } else { (req_a_u128 as u64) };
        let used_b = if (req_b_u128 > 0 && ((req_b_u128 as u64) + 1) <= cap_b) { (req_b_u128 as u64) + 1 } else { (req_b_u128 as u64) };
        assert!(used_a >= amount_a_min && used_b >= amount_b_min, 5);

        let split_a = coin::split(&mut ca, used_a, ctx);
        let split_b = coin::split(&mut cb, used_b, ctx);
        pool::deposit_balances(pool, coin::into_balance(split_a), coin::into_balance(split_b));

        let nft = position_nft::new_nft(object::id(pool), object::id(pool), ctx);
        let nft_addr = object::id_address(&nft);
        table::add(&mut positions.states, nft_addr, PosState {
            pool_id: object::id(pool),
            tick_lower: tl,
            tick_upper: tu,
            liquidity: liq,
            tokens_owed_a: 0,
            tokens_owed_b: 0,
            reward_owed: 0,
        });
        (nft, ca, cb)
    }

    public fun increase_liquidity_with_return_<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        positions: &mut Positions,
        mut coins_a: vector<Coin<CoinTypeA>>,
        mut coins_b: vector<Coin<CoinTypeB>>,
        nft: &mut TurbosPositionNFT,
        amount_a_desired: u64,
        amount_b_desired: u64,
        amount_a_min: u64,
        amount_b_min: u64,
        deadline: u64,
        clock: &Clock,
        _versioned: &Versioned,
        ctx: &mut TxContext,
    ): (Coin<CoinTypeA>, Coin<CoinTypeB>) {
        assert!(clock::timestamp_ms(clock) <= deadline, 8);
        assert!(position_nft::pool_id(nft) == object::id(pool), 15);
        assert!(vector::length(&coins_a) > 0, 4);
        assert!(vector::length(&coins_b) > 0, 4);

        let mut ca = coin::zero<CoinTypeA>(ctx);
        let mut cb = coin::zero<CoinTypeB>(ctx);
        while (!vector::is_empty(&coins_a)) { coin::join(&mut ca, vector::pop_back(&mut coins_a)); };
        while (!vector::is_empty(&coins_b)) { coin::join(&mut cb, vector::pop_back(&mut coins_b)); };
        vector::destroy_empty(coins_a);
        vector::destroy_empty(coins_b);

        let nft_addr = object::id_address(nft);
        let st = table::borrow_mut(&mut positions.states, nft_addr);
        let sqrt_p = pool::get_pool_sqrt_price(pool);
        let sqrt_l = math_tick::sqrt_price_from_tick_index(st.tick_lower);
        let sqrt_u = math_tick::sqrt_price_from_tick_index(st.tick_upper);

        let cap_a = if (coin::value(&ca) >= amount_a_desired) { amount_a_desired } else { coin::value(&ca) };
        let cap_b = if (coin::value(&cb) >= amount_b_desired) { amount_b_desired } else { coin::value(&cb) };
        let liq = math_liquidity::get_liquidity_for_amounts(sqrt_p, sqrt_l, sqrt_u, (cap_a as u128), (cap_b as u128));
        let (req_a_u128, req_b_u128) = math_liquidity::get_amount_for_liquidity(sqrt_p, sqrt_l, sqrt_u, liq);
        let used_a = if (req_a_u128 > 0 && ((req_a_u128 as u64) + 1) <= cap_a) { (req_a_u128 as u64) + 1 } else { (req_a_u128 as u64) };
        let used_b = if (req_b_u128 > 0 && ((req_b_u128 as u64) + 1) <= cap_b) { (req_b_u128 as u64) + 1 } else { (req_b_u128 as u64) };
        assert!(used_a >= amount_a_min && used_b >= amount_b_min, 5);

        let split_a = coin::split(&mut ca, used_a, ctx);
        let split_b = coin::split(&mut cb, used_b, ctx);
        pool::deposit_balances(pool, coin::into_balance(split_a), coin::into_balance(split_b));
        st.liquidity = st.liquidity + liq;
        (ca, cb)
    }

    public fun decrease_liquidity_with_return_<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        positions: &mut Positions,
        nft: &mut TurbosPositionNFT,
        liquidity: u128,
        amount_a_min: u64,
        amount_b_min: u64,
        deadline: u64,
        clock: &Clock,
        _versioned: &Versioned,
        ctx: &mut TxContext,
    ): (Coin<CoinTypeA>, Coin<CoinTypeB>) {
        assert!(clock::timestamp_ms(clock) <= deadline, 8);
        assert!(position_nft::pool_id(nft) == object::id(pool), 15);
        let nft_addr = object::id_address(nft);
        let st = table::borrow_mut(&mut positions.states, nft_addr);
        assert!(st.liquidity >= liquidity, 2);
        let sqrt_p = pool::get_pool_sqrt_price(pool);
        let sqrt_l = math_tick::sqrt_price_from_tick_index(st.tick_lower);
        let sqrt_u = math_tick::sqrt_price_from_tick_index(st.tick_upper);
        let (out_a_u128, out_b_u128) = math_liquidity::get_amount_for_liquidity(sqrt_p, sqrt_l, sqrt_u, liquidity);
        let out_a = (out_a_u128 as u64);
        let out_b = (out_b_u128 as u64);
        assert!(out_a >= amount_a_min && out_b >= amount_b_min, 5);
        st.liquidity = st.liquidity - liquidity;
        pool::take_balances(pool, out_a, out_b, ctx)
    }

    public fun collect_with_return_<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        positions: &mut Positions,
        nft: &mut TurbosPositionNFT,
        amount_a_max: u64,
        amount_b_max: u64,
        _recipient: address,
        deadline: u64,
        clock: &Clock,
        _versioned: &Versioned,
        ctx: &mut TxContext,
    ): (Coin<CoinTypeA>, Coin<CoinTypeB>) {
        assert!(clock::timestamp_ms(clock) <= deadline, 8);
        assert!(position_nft::pool_id(nft) == object::id(pool), 15);
        let nft_addr = object::id_address(nft);
        let st = table::borrow_mut(&mut positions.states, nft_addr);
        st.tokens_owed_a = 0;
        st.tokens_owed_b = 0;
        pool::take_fees(pool, amount_a_max, amount_b_max, ctx)
    }

    public fun collect_reward_with_return_<CoinTypeA, CoinTypeB, FeeType, RewardCoin>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        positions: &mut Positions,
        nft: &mut TurbosPositionNFT,
        vault: &mut PoolRewardVault<RewardCoin>,
        _reward_index: u64,
        amount_max: u64,
        _recipient: address,
        deadline: u64,
        clock: &Clock,
        _versioned: &Versioned,
        ctx: &mut TxContext,
    ): Coin<RewardCoin> {
        assert!(clock::timestamp_ms(clock) <= deadline, 8);
        assert!(position_nft::pool_id(nft) == object::id(pool), 15);
        let nft_addr = object::id_address(nft);
        let st = table::borrow_mut(&mut positions.states, nft_addr);
        let owed = st.reward_owed;
        let take = if (owed < amount_max) { owed } else { amount_max };
        st.reward_owed = owed - take;
        pool::take_reward_from_vault(vault, take, ctx)
    }

    public fun burn<CoinTypeA, CoinTypeB, FeeType>(
        positions: &mut Positions,
        nft: TurbosPositionNFT,
        _versioned: &Versioned,
        _ctx: &mut TxContext,
    ) {
        let nft_addr = object::id_address(&nft);
        let st = table::remove(&mut positions.states, nft_addr);
        // Mirror real Turbos Mainnet burn invariant: liquidity, fees owed, and reward_infos must all be 0!
        assert!(st.liquidity == 0 && st.tokens_owed_a == 0 && st.tokens_owed_b == 0, 6);
        assert!(st.reward_owed == 0, 7);
        position_nft::destroy_nft(nft);
    }

    #[test_only]
    public fun new_for_testing(ctx: &mut TxContext): Positions {
        Positions { id: object::new(ctx), states: table::new(ctx) }
    }

    #[test_only]
    public fun set_position_reward_for_testing(positions: &mut Positions, nft_address: address, reward_owed: u64) {
        let st = table::borrow_mut(&mut positions.states, nft_address);
        st.reward_owed = reward_owed;
    }

    #[test_only]
    public fun set_tokens_owed_for_testing(positions: &mut Positions, nft_address: address, owed_a: u64, owed_b: u64) {
        let st = table::borrow_mut(&mut positions.states, nft_address);
        st.tokens_owed_a = owed_a;
        st.tokens_owed_b = owed_b;
    }

    #[test_only]
    public fun destroy_for_testing(positions: Positions) {
        let Positions { id, states } = positions;
        table::drop(states);
        object::delete(id);
    }
}
