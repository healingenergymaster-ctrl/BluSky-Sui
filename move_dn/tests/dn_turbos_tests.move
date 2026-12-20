#[test_only]
#[allow(deprecated_usage)]
module blusky_dn_vault::dn_turbos_tests {
    use sui::balance;
    use sui::clock::{Self, Clock};
    use sui::coin::{Self, Coin};
    use sui::test_scenario::{Self as ts, Scenario};
    use sui_system::governance_test_utils;
    use sui_system::sui_system::SuiSystemState;
    use turbos_clmm::pool::{
        Self as turbos_pool,
        Pool as TurbosPool,
        Versioned as TurbosVersioned,
    };
    use turbos_clmm::position_manager::{Self as turbos_pm, Positions as TurbosPositions};
    use oracle::oracle::{Self as navi_oracle, PriceOracle as NaviPriceOracle};
    use lending_core::incentive_v2::{Self as navi_inc_v2, Incentive as NaviIncentiveV2};
    use lending_core::incentive_v3::{Self as navi_inc_v3, Incentive as NaviIncentiveV3};
    use lending_core::logic as navi_logic;
    use lending_core::pool::{Self as navi_pool, Pool as NaviPool};
    use lending_core::storage::{Self as navi_storage, Storage as NaviStorage};
    use blusky_dn_vault::dn_core::{Self, DnAdminCap, DnOperatorCap, DnVaultShare};
    use blusky_dn_vault::dn_turbos::{Self, DnTurbosVault};

    // Mock tokens mirroring Mainnet Turbos Pool<SUI (9 dec), USDC (6 dec), FEE500BPS>
    public struct USDC has drop {}
    public struct SUI_TOK has drop {}
    public struct FEE500 has drop {}
    public struct TURBOS_TOK has drop {}

    const ADMIN: address = @0xAD;
    const ALICE: address = @0xA1;
    const BOB: address = @0xB0;
    const TREASURY: address = @0xFE;
    const ATTACKER: address = @0xBAD;

    const USDC_ASSET_ID: u8 = 10;
    const SUI_ASSET_ID: u8 = 0;
    const USDC_ORACLE_ID: u8 = 10;
    const SUI_ORACLE_ID: u8 = 0;

    // Q64.64 sqrt prices for Turbos Pool<SUI (9 dec), USDC (6 dec), FEE500>:
    // raw_B / raw_A = sui_price_usd / 1000
    const SQRT_P_1_00: u128 = 583_337_266_871_351_552;
    const SQRT_P_1_03: u128 = 592_022_645_802_444_800;
    const SQRT_P_0_97: u128 = 574_520_586_383_147_008;
    const SQRT_P_1_08: u128 = 606_222_380_478_940_544;
    const SQRT_P_0_92: u128 = 559_516_728_432_716_544;
    const SQRT_P_1_05: u128 = 597_742_764_955_213_056;
    const SQRT_P_1_40: u128 = 690_213_551_297_810_816;
    const SQRT_P_1_60: u128 = 737_869_762_948_382_080;

    const RAY: u256 = 1_000_000_000_000_000_000_000_000_000;
    const NOW_MS: u64 = 1_000_000;

    // Two's complement signed ticks (spacing 10) bracketing tick -69081 ($1.00 SUI):
    // [-70080, -68080] (~±10%) and [-69580, -68580] (~±5%)
    const TICK_NEG_70080: u32 = 4_294_897_216;
    const TICK_NEG_68080: u32 = 4_294_899_216;
    const TICK_NEG_69580: u32 = 4_294_897_716;
    const TICK_NEG_68580: u32 = 4_294_898_716;

    public struct TestEnv {
        turbos_pool: TurbosPool<SUI_TOK, USDC, FEE500>,
        turbos_positions: TurbosPositions,
        turbos_versioned: TurbosVersioned,
        navi_storage: NaviStorage,
        navi_oracle: NaviPriceOracle,
        navi_usdc_pool: NaviPool<USDC>,
        navi_sui_pool: NaviPool<SUI_TOK>,
        navi_inc_v2: NaviIncentiveV2,
        navi_inc_v3: NaviIncentiveV3,
        clock: Clock,
    }

    fun setup_env(
        scenario: &mut Scenario,
        turbos_fee_rate: u32,
        navi_borrow_fee_bps: u64,
        max_tvl_usdc: u64,
    ): (TestEnv, DnAdminCap, DnOperatorCap) {
        ts::next_tx(scenario, @0x0);
        {
            let v = vector[governance_test_utils::create_validator_for_testing(@0x101, 100, ts::ctx(scenario))];
            governance_test_utils::create_sui_system_state_for_testing(v, 1_000, 0, ts::ctx(scenario));
        };

        ts::next_tx(scenario, ADMIN);
        let ctx = ts::ctx(scenario);
        let mut clock = clock::create_for_testing(ctx);
        clock::set_for_testing(&mut clock, NOW_MS);

        let turbos_versioned = turbos_pool::new_versioned_for_testing(ctx);
        let turbos_positions = turbos_pm::new_for_testing(ctx);
        let turbos_pool = turbos_pool::new_for_testing<SUI_TOK, USDC, FEE500>(
            balance::create_for_testing<SUI_TOK>(500_000_000_000_000),
            balance::create_for_testing<USDC>(500_000_000_000),
            SQRT_P_1_00,
            10,
            turbos_fee_rate,
            ctx,
        );

        let mut storage = navi_storage::new_for_testing(ctx);
        navi_storage::register_reserve_for_testing(&mut storage, USDC_ASSET_ID, USDC_ORACLE_ID, 8_000, 8_500);
        navi_storage::register_reserve_for_testing(&mut storage, SUI_ASSET_ID, SUI_ORACLE_ID, 7_500, 8_000);

        let mut oracle = navi_oracle::new_for_testing(15_000, ctx);
        navi_oracle::set_price_for_testing(&mut oracle, USDC_ORACLE_ID, 1_000_000, 6, NOW_MS);
        navi_oracle::set_price_for_testing(&mut oracle, SUI_ORACLE_ID, 1_000_000_000, 9, NOW_MS);

        let usdc_pool = navi_pool::new_for_testing<USDC>(balance::create_for_testing<USDC>(500_000_000_000), 6, ctx);
        let sui_pool = navi_pool::new_for_testing<SUI_TOK>(balance::create_for_testing<SUI_TOK>(500_000_000_000_000), 9, ctx);
        let inc_v2 = navi_inc_v2::new_for_testing(ctx);
        let inc_v3 = navi_inc_v3::new_for_testing(navi_borrow_fee_bps, ctx);

        let (admin_cap, op_cap) = dn_turbos::create_vault<USDC, SUI_TOK, FEE500>(
            &turbos_pool,
            &turbos_positions,
            &turbos_versioned,
            &storage,
            &oracle,
            &usdc_pool,
            &sui_pool,
            USDC_ASSET_ID,
            SUI_ASSET_ID,
            USDC_ORACLE_ID,
            SUI_ORACLE_ID,
            6,
            9,
            max_tvl_usdc,
            1_000, // 10% performance fee
            TREASURY,
            ctx,
        );

        let env = TestEnv {
            turbos_pool,
            turbos_positions,
            turbos_versioned,
            navi_storage: storage,
            navi_oracle: oracle,
            navi_usdc_pool: usdc_pool,
            navi_sui_pool: sui_pool,
            navi_inc_v2: inc_v2,
            navi_inc_v3: inc_v3,
            clock,
        };
        (env, admin_cap, op_cap)
    }

    fun teardown_env(env: TestEnv, admin_cap: DnAdminCap, op_cap: DnOperatorCap) {
        let TestEnv {
            turbos_pool,
            turbos_positions,
            turbos_versioned,
            navi_storage,
            navi_oracle,
            navi_usdc_pool,
            navi_sui_pool,
            navi_inc_v2,
            navi_inc_v3,
            clock,
        } = env;
        turbos_pool::destroy_for_testing(turbos_pool);
        turbos_pm::destroy_for_testing(turbos_positions);
        turbos_pool::destroy_versioned_for_testing(turbos_versioned);
        navi_storage::destroy_for_testing(navi_storage);
        navi_oracle::destroy_for_testing(navi_oracle);
        navi_pool::destroy_for_testing(navi_usdc_pool);
        navi_pool::destroy_for_testing(navi_sui_pool);
        navi_inc_v2::destroy_for_testing(navi_inc_v2);
        navi_inc_v3::destroy_for_testing(navi_inc_v3);
        clock::destroy_for_testing(clock);
        transfer::public_transfer(admin_cap, ADMIN);
        transfer::public_transfer(op_cap, ADMIN);
    }

    fun get_hf(env: TestEnv, owner: address): (TestEnv, u256) {
        let TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        } = env;
        let hf = navi_logic::user_health_factor(&clock, &mut navi_storage, &navi_oracle, owner);
        (TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, hf)
    }

    fun do_seed(
        scenario: &mut Scenario,
        env: TestEnv,
        op_cap: &DnOperatorCap,
        seed_usdc: u64,
    ): (TestEnv, DnVaultShare<USDC, SUI_TOK>) {
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        let dep = coin::mint_for_testing<USDC>(seed_usdc, ts::ctx(scenario));
        let share = dn_turbos::open_initial_position(
            &mut vault,
            op_cap,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &mut sys,
            &clock,
            TICK_NEG_70080,
            TICK_NEG_68080,
            dep,
            1,
            ts::ctx(scenario),
        );
        ts::return_shared(vault);
        ts::return_shared(sys);
        (TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, share)
    }

    fun do_deposit(
        scenario: &mut Scenario,
        env: TestEnv,
        sender: address,
        amount_usdc: u64,
        min_shares: u64,
    ): (TestEnv, DnVaultShare<USDC, SUI_TOK>) {
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        let dep = coin::mint_for_testing<USDC>(amount_usdc, ts::ctx(scenario));
        let share = dn_turbos::deposit_usdc(
            &mut vault,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &mut sys,
            &clock,
            dep,
            min_shares,
            ts::ctx(scenario),
        );
        ts::return_shared(vault);
        ts::return_shared(sys);
        (TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, share)
    }

    fun do_withdraw(
        scenario: &mut Scenario,
        env: TestEnv,
        sender: address,
        share: DnVaultShare<USDC, SUI_TOK>,
        min_out: u64,
    ): (TestEnv, Coin<USDC>) {
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        let out = dn_turbos::withdraw_usdc(
            &mut vault,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &mut sys,
            &clock,
            share,
            min_out,
            ts::ctx(scenario),
        );
        ts::return_shared(vault);
        ts::return_shared(sys);
        (TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, out)
    }

    // =========================================================================
    // 1. Seed + Zero-Swap Deposit + Multi-User Fair Share Accounting
    // =========================================================================

    #[test]
    fun test_turbos_seed_and_zero_swap_deposit() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);

        // Admin seeds $300 USDC
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        // Alice deposits $300 USDC
        let (env, alice_share) = do_deposit(&mut scenario, env, ALICE, 300_000_000, 1);

        ts::next_tx(&mut scenario, ADMIN);
        let vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        let navi_owner = dn_turbos::navi_account_owner(&vault);
        let liq = dn_turbos::position_liquidity(&vault, &env.turbos_positions);
        let tot = dn_turbos::total_shares(&vault);
        ts::return_shared(vault);

        assert!(liq > 0, 1);
        assert!(tot >= 599_000_000, 2);
        // Admin + Alice should have nearly equal shares (minus 1,000 dead MINIMUM_LIQUIDITY on seed)
        let s_admin = dn_core::share_amount(&admin_share);
        let s_alice = dn_core::share_amount(&alice_share);
        assert!(s_alice >= 299_000_000 && s_alice <= 301_000_000, 3);
        assert!(s_admin >= 299_000_000 && s_admin <= 301_000_000, 4);

        let (env, hf) = get_hf(env, navi_owner);
        // Target LTV 50% with 85% USDC liq threshold => HF ~1.70x (> 1.50x)
        assert!(hf >= (15 * RAY) / 10, 5);

        transfer::public_transfer(admin_share, ADMIN);
        transfer::public_transfer(alice_share, ALICE);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 2. Steady-State Partial & Full Withdrawal
    // =========================================================================

    #[test]
    fun test_turbos_withdraw_steady_and_partial() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);

        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (env, mut alice_share) = do_deposit(&mut scenario, env, ALICE, 300_000_000, 1);

        // Alice withdraws 50% first
        ts::next_tx(&mut scenario, ALICE);
        let half = dn_core::share_amount(&alice_share) / 2;
        let half_share = dn_core::split_share(&mut alice_share, half, ts::ctx(&mut scenario));
        let (env, out1) = do_withdraw(&mut scenario, env, ALICE, half_share, 148_000_000);
        assert!(coin::value(&out1) >= 149_000_000 && coin::value(&out1) <= 151_000_000, 10);

        // Alice withdraws remaining 50%
        let (env, out2) = do_withdraw(&mut scenario, env, ALICE, alice_share, 148_000_000);
        assert!(coin::value(&out2) >= 149_000_000 && coin::value(&out2) <= 151_000_000, 11);

        coin::burn_for_testing(out1);
        coin::burn_for_testing(out2);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 3. Withdrawal After SUI Rally (Exercises Turbos Exact-Output Flash Swap!)
    // =========================================================================

    #[test]
    fun test_turbos_withdraw_after_rally_flash_swap() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);

        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (mut env, alice_share) = do_deposit(&mut scenario, env, ALICE, 300_000_000, 1);

        // SUI rallies +8% to $1.08 -> LP holds fewer SUI than NAVI debt
        turbos_pool::set_sqrt_price_for_testing(&mut env.turbos_pool, SQRT_P_1_08);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_080_000_000, 9, NOW_MS);

        // Alice withdraws cleanly using Turbos flash_swap (USDC -> exact deficit SUI)
        let (env, out_usdc) = do_withdraw(&mut scenario, env, ALICE, alice_share, 290_000_000);
        let got = coin::value(&out_usdc);
        // Delta-neutral: despite +8% SUI move, Alice gets back ~$299+ (only minor CLMM gamma + 0.05% swap fee)
        assert!(got >= 295_000_000 && got <= 301_000_000, 20);

        coin::burn_for_testing(out_usdc);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 4. Withdrawal After SUI Crash (Exercises Surplus SUI -> USDC Flash Swap!)
    // =========================================================================

    #[test]
    fun test_turbos_withdraw_after_crash_surplus_swap() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);

        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (mut env, alice_share) = do_deposit(&mut scenario, env, ALICE, 300_000_000, 1);

        // SUI drops -8% to $0.92 -> LP accumulates surplus SUI above NAVI debt
        turbos_pool::set_sqrt_price_for_testing(&mut env.turbos_pool, SQRT_P_0_92);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 920_000_000, 9, NOW_MS);

        let (env, out_usdc) = do_withdraw(&mut scenario, env, ALICE, alice_share, 290_000_000);
        let got = coin::value(&out_usdc);
        assert!(got >= 295_000_000 && got <= 301_000_000, 21);

        coin::burn_for_testing(out_usdc);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 5. Operator Re-Hedge (Both Net-Long Crash & Net-Short Rally Directions)
    // =========================================================================

    #[test]
    fun test_turbos_rehedge_long_and_short() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (mut env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        // Phase A: SUI drops -3% to $0.97 (~30% delta drift in ±10% range) -> rehedge increases short via flash_swap
        turbos_pool::set_sqrt_price_for_testing(&mut env.turbos_pool, SQRT_P_0_97);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 970_000_000, 9, NOW_MS);

        {
            let TestEnv {
                mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
                mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
            } = env;
            ts::next_tx(&mut scenario, ADMIN);
            let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
            let mut sys = ts::take_shared<SuiSystemState>(&scenario);
            let owner = dn_turbos::navi_account_owner(&vault);
            let debt_before = navi_logic::user_loan_balance(&mut navi_storage, SUI_ASSET_ID, owner);
            dn_turbos::rehedge_delta(
                &mut vault,
                &op_cap,
                &mut turbos_pool,
                &mut turbos_positions,
                &turbos_versioned,
                &mut navi_storage,
                &navi_oracle,
                &mut navi_usdc_pool,
                &mut navi_sui_pool,
                &mut navi_inc_v2,
                &mut navi_inc_v3,
                &mut sys,
                &clock,
                ts::ctx(&mut scenario),
            );
            let debt_after = navi_logic::user_loan_balance(&mut navi_storage, SUI_ASSET_ID, owner);
            assert!(debt_after > debt_before, 30);
            assert!(dn_turbos::rehedge_count(&vault) == 1, 31);
            ts::return_shared(vault);
            ts::return_shared(sys);
            env = TestEnv {
                turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
                navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
            };
        };

        // Advance clock past 60s operator cooldown and refresh oracle timestamps
        clock::increment_for_testing(&mut env.clock, 60_000);
        let t2 = clock::timestamp_ms(&env.clock);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, USDC_ORACLE_ID, 1_000_000, 6, t2);
        // Phase B: SUI rallies to $1.03 -> vault is net SHORT SUI -> rehedge reduces short via flash_swap
        turbos_pool::set_sqrt_price_for_testing(&mut env.turbos_pool, SQRT_P_1_03);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_030_000_000, 9, t2);

        {
            let TestEnv {
                mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
                mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
            } = env;
            ts::next_tx(&mut scenario, ADMIN);
            let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
            let mut sys = ts::take_shared<SuiSystemState>(&scenario);
            let owner = dn_turbos::navi_account_owner(&vault);
            let debt_before = navi_logic::user_loan_balance(&mut navi_storage, SUI_ASSET_ID, owner);
            dn_turbos::rehedge_delta(
                &mut vault,
                &op_cap,
                &mut turbos_pool,
                &mut turbos_positions,
                &turbos_versioned,
                &mut navi_storage,
                &navi_oracle,
                &mut navi_usdc_pool,
                &mut navi_sui_pool,
                &mut navi_inc_v2,
                &mut navi_inc_v3,
                &mut sys,
                &clock,
                ts::ctx(&mut scenario),
            );
            let debt_after = navi_logic::user_loan_balance(&mut navi_storage, SUI_ASSET_ID, owner);
            assert!(debt_after < debt_before, 32);
            assert!(dn_turbos::rehedge_count(&vault) == 2, 33);
            ts::return_shared(vault);
            ts::return_shared(sys);
            env = TestEnv {
                turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
                navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
            };
        };

        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 6. Unclaimed Turbos Rewarder Aborts Burn Inside Rebalance (Code 7)
    // =========================================================================

    #[test]
    #[expected_failure(abort_code = 7, location = turbos_clmm::position_manager)]
    fun test_turbos_rebalance_aborts_when_reward_unclaimed() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        let mut sys = ts::take_shared<SuiSystemState>(&scenario);
        let pos_addr = object::id_to_address(&dn_turbos::position_id(&vault));
        // Simulate unclaimed Turbos SUI/TURBOS rewarder balance on active position
        turbos_pm::set_position_reward_for_testing(&mut turbos_positions, pos_addr, 500_000);

        // Calling rebalance_range without first calling collect_turbos_reward must abort in burn!
        dn_turbos::rebalance_range(
            &mut vault,
            &op_cap,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &mut sys,
            &clock,
            TICK_NEG_69580,
            TICK_NEG_68580,
            100_000_000,
            ts::ctx(&mut scenario),
        );

        ts::return_shared(vault);
        ts::return_shared(sys);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 7. Collect Turbos Rewarder (Routed to Treasury) + Atomic Rebalance Succeeds!
    // =========================================================================

    #[test]
    fun test_turbos_collect_reward_and_rebalance_succeeds() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ADMIN);
        let mut reward_vault = turbos_pool::new_reward_vault_for_testing<TURBOS_TOK>(
            balance::create_for_testing<TURBOS_TOK>(10_000_000),
            ts::ctx(&mut scenario),
        );
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        let mut sys = ts::take_shared<SuiSystemState>(&scenario);
        let old_pos_id = dn_turbos::position_id(&vault);
        let pos_addr = object::id_to_address(&old_pos_id);
        turbos_pm::set_position_reward_for_testing(&mut turbos_positions, pos_addr, 750_000);

        // Step A: Collect Turbos rewarder -> routed directly to TREASURY
        dn_turbos::collect_turbos_reward<USDC, SUI_TOK, FEE500, TURBOS_TOK>(
            &mut vault,
            &op_cap,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut reward_vault,
            0,
            &clock,
            ts::ctx(&mut scenario),
        );

        // Step B: Atomically rebalance into tighter range [-69580, -68580]
        dn_turbos::rebalance_range(
            &mut vault,
            &op_cap,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &mut sys,
            &clock,
            TICK_NEG_69580,
            TICK_NEG_68580,
            100_000_000,
            ts::ctx(&mut scenario),
        );

        let new_pos_id = dn_turbos::position_id(&vault);
        assert!(new_pos_id != old_pos_id, 40);
        let (l, u) = dn_turbos::tick_range(&vault);
        assert!(l == TICK_NEG_69580 && u == TICK_NEG_68580, 41);
        assert!(dn_turbos::rebalance_count(&vault) == 1, 42);
        ts::return_shared(vault);
        ts::return_shared(sys);

        // Verify TREASURY received the 750_000 TURBOS reward
        ts::next_tx(&mut scenario, TREASURY);
        let reward_received = ts::take_from_sender<Coin<TURBOS_TOK>>(&scenario);
        assert!(coin::value(&reward_received) == 750_000, 43);
        coin::burn_for_testing(reward_received);

        turbos_pool::destroy_reward_vault_for_testing(reward_vault);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 8. Pause Blocks Deposits While Allowing Withdrawals
    // =========================================================================

    #[test]
    #[expected_failure(abort_code = 101, location = blusky_dn_vault::dn_core)]
    fun test_turbos_pause_blocks_deposit() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::set_paused(&mut vault, &admin_cap, true);
        ts::return_shared(vault);

        let (env, s) = do_deposit(&mut scenario, env, ALICE, 100_000_000, 1);
        transfer::public_transfer(s, ALICE);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    fun test_turbos_pause_allows_withdraw() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (env, alice_share) = do_deposit(&mut scenario, env, ALICE, 150_000_000, 1);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::set_paused(&mut vault, &admin_cap, true);
        ts::return_shared(vault);

        let (env, out) = do_withdraw(&mut scenario, env, ALICE, alice_share, 145_000_000);
        assert!(coin::value(&out) >= 148_000_000, 50);

        coin::burn_for_testing(out);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 9. Permissionless Emergency Deleverage (HF < 1.25 -> Strictly Improves)
    // =========================================================================

    #[test]
    fun test_turbos_emergency_deleverage_when_hf_critical() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, mut navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        // SUI spikes +60% to $1.60 -> NAVI HF drops from ~1.70x to ~1.06x (< 1.25x emergency threshold!)
        turbos_pool::set_sqrt_price_for_testing(&mut turbos_pool, SQRT_P_1_60);
        navi_oracle::set_price_for_testing(&mut navi_oracle, SUI_ORACLE_ID, 1_600_000_000, 9, NOW_MS);

        ts::next_tx(&mut scenario, BOB);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        let owner = dn_turbos::navi_account_owner(&vault);
        let hf_before = navi_logic::user_health_factor(&clock, &mut navi_storage, &navi_oracle, owner);
        assert!(hf_before < (125 * RAY) / 100, 60);

        // Anyone (BOB, no admin/op cap!) can trigger 50% emergency deleverage
        dn_turbos::emergency_deleverage(
            &mut vault,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &clock,
            5_000,
            ts::ctx(&mut scenario),
        );
        let hf_after = navi_logic::user_health_factor(&clock, &mut navi_storage, &navi_oracle, owner);
        assert!(hf_after > hf_before, 61);
        assert!(hf_after > (150 * RAY) / 100, 62);
        ts::return_shared(vault);

        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 115, location = blusky_dn_vault::dn_core)]
    fun test_turbos_emergency_deleverage_rejected_when_healthy() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ATTACKER);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::emergency_deleverage(
            &mut vault,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &clock,
            5_000,
            ts::ctx(&mut scenario),
        );
        ts::return_shared(vault);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 10. Security Guards: Spot-Oracle Divergence, TVL Cap, Revoked Op, Spoofed Positions
    // =========================================================================

    #[test]
    #[expected_failure(abort_code = 113, location = blusky_dn_vault::dn_core)]
    fun test_turbos_spot_oracle_divergence_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (mut env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        // Flash-loan manipulates Turbos pool spot +5% to $1.05 while NAVI oracle stays at $1.00
        turbos_pool::set_sqrt_price_for_testing(&mut env.turbos_pool, SQRT_P_1_05);

        let (env, s) = do_deposit(&mut scenario, env, ATTACKER, 100_000_000, 1);
        transfer::public_transfer(s, ATTACKER);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 110, location = blusky_dn_vault::dn_core)]
    fun test_turbos_tvl_cap_enforced() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 350_000_000); // $350 TVL cap
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        // Second deposit of $100 pushes NAV to $400 > $350 cap -> must abort!
        let (env, s) = do_deposit(&mut scenario, env, ALICE, 100_000_000, 1);
        transfer::public_transfer(s, ALICE);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 104, location = blusky_dn_vault::dn_core)]
    fun test_turbos_revoked_operator_cap_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::rotate_operator(&mut vault, &admin_cap, BOB, ts::ctx(&mut scenario));
        ts::return_shared(vault);

        // Old op_cap (epoch 1) is now revoked (epoch 2) -> must abort!
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        let mut sys = ts::take_shared<SuiSystemState>(&scenario);
        dn_turbos::rehedge_delta(
            &mut vault,
            &op_cap,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &mut sys,
            &clock,
            ts::ctx(&mut scenario),
        );
        ts::return_shared(vault);
        ts::return_shared(sys);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 300, location = blusky_dn_vault::dn_turbos)]
    fun test_turbos_spoofed_positions_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ATTACKER);
        let mut fake_positions = turbos_pm::new_for_testing(ts::ctx(&mut scenario));
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::harvest_and_supply_fees(
            &mut vault,
            &mut turbos_pool,
            &mut fake_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &clock,
            ts::ctx(&mut scenario),
        );
        ts::return_shared(vault);
        turbos_pm::destroy_for_testing(fake_positions);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 11. Fee Harvest, 10% Performance Fee Split, Treasury Claim & Compounding
    // =========================================================================

    #[test]
    fun test_turbos_harvest_fees_and_claim_protocol_fees() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        // Add accrued LP fees to Turbos pool: 20 SUI (CoinA) and 20 USDC (CoinB)
        turbos_pool::add_fees_for_testing(
            &mut turbos_pool,
            balance::create_for_testing<SUI_TOK>(20_000_000_000),
            balance::create_for_testing<USDC>(20_000_000),
        );

        ts::next_tx(&mut scenario, BOB);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::harvest_and_supply_fees(
            &mut vault,
            &mut turbos_pool,
            &mut turbos_positions,
            &turbos_versioned,
            &mut navi_storage,
            &navi_oracle,
            &mut navi_usdc_pool,
            &mut navi_sui_pool,
            &mut navi_inc_v2,
            &mut navi_inc_v3,
            &clock,
            ts::ctx(&mut scenario),
        );
        let (hq, hb) = dn_turbos::total_fees_harvested(&vault);
        assert!(hq == 20_000_000 && hb == 20_000_000_000, 70);
        // 10% performance fee = 2 USDC + 2 SUI; 90% USDC (18 USDC) compounded straight to NAVI collateral
        assert!(dn_core::accrued_fee_quote_value(dn_turbos::core(&vault)) == 2_000_000, 71);
        assert!(dn_core::accrued_fee_base_value(dn_turbos::core(&vault)) == 2_000_000_000, 72);
        assert!(dn_core::idle_quote_value(dn_turbos::core(&vault)) == 0, 73);
        ts::return_shared(vault);

        // Admin claims protocol fees -> routed strictly to TREASURY
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::claim_protocol_fees(&mut vault, &admin_cap, ts::ctx(&mut scenario));
        ts::return_shared(vault);

        ts::next_tx(&mut scenario, TREASURY);
        let fee_q = ts::take_from_sender<Coin<USDC>>(&scenario);
        let fee_b = ts::take_from_sender<Coin<SUI_TOK>>(&scenario);
        assert!(coin::value(&fee_q) == 2_000_000, 74);
        assert!(coin::value(&fee_b) == 2_000_000_000, 75);
        coin::burn_for_testing(fee_q);
        coin::burn_for_testing(fee_b);

        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 12. Out-of-Range Above Deposit (100% NAVI Collateral, 0 SUI Delta)
    // =========================================================================

    #[test]
    fun test_turbos_deposit_when_out_of_range_above() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (mut env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        // SUI rallies +40% to $1.40 -> strictly above upper tick -68080 ($1.105) -> 100% USDC in LP
        turbos_pool::set_sqrt_price_for_testing(&mut env.turbos_pool, SQRT_P_1_40);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_400_000_000, 9, NOW_MS);

        // Alice deposits $300 -> 100% goes to NAVI collateral (boosting HF above 1.50x), 0 SUI borrowed!
        let (env, alice_share) = do_deposit(&mut scenario, env, ALICE, 300_000_000, 1);
        assert!(dn_core::share_amount(&alice_share) > 250_000_000, 80);

        transfer::public_transfer(admin_share, ADMIN);
        transfer::public_transfer(alice_share, ALICE);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // v4 Security Audit Regression Tests for dn_turbos (F-02, F-03, F-04, F-05)
    // =========================================================================

    // F-02: Turbos emergency_deleverage rejects spot-vs-oracle manipulation (abort 113)
    #[test]
    #[expected_failure(abort_code = 113, location = blusky_dn_vault::dn_core)]
    fun test_f02_turbos_emergency_deleverage_blocks_spot_divergence() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, mut navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        // Oracle at $1.60 (HF < 1.25) while Turbos spot left manipulated at $1.00
        navi_oracle::set_price_for_testing(&mut navi_oracle, SUI_ORACLE_ID, 1_600_000_000, 9, NOW_MS);

        ts::next_tx(&mut scenario, ATTACKER);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::emergency_deleverage(
            &mut vault, &mut turbos_pool, &mut turbos_positions, &turbos_versioned,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &clock, 5_000, ts::ctx(&mut scenario),
        );
        ts::return_shared(vault);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-03: Turbos operator cooldown blocks rapid back-to-back rehedge_delta (abort 125)
    #[test]
    #[expected_failure(abort_code = 125, location = blusky_dn_vault::dn_core)]
    fun test_f03_turbos_operator_cooldown_blocks_rapid_rehedge() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        let mut sys = ts::take_shared<SuiSystemState>(&scenario);
        dn_turbos::rehedge_delta(
            &mut vault, &op_cap, &mut turbos_pool, &mut turbos_positions, &turbos_versioned,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock, ts::ctx(&mut scenario),
        );
        // Immediate second call at same timestamp must abort ECooldownActive (125)
        dn_turbos::rehedge_delta(
            &mut vault, &op_cap, &mut turbos_pool, &mut turbos_positions, &turbos_versioned,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock, ts::ctx(&mut scenario),
        );
        ts::return_shared(vault);
        ts::return_shared(sys);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-04: Turbos pause-safe withdraw_in_kind succeeds while paused and spot-depegged
    #[test]
    fun test_f04_turbos_withdraw_in_kind_while_paused_and_depegged() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (env, alice_share) = do_deposit(&mut scenario, env, ALICE, 300_000_000, 1);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, mut navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
            dn_turbos::set_paused(&mut vault, &admin_cap, true);
            ts::return_shared(vault);
        };

        // Depeg spot ($1.08) vs oracle ($1.40) so withdraw_usdc would abort on ESpotOracleDivergence
        turbos_pool::set_sqrt_price_for_testing(&mut turbos_pool, SQRT_P_1_08);
        navi_oracle::set_price_for_testing(&mut navi_oracle, SUI_ORACLE_ID, 1_400_000_000, 9, NOW_MS);

        ts::next_tx(&mut scenario, ALICE);
        {
            let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
            let mut sys = ts::take_shared<SuiSystemState>(&scenario);
            let repay_sui = coin::mint_for_testing<SUI_TOK>(150_000_000_000, ts::ctx(&mut scenario));
            let (out_usdc, out_sui) = dn_turbos::withdraw_in_kind(
                &mut vault, &mut turbos_pool, &mut turbos_positions, &turbos_versioned,
                &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
                &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
                alice_share, repay_sui, ts::ctx(&mut scenario),
            );
            assert!(coin::value(&out_usdc) > 350_000_000, 2010);
            assert!(coin::value(&out_sui) > 0, 2011);
            coin::burn_for_testing(out_usdc);
            coin::burn_for_testing(out_sui);
            ts::return_shared(vault);
            ts::return_shared(sys);
        };

        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-05: Turbos permissionless harvest_and_supply_fees rejects dust (< 100 raw units)
    #[test]
    #[expected_failure(abort_code = 126, location = blusky_dn_vault::dn_core)]
    fun test_f05_turbos_permissionless_harvest_blocks_dust() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 100_000_000_000);
        let (env, admin_share) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            mut turbos_pool, mut turbos_positions, turbos_versioned, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        turbos_pool::add_fees_for_testing(
            &mut turbos_pool,
            balance::zero<SUI_TOK>(),
            balance::create_for_testing<USDC>(5),
        );

        ts::next_tx(&mut scenario, ATTACKER);
        let mut vault = ts::take_shared<DnTurbosVault<USDC, SUI_TOK, FEE500>>(&scenario);
        dn_turbos::harvest_and_supply_fees(
            &mut vault, &mut turbos_pool, &mut turbos_positions, &turbos_versioned,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &clock, ts::ctx(&mut scenario),
        );
        ts::return_shared(vault);
        transfer::public_transfer(admin_share, ADMIN);
        teardown_env(TestEnv {
            turbos_pool, turbos_positions, turbos_versioned, navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        }, admin_cap, op_cap);
        ts::end(scenario);
    }
}
