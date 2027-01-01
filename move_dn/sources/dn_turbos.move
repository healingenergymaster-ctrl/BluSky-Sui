// move_dn/sources/dn_turbos.move
// BluSky-Sui 100% On-Chain Delta-Neutral Turbos CLMM Vault (Powered by NAVI Protocol + dn_core)
//
// Self-funded architecture:
//   - Users deposit pure QuoteCoin (Native Circle USDC) and withdraw pure QuoteCoin.
//   - Vault owns an internal NAVI AccountCap: deposits USDC collateral (~67%), borrows SUI (~33%),
//     and pairs directly with remaining USDC in a Turbos CLMM Pool<BaseCoin, QuoteCoin, FeeType>
//     with ZERO swap on deposit (using Turbos's exact `math_tick` + `math_liquidity` sizing).
//   - Note Turbos Mainnet coin order: CoinA = BaseCoin (SUI, 9 dec), CoinB = QuoteCoin (USDC, 6 dec),
//     opposite of Cetus — `dn_core::assert_spot_oracle_within_bounds` uses `is_base_coin_a = true`.
//   - Every operation verifies NAVI oracle freshness + Turbos spot-vs-oracle divergence (<= 1.5%),
//     enforces Health Factor >= 1.50, bounds operator NAV impact <= 0.50%, routes Turbos rewarders
//     to `fee_treasury` before `burn`, and provides permissionless `emergency_deleverage` if HF < 1.25.

module blusky_dn_vault::dn_turbos {
    use std::ascii::String;
    use sui::balance::{Self, Balance};
    use sui::clock::{Self, Clock};
    use sui::coin::{Self, Coin};
    use sui::event;
    use sui_system::sui_system::SuiSystemState;
    use turbos_clmm::i32;
    use turbos_clmm::math_liquidity;
    use turbos_clmm::math_tick;
    use turbos_clmm::pool::{
        Self as turbos_pool,
        Pool as TurbosPool,
        PoolRewardVault as TurbosPoolRewardVault,
        Versioned as TurbosVersioned,
    };
    use turbos_clmm::position_manager::{Self as turbos_pm, Positions as TurbosPositions};
    use turbos_clmm::position_nft::TurbosPositionNFT;
    use oracle::oracle::PriceOracle as NaviPriceOracle;
    use lending_core::incentive_v2::Incentive as NaviIncentiveV2;
    use lending_core::incentive_v3::{Incentive as NaviIncentiveV3, RewardFund as NaviRewardFund};
    use lending_core::pool::Pool as NaviPool;
    use lending_core::storage::Storage as NaviStorage;
    use blusky_dn_vault::dn_core::{
        Self,
        DnAdminCap,
        DnCoreState,
        DnOperatorCap,
        DnVaultShare,
        NavSnapshot,
    };

    // --- Error Codes ---
    const EInvalidTurbosObject: u64 = 300;
    const EPositionAlreadyInitialized: u64 = 301;
    const EPositionNotInitialized: u64 = 302;
    const EInvalidTicks: u64 = 303;
    const ESlippageExceeded: u64 = 304;
    const EInvalidDeleverageBps: u64 = 305;
    const EZeroTargetQuote: u64 = 306;
    const EInsufficientQuoteForSwap: u64 = 307;
    const EInsufficientBaseForRepay: u64 = 308;

    // --- Constants ---
    const MIN_SQRT_PRICE_X64: u128 = 4_295_048_017;
    const MAX_SQRT_PRICE_X64: u128 = 79_226_673_515_401_279_992_447_579_054;
    const U64_MAX: u64 = 18_446_744_073_709_551_615;
    const BPS_DENOM: u256 = 10_000;
    const MIN_DELEVERAGE_BPS: u64 = 2_500; // 25%
    const MAX_DELEVERAGE_BPS: u64 = 10_000; // 100%
    const MAX_EMERGENCY_NAV_DROP_BPS: u64 = 300; // 3.0% max slippage/NAV drop during emergency deleverage
    const DEADLINE_BUFFER_MS: u64 = 60_000;
    /// Only invoke NAVI repay on leftover BaseCoin >= 0.001 SUI; smaller rounding dust stays in idle_base.
    const MIN_LEFTOVER_BASE_REPAY_RAW: u64 = 1_000_000;

    // --- Events ---
    public struct DnTurbosVaultCreatedEvent has copy, drop {
        vault_id: ID,
        turbos_pool_id: ID,
        navi_account_owner: address,
        quote_asset_id: u8,
        base_asset_id: u8,
        max_tvl_quote: u64,
        performance_fee_bps: u64,
        fee_treasury: address,
    }

    public struct DnTurbosDepositEvent has copy, drop {
        vault_id: ID,
        depositor: address,
        deposit_quote_raw: u64,
        shares_minted: u64,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        health_factor_ray: u256,
    }

    public struct DnTurbosWithdrawEvent has copy, drop {
        vault_id: ID,
        withdrawer: address,
        shares_burned: u64,
        usdc_returned_raw: u64,
        debt_repaid_raw: u64,
        coll_withdrawn_raw: u64,
        health_factor_after_ray: u256,
    }

    public struct DnTurbosWithdrawInKindEvent has copy, drop {
        vault_id: ID,
        withdrawer: address,
        shares_burned: u64,
        quote_returned_raw: u64,
        base_returned_raw: u64,
        debt_repaid_raw: u64,
        coll_withdrawn_raw: u64,
        health_factor_after_ray: u256,
    }

    public struct DnTurbosRehedgeEvent has copy, drop {
        vault_id: ID,
        operator: address,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        debt_before_raw: u64,
        debt_after_raw: u64,
        health_factor_after_ray: u256,
    }

    public struct DnTurbosRebalanceEvent has copy, drop {
        vault_id: ID,
        operator: address,
        old_lower_tick: u32,
        old_upper_tick: u32,
        new_lower_tick: u32,
        new_upper_tick: u32,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        health_factor_after_ray: u256,
    }

    public struct DnTurbosEmergencyDeleverageEvent has copy, drop {
        vault_id: ID,
        caller: address,
        deleverage_bps: u64,
        hf_before_ray: u256,
        hf_after_ray: u256,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
    }

    public struct DnTurbosFeeHarvestedEvent has copy, drop {
        vault_id: ID,
        gross_quote: u64,
        gross_base: u64,
        perf_fee_quote: u64,
        perf_fee_base: u64,
    }

    public struct DnTurbosRewardCollectedEvent has copy, drop {
        vault_id: ID,
        reward_index: u64,
        treasury: address,
        reward_amount: u64,
    }

    // --- Vault Shared Object ---

    /// Shared Delta-Neutral Turbos Vault for `TurbosPool<BaseCoin, QuoteCoin, FeeType>`
    /// (On Sui Mainnet, Turbos SUI/USDC 0.05% is `Pool<SUI, NativeUSDC, FEE500BPS>`.)
    public struct DnTurbosVault<phantom QuoteCoin, phantom BaseCoin, phantom FeeType> has key {
        id: UID,
        core: DnCoreState<QuoteCoin, BaseCoin>,
        turbos_pool_id: ID,
        turbos_positions_id: ID,
        turbos_versioned_id: ID,
        position: Option<TurbosPositionNFT>,
        lower_tick: u32,
        upper_tick: u32,
        total_fees_harvested_quote: u64,
        total_fees_harvested_base: u64,
        rehedge_count: u64,
        rebalance_count: u64,
    }

    // =========================================================================
    // Creation & Initial Position Seeding
    // =========================================================================

    /// Deploys and shares a new Turbos + NAVI Delta-Neutral Vault, minting an owned NAVI AccountCap inside it.
    /// Returns `(DnAdminCap, DnOperatorCap)` so callers can compose initialization or route caps in a single PTB.
    public fun create_vault<QuoteCoin, BaseCoin, FeeType>(
        turbos_pool: &TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &NaviPool<QuoteCoin>,
        navi_base_pool: &NaviPool<BaseCoin>,
        quote_asset_id: u8,
        base_asset_id: u8,
        quote_oracle_id: u8,
        base_oracle_id: u8,
        quote_decimals: u8,
        base_decimals: u8,
        max_tvl_quote: u64,
        performance_fee_bps: u64,
        fee_treasury: address,
        ctx: &mut TxContext,
    ): (DnAdminCap, DnOperatorCap) {
        let uid = object::new(ctx);
        let vault_id = object::uid_to_inner(&uid);
        let turbos_pool_id = object::id(turbos_pool);
        let turbos_positions_id = object::id(turbos_positions);
        let turbos_versioned_id = object::id(turbos_versioned);

        let (core, admin_cap, operator_cap) = dn_core::new_core_state<QuoteCoin, BaseCoin>(
            vault_id,
            object::id(navi_storage),
            object::id(navi_price_oracle),
            object::id(navi_quote_pool),
            object::id(navi_base_pool),
            quote_asset_id,
            base_asset_id,
            quote_oracle_id,
            base_oracle_id,
            quote_decimals,
            base_decimals,
            max_tvl_quote,
            performance_fee_bps,
            fee_treasury,
            ctx,
        );

        let navi_owner = dn_core::navi_account_owner(&core);
        event::emit(DnTurbosVaultCreatedEvent {
            vault_id,
            turbos_pool_id,
            navi_account_owner: navi_owner,
            quote_asset_id,
            base_asset_id,
            max_tvl_quote,
            performance_fee_bps,
            fee_treasury,
        });

        let vault = DnTurbosVault<QuoteCoin, BaseCoin, FeeType> {
            id: uid,
            core,
            turbos_pool_id,
            turbos_positions_id,
            turbos_versioned_id,
            position: option::none(),
            lower_tick: 0,
            upper_tick: 0,
            total_fees_harvested_quote: 0,
            total_fees_harvested_base: 0,
            rehedge_count: 0,
            rebalance_count: 0,
        };

        transfer::share_object(vault);
        (admin_cap, operator_cap)
    }

    /// Operator seeds the vault and opens the first active Turbos CLMM position `[lower_tick, upper_tick]`.
    /// Self-funds the NAVI SUI hedge directly from `initial_deposit` with ZERO swap!
    public fun open_initial_position<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        op_cap: &DnOperatorCap,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        clock: &Clock,
        lower_tick: u32,
        upper_tick: u32,
        initial_deposit: Coin<QuoteCoin>,
        min_shares_out: u64,
        ctx: &mut TxContext,
    ): DnVaultShare<QuoteCoin, BaseCoin> {
        dn_core::assert_version(&vault.core);
        dn_core::assert_not_paused(&vault.core);
        dn_core::assert_operator(&vault.core, op_cap);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_none(&vault.position), EPositionAlreadyInitialized);

        let spacing = turbos_pool::get_pool_tick_spacing(turbos_pool);
        assert!(dn_core::tick_lt(lower_tick, upper_tick), EInvalidTicks);
        assert!(dn_core::tick_aligned(lower_tick, spacing) && dn_core::tick_aligned(upper_tick, spacing), EInvalidTicks);

        let deposit_raw = coin::value(&initial_deposit);
        dn_core::assert_min_deposit(&vault.core, deposit_raw);

        // Verify oracle freshness and Turbos spot-vs-oracle alignment (CoinA = BaseCoin => is_base_coin_a = true)
        let sqrt_p = turbos_pool::get_pool_sqrt_price(turbos_pool);
        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            sqrt_p,
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );

        let snap_before = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );

        // Compute centered deposit split into NAVI USDC collateral + Turbos LP USDC
        let (coll_quote, lp_quote) = dn_core::compute_centered_deposit_split(&vault.core, deposit_raw);
        assert!(lp_quote > 0, EZeroTargetQuote);
        let mut dep_bal = coin::into_balance(initial_deposit);
        let coll_bal = balance::split(&mut dep_bal, coll_quote);

        // 1. Supply USDC collateral into NAVI
        dn_core::navi_deposit_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            coll_bal,
            ctx,
        );

        // 2. Size exact matching BaseCoin (SUI) for `lp_quote` in [lower_tick, upper_tick] & borrow from NAVI
        let need_base = compute_base_for_quote_in_range(sqrt_p, lower_tick, upper_tick, lp_quote);
        let borrowed_b = dn_core::navi_borrow_base(
            &vault.core,
            clock,
            navi_price_oracle,
            navi_storage,
            navi_base_pool,
            navi_inc_v2,
            navi_inc_v3,
            system_state,
            need_base,
            ctx,
        );

        // 3. Mint Turbos CLMM position directly (ZERO swap!)
        let (tl_abs, tl_neg) = tick_to_abs_neg(lower_tick);
        let (tu_abs, tu_neg) = tick_to_abs_neg(upper_tick);
        let lp_q_bal = balance::split(&mut dep_bal, lp_quote);
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let (pos, leftover_b_coin, leftover_q_coin) = turbos_pm::mint_with_return_<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            turbos_positions,
            vector[coin::from_balance(borrowed_b, ctx)],
            vector[coin::from_balance(lp_q_bal, ctx)],
            tl_abs,
            tl_neg,
            tu_abs,
            tu_neg,
            need_base,
            lp_quote,
            0,
            0,
            deadline,
            clock,
            turbos_versioned,
            ctx,
        );

        // 4. Sweep any leftover USDC into NAVI collateral and any leftover SUI back to NAVI/idle_base
        balance::join(&mut dep_bal, coin::into_balance(leftover_q_coin));
        sweep_leftover_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            dep_bal,
            ctx,
        );
        sweep_leftover_base(
            &mut vault.core,
            clock,
            navi_price_oracle,
            navi_storage,
            navi_base_pool,
            navi_inc_v2,
            navi_inc_v3,
            coin::into_balance(leftover_b_coin),
            ctx,
        );

        option::fill(&mut vault.position, pos);
        vault.lower_tick = lower_tick;
        vault.upper_tick = upper_tick;

        // 5. Enforce post-condition Health Factor & TVL cap, then mint shares on exact NAV delta
        let snap_after = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        dn_core::assert_health_factor_ok(&vault.core, dn_core::snap_health_factor_ray(&snap_after));
        dn_core::assert_tvl_cap(&vault.core, dn_core::snap_nav_usd9(&snap_after), q_price, q_dec);

        let share = dn_core::mint_shares_from_nav_delta(
            &mut vault.core,
            dn_core::snap_nav_usd9(&snap_before),
            dn_core::snap_nav_usd9(&snap_after),
            min_shares_out,
            ctx,
        );

        event::emit(DnTurbosDepositEvent {
            vault_id: object::id(vault),
            depositor: tx_context::sender(ctx),
            deposit_quote_raw: deposit_raw,
            shares_minted: dn_core::share_amount(&share),
            nav_before_usd9: dn_core::snap_nav_usd9(&snap_before),
            nav_after_usd9: dn_core::snap_nav_usd9(&snap_after),
            health_factor_ray: dn_core::snap_health_factor_ray(&snap_after),
        });
        share
    }

    // =========================================================================
    // User Deposit (Pure QuoteCoin -> Self-Funded NAVI Hedge + Turbos LP, Zero Swap!)
    // =========================================================================

    public fun deposit_usdc<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        clock: &Clock,
        deposit_coin: Coin<QuoteCoin>,
        min_shares_out: u64,
        ctx: &mut TxContext,
    ): DnVaultShare<QuoteCoin, BaseCoin> {
        dn_core::assert_version(&vault.core);
        dn_core::assert_sender_allowed(&vault.id, ctx);
        dn_core::assert_not_paused(&vault.core);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let deposit_raw = coin::value(&deposit_coin);
        dn_core::assert_min_deposit(&vault.core, deposit_raw);

        // 1. Oracle freshness + Turbos spot-vs-oracle guard (defeats flash-loan manipulation)
        let sqrt_p = turbos_pool::get_pool_sqrt_price(turbos_pool);
        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            sqrt_p,
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );

        // 2. Harvest pending Turbos LP fees BEFORE measuring nav_before (prevents fee sniping)
        let (_, _) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);

        let snap_before = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let lp_q_usd9 = dn_core::snap_lp_quote_usd9(&snap_before);
        let lp_b_usd9 = dn_core::snap_lp_base_usd9(&snap_before);

        let (coll_quote, lp_quote) = dn_core::compute_deposit_split(&vault.core, deposit_raw, lp_q_usd9, lp_b_usd9);
        let mut dep_bal = coin::into_balance(deposit_coin);
        let coll_bal = balance::split(&mut dep_bal, coll_quote);

        // 3. Deposit USDC collateral into NAVI
        dn_core::navi_deposit_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            coll_bal,
            ctx,
        );

        // 4. Deploy into Turbos LP matching current range ratio with ZERO swap
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let mut leftover_b = balance::zero<BaseCoin>();
        if (lp_q_usd9 > 0 && lp_b_usd9 > 0 && lp_quote > 0) {
            // In-range: compute exact BaseCoin matching `lp_quote` for [lower_tick, upper_tick]
            let need_base = compute_base_for_quote_in_range(sqrt_p, vault.lower_tick, vault.upper_tick, lp_quote);
            let borrowed_b = dn_core::navi_borrow_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                system_state,
                need_base,
                ctx,
            );
            let lp_q_bal = balance::split(&mut dep_bal, lp_quote);
            let pos = option::borrow_mut(&mut vault.position);
            let (ret_b, ret_q) = turbos_pm::increase_liquidity_with_return_<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                turbos_positions,
                vector[coin::from_balance(borrowed_b, ctx)],
                vector[coin::from_balance(lp_q_bal, ctx)],
                pos,
                need_base,
                lp_quote,
                0,
                0,
                deadline,
                clock,
                turbos_versioned,
                ctx,
            );
            balance::join(&mut leftover_b, coin::into_balance(ret_b));
            balance::join(&mut dep_bal, coin::into_balance(ret_q));
        } else if (lp_q_usd9 == 0 && lp_b_usd9 > 0) {
            // Out-of-range below (100% BaseCoin in LP): borrow target_ltv% worth of SUI and add single-sided
            let dep_usd9 = dn_core::raw_to_usd9(deposit_raw, dn_core::quote_decimals(&vault.core), q_price, q_dec);
            let target_borrow_usd9 = dn_core::mul_div_down(
                dep_usd9,
                (dn_core::target_ltv_bps(&vault.core) as u256),
                BPS_DENOM,
            );
            let borrow_b_raw = dn_core::usd9_to_raw_down(
                target_borrow_usd9,
                dn_core::base_decimals(&vault.core),
                b_price,
                b_dec,
            );
            if (borrow_b_raw > 0) {
                let borrowed_b = dn_core::navi_borrow_base(
                    &vault.core,
                    clock,
                    navi_price_oracle,
                    navi_storage,
                    navi_base_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    system_state,
                    borrow_b_raw,
                    ctx,
                );
                let pos = option::borrow_mut(&mut vault.position);
                let (ret_b, ret_q) = turbos_pm::increase_liquidity_with_return_<BaseCoin, QuoteCoin, FeeType>(
                    turbos_pool,
                    turbos_positions,
                    vector[coin::from_balance(borrowed_b, ctx)],
                    vector[coin::zero<QuoteCoin>(ctx)],
                    pos,
                    borrow_b_raw,
                    0,
                    0,
                    0,
                    deadline,
                    clock,
                    turbos_versioned,
                    ctx,
                );
                balance::join(&mut leftover_b, coin::into_balance(ret_b));
                balance::join(&mut dep_bal, coin::into_balance(ret_q));
            };
        };
        // Out-of-range above (lp_b_usd9 == 0): 100% already deposited into NAVI collateral (earning supply APY, 0 delta)

        // Sweep any leftover USDC into NAVI collateral and any leftover SUI cleanly
        sweep_leftover_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            dep_bal,
            ctx,
        );
        sweep_leftover_base(
            &mut vault.core,
            clock,
            navi_price_oracle,
            navi_storage,
            navi_base_pool,
            navi_inc_v2,
            navi_inc_v3,
            leftover_b,
            ctx,
        );

        // 5. Post-condition invariants: HF >= min_hf, TVL <= cap, mint shares on exact NAV delta
        let snap_after = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        dn_core::assert_health_factor_ok(&vault.core, dn_core::snap_health_factor_ray(&snap_after));
        dn_core::assert_tvl_cap(&vault.core, dn_core::snap_nav_usd9(&snap_after), q_price, q_dec);

        let share = dn_core::mint_shares_from_nav_delta(
            &mut vault.core,
            dn_core::snap_nav_usd9(&snap_before),
            dn_core::snap_nav_usd9(&snap_after),
            min_shares_out,
            ctx,
        );

        event::emit(DnTurbosDepositEvent {
            vault_id: object::id(vault),
            depositor: tx_context::sender(ctx),
            deposit_quote_raw: deposit_raw,
            shares_minted: dn_core::share_amount(&share),
            nav_before_usd9: dn_core::snap_nav_usd9(&snap_before),
            nav_after_usd9: dn_core::snap_nav_usd9(&snap_after),
            health_factor_ray: dn_core::snap_health_factor_ray(&snap_after),
        });
        share
    }

    // =========================================================================
    // User Withdraw (Pro-Rata 4-Leg Atomic Unwind -> Pure QuoteCoin, Always Active!)
    // =========================================================================

    /// Redeems `share` for pro-rata vault equity returned purely in `QuoteCoin` (USDC).
    /// Intentionally NOT blocked by `paused` so LPs can never be locked out of their funds.
    /// Uses Turbos `flash_swap` hot-potato ordering (`flash_swap -> repay NAVI -> withdraw NAVI -> repay_flash_swap`)
    /// so withdrawals succeed cleanly even after large SUI price rallies.
    public fun withdraw_usdc<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        clock: &Clock,
        share: DnVaultShare<QuoteCoin, BaseCoin>,
        min_usdc_out: u64,
        ctx: &mut TxContext,
    ): Coin<QuoteCoin> {
        dn_core::assert_version(&vault.core);
        dn_core::assert_sender_allowed(&vault.id, ctx);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        // 1. Oracle freshness + Turbos spot-vs-oracle guard
        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            turbos_pool::get_pool_sqrt_price(turbos_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );

        // 2. Harvest pending Turbos LP fees first so withdrawer gets pro-rata yield
        let (_, _) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);

        let snap_before = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let hf_before = dn_core::snap_health_factor_ray(&snap_before);
        let navi_coll_raw = dn_core::snap_navi_coll_quote_raw(&snap_before);
        let navi_debt_raw = dn_core::snap_navi_debt_base_raw(&snap_before);
        let idle_q_total = dn_core::idle_quote_value(&vault.core);
        let idle_b_total = dn_core::idle_base_value(&vault.core);

        // 3. Burn shares and compute exact pro-rata 4-leg slices
        let (s, total_before) = dn_core::burn_share(&mut vault.core, share);
        let s256 = (s as u256);
        let tot256 = (total_before as u256);

        let (_, _, lp_liq) = turbos_pm::get_position_info(
            turbos_positions,
            object::id_address(option::borrow(&vault.position)),
        );
        let liq_to_remove = (((lp_liq as u256) * s256) / tot256) as u128;
        let debt_to_repay = dn_core::to_u64_checked(dn_core::mul_div_up((navi_debt_raw as u256), s256, tot256));
        let coll_to_withdraw = dn_core::to_u64_checked(dn_core::mul_div_down((navi_coll_raw as u256), s256, tot256));
        let idle_q_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_q_total as u256), s256, tot256));
        let idle_b_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_b_total as u256), s256, tot256));

        // 4. Remove pro-rata liquidity from Turbos + take pro-rata idle balances
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let (mut rem_b, mut rem_q) = if (liq_to_remove > 0) {
            let pos = option::borrow_mut(&mut vault.position);
            let (out_b_coin, out_q_coin) = turbos_pm::decrease_liquidity_with_return_<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                turbos_positions,
                pos,
                liq_to_remove,
                0,
                0,
                deadline,
                clock,
                turbos_versioned,
                ctx,
            );
            (coin::into_balance(out_b_coin), coin::into_balance(out_q_coin))
        } else {
            (balance::zero<BaseCoin>(), balance::zero<QuoteCoin>())
        };
        balance::join(&mut rem_q, dn_core::take_idle_quote(&mut vault.core, idle_q_share));
        balance::join(&mut rem_b, dn_core::take_idle_base(&mut vault.core, idle_b_share));

        // 5. Repay NAVI debt FIRST, then withdraw NAVI collateral (flash-swap covers any SUI delta shortfall!)
        let withdraw_swap_limit_bps = dn_core::max_oracle_spot_diff_bps(&vault.core) + 100;
        let cur_b = balance::value(&rem_b);
        if (cur_b < debt_to_repay) {
            // SUI rallied -> LP holds fewer SUI than borrowed. Flash-swap exact shortfall_b upfront!
            let shortfall_b = debt_to_repay - cur_b;
            let sqrt_limit_b2a = dn_core::compute_oracle_sqrt_price_limit(
                &vault.core,
                q_price,
                q_dec,
                b_price,
                b_dec,
                true,
                false,
                withdraw_swap_limit_bps,
                MIN_SQRT_PRICE_X64,
                MAX_SQRT_PRICE_X64,
            );
            let (bought_b_coin, out_q_zero, flash_receipt) = turbos_pool::flash_swap<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                tx_context::sender(ctx),
                false, // b_to_a: QuoteCoin (CoinB) -> BaseCoin (CoinA)
                (shortfall_b as u128),
                false, // exact output = shortfall_b BaseCoin
                sqrt_limit_b2a,
                clock,
                turbos_versioned,
                ctx,
            );
            coin::destroy_zero(out_q_zero);
            let (_, _, pay_q) = turbos_pool::get_flash_swap_receipt_info(&flash_receipt);
            balance::join(&mut rem_b, coin::into_balance(bought_b_coin));

            // Repay NAVI debt first (frees collateral & preserves HF)
            let refund_b = dn_core::navi_repay_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                rem_b,
                ctx,
            );
            if (balance::value(&refund_b) > 0) {
                dn_core::join_idle_base(&mut vault.core, refund_b);
            } else {
                balance::destroy_zero(refund_b);
            };

            // Withdraw pro-rata USDC collateral from NAVI
            let coll_bal = dn_core::navi_withdraw_quote(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                system_state,
                coll_to_withdraw,
                ctx,
            );
            balance::join(&mut rem_q, coll_bal);

            // Settle Turbos flash swap receipt (CoinA = 0, CoinB = pay_q)
            assert!(balance::value(&rem_q) >= pay_q, EInsufficientQuoteForSwap);
            let pay_q_bal = balance::split(&mut rem_q, pay_q);
            turbos_pool::repay_flash_swap<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                coin::zero<BaseCoin>(ctx),
                coin::from_balance(pay_q_bal, ctx),
                flash_receipt,
                turbos_versioned,
            );
        } else {
            // SUI held steady or fell -> LP holds >= debt_to_repay SUI!
            if (debt_to_repay > 0) {
                let repay_bal = balance::split(&mut rem_b, debt_to_repay);
                let refund_b = dn_core::navi_repay_base(
                    &vault.core,
                    clock,
                    navi_price_oracle,
                    navi_storage,
                    navi_base_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    repay_bal,
                    ctx,
                );
                balance::join(&mut rem_b, refund_b);
            };

            // Withdraw pro-rata USDC collateral from NAVI
            let coll_bal = dn_core::navi_withdraw_quote(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                system_state,
                coll_to_withdraw,
                ctx,
            );
            balance::join(&mut rem_q, coll_bal);

            // Swap any surplus SUI -> USDC so user exits purely in QuoteCoin
            let surplus_b = balance::value(&rem_b);
            if (surplus_b > 0) {
                let sqrt_limit_a2b = dn_core::compute_oracle_sqrt_price_limit(
                    &vault.core,
                    q_price,
                    q_dec,
                    b_price,
                    b_dec,
                    true,
                    true,
                    withdraw_swap_limit_bps,
                    MIN_SQRT_PRICE_X64,
                    MAX_SQRT_PRICE_X64,
                );
                let bought_q = swap_exact_base_to_quote(
                    turbos_pool,
                    turbos_versioned,
                    rem_b,
                    sqrt_limit_a2b,
                    clock,
                    ctx,
                );
                balance::join(&mut rem_q, bought_q);
            } else {
                balance::destroy_zero(rem_b);
            };
        };

        // 6. Verify remaining vault Health Factor did not degrade & user received >= min_usdc_out
        let hf_after = dn_core::navi_health_factor(&vault.core, clock, navi_storage, navi_price_oracle);
        dn_core::assert_withdraw_hf_ok(&vault.core, hf_before, hf_after);

        let usdc_out_raw = balance::value(&rem_q);
        assert!(usdc_out_raw >= min_usdc_out, ESlippageExceeded);

        event::emit(DnTurbosWithdrawEvent {
            vault_id: object::id(vault),
            withdrawer: tx_context::sender(ctx),
            shares_burned: s,
            usdc_returned_raw: usdc_out_raw,
            debt_repaid_raw: debt_to_repay,
            coll_withdrawn_raw: coll_to_withdraw,
            health_factor_after_ray: hf_after,
        });
        coin::from_balance(rem_q, ctx)
    }

    /// Pause-safe, zero-swap pro-rata in-kind redemption for Turbos DN Vault.
    /// Intentionally NOT blocked by `paused` and skips `assert_spot_oracle_within_bounds` because no swap
    /// or price-based share conversion occurs. Callers can pass `repay_base` to cover any SUI debt shortfall
    /// during severe SUI spikes or Turbos spot-oracle depegs; unused `repay_base` is refunded.
    public fun withdraw_in_kind<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        clock: &Clock,
        share: DnVaultShare<QuoteCoin, BaseCoin>,
        repay_base: Coin<BaseCoin>,
        ctx: &mut TxContext,
    ): (Coin<QuoteCoin>, Coin<BaseCoin>) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_sender_allowed(&vault.id, ctx);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let (_, _) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);

        let snap_before = snapshot_vault_saturating(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let hf_before = dn_core::snap_health_factor_ray(&snap_before);
        let navi_coll_raw = dn_core::snap_navi_coll_quote_raw(&snap_before);
        let navi_debt_raw = dn_core::snap_navi_debt_base_raw(&snap_before);
        let idle_q_total = dn_core::idle_quote_value(&vault.core);
        let idle_b_total = dn_core::idle_base_value(&vault.core);

        let (s, total_before) = dn_core::burn_share(&mut vault.core, share);
        let s256 = (s as u256);
        let tot256 = (total_before as u256);

        let (_, _, lp_liq) = turbos_pm::get_position_info(
            turbos_positions,
            object::id_address(option::borrow(&vault.position)),
        );
        let liq_to_remove = (((lp_liq as u256) * s256) / tot256) as u128;
        let debt_to_repay = dn_core::to_u64_checked(dn_core::mul_div_up((navi_debt_raw as u256), s256, tot256));
        let coll_to_withdraw = dn_core::to_u64_checked(dn_core::mul_div_down((navi_coll_raw as u256), s256, tot256));
        let idle_q_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_q_total as u256), s256, tot256));
        let idle_b_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_b_total as u256), s256, tot256));

        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let (mut rem_b, mut rem_q) = if (liq_to_remove > 0) {
            let pos = option::borrow_mut(&mut vault.position);
            let (out_b_coin, out_q_coin) = turbos_pm::decrease_liquidity_with_return_<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                turbos_positions,
                pos,
                liq_to_remove,
                0,
                0,
                deadline,
                clock,
                turbos_versioned,
                ctx,
            );
            (coin::into_balance(out_b_coin), coin::into_balance(out_q_coin))
        } else {
            (balance::zero<BaseCoin>(), balance::zero<QuoteCoin>())
        };
        balance::join(&mut rem_q, dn_core::take_idle_quote(&mut vault.core, idle_q_share));
        balance::join(&mut rem_b, dn_core::take_idle_base(&mut vault.core, idle_b_share));
        balance::join(&mut rem_b, coin::into_balance(repay_base));

        assert!(balance::value(&rem_b) >= debt_to_repay, EInsufficientBaseForRepay);
        if (debt_to_repay > 0) {
            let repay_bal = balance::split(&mut rem_b, debt_to_repay);
            let refund_b = dn_core::navi_repay_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                repay_bal,
                ctx,
            );
            balance::join(&mut rem_b, refund_b);
        };

        let coll_bal = dn_core::navi_withdraw_quote(
            &vault.core,
            clock,
            navi_price_oracle,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            system_state,
            coll_to_withdraw,
            ctx,
        );
        balance::join(&mut rem_q, coll_bal);

        let hf_after = dn_core::navi_health_factor(&vault.core, clock, navi_storage, navi_price_oracle);
        dn_core::assert_withdraw_hf_ok(&vault.core, hf_before, hf_after);

        let quote_out_raw = balance::value(&rem_q);
        let base_out_raw = balance::value(&rem_b);

        event::emit(DnTurbosWithdrawInKindEvent {
            vault_id: object::id(vault),
            withdrawer: tx_context::sender(ctx),
            shares_burned: s,
            quote_returned_raw: quote_out_raw,
            base_returned_raw: base_out_raw,
            debt_repaid_raw: debt_to_repay,
            coll_withdrawn_raw: coll_to_withdraw,
            health_factor_after_ray: hf_after,
        });
        (coin::from_balance(rem_q, ctx), coin::from_balance(rem_b, ctx))
    }

    // =========================================================================
    // Operator Re-Hedge Delta (Restores Net SUI Delta -> 0, Compounds Idle Fees)
    // =========================================================================

    /// Adjusts the NAVI SUI short leg to match exact current Turbos LP SUI inventory (`net_delta -> 0`)
    /// without closing or disturbing the active CLMM position.
    /// Bounded on-chain by `max_operator_nav_drop_bps` (default 0.50%) and HF safety checks.
    public fun rehedge_delta<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        op_cap: &DnOperatorCap,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_not_paused(&vault.core);
        dn_core::assert_operator(&vault.core, op_cap);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        dn_core::assert_and_touch_operator_cooldown(&mut vault.id, clock);

        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            turbos_pool::get_pool_sqrt_price(turbos_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );
        let op_limit_bps = dn_core::operator_swap_limit_bps(&vault.core);
        let sqrt_limit_a2b = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            true,
            op_limit_bps,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );
        let sqrt_limit_b2a = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            false,
            op_limit_bps,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );

        let (_, _) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);
        let snap_before = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let nav_before = dn_core::snap_nav_usd9(&snap_before);
        let hf_before = dn_core::snap_health_factor_ray(&snap_before);
        let debt_before = dn_core::snap_navi_debt_base_raw(&snap_before);

        let mut idle_q = dn_core::take_all_idle_quote(&mut vault.core);
        let mut idle_b = dn_core::take_all_idle_base(&mut vault.core);
        let (_, lp_b_raw) = current_position_amounts(vault, turbos_pool, turbos_positions);
        let idle_b_val = balance::value(&idle_b);
        let total_spot_b = (lp_b_raw as u128) + (idle_b_val as u128);
        let debt_u128 = (debt_before as u128);

        if (total_spot_b > debt_u128) {
            // Vault is net LONG SUI (e.g. SUI price fell -> LP accumulated more SUI)
            let excess_b = ((total_spot_b - debt_u128) as u64);
            let sell_idle = if (idle_b_val >= excess_b) { excess_b } else { idle_b_val };
            if (sell_idle > 0) {
                let to_sell = balance::split(&mut idle_b, sell_idle);
                let bought_q = swap_exact_base_to_quote(turbos_pool, turbos_versioned, to_sell, sqrt_limit_a2b, clock, ctx);
                balance::join(&mut idle_q, bought_q);
            };
            sweep_leftover_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                idle_q,
                ctx,
            );
            let need_borrow = excess_b - sell_idle;
            if (need_borrow > 0) {
                // Flash-swap BaseCoin -> QuoteCoin so USDC collateral is supplied to NAVI FIRST,
                // eliminating any transient LTV spike before borrowing exact `pay_b` SUI.
                let (out_b_zero, proceeds_q_coin, flash_receipt) = turbos_pool::flash_swap<BaseCoin, QuoteCoin, FeeType>(
                    turbos_pool,
                    tx_context::sender(ctx),
                    true, // a_to_b: BaseCoin (CoinA) -> QuoteCoin (CoinB)
                    (need_borrow as u128),
                    true, // exact input = need_borrow
                    sqrt_limit_a2b,
                    clock,
                    turbos_versioned,
                    ctx,
                );
                coin::destroy_zero(out_b_zero);
                let (_, _, pay_b) = turbos_pool::get_flash_swap_receipt_info(&flash_receipt);

                dn_core::navi_deposit_quote(
                    &vault.core,
                    clock,
                    navi_storage,
                    navi_quote_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    coin::into_balance(proceeds_q_coin),
                    ctx,
                );

                let borrowed_b = dn_core::navi_borrow_base(
                    &vault.core,
                    clock,
                    navi_price_oracle,
                    navi_storage,
                    navi_base_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    system_state,
                    pay_b,
                    ctx,
                );
                turbos_pool::repay_flash_swap<BaseCoin, QuoteCoin, FeeType>(
                    turbos_pool,
                    coin::from_balance(borrowed_b, ctx),
                    coin::zero<QuoteCoin>(ctx),
                    flash_receipt,
                    turbos_versioned,
                );
            };
            if (balance::value(&idle_b) > 0) {
                dn_core::join_idle_base(&mut vault.core, idle_b);
            } else {
                balance::destroy_zero(idle_b);
            };
        } else if (debt_u128 > total_spot_b) {
            // Vault is net SHORT SUI (e.g. SUI price rallied -> LP sold SUI into USDC)
            let deficit_b = ((debt_u128 - total_spot_b) as u64);
            let total_repay = deficit_b + idle_b_val;
            let (bought_b_coin, out_q_zero, flash_receipt) = turbos_pool::flash_swap<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                tx_context::sender(ctx),
                false, // QuoteCoin -> BaseCoin
                (deficit_b as u128),
                false, // exact output = deficit_b
                sqrt_limit_b2a,
                clock,
                turbos_versioned,
                ctx,
            );
            coin::destroy_zero(out_q_zero);
            let (_, _, pay_q) = turbos_pool::get_flash_swap_receipt_info(&flash_receipt);
            balance::join(&mut idle_b, coin::into_balance(bought_b_coin));
            assert!(balance::value(&idle_b) == total_repay, ESlippageExceeded);

            let refund_b = dn_core::navi_repay_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                idle_b,
                ctx,
            );
            if (balance::value(&refund_b) > 0) {
                dn_core::join_idle_base(&mut vault.core, refund_b);
            } else {
                balance::destroy_zero(refund_b);
            };

            let have_q = balance::value(&idle_q);
            if (have_q < pay_q) {
                let need_q = pay_q - have_q;
                let withdrawn_q = dn_core::navi_withdraw_quote(
                    &vault.core,
                    clock,
                    navi_price_oracle,
                    navi_storage,
                    navi_quote_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    system_state,
                    need_q,
                    ctx,
                );
                balance::join(&mut idle_q, withdrawn_q);
            };
            let pay_q_bal = balance::split(&mut idle_q, pay_q);
            turbos_pool::repay_flash_swap<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                coin::zero<BaseCoin>(ctx),
                coin::from_balance(pay_q_bal, ctx),
                flash_receipt,
                turbos_versioned,
            );
            sweep_leftover_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                idle_q,
                ctx,
            );
        } else {
            // Already delta-neutral: just sweep idle USDC into NAVI collateral
            sweep_leftover_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                idle_q,
                ctx,
            );
            if (balance::value(&idle_b) > 0) {
                dn_core::join_idle_base(&mut vault.core, idle_b);
            } else {
                balance::destroy_zero(idle_b);
            };
        };

        // Post-condition checks: bounded NAV drop + healthy HF
        let snap_after = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let nav_after = dn_core::snap_nav_usd9(&snap_after);
        let hf_after = dn_core::snap_health_factor_ray(&snap_after);
        dn_core::assert_operator_nav_preserved(&vault.core, nav_before, nav_after);
        dn_core::assert_withdraw_hf_ok(&vault.core, hf_before, hf_after);

        vault.rehedge_count = vault.rehedge_count + 1;
        event::emit(DnTurbosRehedgeEvent {
            vault_id: object::id(vault),
            operator: tx_context::sender(ctx),
            nav_before_usd9: nav_before,
            nav_after_usd9: nav_after,
            debt_before_raw: debt_before,
            debt_after_raw: dn_core::snap_navi_debt_base_raw(&snap_after),
            health_factor_after_ray: hf_after,
        });
    }

    // =========================================================================
    // Operator Atomic CLMM Rebalance + Delta Re-Hedge (Zero Custody Gap!)
    // =========================================================================

    /// Atomically removes 100% liquidity, collects residual owed fees, burns the old Turbos NFT
    /// (caller must first invoke `collect_turbos_reward` in the same PTB for any active pool rewarders),
    /// neutralizes ONLY net delta drift `|rem_b - navi_debt|`, mints a new Turbos position at
    /// `[new_lower_tick, new_upper_tick]`, deploys `target_lp_quote` USDC, and borrows/repays
    /// exact matching SUI on NAVI with ZERO extra swap!
    public fun rebalance_range<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        op_cap: &DnOperatorCap,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        clock: &Clock,
        new_lower_tick: u32,
        new_upper_tick: u32,
        target_lp_quote: u64,
        ctx: &mut TxContext,
    ) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_not_paused(&vault.core);
        dn_core::assert_operator(&vault.core, op_cap);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        assert!(target_lp_quote > 0, EZeroTargetQuote);
        dn_core::assert_and_touch_operator_cooldown(&mut vault.id, clock);

        let spacing = turbos_pool::get_pool_tick_spacing(turbos_pool);
        assert!(dn_core::tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);
        assert!(dn_core::tick_aligned(new_lower_tick, spacing) && dn_core::tick_aligned(new_upper_tick, spacing), EInvalidTicks);

        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            turbos_pool::get_pool_sqrt_price(turbos_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );
        let op_limit_bps = dn_core::operator_swap_limit_bps(&vault.core);
        let sqrt_limit_a2b = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            true,
            op_limit_bps,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );
        let sqrt_limit_b2a = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            q_price,
            q_dec,
            b_price,
            b_dec,
            true,
            false,
            op_limit_bps,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );

        let (_, _) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);
        let snap_before = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let nav_before = dn_core::snap_nav_usd9(&snap_before);
        let navi_debt_before = dn_core::snap_navi_debt_base_raw(&snap_before);

        let old_lower = vault.lower_tick;
        let old_upper = vault.upper_tick;
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;

        // 1. Remove 100% liquidity, collect any residual owed fees, & burn old Turbos NFT atomically
        let mut old_pos = option::extract(&mut vault.position);
        let (_, _, old_liq) = turbos_pm::get_position_info(turbos_positions, object::id_address(&old_pos));
        let (mut rem_b, mut rem_q) = if (old_liq > 0) {
            let (out_b, out_q) = turbos_pm::decrease_liquidity_with_return_<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                turbos_positions,
                &mut old_pos,
                old_liq,
                0,
                0,
                deadline,
                clock,
                turbos_versioned,
                ctx,
            );
            (coin::into_balance(out_b), coin::into_balance(out_q))
        } else {
            (balance::zero<BaseCoin>(), balance::zero<QuoteCoin>())
        };
        let (post_fee_b, post_fee_q) = turbos_pm::collect_with_return_<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            turbos_positions,
            &mut old_pos,
            U64_MAX,
            U64_MAX,
            tx_context::sender(ctx),
            deadline,
            clock,
            turbos_versioned,
            ctx,
        );
        balance::join(&mut rem_b, coin::into_balance(post_fee_b));
        balance::join(&mut rem_q, coin::into_balance(post_fee_q));
        turbos_pm::burn<BaseCoin, QuoteCoin, FeeType>(turbos_positions, old_pos, turbos_versioned, ctx);

        balance::join(&mut rem_q, dn_core::take_all_idle_quote(&mut vault.core));
        balance::join(&mut rem_b, dn_core::take_all_idle_base(&mut vault.core));

        // 2. Neutralize ONLY existing net delta drift |rem_b - navi_debt_before|
        let cur_b = balance::value(&rem_b);
        if (cur_b > navi_debt_before) {
            let excess_b = cur_b - navi_debt_before;
            let to_sell = balance::split(&mut rem_b, excess_b);
            let bought_q = swap_exact_base_to_quote(turbos_pool, turbos_versioned, to_sell, sqrt_limit_a2b, clock, ctx);
            balance::join(&mut rem_q, bought_q);
        } else if (navi_debt_before > cur_b) {
            let deficit_b = navi_debt_before - cur_b;
            let (bought_b_coin, out_q_zero, flash_receipt) = turbos_pool::flash_swap<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                tx_context::sender(ctx),
                false, // QuoteCoin -> BaseCoin
                (deficit_b as u128),
                false, // exact output = deficit_b
                sqrt_limit_b2a,
                clock,
                turbos_versioned,
                ctx,
            );
            coin::destroy_zero(out_q_zero);
            let (_, _, pay_q) = turbos_pool::get_flash_swap_receipt_info(&flash_receipt);

            let refund_b = dn_core::navi_repay_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                coin::into_balance(bought_b_coin),
                ctx,
            );
            balance::join(&mut rem_b, refund_b);

            if (balance::value(&rem_q) < pay_q) {
                let need_q = pay_q - balance::value(&rem_q);
                let withdrawn_q = dn_core::navi_withdraw_quote(
                    &vault.core,
                    clock,
                    navi_price_oracle,
                    navi_storage,
                    navi_quote_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    system_state,
                    need_q,
                    ctx,
                );
                balance::join(&mut rem_q, withdrawn_q);
            };
            let pay_q_bal = balance::split(&mut rem_q, pay_q);
            turbos_pool::repay_flash_swap<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                coin::zero<BaseCoin>(ctx),
                coin::from_balance(pay_q_bal, ctx),
                flash_receipt,
                turbos_versioned,
            );
        };
        // Now balance::value(&rem_b) == current NAVI debt (net delta == 0)!

        // 3. Size exact (pay_q, pay_b) for new range [new_lower_tick, new_upper_tick] at post-neutralize spot price
        let sqrt_p_now = turbos_pool::get_pool_sqrt_price(turbos_pool);
        let pay_q = target_lp_quote;
        let pay_b = compute_base_for_quote_in_range(sqrt_p_now, new_lower_tick, new_upper_tick, pay_q);

        // 4. Adjust NAVI collateral & debt in safe HF-preserving order (ZERO swap!):
        //    Deposit excess QuoteCoin first -> Repay excess BaseCoin -> Withdraw shortfall QuoteCoin -> Borrow shortfall BaseCoin
        if (balance::value(&rem_q) > pay_q) {
            let excess_q = balance::value(&rem_q) - pay_q;
            let dep_q = balance::split(&mut rem_q, excess_q);
            dn_core::navi_deposit_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                dep_q,
                ctx,
            );
        };
        if (balance::value(&rem_b) > pay_b) {
            let excess_b = balance::value(&rem_b) - pay_b;
            let rep_b = balance::split(&mut rem_b, excess_b);
            let refund_b = dn_core::navi_repay_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                rep_b,
                ctx,
            );
            if (balance::value(&refund_b) > 0) {
                dn_core::join_idle_base(&mut vault.core, refund_b);
            } else {
                balance::destroy_zero(refund_b);
            };
        };
        // Borrow BaseCoin BEFORE withdrawing collateral so NAVI's borrow LTV check sees maximal collateral
        if (balance::value(&rem_b) < pay_b) {
            let need_b = pay_b - balance::value(&rem_b);
            let borrowed_b = dn_core::navi_borrow_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                system_state,
                need_b,
                ctx,
            );
            balance::join(&mut rem_b, borrowed_b);
        };
        if (balance::value(&rem_q) < pay_q) {
            let need_q = pay_q - balance::value(&rem_q);
            let withdrawn_q = dn_core::navi_withdraw_quote(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                system_state,
                need_q,
                ctx,
            );
            balance::join(&mut rem_q, withdrawn_q);
        };

        // 5. Mint new Turbos position and sweep any leftovers cleanly
        let (tl_abs, tl_neg) = tick_to_abs_neg(new_lower_tick);
        let (tu_abs, tu_neg) = tick_to_abs_neg(new_upper_tick);
        let pay_q_bal = balance::split(&mut rem_q, pay_q);
        let pay_b_bal = balance::split(&mut rem_b, pay_b);
        let (new_pos, leftover_b_coin, leftover_q_coin) = turbos_pm::mint_with_return_<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            turbos_positions,
            vector[coin::from_balance(pay_b_bal, ctx)],
            vector[coin::from_balance(pay_q_bal, ctx)],
            tl_abs,
            tl_neg,
            tu_abs,
            tu_neg,
            pay_b,
            pay_q,
            0,
            0,
            deadline,
            clock,
            turbos_versioned,
            ctx,
        );

        balance::join(&mut rem_q, coin::into_balance(leftover_q_coin));
        balance::join(&mut rem_b, coin::into_balance(leftover_b_coin));
        sweep_leftover_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            rem_q,
            ctx,
        );
        sweep_leftover_base(
            &mut vault.core,
            clock,
            navi_price_oracle,
            navi_storage,
            navi_base_pool,
            navi_inc_v2,
            navi_inc_v3,
            rem_b,
            ctx,
        );

        option::fill(&mut vault.position, new_pos);
        vault.lower_tick = new_lower_tick;
        vault.upper_tick = new_upper_tick;
        vault.rebalance_count = vault.rebalance_count + 1;

        // 6. Hard post-condition invariants: HF >= min_hf AND NAV drop <= max_operator_nav_drop_bps
        let snap_after = snapshot_vault(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let nav_after = dn_core::snap_nav_usd9(&snap_after);
        let hf_after = dn_core::snap_health_factor_ray(&snap_after);
        dn_core::assert_health_factor_ok(&vault.core, hf_after);
        dn_core::assert_operator_nav_preserved(&vault.core, nav_before, nav_after);

        event::emit(DnTurbosRebalanceEvent {
            vault_id: object::id(vault),
            operator: tx_context::sender(ctx),
            old_lower_tick: old_lower,
            old_upper_tick: old_upper,
            new_lower_tick,
            new_upper_tick,
            nav_before_usd9: nav_before,
            nav_after_usd9: nav_after,
            health_factor_after_ray: hf_after,
        });
    }

    // =========================================================================
    // Permissionless Emergency Deleverage (Liquidation Backstop when HF < 1.25)
    // =========================================================================

    /// Callable by ANYONE if vault NAVI Health Factor falls below `emergency_hf_threshold_ray` (default 1.25).
    /// Unwinds `deleverage_bps` (25%..100%) of Turbos LP, converts QuoteCoin -> BaseCoin as needed to pay down
    /// NAVI SUI debt, supplies any leftover QuoteCoin to NAVI collateral, and enforces strict HF improvement
    /// + bounded <= 3% emergency slippage/NAV guard. Works even when vault is paused!
    public fun emergency_deleverage<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        clock: &Clock,
        deleverage_bps: u64,
        ctx: &mut TxContext,
    ) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_sender_allowed(&vault.id, ctx);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        assert!(deleverage_bps >= MIN_DELEVERAGE_BPS && deleverage_bps <= MAX_DELEVERAGE_BPS, EInvalidDeleverageBps);

        // Enforce spot-vs-oracle guard even in emergency_deleverage (defeats flash-loan sandwiching)
        let (emg_q_price, emg_q_dec, emg_b_price, emg_b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        let emg_max_diff = dn_core::emergency_max_spot_oracle_diff_bps(&vault.core);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            turbos_pool::get_pool_sqrt_price(turbos_pool),
            emg_q_price,
            emg_q_dec,
            emg_b_price,
            emg_b_dec,
            true,
            emg_max_diff,
        );
        let emg_sqrt_limit = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            emg_q_price,
            emg_q_dec,
            emg_b_price,
            emg_b_dec,
            true,
            false,
            emg_max_diff + 50,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );

        let (_, _) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);
        let snap_before = snapshot_vault_saturating(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let hf_before = dn_core::snap_health_factor_ray(&snap_before);
        let nav_before = dn_core::snap_nav_usd9(&snap_before);
        let mut remaining_debt = dn_core::snap_navi_debt_base_raw(&snap_before);

        dn_core::assert_emergency_eligible(&vault.core, hf_before);

        let (_, _, lp_liq) = turbos_pm::get_position_info(
            turbos_positions,
            object::id_address(option::borrow(&vault.position)),
        );
        let liq_to_remove = (((lp_liq as u256) * (deleverage_bps as u256)) / BPS_DENOM) as u128;
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let (mut rem_b, mut rem_q) = if (liq_to_remove > 0) {
            let pos = option::borrow_mut(&mut vault.position);
            let (out_b, out_q) = turbos_pm::decrease_liquidity_with_return_<BaseCoin, QuoteCoin, FeeType>(
                turbos_pool,
                turbos_positions,
                pos,
                liq_to_remove,
                0,
                0,
                deadline,
                clock,
                turbos_versioned,
                ctx,
            );
            (coin::into_balance(out_b), coin::into_balance(out_q))
        } else {
            (balance::zero<BaseCoin>(), balance::zero<QuoteCoin>())
        };
        balance::join(&mut rem_q, dn_core::take_all_idle_quote(&mut vault.core));
        balance::join(&mut rem_b, dn_core::take_all_idle_base(&mut vault.core));

        // 1. Repay NAVI debt directly with available SUI
        if (balance::value(&rem_b) > 0 && remaining_debt > 0) {
            let repay_amt = if (balance::value(&rem_b) > remaining_debt) { remaining_debt } else { balance::value(&rem_b) };
            let rep_bal = balance::split(&mut rem_b, repay_amt);
            let refund_b = dn_core::navi_repay_base(
                &vault.core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                rep_bal,
                ctx,
            );
            let paid = repay_amt - balance::value(&refund_b);
            remaining_debt = if (remaining_debt > paid) { remaining_debt - paid } else { 0 };
            balance::join(&mut rem_b, refund_b);
        };

        // 2. If debt remains AND we have freed QuoteCoin, swap up to ~102% of debt USD value -> BaseCoin
        if (remaining_debt > 0 && balance::value(&rem_q) > 0) {
            let (q_price, q_dec) = dn_core::snap_quote_price(&snap_before);
            let (b_price, b_dec) = dn_core::snap_base_price(&snap_before);
            let debt_usd9 = dn_core::raw_to_usd9(remaining_debt, dn_core::base_decimals(&vault.core), b_price, b_dec);
            let cap_usd9 = dn_core::mul_div_up(debt_usd9, 10_200, BPS_DENOM);
            let max_quote_spend = dn_core::usd9_to_raw_up(cap_usd9, dn_core::quote_decimals(&vault.core), q_price, q_dec);
            let (bought_b, leftover_q) = swap_quote_for_base_bounded(
                turbos_pool,
                turbos_versioned,
                rem_q,
                max_quote_spend,
                emg_sqrt_limit,
                clock,
                ctx,
            );
            rem_q = leftover_q;
            if (balance::value(&bought_b) > 0) {
                let refund_b = dn_core::navi_repay_base(
                    &vault.core,
                    clock,
                    navi_price_oracle,
                    navi_storage,
                    navi_base_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    bought_b,
                    ctx,
                );
                balance::join(&mut rem_b, refund_b);
            } else {
                balance::destroy_zero(bought_b);
            };
        };

        // 3. Deposit all remaining QuoteCoin into NAVI collateral (maximizes HF)
        sweep_leftover_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            rem_q,
            ctx,
        );
        if (balance::value(&rem_b) > 0) {
            dn_core::join_idle_base(&mut vault.core, rem_b);
        } else {
            balance::destroy_zero(rem_b);
        };

        // 4. Verify strict HF improvement, bounded <= 3% emergency NAV drop, and no partial-slice looping
        let snap_after = snapshot_vault_saturating(
            vault,
            turbos_pool,
            turbos_positions,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let hf_after = dn_core::snap_health_factor_ray(&snap_after);
        let nav_after = dn_core::snap_nav_usd9(&snap_after);
        dn_core::assert_emergency_result(
            hf_before,
            hf_after,
            nav_before,
            nav_after,
            MAX_EMERGENCY_NAV_DROP_BPS,
        );
        dn_core::assert_emergency_completion(&vault.core, deleverage_bps, MAX_DELEVERAGE_BPS, hf_after);

        event::emit(DnTurbosEmergencyDeleverageEvent {
            vault_id: object::id(vault),
            caller: tx_context::sender(ctx),
            deleverage_bps,
            hf_before_ray: hf_before,
            hf_after_ray: hf_after,
            nav_before_usd9: nav_before,
            nav_after_usd9: nav_after,
        });
    }

    // =========================================================================
    // Permissionless Fee Harvest & Compounding into NAVI Collateral
    // =========================================================================

    public fun harvest_and_supply_fees<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_sender_allowed(&vault.id, ctx);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let (gross_q, gross_b) = harvest_fees_internal(vault, turbos_pool, turbos_positions, turbos_versioned, clock, ctx);
        dn_core::assert_permissionless_harvest_non_dust(gross_q, gross_b);

        let idle_q = dn_core::take_all_idle_quote(&mut vault.core);
        sweep_leftover_quote(
            &vault.core,
            clock,
            navi_storage,
            navi_quote_pool,
            navi_inc_v2,
            navi_inc_v3,
            idle_q,
            ctx,
        );
    }

    // =========================================================================
    // Operator Turbos Rewarder Collection (Required Before Burn on Active Rewarders)
    // =========================================================================

    /// Collects accrued Turbos CLMM rewarder emissions (e.g. TURBOS or SUI) on the active position
    /// and routes any non-zero reward directly to `fee_treasury` (admin-controlled).
    /// Must be invoked in the same PTB immediately before `rebalance_range` for every configured
    /// pool rewarder index so `turbos_clmm::position_manager::burn` cleanliness invariant passes.
    public fun collect_turbos_reward<QuoteCoin, BaseCoin, FeeType, RewardCoin>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        op_cap: &DnOperatorCap,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        reward_vault: &mut TurbosPoolRewardVault<RewardCoin>,
        reward_index: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_operator(&vault.core, op_cap);
        assert_pinned_turbos(vault, turbos_pool, turbos_positions, turbos_versioned);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let treasury = dn_core::fee_treasury(&vault.core);
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let pos = option::borrow_mut(&mut vault.position);
        let reward_coin = turbos_pm::collect_reward_with_return_<BaseCoin, QuoteCoin, FeeType, RewardCoin>(
            turbos_pool,
            turbos_positions,
            pos,
            reward_vault,
            reward_index,
            U64_MAX,
            treasury,
            deadline,
            clock,
            turbos_versioned,
            ctx,
        );
        let amt = coin::value(&reward_coin);
        if (amt > 0) {
            transfer::public_transfer(reward_coin, treasury);
        } else {
            coin::destroy_zero(reward_coin);
        };
        event::emit(DnTurbosRewardCollectedEvent {
            vault_id: object::id(vault),
            reward_index,
            treasury,
            reward_amount: amt,
        });
    }

    // =========================================================================
    // Admin & Governance Entrypoints (Forwarded cleanly to dn_core)
    // =========================================================================

    public fun set_paused<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        paused: bool,
    ) {
        dn_core::set_paused_internal(&mut vault.core, cap, paused);
    }

    public fun set_max_tvl_quote<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        max_tvl_quote: u64,
    ) {
        dn_core::set_max_tvl_internal(&mut vault.core, cap, max_tvl_quote);
    }

    public fun set_risk_params<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        target_ltv_bps: u64,
        min_health_factor_ray: u256,
        emergency_hf_threshold_ray: u256,
        max_oracle_spot_diff_bps: u64,
        max_operator_nav_drop_bps: u64,
    ) {
        dn_core::set_risk_params_internal(
            &mut vault.core,
            cap,
            target_ltv_bps,
            min_health_factor_ray,
            emergency_hf_threshold_ray,
            max_oracle_spot_diff_bps,
            max_operator_nav_drop_bps,
        );
    }

    public fun set_performance_fee<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        fee_bps: u64,
    ) {
        dn_core::set_performance_fee_internal(&mut vault.core, cap, fee_bps);
    }

    public fun set_fee_treasury<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        new_treasury: address,
    ) {
        dn_core::set_fee_treasury_internal(&mut vault.core, cap, new_treasury);
    }

    public fun rotate_operator<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        new_operator: address,
        ctx: &mut TxContext,
    ) {
        dn_core::rotate_operator_internal(&mut vault.core, cap, new_operator, ctx);
    }

    public fun claim_protocol_fees<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        ctx: &mut TxContext,
    ) {
        dn_core::claim_protocol_fees_internal(&mut vault.core, cap, ctx);
    }

    public fun donate_yield_quote<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        donation: Coin<QuoteCoin>,
        ctx: &TxContext,
    ) {
        dn_core::assert_sender_allowed(&vault.id, ctx);
        dn_core::donate_yield_quote_internal(&mut vault.core, donation, ctx);
    }

    public fun claim_navi_reward<QuoteCoin, BaseCoin, FeeType, RewardCoin>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        clock: &Clock,
        navi_inc_v3: &mut NaviIncentiveV3,
        navi_storage: &mut NaviStorage,
        reward_fund: &mut NaviRewardFund<RewardCoin>,
        coin_types: vector<String>,
        rule_ids: vector<address>,
        ctx: &mut TxContext,
    ): Coin<RewardCoin> {
        dn_core::claim_navi_reward_internal(
            &vault.core,
            cap,
            clock,
            navi_inc_v3,
            navi_storage,
            reward_fund,
            coin_types,
            rule_ids,
            ctx,
        )
    }

    public fun claim_navi_reward_to_treasury<QuoteCoin, BaseCoin, FeeType, RewardCoin>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        clock: &Clock,
        navi_inc_v3: &mut NaviIncentiveV3,
        navi_storage: &mut NaviStorage,
        reward_fund: &mut NaviRewardFund<RewardCoin>,
        coin_types: vector<String>,
        rule_ids: vector<address>,
        ctx: &mut TxContext,
    ): u64 {
        dn_core::claim_navi_reward_to_treasury_internal(
            &vault.core,
            cap,
            clock,
            navi_inc_v3,
            navi_storage,
            reward_fund,
            coin_types,
            rule_ids,
            ctx,
        )
    }

    public fun set_operator_cooldown<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        cooldown_ms: u64,
    ) {
        dn_core::set_operator_cooldown_internal(&mut vault.id, &vault.core, cap, cooldown_ms);
    }

    public fun min_operator_cooldown_ms<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): u64 {
        dn_core::min_operator_cooldown_ms(&vault.id)
    }

    public fun set_access_restricted<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        restricted: bool,
    ) {
        dn_core::set_access_restricted_internal(&mut vault.id, &vault.core, cap, restricted);
    }

    public fun add_allowed_address<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        addr: address,
    ) {
        dn_core::add_allowed_address_internal(&mut vault.id, &vault.core, cap, addr);
    }

    public fun remove_allowed_address<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
        addr: address,
    ) {
        dn_core::remove_allowed_address_internal(&mut vault.id, &vault.core, cap, addr);
    }

    public fun is_access_restricted<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): bool {
        dn_core::is_access_restricted(&vault.id)
    }

    public fun is_address_allowed<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        addr: address,
    ): bool {
        dn_core::is_address_allowed(&vault.id, addr)
    }

    public fun is_address_allowlisted<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        addr: address,
    ): bool {
        dn_core::is_address_allowlisted(&vault.id, addr)
    }

    public fun migrate_version<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        cap: &DnAdminCap,
    ) {
        dn_core::migrate_version_internal(&mut vault.core, cap);
    }

    // =========================================================================
    // Internal Helpers
    // =========================================================================

    fun tick_to_abs_neg(t: u32): (u32, bool) {
        if (t < 0x80000000u32) {
            (t, false)
        } else {
            (((0x100000000u64 - (t as u64)) as u32), true)
        }
    }

    fun assert_pinned_turbos<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &TurbosPositions,
        turbos_versioned: &TurbosVersioned,
    ) {
        assert!(object::id(turbos_pool) == vault.turbos_pool_id, EInvalidTurbosObject);
        assert!(object::id(turbos_positions) == vault.turbos_positions_id, EInvalidTurbosObject);
        assert!(object::id(turbos_versioned) == vault.turbos_versioned_id, EInvalidTurbosObject);
    }

    /// Computes exact BaseCoin (CoinA) required to pair with `lp_quote` (CoinB) in an active
    /// in-range Turbos position `[lower_tick, upper_tick]`, adding a tiny +0.001% + 100 MIST
    /// rounding cushion so `mint_with_return_` / `increase_liquidity_with_return_` consumes ~100%
    /// of `lp_quote` without swapping.
    fun compute_base_for_quote_in_range(
        sqrt_p: u128,
        lower_tick: u32,
        upper_tick: u32,
        lp_quote: u64,
    ): u64 {
        let sqrt_l = math_tick::sqrt_price_from_tick_index(i32::from_u32(lower_tick));
        let sqrt_u = math_tick::sqrt_price_from_tick_index(i32::from_u32(upper_tick));
        assert!(sqrt_l < sqrt_p && sqrt_p < sqrt_u, EInvalidTicks);
        let target_liq = math_liquidity::get_liquidity_for_amount_b(sqrt_l, sqrt_p, (lp_quote as u128));
        assert!(target_liq > 0, EZeroTargetQuote);
        let raw_a = math_liquidity::get_amount_a_for_liquidity(sqrt_p, sqrt_u, target_liq);
        let padded = (raw_a as u256) + ((raw_a as u256) / 100_000) + 100;
        dn_core::to_u64_checked(padded)
    }

    /// Returns `(lp_quote_raw, lp_base_raw)` for the active Turbos CLMM position.
    fun current_position_amounts<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &TurbosPositions,
    ): (u64, u64) {
        if (option::is_none(&vault.position)) {
            return (0, 0)
        };
        let pos = option::borrow(&vault.position);
        let (tl, tu, liq) = turbos_pm::get_position_info(turbos_positions, object::id_address(pos));
        if (liq == 0) {
            return (0, 0)
        };
        let sqrt_p = turbos_pool::get_pool_sqrt_price(turbos_pool);
        let sqrt_l = math_tick::sqrt_price_from_tick_index(tl);
        let sqrt_u = math_tick::sqrt_price_from_tick_index(tu);
        let (amt_a_base, amt_b_quote) = math_liquidity::get_amount_for_liquidity(sqrt_p, sqrt_l, sqrt_u, liq);
        (
            dn_core::to_u64_checked((amt_b_quote as u256)),
            dn_core::to_u64_checked((amt_a_base as u256)),
        )
    }

    fun snapshot_vault<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &TurbosPositions,
        clock: &Clock,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &NaviPool<QuoteCoin>,
        navi_base_pool: &NaviPool<BaseCoin>,
    ): NavSnapshot {
        let (lp_q, lp_b) = current_position_amounts(vault, turbos_pool, turbos_positions);
        dn_core::compute_nav_snapshot(
            &vault.core,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
            lp_q,
            lp_b,
        )
    }

    fun snapshot_vault_saturating<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &TurbosPositions,
        clock: &Clock,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &NaviPool<QuoteCoin>,
        navi_base_pool: &NaviPool<BaseCoin>,
    ): NavSnapshot {
        let (lp_q, lp_b) = current_position_amounts(vault, turbos_pool, turbos_positions);
        dn_core::compute_nav_snapshot_saturating(
            &vault.core,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
            lp_q,
            lp_b,
        )
    }

    fun harvest_fees_internal<QuoteCoin, BaseCoin, FeeType>(
        vault: &mut DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_positions: &mut TurbosPositions,
        turbos_versioned: &TurbosVersioned,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (u64, u64) {
        if (option::is_none(&vault.position)) return (0, 0);
        let deadline = clock::timestamp_ms(clock) + DEADLINE_BUFFER_MS;
        let pos = option::borrow_mut(&mut vault.position);
        let (fee_b_coin, fee_q_coin) = turbos_pm::collect_with_return_<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            turbos_positions,
            pos,
            U64_MAX,
            U64_MAX,
            tx_context::sender(ctx),
            deadline,
            clock,
            turbos_versioned,
            ctx,
        );
        let (gross_q, gross_b, perf_q, perf_b) = dn_core::absorb_harvested_fees(
            &mut vault.core,
            coin::into_balance(fee_q_coin),
            coin::into_balance(fee_b_coin),
        );
        if (gross_q > 0 || gross_b > 0) {
            vault.total_fees_harvested_quote = vault.total_fees_harvested_quote + gross_q;
            vault.total_fees_harvested_base = vault.total_fees_harvested_base + gross_b;
            event::emit(DnTurbosFeeHarvestedEvent {
                vault_id: object::id(vault),
                gross_quote: gross_q,
                gross_base: gross_b,
                perf_fee_quote: perf_q,
                perf_fee_base: perf_b,
            });
        };
        (gross_q, gross_b)
    }

    fun sweep_leftover_quote<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        navi_storage: &mut NaviStorage,
        navi_quote_pool: &mut NaviPool<QuoteCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        bal: Balance<QuoteCoin>,
        ctx: &mut TxContext,
    ) {
        if (balance::value(&bal) > 0) {
            dn_core::navi_deposit_quote(
                core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                bal,
                ctx,
            );
        } else {
            balance::destroy_zero(bal);
        };
    }

    fun sweep_leftover_base<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        navi_price_oracle: &NaviPriceOracle,
        navi_storage: &mut NaviStorage,
        navi_base_pool: &mut NaviPool<BaseCoin>,
        navi_inc_v2: &mut NaviIncentiveV2,
        navi_inc_v3: &mut NaviIncentiveV3,
        bal: Balance<BaseCoin>,
        ctx: &mut TxContext,
    ) {
        let amt = balance::value(&bal);
        if (amt >= MIN_LEFTOVER_BASE_REPAY_RAW) {
            let refund = dn_core::navi_repay_base(
                core,
                clock,
                navi_price_oracle,
                navi_storage,
                navi_base_pool,
                navi_inc_v2,
                navi_inc_v3,
                bal,
                ctx,
            );
            if (balance::value(&refund) > 0) {
                dn_core::join_idle_base(core, refund);
            } else {
                balance::destroy_zero(refund);
            };
        } else if (amt > 0) {
            dn_core::join_idle_base(core, bal);
        } else {
            balance::destroy_zero(bal);
        };
    }

    /// Swaps exact `in_base` of BaseCoin (CoinA) -> QuoteCoin (CoinB) on Turbos via `flash_swap` with oracle-anchored limit.
    fun swap_exact_base_to_quote<QuoteCoin, BaseCoin, FeeType>(
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_versioned: &TurbosVersioned,
        mut in_base: Balance<BaseCoin>,
        sqrt_price_limit: u128,
        clock: &Clock,
        ctx: &mut TxContext,
    ): Balance<QuoteCoin> {
        let amt = balance::value(&in_base);
        if (amt == 0) {
            balance::destroy_zero(in_base);
            return balance::zero<QuoteCoin>()
        };
        let (out_b_zero, bought_q_coin, flash_receipt) = turbos_pool::flash_swap<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            tx_context::sender(ctx),
            true, // a_to_b: BaseCoin (CoinA) -> QuoteCoin (CoinB)
            (amt as u128),
            true, // exact input
            sqrt_price_limit,
            clock,
            turbos_versioned,
            ctx,
        );
        coin::destroy_zero(out_b_zero);
        let (_, _, pay_b) = turbos_pool::get_flash_swap_receipt_info(&flash_receipt);
        let pay_b_bal = balance::split(&mut in_base, pay_b);
        turbos_pool::repay_flash_swap<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            coin::from_balance(pay_b_bal, ctx),
            coin::zero<QuoteCoin>(ctx),
            flash_receipt,
            turbos_versioned,
        );
        balance::destroy_zero(in_base);
        coin::into_balance(bought_q_coin)
    }

    /// Emergency swap helper: swaps up to `min(in_quote, max_quote_spend)` QuoteCoin (CoinB) -> BaseCoin (CoinA),
    /// bounded by oracle-anchored `sqrt_price_limit`, returning `(bought_base, leftover_quote)`.
    fun swap_quote_for_base_bounded<QuoteCoin, BaseCoin, FeeType>(
        turbos_pool: &mut TurbosPool<BaseCoin, QuoteCoin, FeeType>,
        turbos_versioned: &TurbosVersioned,
        mut in_quote: Balance<QuoteCoin>,
        max_quote_spend: u64,
        sqrt_price_limit: u128,
        clock: &Clock,
        ctx: &mut TxContext,
    ): (Balance<BaseCoin>, Balance<QuoteCoin>) {
        let have_q = balance::value(&in_quote);
        let amt_q = if (have_q > max_quote_spend) { max_quote_spend } else { have_q };
        if (amt_q == 0) {
            return (balance::zero<BaseCoin>(), in_quote)
        };
        let (bought_b_coin, out_q_zero, flash_receipt) = turbos_pool::flash_swap<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            tx_context::sender(ctx),
            false, // b_to_a: QuoteCoin (CoinB) -> BaseCoin (CoinA)
            (amt_q as u128),
            true,  // exact input = amt_q
            sqrt_price_limit,
            clock,
            turbos_versioned,
            ctx,
        );
        coin::destroy_zero(out_q_zero);
        let (_, _, pay_q) = turbos_pool::get_flash_swap_receipt_info(&flash_receipt);
        let pay_q_bal = balance::split(&mut in_quote, pay_q);
        turbos_pool::repay_flash_swap<BaseCoin, QuoteCoin, FeeType>(
            turbos_pool,
            coin::zero<BaseCoin>(ctx),
            coin::from_balance(pay_q_bal, ctx),
            flash_receipt,
            turbos_versioned,
        );
        (coin::into_balance(bought_b_coin), in_quote)
    }

    // =========================================================================
    // Public View Getters
    // =========================================================================

    public fun core<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): &DnCoreState<QuoteCoin, BaseCoin> {
        &vault.core
    }

    public fun has_position<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): bool {
        option::is_some(&vault.position)
    }

    public fun position_id<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): ID {
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        object::id(option::borrow(&vault.position))
    }

    public fun position_liquidity<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
        turbos_positions: &TurbosPositions,
    ): u128 {
        if (option::is_none(&vault.position)) return 0;
        let (_, _, liq) = turbos_pm::get_position_info(
            turbos_positions,
            object::id_address(option::borrow(&vault.position)),
        );
        liq
    }

    public fun tick_range<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): (u32, u32) {
        (vault.lower_tick, vault.upper_tick)
    }

    public fun turbos_pool_id<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): ID {
        vault.turbos_pool_id
    }

    public fun turbos_positions_id<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): ID {
        vault.turbos_positions_id
    }

    public fun navi_account_owner<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): address {
        dn_core::navi_account_owner(&vault.core)
    }

    public fun total_shares<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): u64 {
        dn_core::total_shares(&vault.core)
    }

    public fun rehedge_count<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): u64 {
        vault.rehedge_count
    }

    public fun rebalance_count<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): u64 {
        vault.rebalance_count
    }

    public fun total_fees_harvested<QuoteCoin, BaseCoin, FeeType>(
        vault: &DnTurbosVault<QuoteCoin, BaseCoin, FeeType>,
    ): (u64, u64) {
        (vault.total_fees_harvested_quote, vault.total_fees_harvested_base)
    }
}
