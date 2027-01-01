// move_dn/sources/dn_cetus.move
// BluSky-Sui 100% On-Chain Delta-Neutral Cetus CLMM Vault (Powered by NAVI Protocol + dn_core)
//
// Self-funded architecture:
//   - Users deposit pure QuoteCoin (Native Circle USDC) and withdraw pure QuoteCoin.
//   - Vault owns an internal NAVI AccountCap: deposits USDC collateral (~67%), borrows SUI (~33%),
//     and pairs directly with remaining USDC in a Cetus CLMM Pool<QuoteCoin, BaseCoin> with ZERO swap on deposit.
//   - Every operation verifies NAVI oracle freshness + Cetus spot-vs-oracle divergence (<= 1.5%),
//     enforces Health Factor >= 1.50, bounds operator NAV impact <= 0.50%, and provides a
//     permissionless `emergency_deleverage` liquidation backstop if HF < 1.25.

module blusky_dn_vault::dn_cetus {
    use std::ascii::String;
    use sui::balance::{Self, Balance};
    use sui::clock::Clock;
    use sui::coin::{Self, Coin};
    use sui::event;
    use sui_system::sui_system::SuiSystemState;
    use cetusclmm::config::GlobalConfig as CetusGlobalConfig;
    use cetusclmm::pool::{Self as cetus_pool, Pool as CetusPool};
    use cetusclmm::position::{Self as cetus_position, Position as CetusPosition};
    use cetusclmm::rewarder::RewarderGlobalVault as CetusRewarderGlobalVault;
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
    const EInvalidCetusObject: u64 = 200;
    const EPositionAlreadyInitialized: u64 = 201;
    const EPositionNotInitialized: u64 = 202;
    const EInvalidTicks: u64 = 203;
    const ESlippageExceeded: u64 = 204;
    const EInvalidDeleverageBps: u64 = 205;
    const EZeroTargetQuote: u64 = 206;
    const EInsufficientQuoteForSwap: u64 = 207;
    const EInsufficientBaseForRepay: u64 = 208;

    // --- Constants ---
    const MIN_SQRT_PRICE_X64: u128 = 4_295_048_017;
    const MAX_SQRT_PRICE_X64: u128 = 79_226_673_515_401_279_992_447_579_054;
    const BPS_DENOM: u256 = 10_000;
    const MIN_DELEVERAGE_BPS: u64 = 2_500; // 25%
    const MAX_DELEVERAGE_BPS: u64 = 10_000; // 100%
    const MAX_EMERGENCY_NAV_DROP_BPS: u64 = 300; // 3.0% max slippage/NAV drop during emergency deleverage

    // --- Events ---
    public struct DnVaultCreatedEvent has copy, drop {
        vault_id: ID,
        cetus_pool_id: ID,
        navi_account_owner: address,
        quote_asset_id: u8,
        base_asset_id: u8,
        max_tvl_quote: u64,
        performance_fee_bps: u64,
        fee_treasury: address,
    }

    public struct DnDepositEvent has copy, drop {
        vault_id: ID,
        depositor: address,
        deposit_quote_raw: u64,
        shares_minted: u64,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        health_factor_ray: u256,
    }

    public struct DnWithdrawEvent has copy, drop {
        vault_id: ID,
        withdrawer: address,
        shares_burned: u64,
        usdc_returned_raw: u64,
        debt_repaid_raw: u64,
        coll_withdrawn_raw: u64,
        health_factor_after_ray: u256,
    }

    public struct DnWithdrawInKindEvent has copy, drop {
        vault_id: ID,
        withdrawer: address,
        shares_burned: u64,
        quote_returned_raw: u64,
        base_returned_raw: u64,
        debt_repaid_raw: u64,
        coll_withdrawn_raw: u64,
        health_factor_after_ray: u256,
    }

    public struct DnRehedgeEvent has copy, drop {
        vault_id: ID,
        operator: address,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        debt_before_raw: u64,
        debt_after_raw: u64,
        health_factor_after_ray: u256,
    }

    public struct DnRebalanceEvent has copy, drop {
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

    public struct DnEmergencyDeleverageEvent has copy, drop {
        vault_id: ID,
        caller: address,
        deleverage_bps: u64,
        hf_before_ray: u256,
        hf_after_ray: u256,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
    }

    public struct DnFeeHarvestedEvent has copy, drop {
        vault_id: ID,
        gross_quote: u64,
        gross_base: u64,
        perf_fee_quote: u64,
        perf_fee_base: u64,
    }

    public struct DnCetusRewardCollectedEvent has copy, drop {
        vault_id: ID,
        treasury: address,
        reward_amount: u64,
    }

    // --- Vault Shared Object ---

    /// Shared Delta-Neutral Cetus Vault for `CetusPool<QuoteCoin, BaseCoin>`
    /// (On Sui Mainnet, Cetus SUI/USDC 0.05% and 0.25% pools are `Pool<NativeUSDC, SUI>`.)
    public struct DnCetusVault<phantom QuoteCoin, phantom BaseCoin> has key {
        id: UID,
        core: DnCoreState<QuoteCoin, BaseCoin>,
        cetus_pool_id: ID,
        cetus_global_config_id: ID,
        position: Option<CetusPosition>,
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

    /// Deploys and shares a new Cetus + NAVI Delta-Neutral Vault, minting an owned NAVI AccountCap inside it.
    /// Returns `(DnAdminCap, DnOperatorCap)` so callers can compose initialization or route caps in a single PTB.
    public fun create_vault<QuoteCoin, BaseCoin>(
        cetus_global_config: &CetusGlobalConfig,
        cetus_pool: &CetusPool<QuoteCoin, BaseCoin>,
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
        let cetus_pool_id = object::id(cetus_pool);
        let cetus_global_config_id = object::id(cetus_global_config);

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
        event::emit(DnVaultCreatedEvent {
            vault_id,
            cetus_pool_id,
            navi_account_owner: navi_owner,
            quote_asset_id,
            base_asset_id,
            max_tvl_quote,
            performance_fee_bps,
            fee_treasury,
        });

        let vault = DnCetusVault<QuoteCoin, BaseCoin> {
            id: uid,
            core,
            cetus_pool_id,
            cetus_global_config_id,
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

    /// Operator seeds the vault and opens the first active Cetus CLMM position `[lower_tick, upper_tick]`.
    /// Self-funds the NAVI SUI hedge directly from `initial_deposit` with zero swap!
    public fun open_initial_position<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        op_cap: &DnOperatorCap,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_none(&vault.position), EPositionAlreadyInitialized);

        let spacing = cetus_pool::tick_spacing(cetus_pool);
        assert!(dn_core::tick_lt(lower_tick, upper_tick), EInvalidTicks);
        assert!(dn_core::tick_aligned(lower_tick, spacing) && dn_core::tick_aligned(upper_tick, spacing), EInvalidTicks);

        let deposit_raw = coin::value(&initial_deposit);
        dn_core::assert_min_deposit(&vault.core, deposit_raw);

        // Verify oracle freshness and Cetus spot-vs-oracle alignment
        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            cetus_pool::current_sqrt_price(cetus_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            false, // Cetus Pool<QuoteCoin, BaseCoin> => is_base_coin_a == false
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );

        let snap_before = snapshot_vault(
            vault,
            cetus_pool,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );

        // Split deposit into NAVI collateral + Cetus LP QuoteCoin
        let (coll_quote, lp_quote) = dn_core::compute_centered_deposit_split(&vault.core, deposit_raw);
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

        // 2. Open Cetus position and add liquidity using hot-potato exact BaseCoin sizing
        let mut pos = cetus_pool::open_position(cetus_config, cetus_pool, lower_tick, upper_tick, ctx);
        if (lp_quote > 0) {
            let receipt = cetus_pool::add_liquidity_fix_coin(
                cetus_config,
                cetus_pool,
                &mut pos,
                lp_quote,
                true,
                clock,
            );
            let (pay_q, pay_b) = cetus_pool::add_liquidity_pay_amount(&receipt);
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
            let pay_q_bal = balance::split(&mut dep_bal, pay_q);
            cetus_pool::repay_add_liquidity(cetus_config, cetus_pool, pay_q_bal, borrowed_b, receipt);
        };
        if (balance::value(&dep_bal) > 0) {
            dn_core::navi_deposit_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                dep_bal,
                ctx,
            );
        } else {
            balance::destroy_zero(dep_bal);
        };

        option::fill(&mut vault.position, pos);
        vault.lower_tick = lower_tick;
        vault.upper_tick = upper_tick;

        // 3. Enforce post-condition Health Factor & TVL cap, then mint shares on exact NAV delta
        let snap_after = snapshot_vault(
            vault,
            cetus_pool,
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

        event::emit(DnDepositEvent {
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
    // User Deposit (Pure QuoteCoin -> Self-Funded NAVI Hedge + Cetus LP, Zero Swap!)
    // =========================================================================

    public fun deposit_usdc<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let deposit_raw = coin::value(&deposit_coin);
        dn_core::assert_min_deposit(&vault.core, deposit_raw);

        // 1. Oracle freshness + Cetus spot-vs-oracle guard (defeats flash-loan manipulation)
        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            cetus_pool::current_sqrt_price(cetus_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            false,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );

        // 2. Harvest pending Cetus LP fees BEFORE measuring nav_before (prevents fee sniping)
        let (_, _) = harvest_fees_internal(vault, cetus_config, cetus_pool);

        let snap_before = snapshot_vault(
            vault,
            cetus_pool,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let lp_q_usd9 = dn_core::snap_lp_quote_usd9(&snap_before);
        let lp_b_usd9 = dn_core::snap_lp_base_usd9(&snap_before);

        let (mut coll_quote, lp_quote) = dn_core::compute_deposit_split(&vault.core, deposit_raw, lp_q_usd9, lp_b_usd9);
        // Reserve a small QuoteCoin cushion at the lower tick boundary in case `add_liquidity_fix_coin` rounds `pay_q` up
        if (lp_q_usd9 == 0 && lp_b_usd9 > 0 && coll_quote > 10) {
            coll_quote = coll_quote - 10;
        };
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

        // 4. Deploy into Cetus LP matching current range ratio with ZERO swap
        if (lp_q_usd9 > 0 && lp_b_usd9 > 0 && lp_quote > 0) {
            // In-range: fix QuoteCoin = lp_quote, borrow EXACT BaseCoin required by Cetus receipt
            let pos = option::borrow_mut(&mut vault.position);
            let receipt = cetus_pool::add_liquidity_fix_coin(
                cetus_config,
                cetus_pool,
                pos,
                lp_quote,
                true,
                clock,
            );
            let (pay_q, pay_b) = cetus_pool::add_liquidity_pay_amount(&receipt);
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
            let pay_q_bal = balance::split(&mut dep_bal, pay_q);
            cetus_pool::repay_add_liquidity(cetus_config, cetus_pool, pay_q_bal, borrowed_b, receipt);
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
                let pos = option::borrow_mut(&mut vault.position);
                let receipt = cetus_pool::add_liquidity_fix_coin(
                    cetus_config,
                    cetus_pool,
                    pos,
                    borrow_b_raw,
                    false,
                    clock,
                );
                let (pay_q, pay_b) = cetus_pool::add_liquidity_pay_amount(&receipt);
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
                let pay_q_bal = if (pay_q > 0) {
                    balance::split(&mut dep_bal, pay_q)
                } else {
                    balance::zero<QuoteCoin>()
                };
                cetus_pool::repay_add_liquidity(cetus_config, cetus_pool, pay_q_bal, borrowed_b, receipt);
            };
        };
        // Out-of-range above (lp_b_usd9 == 0): 100% already deposited into NAVI collateral (earning supply APY, 0 delta)

        // Deposit any rounding leftover QuoteCoin into NAVI collateral
        if (balance::value(&dep_bal) > 0) {
            dn_core::navi_deposit_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                dep_bal,
                ctx,
            );
        } else {
            balance::destroy_zero(dep_bal);
        };

        // 5. Post-condition invariants: HF >= min_hf, TVL <= cap, mint shares on exact NAV delta
        let snap_after = snapshot_vault(
            vault,
            cetus_pool,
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

        event::emit(DnDepositEvent {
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
    /// Uses Cetus `flash_swap` hot-potato ordering (`flash_swap -> repay NAVI -> withdraw NAVI -> repay_flash_swap`)
    /// so withdrawals succeed cleanly even after large SUI price rallies.
    public fun withdraw_usdc<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        // 1. Oracle freshness + Cetus spot-vs-oracle guard
        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            cetus_pool::current_sqrt_price(cetus_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            false,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );

        // 2. Harvest pending Cetus LP fees first so withdrawer gets pro-rata yield
        let (_, _) = harvest_fees_internal(vault, cetus_config, cetus_pool);

        let snap_before = snapshot_vault(
            vault,
            cetus_pool,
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

        let lp_liq = cetus_position::liquidity(option::borrow(&vault.position));
        let liq_to_remove = (((lp_liq as u256) * s256) / tot256) as u128;
        let debt_to_repay = dn_core::to_u64_checked(dn_core::mul_div_up((navi_debt_raw as u256), s256, tot256));
        let coll_to_withdraw = dn_core::to_u64_checked(dn_core::mul_div_down((navi_coll_raw as u256), s256, tot256));
        let idle_q_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_q_total as u256), s256, tot256));
        let idle_b_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_b_total as u256), s256, tot256));

        // 4. Remove pro-rata liquidity from Cetus + take pro-rata idle balances
        let (mut rem_q, mut rem_b) = if (liq_to_remove > 0) {
            let pos = option::borrow_mut(&mut vault.position);
            cetus_pool::remove_liquidity(cetus_config, cetus_pool, pos, liq_to_remove, clock)
        } else {
            (balance::zero<QuoteCoin>(), balance::zero<BaseCoin>())
        };
        balance::join(&mut rem_q, dn_core::take_idle_quote(&mut vault.core, idle_q_share));
        balance::join(&mut rem_b, dn_core::take_idle_base(&mut vault.core, idle_b_share));

        // 5. Repay NAVI debt FIRST, then withdraw NAVI collateral (flash-swap covers any SUI delta shortfall!)
        let withdraw_swap_limit_bps = dn_core::max_oracle_spot_diff_bps(&vault.core) + 100;
        let cur_b = balance::value(&rem_b);
        if (cur_b < debt_to_repay) {
            // SUI rallied -> LP holds fewer SUI than borrowed. Flash-swap exact shortfall_b upfront!
            let shortfall_b = debt_to_repay - cur_b;
            let sqrt_limit_a2b = dn_core::compute_oracle_sqrt_price_limit(
                &vault.core,
                q_price,
                q_dec,
                b_price,
                b_dec,
                false,
                true,
                withdraw_swap_limit_bps,
                MIN_SQRT_PRICE_X64,
                MAX_SQRT_PRICE_X64,
            );
            let (out_q_zero, bought_b, flash_receipt) = cetus_pool::flash_swap(
                cetus_config,
                cetus_pool,
                true,  // a2b: QuoteCoin -> BaseCoin
                false, // exact output = shortfall_b BaseCoin
                shortfall_b,
                sqrt_limit_a2b,
                clock,
            );
            balance::destroy_zero(out_q_zero);
            let pay_q = cetus_pool::swap_pay_amount(&flash_receipt);
            balance::join(&mut rem_b, bought_b);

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

            // Settle Cetus flash swap receipt
            assert!(balance::value(&rem_q) >= pay_q, EInsufficientQuoteForSwap);
            let pay_q_bal = balance::split(&mut rem_q, pay_q);
            cetus_pool::repay_flash_swap(
                cetus_config,
                cetus_pool,
                pay_q_bal,
                balance::zero<BaseCoin>(),
                flash_receipt,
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
                let sqrt_limit_b2a = dn_core::compute_oracle_sqrt_price_limit(
                    &vault.core,
                    q_price,
                    q_dec,
                    b_price,
                    b_dec,
                    false,
                    false,
                    withdraw_swap_limit_bps,
                    MIN_SQRT_PRICE_X64,
                    MAX_SQRT_PRICE_X64,
                );
                let (bought_q, out_b_zero, flash_receipt) = cetus_pool::flash_swap(
                    cetus_config,
                    cetus_pool,
                    false, // b2a: BaseCoin -> QuoteCoin
                    true,  // exact input = surplus_b
                    surplus_b,
                    sqrt_limit_b2a,
                    clock,
                );
                balance::destroy_zero(out_b_zero);
                let pay_b = cetus_pool::swap_pay_amount(&flash_receipt);
                let pay_b_bal = balance::split(&mut rem_b, pay_b);
                cetus_pool::repay_flash_swap(
                    cetus_config,
                    cetus_pool,
                    balance::zero<QuoteCoin>(),
                    pay_b_bal,
                    flash_receipt,
                );
                balance::join(&mut rem_q, bought_q);
                if (balance::value(&rem_b) > 0) {
                    dn_core::join_idle_base(&mut vault.core, rem_b);
                } else {
                    balance::destroy_zero(rem_b);
                };
            } else {
                balance::destroy_zero(rem_b);
            };
        };

        // 6. Verify remaining vault Health Factor did not degrade & user received >= min_usdc_out
        let hf_after = dn_core::navi_health_factor(&vault.core, clock, navi_storage, navi_price_oracle);
        dn_core::assert_withdraw_hf_ok(&vault.core, hf_before, hf_after);

        let usdc_out_raw = balance::value(&rem_q);
        assert!(usdc_out_raw >= min_usdc_out, ESlippageExceeded);

        event::emit(DnWithdrawEvent {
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

    /// Pause-safe, zero-swap pro-rata in-kind redemption.
    /// Intentionally NOT blocked by `paused` and skips `assert_spot_oracle_within_bounds` because no swap
    /// or price-based share conversion occurs — users receive exact pro-rata `(QuoteCoin, BaseCoin)` after
    /// repaying their exact pro-rata NAVI debt (rounded up). Callers can pass `repay_base` to cover any
    /// SUI debt shortfall during severe SUI rallies or Cetus spot-oracle depegs; unused `repay_base` is refunded.
    public fun withdraw_in_kind<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let (_, _) = harvest_fees_internal(vault, cetus_config, cetus_pool);

        let snap_before = snapshot_vault_saturating(
            vault,
            cetus_pool,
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

        let lp_liq = cetus_position::liquidity(option::borrow(&vault.position));
        let liq_to_remove = (((lp_liq as u256) * s256) / tot256) as u128;
        let debt_to_repay = dn_core::to_u64_checked(dn_core::mul_div_up((navi_debt_raw as u256), s256, tot256));
        let coll_to_withdraw = dn_core::to_u64_checked(dn_core::mul_div_down((navi_coll_raw as u256), s256, tot256));
        let idle_q_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_q_total as u256), s256, tot256));
        let idle_b_share = dn_core::to_u64_checked(dn_core::mul_div_down((idle_b_total as u256), s256, tot256));

        let (mut rem_q, mut rem_b) = if (liq_to_remove > 0) {
            let pos = option::borrow_mut(&mut vault.position);
            cetus_pool::remove_liquidity(cetus_config, cetus_pool, pos, liq_to_remove, clock)
        } else {
            (balance::zero<QuoteCoin>(), balance::zero<BaseCoin>())
        };
        balance::join(&mut rem_q, dn_core::take_idle_quote(&mut vault.core, idle_q_share));
        balance::join(&mut rem_b, dn_core::take_idle_base(&mut vault.core, idle_b_share));
        balance::join(&mut rem_b, coin::into_balance(repay_base));

        // Repay exact pro-rata NAVI debt FIRST using LP SUI + caller-supplied repay_base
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

        let hf_after = dn_core::navi_health_factor(&vault.core, clock, navi_storage, navi_price_oracle);
        dn_core::assert_withdraw_hf_ok(&vault.core, hf_before, hf_after);

        let quote_out_raw = balance::value(&rem_q);
        let base_out_raw = balance::value(&rem_b);

        event::emit(DnWithdrawInKindEvent {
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

    /// Adjusts the NAVI SUI short leg to match exact current Cetus LP SUI inventory (`net_delta -> 0`)
    /// without closing or disturbing the active CLMM position.
    /// Bounded on-chain by `max_operator_nav_drop_bps` (default 0.50%) and HF safety checks.
    public fun rehedge_delta<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        op_cap: &DnOperatorCap,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        dn_core::assert_and_touch_operator_cooldown(&mut vault.id, clock);

        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            cetus_pool::current_sqrt_price(cetus_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            false,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );
        let op_limit_bps = dn_core::operator_swap_limit_bps(&vault.core);
        let sqrt_limit_a2b = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            q_price,
            q_dec,
            b_price,
            b_dec,
            false,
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
            false,
            false,
            op_limit_bps,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );

        let (_, _) = harvest_fees_internal(vault, cetus_config, cetus_pool);
        let snap_before = snapshot_vault(
            vault,
            cetus_pool,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let nav_before = dn_core::snap_nav_usd9(&snap_before);
        let hf_before = dn_core::snap_health_factor_ray(&snap_before);
        let debt_before = dn_core::snap_navi_debt_base_raw(&snap_before);

        // Sweep idle QuoteCoin into NAVI collateral to earn yield & strengthen HF
        let mut idle_q = dn_core::take_all_idle_quote(&mut vault.core);
        let mut idle_b = dn_core::take_all_idle_base(&mut vault.core);
        let (_, lp_b_raw) = current_position_amounts(vault, cetus_pool);
        let idle_b_val = balance::value(&idle_b);
        let total_spot_b = (lp_b_raw as u128) + (idle_b_val as u128);
        let debt_u128 = (debt_before as u128);

        if (total_spot_b > debt_u128) {
            // Vault is net LONG SUI (e.g. SUI price fell -> LP accumulated more SUI)
            let excess_b = ((total_spot_b - debt_u128) as u64);
            // Step 1: Sell idle SUI first (reduces long exposure without borrowing)
            let sell_idle = if (idle_b_val >= excess_b) { excess_b } else { idle_b_val };
            if (sell_idle > 0) {
                let to_sell = balance::split(&mut idle_b, sell_idle);
                let bought_q = swap_exact_base_to_quote(cetus_config, cetus_pool, to_sell, sqrt_limit_b2a, clock);
                balance::join(&mut idle_q, bought_q);
            };
            // Step 2: Deposit any idle QuoteCoin into NAVI collateral first to boost borrow headroom
            if (balance::value(&idle_q) > 0) {
                dn_core::navi_deposit_quote(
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
                balance::destroy_zero(idle_q);
            };
            // Step 3: Flash-swap BaseCoin -> QuoteCoin so USDC collateral is supplied to NAVI FIRST
            // (eliminates transient LTV spikes), then borrow exact pay_b SUI and repay the flash swap.
            let need_borrow = excess_b - sell_idle;
            if (need_borrow > 0) {
                let (proceeds_q, out_b_zero, flash_receipt) = cetus_pool::flash_swap(
                    cetus_config,
                    cetus_pool,
                    false, // b2a: BaseCoin -> QuoteCoin
                    true,  // exact input = need_borrow
                    need_borrow,
                    sqrt_limit_b2a,
                    clock,
                );
                balance::destroy_zero(out_b_zero);
                let pay_b = cetus_pool::swap_pay_amount(&flash_receipt);
                dn_core::navi_deposit_quote(
                    &vault.core,
                    clock,
                    navi_storage,
                    navi_quote_pool,
                    navi_inc_v2,
                    navi_inc_v3,
                    proceeds_q,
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
                cetus_pool::repay_flash_swap(
                    cetus_config,
                    cetus_pool,
                    balance::zero<QuoteCoin>(),
                    borrowed_b,
                    flash_receipt,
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
            // Also repay idle_b if any, so total reduction covers deficit + idle_b (leaving idle_b == 0)
            let total_repay = deficit_b + idle_b_val;
            let (out_q_zero, bought_b, flash_receipt) = cetus_pool::flash_swap(
                cetus_config,
                cetus_pool,
                true,  // QuoteCoin -> BaseCoin
                false, // exact output = deficit_b
                deficit_b,
                sqrt_limit_a2b,
                clock,
            );
            balance::destroy_zero(out_q_zero);
            let pay_q = cetus_pool::swap_pay_amount(&flash_receipt);
            balance::join(&mut idle_b, bought_b);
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

            // Pay flash swap using idle_q first, then withdraw remainder from NAVI collateral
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
            cetus_pool::repay_flash_swap(
                cetus_config,
                cetus_pool,
                pay_q_bal,
                balance::zero<BaseCoin>(),
                flash_receipt,
            );
            if (balance::value(&idle_q) > 0) {
                dn_core::navi_deposit_quote(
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
                balance::destroy_zero(idle_q);
            };
        } else {
            // Already delta-neutral: just sweep idle USDC into NAVI collateral
            if (balance::value(&idle_q) > 0) {
                dn_core::navi_deposit_quote(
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
                balance::destroy_zero(idle_q);
            };
            if (balance::value(&idle_b) > 0) {
                dn_core::join_idle_base(&mut vault.core, idle_b);
            } else {
                balance::destroy_zero(idle_b);
            };
        };

        // Post-condition checks: bounded NAV drop + healthy HF
        let snap_after = snapshot_vault(
            vault,
            cetus_pool,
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
        event::emit(DnRehedgeEvent {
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

    /// Atomically closes the old Cetus position, neutralizes ONLY the net delta drift `|rem_b - navi_debt|`,
    /// opens a new Cetus position at `[new_lower_tick, new_upper_tick]`, deploys `target_lp_quote` USDC,
    /// and borrows/repays the exact matching SUI on NAVI with ZERO extra swap.
    public fun rebalance_range<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        op_cap: &DnOperatorCap,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        assert!(target_lp_quote > 0, EZeroTargetQuote);
        dn_core::assert_and_touch_operator_cooldown(&mut vault.id, clock);

        let spacing = cetus_pool::tick_spacing(cetus_pool);
        assert!(dn_core::tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);
        assert!(dn_core::tick_aligned(new_lower_tick, spacing) && dn_core::tick_aligned(new_upper_tick, spacing), EInvalidTicks);

        let (q_price, q_dec, b_price, b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            cetus_pool::current_sqrt_price(cetus_pool),
            q_price,
            q_dec,
            b_price,
            b_dec,
            false,
            dn_core::max_oracle_spot_diff_bps(&vault.core),
        );
        let op_limit_bps = dn_core::operator_swap_limit_bps(&vault.core);
        let sqrt_limit_a2b = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            q_price,
            q_dec,
            b_price,
            b_dec,
            false,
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
            false,
            false,
            op_limit_bps,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );

        let (_, _) = harvest_fees_internal(vault, cetus_config, cetus_pool);
        let snap_before = snapshot_vault(
            vault,
            cetus_pool,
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

        // 1. Remove 100% liquidity & close old Cetus position atomically
        let mut old_pos = option::extract(&mut vault.position);
        let old_liq = cetus_position::liquidity(&old_pos);
        let (mut rem_q, mut rem_b) = if (old_liq > 0) {
            cetus_pool::remove_liquidity(cetus_config, cetus_pool, &mut old_pos, old_liq, clock)
        } else {
            (balance::zero<QuoteCoin>(), balance::zero<BaseCoin>())
        };
        let (post_fee_q, post_fee_b) = cetus_pool::collect_fee(cetus_config, cetus_pool, &old_pos, false);
        balance::join(&mut rem_q, post_fee_q);
        balance::join(&mut rem_b, post_fee_b);
        cetus_pool::close_position(cetus_config, cetus_pool, old_pos);

        balance::join(&mut rem_q, dn_core::take_all_idle_quote(&mut vault.core));
        balance::join(&mut rem_b, dn_core::take_all_idle_base(&mut vault.core));

        // 2. Neutralize ONLY existing net delta drift |rem_b - navi_debt_before|
        let cur_b = balance::value(&rem_b);
        if (cur_b > navi_debt_before) {
            // Net LONG -> sell ONLY excess SUI to USDC so remaining rem_b == navi_debt_before
            let excess_b = cur_b - navi_debt_before;
            let to_sell = balance::split(&mut rem_b, excess_b);
            let bought_q = swap_exact_base_to_quote(cetus_config, cetus_pool, to_sell, sqrt_limit_b2a, clock);
            balance::join(&mut rem_q, bought_q);
        } else if (navi_debt_before > cur_b) {
            // Net SHORT -> flash-swap ONLY deficit SUI, repay NAVI debt, settle from rem_q / NAVI collateral
            let deficit_b = navi_debt_before - cur_b;
            let (out_q_zero, bought_b, flash_receipt) = cetus_pool::flash_swap(
                cetus_config,
                cetus_pool,
                true,  // QuoteCoin -> BaseCoin
                false, // exact output = deficit_b
                deficit_b,
                sqrt_limit_a2b,
                clock,
            );
            balance::destroy_zero(out_q_zero);
            let pay_q = cetus_pool::swap_pay_amount(&flash_receipt);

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
            cetus_pool::repay_flash_swap(
                cetus_config,
                cetus_pool,
                pay_q_bal,
                balance::zero<BaseCoin>(),
                flash_receipt,
            );
        };
        // Now balance::value(&rem_b) == current NAVI debt (net delta == 0)!

        // 3. Open new Cetus position & size exact (pay_q, pay_b) via AddLiquidityReceipt hot potato
        let mut new_pos = cetus_pool::open_position(cetus_config, cetus_pool, new_lower_tick, new_upper_tick, ctx);
        let receipt = cetus_pool::add_liquidity_fix_coin(
            cetus_config,
            cetus_pool,
            &mut new_pos,
            target_lp_quote,
            true,
            clock,
        );
        let (pay_q, pay_b) = cetus_pool::add_liquidity_pay_amount(&receipt);

        // 4. Adjust NAVI debt & collateral in safe HF-preserving order (ZERO swap!):
        //    - Deposit excess QuoteCoin first (boosts HF)
        //    - Repay excess BaseCoin first (boosts HF)
        //    - Withdraw shortfall QuoteCoin / Borrow shortfall BaseCoin last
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

        // 5. Repay Cetus AddLiquidityReceipt and store new position
        let pay_q_bal = balance::split(&mut rem_q, pay_q);
        let pay_b_bal = balance::split(&mut rem_b, pay_b);
        cetus_pool::repay_add_liquidity(cetus_config, cetus_pool, pay_q_bal, pay_b_bal, receipt);

        if (balance::value(&rem_q) > 0) {
            dn_core::navi_deposit_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                rem_q,
                ctx,
            );
        } else {
            balance::destroy_zero(rem_q);
        };
        if (balance::value(&rem_b) > 0) {
            dn_core::join_idle_base(&mut vault.core, rem_b);
        } else {
            balance::destroy_zero(rem_b);
        };

        option::fill(&mut vault.position, new_pos);
        vault.lower_tick = new_lower_tick;
        vault.upper_tick = new_upper_tick;
        vault.rebalance_count = vault.rebalance_count + 1;

        // 6. Hard post-condition invariants: HF >= min_hf AND NAV drop <= max_operator_nav_drop_bps
        let snap_after = snapshot_vault(
            vault,
            cetus_pool,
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

        event::emit(DnRebalanceEvent {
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
    /// Unwinds `deleverage_bps` (25%..100%) of Cetus LP, converts QuoteCoin -> BaseCoin as needed to pay down
    /// NAVI SUI debt, supplies any leftover QuoteCoin to NAVI collateral, and enforces strict HF improvement
    /// + bounded <= 3% emergency slippage/NAV guard. Works even when vault is paused!
    public fun emergency_deleverage<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        assert!(deleverage_bps >= MIN_DELEVERAGE_BPS && deleverage_bps <= MAX_DELEVERAGE_BPS, EInvalidDeleverageBps);

        // Enforce spot-vs-oracle guard even in emergency_deleverage (defeats flash-loan sandwiching)
        let (emg_q_price, emg_q_dec, emg_b_price, emg_b_dec) = dn_core::read_verified_prices(&vault.core, clock, navi_price_oracle);
        let emg_max_diff = dn_core::emergency_max_spot_oracle_diff_bps(&vault.core);
        dn_core::assert_spot_oracle_within_bounds(
            &vault.core,
            cetus_pool::current_sqrt_price(cetus_pool),
            emg_q_price,
            emg_q_dec,
            emg_b_price,
            emg_b_dec,
            false,
            emg_max_diff,
        );
        let emg_sqrt_limit = dn_core::compute_oracle_sqrt_price_limit(
            &vault.core,
            emg_q_price,
            emg_q_dec,
            emg_b_price,
            emg_b_dec,
            false,
            true,
            emg_max_diff + 50,
            MIN_SQRT_PRICE_X64,
            MAX_SQRT_PRICE_X64,
        );

        let (_, _) = harvest_fees_internal(vault, cetus_config, cetus_pool);
        let snap_before = snapshot_vault_saturating(
            vault,
            cetus_pool,
            clock,
            navi_storage,
            navi_price_oracle,
            navi_quote_pool,
            navi_base_pool,
        );
        let hf_before = dn_core::snap_health_factor_ray(&snap_before);
        let nav_before = dn_core::snap_nav_usd9(&snap_before);
        let mut remaining_debt = dn_core::snap_navi_debt_base_raw(&snap_before);

        // Only callable when HF is genuinely in the danger zone!
        dn_core::assert_emergency_eligible(&vault.core, hf_before);

        // Remove `deleverage_bps` of Cetus LP liquidity
        let lp_liq = cetus_position::liquidity(option::borrow(&vault.position));
        let liq_to_remove = (((lp_liq as u256) * (deleverage_bps as u256)) / BPS_DENOM) as u128;
        let (mut rem_q, mut rem_b) = if (liq_to_remove > 0) {
            let pos = option::borrow_mut(&mut vault.position);
            cetus_pool::remove_liquidity(cetus_config, cetus_pool, pos, liq_to_remove, clock)
        } else {
            (balance::zero<QuoteCoin>(), balance::zero<BaseCoin>())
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

        // 2. If debt remains AND we have freed QuoteCoin, swap ONLY up to ~102% of debt USD value
        //    from QuoteCoin -> BaseCoin so leftover QuoteCoin goes straight back into NAVI collateral.
        if (remaining_debt > 0 && balance::value(&rem_q) > 0) {
            let (q_price, q_dec) = dn_core::snap_quote_price(&snap_before);
            let (b_price, b_dec) = dn_core::snap_base_price(&snap_before);
            let debt_usd9 = dn_core::raw_to_usd9(remaining_debt, dn_core::base_decimals(&vault.core), b_price, b_dec);
            let cap_usd9 = dn_core::mul_div_up(debt_usd9, 10_200, BPS_DENOM);
            let max_quote_spend = dn_core::usd9_to_raw_up(cap_usd9, dn_core::quote_decimals(&vault.core), q_price, q_dec);
            let (bought_b, leftover_q) = swap_quote_for_base_bounded(
                cetus_config,
                cetus_pool,
                rem_q,
                max_quote_spend,
                emg_sqrt_limit,
                clock,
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
        if (balance::value(&rem_q) > 0) {
            dn_core::navi_deposit_quote(
                &vault.core,
                clock,
                navi_storage,
                navi_quote_pool,
                navi_inc_v2,
                navi_inc_v3,
                rem_q,
                ctx,
            );
        } else {
            balance::destroy_zero(rem_q);
        };
        if (balance::value(&rem_b) > 0) {
            dn_core::join_idle_base(&mut vault.core, rem_b);
        } else {
            balance::destroy_zero(rem_b);
        };

        // 4. Verify strict HF improvement, bounded <= 3% emergency NAV drop, and no partial-slice looping
        let snap_after = snapshot_vault_saturating(
            vault,
            cetus_pool,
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

        event::emit(DnEmergencyDeleverageEvent {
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

    public fun harvest_and_supply_fees<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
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
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        dn_core::assert_pinned_navi(&vault.core, navi_storage, navi_price_oracle, navi_quote_pool, navi_base_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let (gross_q, gross_b) = harvest_fees_internal(vault, cetus_config, cetus_pool);
        dn_core::assert_permissionless_harvest_non_dust(gross_q, gross_b);

        // Immediately put idle USDC fees to work in NAVI collateral (earns supply APY & raises HF)
        let idle_q = dn_core::take_all_idle_quote(&mut vault.core);
        if (balance::value(&idle_q) > 0) {
            dn_core::navi_deposit_quote(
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
            balance::destroy_zero(idle_q);
        };
    }

    // =========================================================================
    // Admin & Governance Entrypoints (Forwarded cleanly to dn_core)
    // =========================================================================

    public fun set_paused<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        paused: bool,
    ) {
        dn_core::set_paused_internal(&mut vault.core, cap, paused);
    }

    public fun set_max_tvl_quote<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        max_tvl_quote: u64,
    ) {
        dn_core::set_max_tvl_internal(&mut vault.core, cap, max_tvl_quote);
    }

    public fun set_risk_params<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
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

    public fun set_performance_fee<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        fee_bps: u64,
    ) {
        dn_core::set_performance_fee_internal(&mut vault.core, cap, fee_bps);
    }

    public fun set_fee_treasury<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        new_treasury: address,
    ) {
        dn_core::set_fee_treasury_internal(&mut vault.core, cap, new_treasury);
    }

    public fun rotate_operator<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        new_operator: address,
        ctx: &mut TxContext,
    ) {
        dn_core::rotate_operator_internal(&mut vault.core, cap, new_operator, ctx);
    }

    public fun claim_protocol_fees<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        ctx: &mut TxContext,
    ) {
        dn_core::claim_protocol_fees_internal(&mut vault.core, cap, ctx);
    }

    public fun donate_yield_quote<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        donation: Coin<QuoteCoin>,
        ctx: &TxContext,
    ) {
        dn_core::assert_sender_allowed(&vault.id, ctx);
        dn_core::donate_yield_quote_internal(&mut vault.core, donation, ctx);
    }

    /// Claims NAVI incentive_v3 rewards (e.g. NAVX / vSUI / USDC) earned by the vault's AccountCap.
    public fun claim_navi_reward<QuoteCoin, BaseCoin, RewardCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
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

    public fun claim_navi_reward_to_treasury<QuoteCoin, BaseCoin, RewardCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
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

    public fun set_operator_cooldown<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        cooldown_ms: u64,
    ) {
        dn_core::set_operator_cooldown_internal(&mut vault.id, &vault.core, cap, cooldown_ms);
    }

    public fun min_operator_cooldown_ms<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
    ): u64 {
        dn_core::min_operator_cooldown_ms(&vault.id)
    }

    public fun set_access_restricted<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        restricted: bool,
    ) {
        dn_core::set_access_restricted_internal(&mut vault.id, &vault.core, cap, restricted);
    }

    public fun add_allowed_address<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        addr: address,
    ) {
        dn_core::add_allowed_address_internal(&mut vault.id, &vault.core, cap, addr);
    }

    public fun remove_allowed_address<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        addr: address,
    ) {
        dn_core::remove_allowed_address_internal(&mut vault.id, &vault.core, cap, addr);
    }

    public fun is_access_restricted<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
    ): bool {
        dn_core::is_access_restricted(&vault.id)
    }

    public fun is_address_allowed<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
        addr: address,
    ): bool {
        dn_core::is_address_allowed(&vault.id, addr)
    }

    public fun is_address_allowlisted<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
        addr: address,
    ): bool {
        dn_core::is_address_allowlisted(&vault.id, addr)
    }

    /// Collects accrued Cetus CLMM rewarder emissions (e.g. CETUS) on the active position
    /// and routes any non-zero reward directly to `fee_treasury` (admin-controlled).
    /// Must be invoked before `rebalance_range` on pools with active rewarders so Cetus
    /// `close_position` cleanliness invariant (`reward_amount_owed == 0`) passes.
    public fun collect_cetus_reward<QuoteCoin, BaseCoin, RewardCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        op_cap: &DnOperatorCap,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
        rewarder_vault: &mut CetusRewarderGlobalVault,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        dn_core::assert_version(&vault.core);
        dn_core::assert_operator(&vault.core, op_cap);
        assert_pinned_cetus(vault, cetus_config, cetus_pool);
        assert!(option::is_some(&vault.position), EPositionNotInitialized);

        let pos = option::borrow(&vault.position);
        let reward_bal = cetus_pool::collect_reward<QuoteCoin, BaseCoin, RewardCoin>(
            cetus_config,
            cetus_pool,
            pos,
            rewarder_vault,
            true,
            clock,
        );
        let amt = balance::value(&reward_bal);
        let treasury = dn_core::fee_treasury(&vault.core);
        if (amt > 0) {
            transfer::public_transfer(coin::from_balance(reward_bal, ctx), treasury);
        } else {
            balance::destroy_zero(reward_bal);
        };
        event::emit(DnCetusRewardCollectedEvent {
            vault_id: object::id(vault),
            treasury,
            reward_amount: amt,
        });
    }

    public fun migrate_version<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
    ) {
        dn_core::migrate_version_internal(&mut vault.core, cap);
    }

    // =========================================================================
    // Internal Helpers
    // =========================================================================

    fun assert_pinned_cetus<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &CetusPool<QuoteCoin, BaseCoin>,
    ) {
        assert!(object::id(cetus_config) == vault.cetus_global_config_id, EInvalidCetusObject);
        assert!(object::id(cetus_pool) == vault.cetus_pool_id, EInvalidCetusObject);
    }

    fun current_position_amounts<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_pool: &CetusPool<QuoteCoin, BaseCoin>,
    ): (u64, u64) {
        if (option::is_none(&vault.position)) {
            return (0, 0)
        };
        let pos = option::borrow(&vault.position);
        if (cetus_position::liquidity(pos) == 0) {
            return (0, 0)
        };
        cetus_pool::get_position_amounts_v2(cetus_pool, object::id(pos))
    }

    fun snapshot_vault<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_pool: &CetusPool<QuoteCoin, BaseCoin>,
        clock: &Clock,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &NaviPool<QuoteCoin>,
        navi_base_pool: &NaviPool<BaseCoin>,
    ): NavSnapshot {
        let (lp_q, lp_b) = current_position_amounts(vault, cetus_pool);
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

    fun snapshot_vault_saturating<QuoteCoin, BaseCoin>(
        vault: &DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_pool: &CetusPool<QuoteCoin, BaseCoin>,
        clock: &Clock,
        navi_storage: &mut NaviStorage,
        navi_price_oracle: &NaviPriceOracle,
        navi_quote_pool: &NaviPool<QuoteCoin>,
        navi_base_pool: &NaviPool<BaseCoin>,
    ): NavSnapshot {
        let (lp_q, lp_b) = current_position_amounts(vault, cetus_pool);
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

    fun harvest_fees_internal<QuoteCoin, BaseCoin>(
        vault: &mut DnCetusVault<QuoteCoin, BaseCoin>,
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
    ): (u64, u64) {
        if (option::is_none(&vault.position)) return (0, 0);
        let (fee_q, fee_b) = cetus_pool::collect_fee(
            cetus_config,
            cetus_pool,
            option::borrow(&vault.position),
            true,
        );
        let (gross_q, gross_b, perf_q, perf_b) = dn_core::absorb_harvested_fees(&mut vault.core, fee_q, fee_b);
        if (gross_q > 0 || gross_b > 0) {
            vault.total_fees_harvested_quote = vault.total_fees_harvested_quote + gross_q;
            vault.total_fees_harvested_base = vault.total_fees_harvested_base + gross_b;
            event::emit(DnFeeHarvestedEvent {
                vault_id: object::id(vault),
                gross_quote: gross_q,
                gross_base: gross_b,
                perf_fee_quote: perf_q,
                perf_fee_base: perf_b,
            });
        };
        (gross_q, gross_b)
    }

    /// Swaps exact `in_base` of BaseCoin -> QuoteCoin on Cetus via `flash_swap` with oracle-anchored limit.
    fun swap_exact_base_to_quote<QuoteCoin, BaseCoin>(
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
        mut in_base: Balance<BaseCoin>,
        sqrt_price_limit: u128,
        clock: &Clock,
    ): Balance<QuoteCoin> {
        let amt = balance::value(&in_base);
        if (amt == 0) {
            balance::destroy_zero(in_base);
            return balance::zero<QuoteCoin>()
        };
        let (bought_q, out_b_zero, flash_receipt) = cetus_pool::flash_swap(
            cetus_config,
            cetus_pool,
            false, // b2a: BaseCoin -> QuoteCoin
            true,  // exact input
            amt,
            sqrt_price_limit,
            clock,
        );
        balance::destroy_zero(out_b_zero);
        let pay_b = cetus_pool::swap_pay_amount(&flash_receipt);
        let pay_b_bal = balance::split(&mut in_base, pay_b);
        cetus_pool::repay_flash_swap(
            cetus_config,
            cetus_pool,
            balance::zero<QuoteCoin>(),
            pay_b_bal,
            flash_receipt,
        );
        balance::destroy_zero(in_base);
        bought_q
    }

    /// Emergency swap helper: swaps up to `min(in_quote, max_quote_spend)` into BaseCoin,
    /// bounded by oracle-anchored `sqrt_price_limit`, returning `(bought_base, leftover_quote)`.
    fun swap_quote_for_base_bounded<QuoteCoin, BaseCoin>(
        cetus_config: &CetusGlobalConfig,
        cetus_pool: &mut CetusPool<QuoteCoin, BaseCoin>,
        mut in_quote: Balance<QuoteCoin>,
        max_quote_spend: u64,
        sqrt_price_limit: u128,
        clock: &Clock,
    ): (Balance<BaseCoin>, Balance<QuoteCoin>) {
        let have_q = balance::value(&in_quote);
        let amt_q = if (have_q > max_quote_spend) { max_quote_spend } else { have_q };
        if (amt_q == 0) {
            return (balance::zero<BaseCoin>(), in_quote)
        };
        let (out_q_zero, bought_b, flash_receipt) = cetus_pool::flash_swap(
            cetus_config,
            cetus_pool,
            true, // a2b: QuoteCoin -> BaseCoin
            true, // exact input = amt_q
            amt_q,
            sqrt_price_limit,
            clock,
        );
        balance::destroy_zero(out_q_zero);
        let pay_q = cetus_pool::swap_pay_amount(&flash_receipt);
        let pay_q_bal = balance::split(&mut in_quote, pay_q);
        cetus_pool::repay_flash_swap(
            cetus_config,
            cetus_pool,
            pay_q_bal,
            balance::zero<BaseCoin>(),
            flash_receipt,
        );
        (bought_b, in_quote)
    }

    // =========================================================================
    // Public View Getters
    // =========================================================================

    public fun core<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): &DnCoreState<QuoteCoin, BaseCoin> {
        &vault.core
    }

    public fun has_position<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): bool {
        option::is_some(&vault.position)
    }

    public fun position_id<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): ID {
        assert!(option::is_some(&vault.position), EPositionNotInitialized);
        object::id(option::borrow(&vault.position))
    }

    public fun position_liquidity<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): u128 {
        if (option::is_none(&vault.position)) return 0;
        cetus_position::liquidity(option::borrow(&vault.position))
    }

    public fun tick_range<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): (u32, u32) {
        (vault.lower_tick, vault.upper_tick)
    }

    public fun cetus_pool_id<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): ID {
        vault.cetus_pool_id
    }

    public fun navi_account_owner<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): address {
        dn_core::navi_account_owner(&vault.core)
    }

    public fun total_shares<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): u64 {
        dn_core::total_shares(&vault.core)
    }

    public fun rehedge_count<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): u64 {
        vault.rehedge_count
    }

    public fun rebalance_count<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): u64 {
        vault.rebalance_count
    }

    public fun total_fees_harvested<QuoteCoin, BaseCoin>(vault: &DnCetusVault<QuoteCoin, BaseCoin>): (u64, u64) {
        (vault.total_fees_harvested_quote, vault.total_fees_harvested_base)
    }
}
