#[test_only]
#[allow(deprecated_usage)]
module blusky_dn_vault::dn_vault_tests {
    use sui::balance;
    use sui::clock::{Self, Clock};
    use sui::coin::{Self, Coin};
    use sui::test_scenario::{Self as ts, Scenario};
    use sui_system::governance_test_utils;
    use sui_system::sui_system::SuiSystemState;
    use cetusclmm::config::{Self as cetus_cfg, GlobalConfig as CetusGlobalConfig};
    use cetusclmm::pool::{Self as cetus_pool, Pool as CetusPool};
    use cetusclmm::rewarder::{Self as cetus_rewarder};
    use oracle::oracle::{Self as navi_oracle, PriceOracle as NaviPriceOracle};
    use lending_core::incentive_v2::{Self as navi_inc_v2, Incentive as NaviIncentiveV2};
    use lending_core::incentive_v3::{Self as navi_inc_v3, Incentive as NaviIncentiveV3};
    use lending_core::logic as navi_logic;
    use lending_core::pool::{Self as navi_pool, Pool as NaviPool};
    use lending_core::storage::{Self as navi_storage, Storage as NaviStorage};
    use blusky_dn_vault::dn_core::{Self, DnAdminCap, DnOperatorCap, DnVaultShare};
    use blusky_dn_vault::dn_cetus::{Self, DnCetusVault};

    // Mock tokens mirroring Mainnet decimals: USDC (6 dec), SUI (9 dec), CETUS rewarder
    public struct USDC has drop {}
    public struct SUI_TOK has drop {}
    public struct CETUS_TOK has drop {}

    const ADMIN: address = @0xAD;
    const ALICE: address = @0xA1;
    const BOB: address = @0xB0;
    const TREASURY: address = @0xFE;
    const ATTACKER: address = @0xBAD;

    const USDC_ASSET_ID: u8 = 10;
    const SUI_ASSET_ID: u8 = 0;
    const USDC_ORACLE_ID: u8 = 10;
    const SUI_ORACLE_ID: u8 = 0;

    // Q64.64 sqrt prices for Pool<USDC (6 dec), SUI (9 dec)>:
    // raw_B / raw_A = (1 / sui_price_usd) * 1000
    const SQRT_P_1_00: u128 = 583_337_266_871_351_588_480;
    const SQRT_P_1_40: u128 = 493_006_969_847_298_445_312;
    const SQRT_P_0_65: u128 = 723_540_226_127_818_424_320;
    const SQRT_P_1_60: u128 = 461_168_601_842_738_790_400;
    const SQRT_P_1_05: u128 = 569_278_767_745_488_000_000;

    const RAY: u256 = 1_000_000_000_000_000_000_000_000_000;
    const NOW_MS: u64 = 1_000_000;

    // Two's complement signed ticks: -200, +200, -100, +100
    const TICK_NEG_200: u32 = 4_294_967_096;
    const TICK_POS_200: u32 = 200;
    const TICK_NEG_100: u32 = 4_294_967_196;
    const TICK_POS_100: u32 = 100;

    public struct TestEnv {
        cetus_cfg: CetusGlobalConfig,
        cetus_pool: CetusPool<USDC, SUI_TOK>,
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
        cetus_fee_rate: u64,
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

        let cetus_cfg = cetus_cfg::new_for_testing(ctx);
        let cetus_pool = cetus_pool::new_for_testing<USDC, SUI_TOK>(
            balance::create_for_testing<USDC>(500_000_000_000),
            balance::create_for_testing<SUI_TOK>(500_000_000_000_000),
            SQRT_P_1_00,
            10,
            cetus_fee_rate,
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

        let (admin_cap, op_cap) = dn_cetus::create_vault<USDC, SUI_TOK>(
            &cetus_cfg,
            &cetus_pool,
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
            cetus_cfg,
            cetus_pool,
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
            cetus_cfg,
            cetus_pool,
            navi_storage,
            navi_oracle,
            navi_usdc_pool,
            navi_sui_pool,
            navi_inc_v2,
            navi_inc_v3,
            clock,
        } = env;
        cetus_cfg::destroy_for_testing(cetus_cfg);
        cetus_pool::destroy_for_testing(cetus_pool);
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

    // --- Split-Borrow-Clean Helpers ---

    fun get_hf(env: TestEnv, owner: address): (TestEnv, u256) {
        let TestEnv {
            cetus_cfg, cetus_pool, mut navi_storage, navi_oracle,
            navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock
        } = env;
        let hf = navi_logic::user_health_factor(&clock, &mut navi_storage, &navi_oracle, owner);
        (TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }, hf)
    }

    fun do_seed(
        scenario: &mut Scenario,
        env: TestEnv,
        op_cap: &DnOperatorCap,
        seed_usdc: u64,
    ): (TestEnv, DnVaultShare<USDC, SUI_TOK>) {
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, ADMIN);
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        let dep = coin::mint_for_testing<USDC>(seed_usdc, ts::ctx(scenario));
        let share = dn_cetus::open_initial_position(
            &mut vault, op_cap, &cetus_cfg, &mut cetus_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
            TICK_NEG_200, TICK_POS_200, dep, 1, ts::ctx(scenario),
        );
        ts::return_shared(sys);
        ts::return_shared(vault);
        (TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }, share)
    }

    fun do_deposit(
        scenario: &mut Scenario,
        sender: address,
        env: TestEnv,
        amount_usdc: u64,
        min_shares_out: u64,
    ): (TestEnv, DnVaultShare<USDC, SUI_TOK>) {
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        let dep = coin::mint_for_testing<USDC>(amount_usdc, ts::ctx(scenario));
        let share = dn_cetus::deposit_usdc(
            &mut vault, &cetus_cfg, &mut cetus_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
            dep, min_shares_out, ts::ctx(scenario),
        );
        ts::return_shared(sys);
        ts::return_shared(vault);
        (TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }, share)
    }

    fun do_withdraw(
        scenario: &mut Scenario,
        sender: address,
        env: TestEnv,
        share: DnVaultShare<USDC, SUI_TOK>,
        min_usdc_out: u64,
    ): (TestEnv, Coin<USDC>) {
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        let usdc_out = dn_cetus::withdraw_usdc(
            &mut vault, &cetus_cfg, &mut cetus_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
            share, min_usdc_out, ts::ctx(scenario),
        );
        ts::return_shared(sys);
        ts::return_shared(vault);
        (TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }, usdc_out)
    }

    fun do_rehedge(
        scenario: &mut Scenario,
        sender: address,
        env: TestEnv,
        op_cap: &DnOperatorCap,
    ): TestEnv {
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        dn_cetus::rehedge_delta(
            &mut vault, op_cap, &cetus_cfg, &mut cetus_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
            ts::ctx(scenario),
        );
        ts::return_shared(sys);
        ts::return_shared(vault);
        TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }
    }

    fun do_rebalance(
        scenario: &mut Scenario,
        sender: address,
        env: TestEnv,
        op_cap: &DnOperatorCap,
        new_lower: u32,
        new_upper: u32,
        target_lp_quote: u64,
    ): TestEnv {
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(scenario);
        let mut sys = ts::take_shared<SuiSystemState>(scenario);
        dn_cetus::rebalance_range(
            &mut vault, op_cap, &cetus_cfg, &mut cetus_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
            new_lower, new_upper, target_lp_quote, ts::ctx(scenario),
        );
        ts::return_shared(sys);
        ts::return_shared(vault);
        TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }
    }

    fun do_emergency(
        scenario: &mut Scenario,
        sender: address,
        env: TestEnv,
        deleverage_bps: u64,
    ): TestEnv {
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(scenario, sender);
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(scenario);
        dn_cetus::emergency_deleverage(
            &mut vault, &cetus_cfg, &mut cetus_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &clock,
            deleverage_bps, ts::ctx(scenario),
        );
        ts::return_shared(vault);
        TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock }
    }

    // =========================================================================
    // 1. Seed + Self-Funded Deposit (Zero Swap, Zero Dilution Under Borrow Fee)
    // =========================================================================
    #[test]
    fun test_seed_and_self_funded_deposit_zero_dilution() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 30, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ALICE);
        let owner = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let o = dn_cetus::navi_account_owner(&vault);
            assert!(dn_cetus::total_shares(&vault) == dn_core::share_amount(&share_seed) + 1_000, 4);
            ts::return_shared(vault);
            o
        };

        let coll = navi_logic::user_collateral_balance(&mut env.navi_storage, USDC_ASSET_ID, owner);
        let debt = navi_logic::user_loan_balance(&mut env.navi_storage, SUI_ASSET_ID, owner);
        let (env, hf) = get_hf(env, owner);
        assert!(coll == 200_000_000_000, 1);
        assert!(debt == 100_300_000_000, 2); // 100 SUI + 0.30% NAVI borrow fee
        assert!(hf > (169 * RAY) / 100 && hf < (170 * RAY) / 100, 3);

        // Alice deposits $300 USDC -> pays her own NAVI borrow fee (zero dilution of seed LP)
        let (env, share_alice) = do_deposit(&mut scenario, ALICE, env, 300_000_000, 290_000_000);
        let seed_total = dn_core::share_amount(&share_seed) + 1_000;
        let alice_shares = dn_core::share_amount(&share_alice);
        assert!(alice_shares >= seed_total - 5 && alice_shares <= seed_total + 5, 5);

        transfer::public_transfer(share_seed, ADMIN);
        transfer::public_transfer(share_alice, ALICE);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 2. Pro-Rata Withdraw (Partial via split_share) at Steady Price
    // =========================================================================
    #[test]
    fun test_pro_rata_withdraw_steady_price() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (env, mut share_bob) = do_deposit(&mut scenario, BOB, env, 300_000_000, 299_000_000);

        ts::next_tx(&mut scenario, BOB);
        let half = dn_core::share_amount(&share_bob) / 2;
        let split_s = dn_core::split_share(&mut share_bob, half, ts::ctx(&mut scenario));
        let (env, usdc_out) = do_withdraw(&mut scenario, BOB, env, split_s, 149_500_000);
        assert!(coin::value(&usdc_out) >= 149_990_000 && coin::value(&usdc_out) <= 150_010_000, 10);
        coin::burn_for_testing(usdc_out);

        ts::next_tx(&mut scenario, BOB);
        let owner = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let o = dn_cetus::navi_account_owner(&vault);
            ts::return_shared(vault);
            o
        };
        let (env, hf) = get_hf(env, owner);
        assert!(hf >= (169 * RAY) / 100, 11);

        transfer::public_transfer(share_seed, ADMIN);
        transfer::public_transfer(share_bob, BOB);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 3. Withdraw After +40% SUI Rally (Flash-Swap Shortfall Unwind!)
    // =========================================================================
    #[test]
    fun test_withdraw_after_sui_rally_flash_swap_shortfall() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (mut env, share_bob) = do_deposit(&mut scenario, BOB, env, 300_000_000, 299_000_000);

        ts::next_tx(&mut scenario, BOB);
        let pid = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let p = dn_cetus::position_id(&vault);
            ts::return_shared(vault);
            p
        };
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_400_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_40, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 430_000_000, 30_000_000_000);

        // Bob (50% shares) owes 100 SUI debt, LP only holds 15 SUI -> 85 SUI flash-swap shortfall!
        // HF before withdraw is 1.214 (< 1.50), and withdraw MUST still succeed without degrading HF!
        let (env, usdc_out) = do_withdraw(&mut scenario, BOB, env, share_bob, 290_000_000);
        assert!(coin::value(&usdc_out) >= 295_000_000 && coin::value(&usdc_out) <= 296_500_000, 12);
        coin::burn_for_testing(usdc_out);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 4. Withdraw After -35% SUI Crash (Surplus SUI -> USDC Swap!)
    // =========================================================================
    #[test]
    fun test_withdraw_after_sui_crash_surplus_swap() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (mut env, share_bob) = do_deposit(&mut scenario, BOB, env, 300_000_000, 299_000_000);

        ts::next_tx(&mut scenario, BOB);
        let pid = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let p = dn_cetus::position_id(&vault);
            ts::return_shared(vault);
            p
        };
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 650_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_0_65, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 40_000_000, 430_000_000_000);

        let (env, usdc_out) = do_withdraw(&mut scenario, BOB, env, share_bob, 290_000_000);
        assert!(coin::value(&usdc_out) >= 294_000_000 && coin::value(&usdc_out) <= 295_000_000, 13);
        coin::burn_for_testing(usdc_out);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 5 & 6. Flash-Loan Spot-vs-Oracle Divergence Aborts Deposit & Withdraw
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 113, location = blusky_dn_vault::dn_core)]
    fun test_flash_loan_spot_divergence_aborts_deposit() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_05, true);

        let (env, s) = do_deposit(&mut scenario, ATTACKER, env, 100_000_000, 1);
        transfer::public_transfer(s, ATTACKER);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 113, location = blusky_dn_vault::dn_core)]
    fun test_flash_loan_spot_divergence_aborts_withdraw() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_05, true);

        let (env, c) = do_withdraw(&mut scenario, ADMIN, env, share_seed, 1);
        coin::burn_for_testing(c);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 7. Stale NAVI Oracle Price (> 15s) Aborts Deposit
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 112, location = blusky_dn_vault::dn_core)]
    fun test_stale_oracle_aborts_deposit() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        clock::increment_for_testing(&mut env.clock, 20_000);

        let (env, s) = do_deposit(&mut scenario, ALICE, env, 100_000_000, 1);
        transfer::public_transfer(s, ALICE);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 8. Auto-Harvest Before Deposit Defeats Fee-Sniping + Claims 10% Perf Fee
    // =========================================================================
    #[test]
    fun test_fee_harvest_prevents_sniping_and_claims_treasury_fee() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        // Accrue $20 USDC + 10 SUI in pending Cetus LP fees (10% perf fee = $2 + 1 SUI; 90% LP = $27 -> NAV $327)
        cetus_pool::add_fees_for_testing(
            &mut env.cetus_pool,
            balance::create_for_testing<USDC>(20_000_000),
            balance::create_for_testing<SUI_TOK>(10_000_000_000),
        );

        let (env, share_bob) = do_deposit(&mut scenario, BOB, env, 327_000_000, 290_000_000);
        let bob_shares = dn_core::share_amount(&share_bob);
        assert!(bob_shares >= 299_900_000 && bob_shares <= 300_100_000, 22);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            assert!(dn_core::accrued_fee_quote_value(dn_cetus::core(&vault)) == 2_000_000, 20);
            assert!(dn_core::accrued_fee_base_value(dn_cetus::core(&vault)) == 1_000_000_000, 21);
            dn_cetus::claim_protocol_fees(&mut vault, &admin_cap, ts::ctx(&mut scenario));
            assert!(dn_core::accrued_fee_quote_value(dn_cetus::core(&vault)) == 0, 23);
            assert!(dn_core::accrued_fee_base_value(dn_cetus::core(&vault)) == 0, 24);
            ts::return_shared(vault);
        };

        ts::next_tx(&mut scenario, TREASURY);
        {
            let fee_usdc = ts::take_from_sender<Coin<USDC>>(&scenario);
            let fee_sui = ts::take_from_sender<Coin<SUI_TOK>>(&scenario);
            assert!(coin::value(&fee_usdc) == 2_000_000, 25);
            assert!(coin::value(&fee_sui) == 1_000_000_000, 26);
            coin::burn_for_testing(fee_usdc);
            coin::burn_for_testing(fee_sui);
        };

        transfer::public_transfer(share_seed, ADMIN);
        transfer::public_transfer(share_bob, BOB);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 9. Operator rehedge_delta Restores Net Delta -> 0 in Both Directions
    // =========================================================================
    #[test]
    fun test_rehedge_delta_both_directions() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 600_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let (pid, owner) = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let pid_val = dn_cetus::position_id(&vault);
            let owner_val = dn_cetus::navi_account_owner(&vault);
            ts::return_shared(vault);
            (pid_val, owner_val)
        };

        // Direction A: SUI drops to $0.65, LP holds $50 USDC + 400 SUI (net LONG +200 SUI)
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 650_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_0_65, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 50_000_000, 400_000_000_000);

        let mut env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);
        assert!(navi_logic::user_loan_balance(&mut env.navi_storage, SUI_ASSET_ID, owner) == 400_000_000_000, 30);

        // Advance clock past 60s operator cooldown and refresh oracle timestamps
        clock::increment_for_testing(&mut env.clock, 60_000);
        let t2 = clock::timestamp_ms(&env.clock);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, USDC_ORACLE_ID, 1_000_000, 6, t2);
        // Direction B: SUI rebounds to $1.00, LP holds $250 USDC + 150 SUI (net SHORT -250 SUI)
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_000_000_000, 9, t2);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_00, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 250_000_000, 150_000_000_000);

        let mut env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);
        assert!(navi_logic::user_loan_balance(&mut env.navi_storage, SUI_ASSET_ID, owner) == 150_000_000_000, 32);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            assert!(dn_cetus::rehedge_count(&vault) == 2, 33);
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 10. Operator Atomic rebalance_range (Zero Custody Gap, Minimal Swap)
    // =========================================================================
    #[test]
    fun test_rebalance_range_atomic_minimal_swap() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 600_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let (old_pid, owner) = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let pid_val = dn_cetus::position_id(&vault);
            let owner_val = dn_cetus::navi_account_owner(&vault);
            ts::return_shared(vault);
            (pid_val, owner_val)
        };

        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, old_pid, 220_000_000, 180_000_000_000);
        let mut env = do_rebalance(&mut scenario, ADMIN, env, &op_cap, TICK_NEG_100, TICK_POS_100, 200_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let new_pid = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let np = dn_cetus::position_id(&vault);
            assert!(np != old_pid, 40);
            let (lt, ut) = dn_cetus::tick_range(&vault);
            assert!(lt == TICK_NEG_100 && ut == TICK_POS_100, 41);
            assert!(dn_cetus::rebalance_count(&vault) == 1, 42);
            ts::return_shared(vault);
            np
        };

        let (lp_q, lp_b) = cetus_pool::get_position_amounts_v2(&env.cetus_pool, new_pid);
        let debt = navi_logic::user_loan_balance(&mut env.navi_storage, SUI_ASSET_ID, owner);
        let (env, hf) = get_hf(env, owner);
        assert!(lp_q == 200_000_000, 43);
        assert!((lp_b as u256) == debt, 44);
        assert!(hf >= (165 * RAY) / 100, 45);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 11. Compromised Operator High-Slippage Rehedge Aborts (NAV-Drop Guard!)
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 118, location = blusky_dn_vault::dn_core)]
    fun test_compromised_operator_nav_drop_aborts() {
        let mut scenario = ts::begin(ADMIN);
        // 2.5% swap fee (25_000 ppm) triggers > 0.50% NAV drop guard on large swap
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 25_000, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let pid = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let p = dn_cetus::position_id(&vault);
            ts::return_shared(vault);
            p
        };
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 200_000_000, 0);

        let env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 12. Revoked OperatorCap Aborts Immediately After rotate_operator
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 104, location = blusky_dn_vault::dn_core)]
    fun test_revoked_operator_cap_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, old_op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &old_op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::rotate_operator(&mut vault, &admin_cap, ALICE, ts::ctx(&mut scenario));
            ts::return_shared(vault);
        };

        let env = do_rehedge(&mut scenario, ADMIN, env, &old_op_cap);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, old_op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 13. Permissionless Emergency Deleverage Rescues Critical HF (< 1.25)
    // =========================================================================
    #[test]
    fun test_permissionless_emergency_deleverage_when_hf_critical() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let (pid, owner) = {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            // Pause vault too: verify emergency_deleverage STILL works while paused!
            dn_cetus::set_paused(&mut vault, &admin_cap, true);
            let pid_val = dn_cetus::position_id(&vault);
            let owner_val = dn_cetus::navi_account_owner(&vault);
            ts::return_shared(vault);
            (pid_val, owner_val)
        };

        // SUI surges +60% ($1.00 -> $1.60) -> HF drops to (200 * 0.85) / 160 = 1.0625 < 1.25!
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_600_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_60, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 240_000_000, 10_000_000_000);

        let (env, hf_before) = get_hf(env, owner);
        assert!(hf_before < (125 * RAY) / 100, 50);

        // Random third-party caller BOB (zero caps!) rescues the vault!
        let env = do_emergency(&mut scenario, BOB, env, 5_000);
        let (env, hf_after) = get_hf(env, owner);
        assert!(hf_after > (300 * RAY) / 100, 51);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 14. Emergency Deleverage Blocked When Vault is Healthy (HF >= 1.25)
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 115, location = blusky_dn_vault::dn_core)]
    fun test_emergency_deleverage_blocked_when_healthy() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        let env = do_emergency(&mut scenario, ATTACKER, env, 5_000);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 15. Paused Vault Blocks Deposits BUT Still Allows User Withdrawals!
    // =========================================================================
    #[test]
    fun test_paused_allows_withdraw_never_traps_users() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (env, share_alice) = do_deposit(&mut scenario, ALICE, env, 100_000_000, 99_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::set_paused(&mut vault, &admin_cap, true);
            ts::return_shared(vault);
        };

        let (env, usdc_out) = do_withdraw(&mut scenario, ALICE, env, share_alice, 99_500_000);
        assert!(coin::value(&usdc_out) >= 99_990_000, 60);
        coin::burn_for_testing(usdc_out);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 101, location = blusky_dn_vault::dn_core)]
    fun test_paused_blocks_deposit() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::set_paused(&mut vault, &admin_cap, true);
            ts::return_shared(vault);
        };

        let (env, s) = do_deposit(&mut scenario, ALICE, env, 100_000_000, 1);
        transfer::public_transfer(s, ALICE);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 16. TVL Cap Enforced on Deposit ($500 cap)
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 110, location = blusky_dn_vault::dn_core)]
    fun test_tvl_cap_enforced() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 500_000_000); // $500 cap
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        let (env, s) = do_deposit(&mut scenario, ALICE, env, 250_000_000, 1);
        transfer::public_transfer(s, ALICE);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 17. Out-of-Range Deposits (Single-Sided SUI below & Pure NAVI above)
    // =========================================================================
    #[test]
    fun test_out_of_range_deposits_both_edges() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ALICE);
        let (pid, owner) = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let pid_val = dn_cetus::position_id(&vault);
            let owner_val = dn_cetus::navi_account_owner(&vault);
            ts::return_shared(vault);
            (pid_val, owner_val)
        };

        // Edge 1: Out-of-range BELOW (100% SUI in LP, 0 USDC in LP)
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 0, 100_000_000_000);
        cetus_pool::set_lp_ratio_for_testing(&mut env.cetus_pool, 0, true);
        let (mut env, share_alice) = do_deposit(&mut scenario, ALICE, env, 200_000_000, 1);
        assert!(navi_logic::user_collateral_balance(&mut env.navi_storage, USDC_ASSET_ID, owner) == 400_000_000_000, 70);
        assert!(navi_logic::user_loan_balance(&mut env.navi_storage, SUI_ASSET_ID, owner) == 200_000_000_000, 71);
        let (lp_q, lp_b) = cetus_pool::get_position_amounts_v2(&env.cetus_pool, pid);
        assert!(lp_q == 0 && lp_b == 200_000_000_000, 72);

        // Edge 2: Out-of-range ABOVE (100% USDC in LP, 0 SUI in LP) -> 100% into NAVI collateral, 0 new debt!
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 200_000_000, 0);
        cetus_pool::set_lp_ratio_for_testing(&mut env.cetus_pool, 0, false);
        let (mut env, share_bob) = do_deposit(&mut scenario, BOB, env, 100_000_000, 1);
        assert!(navi_logic::user_collateral_balance(&mut env.navi_storage, USDC_ASSET_ID, owner) == 500_000_000_000, 73);
        assert!(navi_logic::user_loan_balance(&mut env.navi_storage, SUI_ASSET_ID, owner) == 200_000_000_000, 74);

        transfer::public_transfer(share_seed, ADMIN);
        transfer::public_transfer(share_alice, ALICE);
        transfer::public_transfer(share_bob, BOB);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // =========================================================================
    // 18. Spoofed Cetus Pool Aborts + Signed Tick Helpers + Yield Donation
    // =========================================================================
    #[test]
    #[expected_failure(abort_code = 200, location = blusky_dn_vault::dn_cetus)]
    fun test_spoofed_cetus_pool_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        let TestEnv {
            cetus_cfg, cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;

        ts::next_tx(&mut scenario, ATTACKER);
        let mut fake_pool = cetus_pool::new_for_testing<USDC, SUI_TOK>(
            balance::create_for_testing<USDC>(1_000_000_000),
            balance::create_for_testing<SUI_TOK>(1_000_000_000_000),
            SQRT_P_1_00,
            10,
            500,
            ts::ctx(&mut scenario),
        );
        let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
        let mut sys = ts::take_shared<SuiSystemState>(&scenario);
        let s = dn_cetus::deposit_usdc(
            &mut vault, &cetus_cfg, &mut fake_pool,
            &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
            &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
            coin::mint_for_testing<USDC>(100_000_000, ts::ctx(&mut scenario)),
            1, ts::ctx(&mut scenario),
        );
        transfer::public_transfer(s, ATTACKER);
        cetus_pool::destroy_for_testing(fake_pool);
        ts::return_shared(sys);
        ts::return_shared(vault);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(
            TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock },
            admin_cap,
            op_cap,
        );
        ts::end(scenario);
    }

    #[test]
    fun test_signed_tick_helpers_and_donate_yield() {
        assert!(dn_core::tick_lt(TICK_NEG_200, TICK_NEG_100), 80);
        assert!(dn_core::tick_lt(TICK_NEG_100, 0), 81);
        assert!(dn_core::tick_lt(0, TICK_POS_100), 82);
        assert!(!dn_core::tick_lt(TICK_POS_100, TICK_NEG_100), 83);
        assert!(dn_core::tick_aligned(TICK_NEG_200, 10), 84);
        assert!(!dn_core::tick_aligned(TICK_NEG_200 + 3, 10), 85);

        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, mut share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let s2 = dn_core::split_share(&mut share_seed, 50_000_000, ts::ctx(&mut scenario));
            dn_core::join_share(&mut share_seed, s2);
            assert!(dn_core::share_amount(&share_seed) == 300_000_000 - 1_000, 86);

            dn_cetus::donate_yield_quote(
                &mut vault,
                coin::mint_for_testing<USDC>(15_000_000, ts::ctx(&mut scenario)),
                ts::ctx(&mut scenario),
            );
            assert!(dn_core::idle_quote_value(dn_cetus::core(&vault)) == 15_000_000, 87);

            dn_cetus::set_max_tvl_quote(&mut vault, &admin_cap, 2_000_000_000);
            dn_cetus::set_risk_params(
                &mut vault,
                &admin_cap,
                4_500,
                (160 * RAY) / 100,
                (130 * RAY) / 100,
                200,
                75,
            );
            assert!(dn_core::target_ltv_bps(dn_cetus::core(&vault)) == 4_500, 88);
            assert!(dn_core::max_tvl_quote(dn_cetus::core(&vault)) == 2_000_000_000, 89);
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    #[test]
    #[expected_failure(abort_code = 7, location = cetusclmm::pool)]
    fun test_rebalance_aborts_if_cetus_rewarder_unclaimed() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            cetus_cfg,
            mut cetus_pool,
            mut navi_storage,
            navi_oracle,
            mut navi_usdc_pool,
            mut navi_sui_pool,
            mut navi_inc_v2,
            mut navi_inc_v3,
            clock,
        } = env;

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let mut sys = ts::take_shared<SuiSystemState>(&scenario);
            let pos_id = dn_cetus::position_id(&vault);
            cetus_pool::set_position_reward_for_testing(&mut cetus_pool, pos_id, 500_000);

            dn_cetus::rebalance_range(
                &mut vault, &op_cap, &cetus_cfg, &mut cetus_pool,
                &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
                &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
                TICK_NEG_200, TICK_POS_200, 100_000_000, ts::ctx(&mut scenario),
            );
            ts::return_shared(sys);
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(
            TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock },
            admin_cap,
            op_cap,
        );
        ts::end(scenario);
    }

    #[test]
    fun test_collect_cetus_reward_to_treasury_then_rebalance_succeeds() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let TestEnv {
            cetus_cfg,
            mut cetus_pool,
            mut navi_storage,
            navi_oracle,
            mut navi_usdc_pool,
            mut navi_sui_pool,
            mut navi_inc_v2,
            mut navi_inc_v3,
            clock,
        } = env;
        let mut rewarder_vault = cetus_rewarder::create_vault_for_testing(ts::ctx(&mut scenario));
        cetus_rewarder::add_reward_for_testing<CETUS_TOK>(
            &mut rewarder_vault,
            balance::create_for_testing<CETUS_TOK>(1_000_000),
        );

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let mut sys = ts::take_shared<SuiSystemState>(&scenario);
            let pos_id = dn_cetus::position_id(&vault);
            cetus_pool::set_position_reward_for_testing(&mut cetus_pool, pos_id, 500_000);

            // Step 1: Operator collects pending CETUS reward directly to admin-pinned TREASURY
            dn_cetus::collect_cetus_reward<USDC, SUI_TOK, CETUS_TOK>(
                &mut vault,
                &op_cap,
                &cetus_cfg,
                &mut cetus_pool,
                &mut rewarder_vault,
                &clock,
                ts::ctx(&mut scenario),
            );

            // Step 2: Atomic rebalance_range now passes close_position cleanly!
            dn_cetus::rebalance_range(
                &mut vault, &op_cap, &cetus_cfg, &mut cetus_pool,
                &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
                &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
                TICK_NEG_200, TICK_POS_200, 100_000_000, ts::ctx(&mut scenario),
            );
            assert!(dn_cetus::rebalance_count(&vault) == 1, 90);
            ts::return_shared(sys);
            ts::return_shared(vault);
        };

        // Verify TREASURY received the exact 500_000 CETUS_TOK reward
        ts::next_tx(&mut scenario, TREASURY);
        {
            let reward_coin = ts::take_from_sender<Coin<CETUS_TOK>>(&scenario);
            assert!(coin::value(&reward_coin) == 500_000, 91);
            coin::burn_for_testing(reward_coin);
        };

        cetus_rewarder::destroy_vault_for_testing<CETUS_TOK>(rewarder_vault);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(
            TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock },
            admin_cap,
            op_cap,
        );
        ts::end(scenario);
    }

    // =========================================================================
    // v4 Security Audit Regression Tests (F-02 through F-07)
    // =========================================================================

    // F-02a: emergency_deleverage rejects flash-loan spot-vs-oracle manipulation (abort 113)
    #[test]
    #[expected_failure(abort_code = 113, location = blusky_dn_vault::dn_core)]
    fun test_f02_emergency_deleverage_blocks_spot_oracle_manipulation() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let pid = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let p = dn_cetus::position_id(&vault);
            ts::return_shared(vault);
            p
        };

        // SUI oracle at $1.60 (HF = 1.06 < 1.25), but attacker pushes Cetus spot to $1.00 (> 37% off oracle!)
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_600_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_00, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 240_000_000, 10_000_000_000);

        let env = do_emergency(&mut scenario, ATTACKER, env, 5_000);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-02b: emergency_deleverage blocks partial 25% slice that leaves HF still < emergency threshold (anti-loop)
    #[test]
    #[expected_failure(abort_code = 114, location = blusky_dn_vault::dn_core)]
    fun test_f02_emergency_deleverage_blocks_incomplete_partial_slice() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let pid = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let p = dn_cetus::position_id(&vault);
            ts::return_shared(vault);
            p
        };

        // Extreme spike to $1.60 with tiny LP remaining so 25% unwind improves HF slightly but stays < 1.25
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_600_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_60, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 40_000_000, 1_000_000_000);

        let env = do_emergency(&mut scenario, ATTACKER, env, 2_500);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-03a: On-chain operator cooldown blocks single-PTB / rapid-fire rehedge_delta loop (abort 125)
    #[test]
    #[expected_failure(abort_code = 125, location = blusky_dn_vault::dn_core)]
    fun test_f03_operator_cooldown_blocks_rapid_rehedge_loop() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 600_000_000);

        let env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);
        // Immediate second call at the same timestamp must abort with ECooldownActive (125)
        let env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-03b: Admin can configure operator cooldown and view getter reflects it
    #[test]
    fun test_f03_admin_configures_operator_cooldown() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 600_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            assert!(dn_cetus::min_operator_cooldown_ms(&vault) == 60_000, 1001);
            dn_cetus::set_operator_cooldown(&mut vault, &admin_cap, 5_000);
            assert!(dn_cetus::min_operator_cooldown_ms(&vault) == 5_000, 1002);
            ts::return_shared(vault);
        };

        let mut env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);
        clock::increment_for_testing(&mut env.clock, 5_000);
        let t2 = clock::timestamp_ms(&env.clock);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, USDC_ORACLE_ID, 1_000_000, 6, t2);
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_000_000_000, 9, t2);
        let env = do_rehedge(&mut scenario, ADMIN, env, &op_cap);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-04a: Pause-safe withdraw_in_kind works even while vault is PAUSED AND Cetus spot is depegged!
    #[test]
    fun test_f04_withdraw_in_kind_works_when_paused_and_depegged() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);
        let (mut env, share_alice) = do_deposit(&mut scenario, ALICE, env, 300_000_000, 299_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let pid = {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::set_paused(&mut vault, &admin_cap, true);
            let p = dn_cetus::position_id(&vault);
            ts::return_shared(vault);
            p
        };

        // Simulate severe +40% SUI spike + broken/depegged Cetus spot price ($1.00 spot vs $1.40 oracle)
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 1_400_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, SQRT_P_1_00, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 430_000_000, 30_000_000_000);

        // Alice supplies 100 SUI repay_base to cover her 85 SUI debt shortfall (receives 15 SUI change + pro-rata USDC!)
        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(&mut scenario, ALICE);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let mut sys = ts::take_shared<SuiSystemState>(&scenario);
            let repay_sui = coin::mint_for_testing<SUI_TOK>(100_000_000_000, ts::ctx(&mut scenario));
            let (out_usdc, out_sui) = dn_cetus::withdraw_in_kind(
                &mut vault, &cetus_cfg, &mut cetus_pool,
                &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
                &mut navi_inc_v2, &mut navi_inc_v3, &mut sys, &clock,
                share_alice, repay_sui, ts::ctx(&mut scenario),
            );
            // Alice gets 50% of (430 USDC LP + 400 USDC NAVI coll) = ~$415 USDC + 15 SUI refund!
            assert!(coin::value(&out_usdc) >= 414_000_000 && coin::value(&out_usdc) <= 416_000_000, 1010);
            assert!(coin::value(&out_sui) >= 14_900_000_000 && coin::value(&out_sui) <= 15_100_000_000, 1011);
            coin::burn_for_testing(out_usdc);
            coin::burn_for_testing(out_sui);
            ts::return_shared(sys);
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(
            TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock },
            admin_cap,
            op_cap,
        );
        ts::end(scenario);
    }

    // F-04b: emergency_deleverage succeeds even during brief insolvency (gross < debt) via saturating snapshot
    #[test]
    fun test_f04_emergency_deleverage_works_under_brief_insolvency() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let (pid, owner) = {
            let vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            let p = dn_cetus::position_id(&vault);
            let o = dn_cetus::navi_account_owner(&vault);
            ts::return_shared(vault);
            (p, o)
        };

        // Extreme scenario: debt = 100 SUI @ $1.60 = $160, collateral = $200, but LP reduced so gross < debt?
        // Actually simulate SUI = $3.50 (100 SUI debt = $350 > $200 coll + $140 LP = $340 -> insolvent by $10!)
        // sqrt_price for SUI=$3.50 on Pool<USDC(6), SUI(9)>: sqrt(1000 / 3.5) * 2^64 = 311_806_935_895_828_283_392
        let sqrt_p_3_50: u128 = 311_806_935_895_828_283_392;
        navi_oracle::set_price_for_testing(&mut env.navi_oracle, SUI_ORACLE_ID, 3_500_000_000, 9, NOW_MS);
        cetus_pool::set_sqrt_price_for_testing(&mut env.cetus_pool, sqrt_p_3_50, true);
        cetus_pool::set_position_amounts_for_testing(&mut env.cetus_pool, pid, 140_000_000, 0);

        let (env, hf_before) = get_hf(env, owner);
        // Full 100% emergency deleverage rescues HF without aborting EVaultInsolvent!
        let env = do_emergency(&mut scenario, BOB, env, 10_000);
        let (env, hf_after) = get_hf(env, owner);
        assert!(hf_after > hf_before, 1020);

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // F-05: Permissionless harvest_and_supply_fees rejects dust (< 100 raw units) to block 0%-fee dodging
    #[test]
    #[expected_failure(abort_code = 126, location = blusky_dn_vault::dn_core)]
    fun test_f05_permissionless_harvest_blocks_dust_fee_dodging() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        cetus_pool::add_fees_for_testing(
            &mut env.cetus_pool,
            balance::create_for_testing<USDC>(5),
            balance::zero<SUI_TOK>(),
        );

        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(&mut scenario, ATTACKER);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::harvest_and_supply_fees(
                &mut vault, &cetus_cfg, &mut cetus_pool,
                &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
                &mut navi_inc_v2, &mut navi_inc_v3, &clock, ts::ctx(&mut scenario),
            );
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(
            TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock },
            admin_cap,
            op_cap,
        );
        ts::end(scenario);
    }

    // F-07a: dn_core::split_share rejects full split that would leave a 0-share zombie object (abort 106)
    #[test]
    #[expected_failure(abort_code = 106, location = blusky_dn_vault::dn_core)]
    fun test_f07_split_share_blocks_zero_share_zombie() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, mut share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        let full = dn_core::share_amount(&share_seed);
        let split = dn_core::split_share(&mut share_seed, full, ts::ctx(&mut scenario));

        transfer::public_transfer(split, ADMIN);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // v6: Personal / Allowlist Mode blocks unauthorized depositor (abort 127 = EUnauthorizedSender)
    #[test]
    #[expected_failure(abort_code = 127, location = blusky_dn_vault::dn_core)]
    fun test_v6_allowlist_blocks_unauthorized_deposit() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::add_allowed_address(&mut vault, &admin_cap, ALICE);
            dn_cetus::set_access_restricted(&mut vault, &admin_cap, true);
            assert!(dn_cetus::is_access_restricted(&vault), 1030);
            assert!(dn_cetus::is_address_allowed(&vault, ALICE), 1031);
            assert!(!dn_cetus::is_address_allowed(&vault, ATTACKER), 1032);
            ts::return_shared(vault);
        };

        // ATTACKER is not allowlisted -> must abort with EUnauthorizedSender (127)
        let (env, share_atk) = do_deposit(&mut scenario, ATTACKER, env, 100_000_000, 0);

        transfer::public_transfer(share_atk, ATTACKER);
        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }

    // v6: Personal / Allowlist Mode blocks unauthorized permissionless harvest (abort 127)
    #[test]
    #[expected_failure(abort_code = 127, location = blusky_dn_vault::dn_core)]
    fun test_v6_allowlist_blocks_unauthorized_harvest() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (mut env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::add_allowed_address(&mut vault, &admin_cap, ALICE);
            dn_cetus::set_access_restricted(&mut vault, &admin_cap, true);
            ts::return_shared(vault);
        };

        cetus_pool::add_fees_for_testing(
            &mut env.cetus_pool,
            balance::create_for_testing<USDC>(50_000),
            balance::zero<SUI_TOK>(),
        );

        let TestEnv {
            cetus_cfg, mut cetus_pool, mut navi_storage, navi_oracle,
            mut navi_usdc_pool, mut navi_sui_pool, mut navi_inc_v2, mut navi_inc_v3, clock
        } = env;
        ts::next_tx(&mut scenario, ATTACKER);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::harvest_and_supply_fees(
                &mut vault, &cetus_cfg, &mut cetus_pool,
                &mut navi_storage, &navi_oracle, &mut navi_usdc_pool, &mut navi_sui_pool,
                &mut navi_inc_v2, &mut navi_inc_v3, &clock, ts::ctx(&mut scenario),
            );
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(
            TestEnv { cetus_cfg, cetus_pool, navi_storage, navi_oracle, navi_usdc_pool, navi_sui_pool, navi_inc_v2, navi_inc_v3, clock },
            admin_cap,
            op_cap,
        );
        ts::end(scenario);
    }

    // v6: Allowlisted user deposits & withdraws cleanly; adding BOB grants access; removing / reopening works
    #[test]
    fun test_v6_allowlist_add_remove_and_reopen_public() {
        let mut scenario = ts::begin(ADMIN);
        let (env, admin_cap, op_cap) = setup_env(&mut scenario, 500, 0, 5_000_000_000);
        let (env, share_seed) = do_seed(&mut scenario, env, &op_cap, 300_000_000);

        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::add_allowed_address(&mut vault, &admin_cap, ALICE);
            dn_cetus::set_access_restricted(&mut vault, &admin_cap, true);
            assert!(dn_cetus::is_access_restricted(&vault), 1040);
            assert!(dn_cetus::is_address_allowed(&vault, ALICE), 1041);
            assert!(!dn_cetus::is_address_allowed(&vault, BOB), 1042);
            ts::return_shared(vault);
        };

        // ALICE succeeds while restricted
        let (env, share_alice) = do_deposit(&mut scenario, ALICE, env, 100_000_000, 0);
        let (env, out_alice) = do_withdraw(&mut scenario, ALICE, env, share_alice, 0);
        assert!(coin::value(&out_alice) > 95_000_000, 1043);
        coin::burn_for_testing(out_alice);

        // Admin adds BOB -> BOB can now deposit & withdraw cleanly
        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::add_allowed_address(&mut vault, &admin_cap, BOB);
            assert!(dn_cetus::is_address_allowed(&vault, BOB), 1044);
            ts::return_shared(vault);
        };
        let (env, share_bob) = do_deposit(&mut scenario, BOB, env, 100_000_000, 0);
        let (env, out_bob) = do_withdraw(&mut scenario, BOB, env, share_bob, 0);
        coin::burn_for_testing(out_bob);

        // Admin removes BOB, then re-opens public mode -> BOB allowed again when unrestricted
        ts::next_tx(&mut scenario, ADMIN);
        {
            let mut vault = ts::take_shared<DnCetusVault<USDC, SUI_TOK>>(&scenario);
            dn_cetus::remove_allowed_address(&mut vault, &admin_cap, BOB);
            assert!(!dn_cetus::is_address_allowlisted(&vault, BOB), 1045);
            assert!(!dn_cetus::is_address_allowed(&vault, BOB), 1046);
            dn_cetus::set_access_restricted(&mut vault, &admin_cap, false);
            assert!(!dn_cetus::is_access_restricted(&vault), 1047);
            assert!(dn_cetus::is_address_allowed(&vault, BOB), 1048);
            ts::return_shared(vault);
        };

        transfer::public_transfer(share_seed, ADMIN);
        teardown_env(env, admin_cap, op_cap);
        ts::end(scenario);
    }
}
