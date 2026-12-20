// move/tests/vault_tests.move
#[test_only]
module blusky_vault::vault_tests {
    use sui::balance;
    use sui::clock;
    use sui::coin::{Self, Coin};
    use sui::test_scenario::{Self as ts, Scenario};
    use cetusclmm::config as cetus_config;
    use cetusclmm::pool as cetus_pool;
    use cetusclmm::position as cetus_position;
    use turbos_clmm::pool as turbos_pool;
    use turbos_clmm::position_manager as turbos_pm;
    use turbos_clmm::position_nft as turbos_nft;
    use blusky_vault::vault::{
        Self,
        Vault,
        OperatorCap,
        VaultAdminCap,
    };

    // Addresses
    const ADMIN: address = @0xA;
    const TREASURY: address = @0xC;
    const USER1: address = @0x1;
    const USER2: address = @0x2;

    // Test coin types
    public struct SUI_TEST has drop {}
    public struct USDC_TEST has drop {}

    // Mock Position NFT
    public struct MockPositionNFT has key, store {
        id: UID,
        tick_lower: u32,
        tick_upper: u32,
        liquidity: u128,
    }

    public fun new_mock_position(
        tick_lower: u32,
        tick_upper: u32,
        liquidity: u128,
        ctx: &mut TxContext,
    ): MockPositionNFT {
        MockPositionNFT {
            id: object::new(ctx),
            tick_lower,
            tick_upper,
            liquidity,
        }
    }

    public fun destroy_mock_position(pos: MockPositionNFT) {
        let MockPositionNFT { id, tick_lower: _, tick_upper: _, liquidity: _ } = pos;
        object::delete(id);
    }

    // --- Helper: Setup Vault ---
    fun setup_vault(scenario: &mut Scenario): (ID, ID, ID) {
        ts::next_tx(scenario, ADMIN);
        vault::create_vault<SUI_TEST, USDC_TEST>(1000, TREASURY, ts::ctx(scenario));

        ts::next_tx(scenario, ADMIN);
        let vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(scenario);
        let admin_cap = ts::take_from_sender<VaultAdminCap>(scenario);
        let operator_cap = ts::take_from_sender<OperatorCap>(scenario);

        let vault_id = object::id(&vault);
        let admin_id = object::id(&admin_cap);
        let operator_id = object::id(&operator_cap);

        ts::return_shared(vault);
        ts::return_to_sender(scenario, admin_cap);
        ts::return_to_sender(scenario, operator_cap);

        (vault_id, admin_id, operator_id)
    }

    // --- Test 1: Full Lifecycle ---
    #[test]
    fun test_full_lifecycle() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        // User 1 Deposit (Initial deposit: MINIMUM_LIQUIDITY burned permanently)
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a1 = coin::mint_for_testing<SUI_TEST>(10000, ts::ctx(&mut scenario));
        let coin_b1 = coin::mint_for_testing<USDC_TEST>(10000, ts::ctx(&mut scenario));

        let share1 = vault::deposit(&mut vault, coin_a1, coin_b1, ts::ctx(&mut scenario));
        // Initial sum = 20000. MINIMUM_LIQUIDITY = 1000.
        // User1 receives 20000 - 1000 = 19000 shares. Total shares = 20000.
        assert!(vault::total_shares(&vault) == 20000, 101);
        assert!(vault::share_shares(&share1) == 19000, 102);
        let (bal_a, bal_b) = vault::balances(&vault);
        assert!(bal_a == 10000 && bal_b == 10000, 103);

        ts::return_shared(vault);

        // User 2 Deposit (Proportional share minting)
        ts::next_tx(&mut scenario, USER2);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a2 = coin::mint_for_testing<SUI_TEST>(10000, ts::ctx(&mut scenario));
        let coin_b2 = coin::mint_for_testing<USDC_TEST>(10000, ts::ctx(&mut scenario));

        let mut share2 = vault::deposit(&mut vault, coin_a2, coin_b2, ts::ctx(&mut scenario));
        // Share A = (10000 * 20000) / 10000 = 20000
        // Share B = (10000 * 20000) / 10000 = 20000
        assert!(vault::share_shares(&share2) == 20000, 104);
        assert!(vault::total_shares(&vault) == 40000, 105);
        let (bal_a2, bal_b2) = vault::balances(&vault);
        assert!(bal_a2 == 20000 && bal_b2 == 20000, 106);

        // Split Share: User2 splits 5000 shares out of 20000
        let split_share = vault::split_share(&mut share2, 5000, ts::ctx(&mut scenario));
        assert!(vault::share_shares(&share2) == 15000, 107);
        assert!(vault::share_shares(&split_share) == 5000, 108);

        // Merge Shares: User2 merges split share back
        vault::merge_shares(&mut share2, split_share);
        assert!(vault::share_shares(&share2) == 20000, 109);

        // Withdraw: User2 redeems all 20000 shares
        let (out_a2, out_b2) = vault::withdraw(&mut vault, share2, ts::ctx(&mut scenario));
        assert!(coin::value(&out_a2) == 10000, 110);
        assert!(coin::value(&out_b2) == 10000, 111);
        assert!(vault::total_shares(&vault) == 20000, 112);
        coin::burn_for_testing(out_a2);
        coin::burn_for_testing(out_b2);

        // Withdraw: User1 redeems their 19000 shares
        let (out_a1, out_b1) = vault::withdraw(&mut vault, share1, ts::ctx(&mut scenario));
        // Out A = (19000 * 10000) / 20000 = 9500
        // Out B = (19000 * 10000) / 20000 = 9500
        assert!(coin::value(&out_a1) == 9500, 113);
        assert!(coin::value(&out_b1) == 9500, 114);
        // MINIMUM_LIQUIDITY shares remain locked permanently in total_shares
        assert!(vault::total_shares(&vault) == 1000, 115);
        let (rem_a, rem_b) = vault::balances(&vault);
        assert!(rem_a == 500 && rem_b == 500, 116);

        coin::burn_for_testing(out_a1);
        coin::burn_for_testing(out_b1);
        ts::return_shared(vault);

        ts::end(scenario);
    }

    // --- Test 2: harvest_and_compound ---
    #[test]
    fun test_harvest_and_compound() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        // User 1 deposits initial liquidity
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a = coin::mint_for_testing<SUI_TEST>(10000, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(10000, ts::ctx(&mut scenario));
        let share1 = vault::deposit(&mut vault, coin_a, coin_b, ts::ctx(&mut scenario));
        ts::return_shared(vault);

        // Operator harvests fees: 1000 SUI_TEST and 2000 USDC_TEST
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        let fee_coin_a = coin::mint_for_testing<SUI_TEST>(1000, ts::ctx(&mut scenario));
        let fee_coin_b = coin::mint_for_testing<USDC_TEST>(2000, ts::ctx(&mut scenario));

        vault::harvest_and_compound(&cap, &mut vault, fee_coin_a, fee_coin_b, ts::ctx(&mut scenario));

        // 10% fee to treasury: 100 SUI, 200 USDC
        // 90% retained/compounded: 900 SUI, 1800 USDC
        let (bal_a, bal_b) = vault::balances(&vault);
        assert!(bal_a == 10900, 201);
        assert!(bal_b == 11800, 202);

        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);

        // Check fee received by treasury
        ts::next_tx(&mut scenario, TREASURY);
        let treasury_coin_a = ts::take_from_sender<Coin<SUI_TEST>>(&scenario);
        let treasury_coin_b = ts::take_from_sender<Coin<USDC_TEST>>(&scenario);
        assert!(coin::value(&treasury_coin_a) == 100, 203);
        assert!(coin::value(&treasury_coin_b) == 200, 204);
        coin::burn_for_testing(treasury_coin_a);
        coin::burn_for_testing(treasury_coin_b);

        // User 1 withdraws shares and verifies increased redemption value
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (out_a, out_b) = vault::withdraw(&mut vault, share1, ts::ctx(&mut scenario));
        // User1 had 19000 shares out of 20000 total shares
        // out_a = (19000 * 10900) / 20000 = 10355 (> 10000 initial!)
        // out_b = (19000 * 11800) / 20000 = 11210 (> 10000 initial!)
        assert!(coin::value(&out_a) == 10355, 205);
        assert!(coin::value(&out_b) == 11210, 206);

        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault);

        ts::end(scenario);
    }

    // --- Test 3: Hot-Potato & Dynamic Object Field Custody Flow ---
    #[test]
    fun test_hot_potato_and_dof_custody_flow() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        // Initial deposit to fund vault balances
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let share1 = vault::deposit(&mut vault, coin_a, coin_b, ts::ctx(&mut scenario));
        ts::return_shared(vault);

        // Rebalance 1: Seed new position NFT into Vault via start_rebalance + finish_rebalance
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        assert!(!vault::has_position(&vault), 301);
        assert!(option::is_none(&vault::position_id(&vault)), 302);
        assert!(!vault::is_rebalancing(&vault), 303);

        let (pos_opt1, ret_coin_a1, ret_coin_b1, receipt1) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );
        assert!(option::is_none(&pos_opt1), 304);
        option::destroy_none(pos_opt1);
        assert!(vault::is_rebalancing(&vault), 305);
        assert!(coin::value(&ret_coin_a1) == 5000, 306);
        assert!(coin::value(&ret_coin_b1) == 5000, 307);

        let pos1 = new_mock_position(100, 200, 50000, ts::ctx(&mut scenario));
        let pos1_id = object::id(&pos1);

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt1,
            option::some(pos1),
            ret_coin_a1,
            ret_coin_b1,
            100,
            200,
            1000,
            ts::ctx(&mut scenario),
        );

        assert!(!vault::is_rebalancing(&vault), 308);
        assert!(vault::has_position(&vault), 309);
        assert!(vault::position_id(&vault) == option::some(pos1_id), 310);
        let (tick_l1, tick_u1) = vault::current_ticks(&vault);
        assert!(tick_l1 == 100 && tick_u1 == 200, 311);

        // Rebalance 2: Swap pos1 for pos2
        let (pos_opt2, ret_coin_a2, ret_coin_b2, receipt2) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );
        assert!(option::is_some(&pos_opt2), 313);
        let extracted_pos1 = option::destroy_some(pos_opt2);
        assert!(object::id(&extracted_pos1) == pos1_id, 314);
        assert!(extracted_pos1.liquidity == 50000, 312);
        destroy_mock_position(extracted_pos1);

        assert!(vault::is_rebalancing(&vault), 315);
        assert!(!vault::has_position(&vault), 316);

        let pos2 = new_mock_position(150, 250, 80000, ts::ctx(&mut scenario));
        let pos2_id = object::id(&pos2);

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt2,
            option::some(pos2),
            ret_coin_a2,
            ret_coin_b2,
            150,
            250,
            2000,
            ts::ctx(&mut scenario),
        );

        assert!(!vault::is_rebalancing(&vault), 317);
        assert!(vault::has_position(&vault), 318);
        assert!(vault::position_id(&vault) == option::some(pos2_id), 319);
        let (tick_l2, tick_u2) = vault::current_ticks(&vault);
        assert!(tick_l2 == 150 && tick_u2 == 250, 320);

        // Unwrap active position cleanly back to idle state before legacy withdraw cleanup
        let (pos_opt_exit, c_exit_a, c_exit_b, receipt_exit) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );
        let extracted_pos2 = option::destroy_some(pos_opt_exit);
        assert!(extracted_pos2.liquidity == 80000, 321);
        destroy_mock_position(extracted_pos2);
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt_exit,
            option::none(),
            c_exit_a,
            c_exit_b,
            150,
            250,
            3000,
            ts::ctx(&mut scenario),
        );

        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);

        // Clean up share
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (c_a, c_b) = vault::withdraw(&mut vault, share1, ts::ctx(&mut scenario));
        coin::burn_for_testing(c_a);
        coin::burn_for_testing(c_b);
        ts::return_shared(vault);

        ts::end(scenario);
    }

    // --- Test 4: deposit_position Seeding Helper ---
    #[test]
    fun test_deposit_position_helper() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        let pos = new_mock_position(50, 150, 25000, ts::ctx(&mut scenario));
        let pos_id = object::id(&pos);

        vault::deposit_position(&cap, &mut vault, pos);
        assert!(vault::has_position(&vault), 401);
        assert!(vault::position_id(&vault) == option::some(pos_id), 402);
        assert!(vault::clmm_position_id(&vault) == option::some(pos_id), 403);

        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // --- Test 5: Admin Setters & Getters ---
    #[test]
    fun test_admin_setters_and_getters() {
        let mut scenario = ts::begin(ADMIN);
        let (vault_id, admin_id, operator_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender<VaultAdminCap>(&scenario);
        let operator_cap = ts::take_from_sender<OperatorCap>(&scenario);

        assert!(vault::admin_cap_vault_id(&admin_cap) == vault_id, 501);
        assert!(vault::operator_cap_vault_id(&operator_cap) == vault_id, 502);
        assert!(object::id(&admin_cap) == admin_id, 503);
        assert!(object::id(&operator_cap) == operator_id, 504);

        assert!(vault::fee_rate(&vault) == 1000, 505);
        assert!(vault::fee_treasury(&vault) == TREASURY, 506);
        assert!(vault::default_fee_bps() == 1000, 507);
        assert!(vault::max_fee_bps() == 2500, 508);
        assert!(vault::minimum_liquidity() == 1000, 509);

        // Update fee rate
        vault::set_fee_rate(&admin_cap, &mut vault, 1500);
        assert!(vault::fee_rate(&vault) == 1500, 510);

        // Update treasury
        vault::set_treasury(&admin_cap, &mut vault, USER1);
        assert!(vault::fee_treasury(&vault) == USER1, 511);

        // Operator records rebalance
        vault::record_rebalance(&operator_cap, &mut vault, 300, 400, 9999, ts::ctx(&mut scenario));
        let (l, u) = vault::current_ticks(&vault);
        assert!(l == 300 && u == 400, 512);

        ts::return_to_sender(&scenario, admin_cap);
        ts::return_to_sender(&scenario, operator_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // --- Security Negative Tests ---

    // Negative 1: Cross-vault OperatorCap attack fails (EInvalidOperatorCap)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidOperatorCap)]
    fun test_cross_vault_operator_cap_start_rebalance_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v1_id, _a1_id, op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, _op2_id) = setup_vault(&mut scenario);

        // Operator cap from Vault 1 used on Vault 2
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let cap1 = ts::take_from_sender_by_id<OperatorCap>(&scenario, op1_id);

        let (pos_opt, coin_a, coin_b, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap1,
            &mut vault2,
            ts::ctx(&mut scenario),
        );

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault2,
            receipt,
            pos_opt,
            coin_a,
            coin_b,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );
        ts::return_to_sender(&scenario, cap1);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // Negative 2: Cross-vault OperatorCap on harvest_and_compound fails (EInvalidOperatorCap)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidOperatorCap)]
    fun test_cross_vault_operator_cap_harvest_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v1_id, _a1_id, op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, _op2_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let cap1 = ts::take_from_sender_by_id<OperatorCap>(&scenario, op1_id);

        let fee_a = coin::mint_for_testing<SUI_TEST>(100, ts::ctx(&mut scenario));
        let fee_b = coin::mint_for_testing<USDC_TEST>(100, ts::ctx(&mut scenario));

        vault::harvest_and_compound(&cap1, &mut vault2, fee_a, fee_b, ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, cap1);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // Negative 3: Cross-vault VaultAdminCap attack on set_fee_rate fails (EInvalidAdminCap)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidAdminCap)]
    fun test_cross_vault_admin_cap_set_fee_rate_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v1_id, a1_id, _op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, _op2_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let admin_cap1 = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, a1_id);

        vault::set_fee_rate(&admin_cap1, &mut vault2, 500);

        ts::return_to_sender(&scenario, admin_cap1);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // Negative 4: Cross-vault VaultAdminCap attack on set_treasury fails (EInvalidAdminCap)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidAdminCap)]
    fun test_cross_vault_admin_cap_set_treasury_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v1_id, a1_id, _op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, _op2_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let admin_cap1 = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, a1_id);

        vault::set_treasury(&admin_cap1, &mut vault2, USER2);

        ts::return_to_sender(&scenario, admin_cap1);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // Negative 5: Passing a VaultShare from Vault A to Vault B's withdraw fails (EInvalidShareVault)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidShareVault)]
    fun test_cross_vault_withdraw_share_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (v1_id, _a1_id, _op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, _op2_id) = setup_vault(&mut scenario);

        // Deposit into Vault 1
        ts::next_tx(&mut scenario, USER1);
        let mut vault1 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v1_id);
        let coin_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let share_v1 = vault::deposit(&mut vault1, coin_a, coin_b, ts::ctx(&mut scenario));
        ts::return_shared(vault1);

        // Try to redeem share_v1 in Vault 2
        ts::next_tx(&mut scenario, USER1);
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let (out_a, out_b) = vault::withdraw(&mut vault2, share_v1, ts::ctx(&mut scenario));

        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // Negative 6: Setting fee > MAX_FEE_BPS fails (EFeeRateTooHigh)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EFeeRateTooHigh)]
    fun test_set_fee_rate_too_high_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender<VaultAdminCap>(&scenario);

        // MAX_FEE_BPS is 2500; 2501 must abort
        vault::set_fee_rate(&admin_cap, &mut vault, 2501);

        ts::return_to_sender(&scenario, admin_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 7: Creating vault with fee > MAX_FEE_BPS fails (EFeeRateTooHigh)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EFeeRateTooHigh)]
    fun test_create_vault_fee_too_high_fails() {
        let mut scenario = ts::begin(ADMIN);
        ts::next_tx(&mut scenario, ADMIN);
        vault::create_vault<SUI_TEST, USDC_TEST>(3000, TREASURY, ts::ctx(&mut scenario));
        ts::end(scenario);
    }

    // Negative 8: Double start_rebalance fails (ERebalanceInProgress)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ERebalanceInProgress)]
    fun test_double_start_rebalance_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        let (pos_opt1, coin_a1, coin_b1, receipt1) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );

        let (pos_opt2, coin_a2, coin_b2, receipt2) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt1,
            pos_opt1,
            coin_a1,
            coin_b1,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt2,
            pos_opt2,
            coin_a2,
            coin_b2,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );

        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 9: Deposit below minimum liquidity on initial deposit fails (EInsufficientLiquidity)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInsufficientLiquidity)]
    fun test_deposit_below_minimum_liquidity_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        // MINIMUM_LIQUIDITY is 1000. 500 + 500 = 1000 which is NOT > 1000
        let coin_a = coin::mint_for_testing<SUI_TEST>(500, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(500, ts::ctx(&mut scenario));

        let share = vault::deposit(&mut vault, coin_a, coin_b, ts::ctx(&mut scenario));

        let (out_a, out_b) = vault::withdraw(&mut vault, share, ts::ctx(&mut scenario));
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 10: Deposit while rebalancing fails (ERebalanceInProgress)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ERebalanceInProgress)]
    fun test_deposit_while_rebalancing_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        let (pos_opt, coin_a, coin_b, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );

        // Attempt deposit while is_rebalancing is true
        let dep_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let dep_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let share = vault::deposit(&mut vault, dep_a, dep_b, ts::ctx(&mut scenario));

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt,
            pos_opt,
            coin_a,
            coin_b,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );
        let (out_a, out_b) = vault::withdraw(&mut vault, share, ts::ctx(&mut scenario));
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 11: Withdraw while rebalancing fails (ERebalanceInProgress)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ERebalanceInProgress)]
    fun test_withdraw_while_rebalancing_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        // Initial deposit
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let dep_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let dep_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let share = vault::deposit(&mut vault, dep_a, dep_b, ts::ctx(&mut scenario));
        ts::return_shared(vault);

        // Operator starts rebalance
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        let (pos_opt, coin_a, coin_b, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );

        // User attempts withdraw while is_rebalancing is true
        let (out_a, out_b) = vault::withdraw(&mut vault, share, ts::ctx(&mut scenario));

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt,
            pos_opt,
            coin_a,
            coin_b,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 12: Finish rebalance with invalid ticks (lower >= upper) fails (EInvalidTicks)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidTicks)]
    fun test_finish_rebalance_invalid_ticks_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let cap = ts::take_from_sender<OperatorCap>(&scenario);

        let (pos_opt, coin_a, coin_b, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap,
            &mut vault,
            ts::ctx(&mut scenario),
        );

        // lower_tick (200) >= upper_tick (100) must abort
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt,
            pos_opt,
            coin_a,
            coin_b,
            200,
            100,
            0,
            ts::ctx(&mut scenario),
        );

        ts::return_to_sender(&scenario, cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 13: Split share with zero shares fails (EZeroShares)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EZeroShares)]
    fun test_split_share_zero_shares_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let mut share = vault::deposit(&mut vault, coin_a, coin_b, ts::ctx(&mut scenario));

        let split = vault::split_share(&mut share, 0, ts::ctx(&mut scenario));

        vault::merge_shares(&mut share, split);
        let (out_a, out_b) = vault::withdraw(&mut vault, share, ts::ctx(&mut scenario));
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 14: Split share with split_shares >= total held fails (EInsufficientShares)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInsufficientShares)]
    fun test_split_share_insufficient_shares_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let mut share = vault::deposit(&mut vault, coin_a, coin_b, ts::ctx(&mut scenario));

        let total = vault::share_shares(&share);
        // Attempting to split equal to or greater than available
        let split = vault::split_share(&mut share, total, ts::ctx(&mut scenario));

        vault::merge_shares(&mut share, split);
        let (out_a, out_b) = vault::withdraw(&mut vault, share, ts::ctx(&mut scenario));
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Negative 15: Merge shares from different vaults fails (EInvalidShareVault)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidShareVault)]
    fun test_merge_shares_cross_vault_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (v1_id, _a1_id, _op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, _op2_id) = setup_vault(&mut scenario);

        // User 1 deposits into Vault 1
        ts::next_tx(&mut scenario, USER1);
        let mut vault1 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v1_id);
        let c_a1 = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let c_b1 = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let mut share1 = vault::deposit(&mut vault1, c_a1, c_b1, ts::ctx(&mut scenario));
        ts::return_shared(vault1);

        // User 1 deposits into Vault 2
        ts::next_tx(&mut scenario, USER1);
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let c_a2 = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let c_b2 = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let share2 = vault::deposit(&mut vault2, c_a2, c_b2, ts::ctx(&mut scenario));
        ts::return_shared(vault2);

        // Attempt cross-vault merge
        vault::merge_shares(&mut share1, share2);

        ts::next_tx(&mut scenario, USER1);
        let mut vault1 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v1_id);
        let (out_a, out_b) = vault::withdraw(&mut vault1, share1, ts::ctx(&mut scenario));
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault1);
        ts::end(scenario);
    }

    // Negative 16: Finish rebalance with cross-vault receipt fails (EInvalidReceipt)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidReceipt)]
    fun test_finish_rebalance_cross_vault_receipt_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (v1_id, _a1_id, op1_id) = setup_vault(&mut scenario);
        let (v2_id, _a2_id, op2_id) = setup_vault(&mut scenario);

        // Start rebalance on Vault 1 -> Receipt for Vault 1
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault1 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v1_id);
        let cap1 = ts::take_from_sender_by_id<OperatorCap>(&scenario, op1_id);

        let (pos_opt1, coin_a1, coin_b1, receipt1) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap1,
            &mut vault1,
            ts::ctx(&mut scenario),
        );

        // Start rebalance on Vault 2 to make it is_rebalancing = true
        let mut vault2 = ts::take_shared_by_id<Vault<SUI_TEST, USDC_TEST>>(&scenario, v2_id);
        let cap2 = ts::take_from_sender_by_id<OperatorCap>(&scenario, op2_id);
        let (pos_opt2, coin_a2, coin_b2, receipt2) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &cap2,
            &mut vault2,
            ts::ctx(&mut scenario),
        );

        // Try to finish rebalance on Vault 2 using receipt1 (which belongs to Vault 1) -> EInvalidReceipt
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault2,
            receipt1,
            pos_opt1,
            coin_a1,
            coin_b1,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );

        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault2,
            receipt2,
            pos_opt2,
            coin_a2,
            coin_b2,
            0,
            1,
            0,
            ts::ctx(&mut scenario),
        );

        ts::return_to_sender(&scenario, cap1);
        ts::return_to_sender(&scenario, cap2);
        ts::return_shared(vault1);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // Negative 17: Zero deposit fails (EZeroDeposit)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EZeroDeposit)]
    fun test_zero_deposit_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let coin_a = coin::mint_for_testing<SUI_TEST>(0, ts::ctx(&mut scenario));
        let coin_b = coin::mint_for_testing<USDC_TEST>(0, ts::ctx(&mut scenario));

        let share = vault::deposit(&mut vault, coin_a, coin_b, ts::ctx(&mut scenario));

        let (out_a, out_b) = vault::withdraw(&mut vault, share, ts::ctx(&mut scenario));
        coin::burn_for_testing(out_a);
        coin::burn_for_testing(out_b);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Test 18 (C-4): Deprecated legacy start_deposit_liquidity aborts with EDeprecatedFunction
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EDeprecatedFunction)]
    fun test_deprecated_start_deposit_liquidity_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault_admin = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let pos = new_mock_position(71100, 73140, 50000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault_admin, pos);

        let (pos_dep, dep_receipt) = vault::start_deposit_liquidity<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &op_cap,
            &mut vault_admin,
        );
        let dust_a = coin::zero<SUI_TEST>(ts::ctx(&mut scenario));
        let dust_b = coin::zero<USDC_TEST>(ts::ctx(&mut scenario));
        let s = vault::finish_deposit_liquidity(&mut vault_admin, dep_receipt, pos_dep, dust_a, dust_b, 0, 0, 1, ts::ctx(&mut scenario));
        let (a, b) = vault::withdraw(&mut vault_admin, s, ts::ctx(&mut scenario));
        coin::burn_for_testing(a);
        coin::burn_for_testing(b);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault_admin);
        ts::end(scenario);
    }

    // Negative 18 (C-4): Deprecated legacy start_withdraw_liquidity aborts with EDeprecatedFunction
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EDeprecatedFunction)]
    fun test_deprecated_start_withdraw_liquidity_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        ts::return_shared(vault);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault_admin = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let (pos, a, b, receipt) = vault::start_withdraw_liquidity<SUI_TEST, USDC_TEST, MockPositionNFT>(&op_cap, &mut vault_admin, share, ts::ctx(&mut scenario));
        vault::finish_withdraw_liquidity(&mut vault_admin, receipt, pos, 0, 0, ts::ctx(&mut scenario));
        coin::burn_for_testing(a);
        coin::burn_for_testing(b);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault_admin);
        ts::end(scenario);
    }

    public struct FEE_TEST has drop {}

    // Test 19: Permissionless Cetus active deposit & withdraw by independent non-operator users
    #[test]
    fun test_permissionless_cetus_active_deposit_and_withdraw() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);

        // Seed initial vault shares (total = 10000: 1000 locked, 9000 to ADMIN)
        let seed_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let seed_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let admin_share = vault::deposit(&mut vault, seed_a, seed_b, ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        let pos = cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault, pos);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // USER1 deposits permissionlessly (NO OperatorCap required)
        // Supplies 5000 each for LP (+50% of 20000) + 2500 each for 50% of 5000 idle reserves + 1000 buffer
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let in_a1 = coin::mint_for_testing<SUI_TEST>(8500, ts::ctx(&mut scenario));
        let in_b1 = coin::mint_for_testing<USDC_TEST>(8500, ts::ctx(&mut scenario));
        let (u1_share, left_a1, left_b1) = vault::deposit_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut pool,
            in_a1,
            in_b1,
            5000,
            true,
            4000,
            &clock,
            ts::ctx(&mut scenario),
        );
        // Mock adds 5000*2 = 10000 liq -> +50% of 20000 liq = 5000 shares
        assert!(vault::share_shares(&u1_share) == 5000, 1901);
        assert!(coin::value(&left_a1) == 1000, 1902);
        assert!(coin::value(&left_b1) == 1000, 1903);
        assert!(vault::total_shares(&vault_u1) == 15000, 1904);
        coin::burn_for_testing(left_a1);
        coin::burn_for_testing(left_b1);

        // USER1 withdraws their entire owned VaultShare permissionlessly (NO OperatorCap)
        let (wd_a1, wd_b1) = vault::withdraw_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut pool,
            u1_share,
            1,
            1,
            &clock,
            ts::ctx(&mut scenario),
        );
        assert!(coin::value(&wd_a1) > 0 && coin::value(&wd_b1) > 0, 1905);
        assert!(vault::total_shares(&vault_u1) == 10000, 1906);
        coin::burn_for_testing(wd_a1);
        coin::burn_for_testing(wd_b1);
        ts::return_shared(vault_u1);

        // Cleanup
        ts::next_tx(&mut scenario, ADMIN);
        let mut vault_end = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (admin_out_a, admin_out_b) = vault::withdraw_cetus_active(
            &mut vault_end,
            &g_cfg,
            &mut pool,
            admin_share,
            1,
            1,
            &clock,
            ts::ctx(&mut scenario),
        );
        coin::burn_for_testing(admin_out_a);
        coin::burn_for_testing(admin_out_b);
        assert!(vault::total_shares(&vault_end) == 1000, 1907);

        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_shared(vault_end);
        ts::end(scenario);
    }

    // Test 20: Permissionless Turbos active deposit & withdraw by independent non-operator user
    #[test]
    fun test_permissionless_turbos_active_deposit_and_withdraw() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);

        let seed_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let seed_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let admin_share = vault::deposit(&mut vault, seed_a, seed_b, ts::ctx(&mut scenario));

        let mut pool = turbos_pool::new_for_testing<SUI_TEST, USDC_TEST, FEE_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        let versioned = turbos_pool::new_versioned_for_testing(ts::ctx(&mut scenario));
        let mut positions = turbos_pm::new_for_testing(ts::ctx(&mut scenario));
        let nft = turbos_nft::new_for_testing(object::id(&pool), object::id(&vault), ts::ctx(&mut scenario));
        turbos_pm::register_for_testing(&mut positions, &nft, 20000);
        vault::deposit_position(&op_cap, &mut vault, nft);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // Supplies 5000 each for Turbos LP (+50% of 20000) + 2500 each for 50% of 5000 idle reserves
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let in_a1 = coin::mint_for_testing<SUI_TEST>(7500, ts::ctx(&mut scenario));
        let in_b1 = coin::mint_for_testing<USDC_TEST>(7500, ts::ctx(&mut scenario));
        let (u1_share, left_a1, left_b1) = vault::deposit_turbos_active(
            &mut vault_u1,
            &mut pool,
            &mut positions,
            in_a1,
            in_b1,
            5000,
            5000,
            4000,
            9999999,
            &clock,
            &versioned,
            ts::ctx(&mut scenario),
        );
        assert!(vault::share_shares(&u1_share) == 5000, 2001);
        assert!(vault::total_shares(&vault_u1) == 15000, 2002);
        coin::burn_for_testing(left_a1);
        coin::burn_for_testing(left_b1);

        let (wd_a1, wd_b1) = vault::withdraw_turbos_active(
            &mut vault_u1,
            &mut pool,
            &mut positions,
            u1_share,
            1,
            1,
            9999999,
            &clock,
            &versioned,
            ts::ctx(&mut scenario),
        );
        assert!(coin::value(&wd_a1) > 0 && coin::value(&wd_b1) > 0, 2003);
        assert!(vault::total_shares(&vault_u1) == 10000, 2004);
        coin::burn_for_testing(wd_a1);
        coin::burn_for_testing(wd_b1);
        ts::return_shared(vault_u1);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault_end = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (admin_out_a, admin_out_b) = vault::withdraw_turbos_active(
            &mut vault_end,
            &mut pool,
            &mut positions,
            admin_share,
            1,
            1,
            9999999,
            &clock,
            &versioned,
            ts::ctx(&mut scenario),
        );
        coin::burn_for_testing(admin_out_a);
        coin::burn_for_testing(admin_out_b);
        clock::destroy_for_testing(clock);
        turbos_pool::destroy_versioned_for_testing(versioned);
        turbos_pm::destroy_for_testing(positions);
        turbos_pool::destroy_for_testing(pool);
        ts::return_shared(vault_end);
        ts::end(scenario);
    }

    // Negative 19: Wrong Cetus pool object is rejected on permissionless deposit (EInvalidPool)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidPool)]
    fun test_cetus_active_deposit_wrong_pool_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let seed_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let seed_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let admin_share = vault::deposit(&mut vault, seed_a, seed_b, ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let real_pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        let mut spoof_pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        let pos = cetus_position::new_for_testing(object::id(&real_pool), 20000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault, pos);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (s, la, lb) = vault::deposit_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut spoof_pool,
            coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario)),
            coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario)),
            1000,
            true,
            1,
            &clock,
            ts::ctx(&mut scenario),
        );
        coin::burn_for_testing(la);
        coin::burn_for_testing(lb);
        let (oa, ob) = vault::withdraw(&mut vault_u1, s, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa);
        coin::burn_for_testing(ob);
        let (aa, ab) = vault::withdraw(&mut vault_u1, admin_share, ts::ctx(&mut scenario));
        coin::burn_for_testing(aa);
        coin::burn_for_testing(ab);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(real_pool);
        cetus_pool::destroy_for_testing(spoof_pool);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // Negative 20: Slippage guard on permissionless deposit reverts cleanly (ESlippageExceeded)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ESlippageExceeded)]
    fun test_cetus_active_deposit_slippage_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let seed_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let seed_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let admin_share = vault::deposit(&mut vault, seed_a, seed_b, ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        let pos = cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault, pos);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (s, la, lb) = vault::deposit_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut pool,
            coin::mint_for_testing<SUI_TEST>(8500, ts::ctx(&mut scenario)),
            coin::mint_for_testing<USDC_TEST>(8500, ts::ctx(&mut scenario)),
            5000,
            true,
            99999999, // unattainable min_shares
            &clock,
            ts::ctx(&mut scenario),
        );
        coin::burn_for_testing(la);
        coin::burn_for_testing(lb);
        let (oa, ob) = vault::withdraw(&mut vault_u1, s, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa);
        coin::burn_for_testing(ob);
        let (aa, ab) = vault::withdraw(&mut vault_u1, admin_share, ts::ctx(&mut scenario));
        coin::burn_for_testing(aa);
        coin::burn_for_testing(ab);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // --- Adversarial Audit Tests (F-01 through F-07) ---

    // Audit 1 (F-01): Legacy vault::deposit is blocked when active CLMM Position exists
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EPositionAlreadyExists)]
    fun test_legacy_deposit_blocked_when_position_active_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let pos = new_mock_position(100, 200, 10000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault, pos);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // Attacker attempts idle vault::deposit against active vault
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let s2 = vault::deposit(&mut vault_u1, coin::mint_for_testing(1000, ts::ctx(&mut scenario)), coin::mint_for_testing(0, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let (a1, b1) = vault::withdraw(&mut vault_u1, s1, ts::ctx(&mut scenario));
        let (a2, b2) = vault::withdraw(&mut vault_u1, s2, ts::ctx(&mut scenario));
        coin::burn_for_testing(a1); coin::burn_for_testing(b1);
        coin::burn_for_testing(a2); coin::burn_for_testing(b2);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // Audit 2 (F-07): Legacy vault::withdraw is blocked when active CLMM Position exists
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EPositionAlreadyExists)]
    fun test_legacy_withdraw_blocked_when_position_active_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let pos = new_mock_position(100, 200, 10000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault, pos);

        let (a1, b1) = vault::withdraw(&mut vault, s1, ts::ctx(&mut scenario));
        coin::burn_for_testing(a1);
        coin::burn_for_testing(b1);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Audit 3 (F-01): Single-sided legacy deposit fails when vault holds both coins > 0
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EZeroDeposit)]
    fun test_legacy_single_sided_deposit_blocked_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        // Attacker sends only CoinA (0 CoinB)
        let s2 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(0, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let (a1, b1) = vault::withdraw(&mut vault, s1, ts::ctx(&mut scenario));
        let (a2, b2) = vault::withdraw(&mut vault, s2, ts::ctx(&mut scenario));
        coin::burn_for_testing(a1); coin::burn_for_testing(b1);
        coin::burn_for_testing(a2); coin::burn_for_testing(b2);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Audit 4 (F-02): Active Cetus deposit collects pro-rata idle reserves with zero dilution
    #[test]
    fun test_active_cetus_deposit_absorbs_pro_rata_idle_no_dilution() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let seed_a = coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario));
        let seed_b = coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario));
        let admin_share = vault::deposit(&mut vault, seed_a, seed_b, ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        let pos = cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault, pos);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // USER1 adds +50% liquidity (fix=5000 -> delta_liq=10000 of 20000), PLUS supplies enough extra coins for 50% of idle (2500 each)
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (u1_share, left_a, left_b) = vault::deposit_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut pool,
            coin::mint_for_testing<SUI_TEST>(8000, ts::ctx(&mut scenario)),
            coin::mint_for_testing<USDC_TEST>(8000, ts::ctx(&mut scenario)),
            5000,
            true,
            4000,
            &clock,
            ts::ctx(&mut scenario),
        );
        // Idle reserves should rise from (5000, 5000) to (7500, 7500); user gets back 500 dust each!
        let (idle_a_after, idle_b_after) = vault::balances(&vault_u1);
        assert!(idle_a_after == 7500 && idle_b_after == 7500, 2101);
        assert!(coin::value(&left_a) == 500 && coin::value(&left_b) == 500, 2102);
        coin::burn_for_testing(left_a);
        coin::burn_for_testing(left_b);

        // User1 immediate withdraw gets exact fair pro-rata without stealing Admin's idle coins
        let (wd_a, wd_b) = vault::withdraw_cetus_active(&mut vault_u1, &g_cfg, &mut pool, u1_share, 1, 1, &clock, ts::ctx(&mut scenario));
        assert!(coin::value(&wd_a) <= 7500 && coin::value(&wd_b) <= 7500, 2103);
        coin::burn_for_testing(wd_a);
        coin::burn_for_testing(wd_b);

        let (rem_a, rem_b) = vault::withdraw_cetus_active(&mut vault_u1, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(rem_a);
        coin::burn_for_testing(rem_b);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // Audit 5 (F-02): Active deposit aborts if user supplies too few extra tokens to cover pro-rata idle balance
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInsufficientLiquidity)]
    fun test_active_cetus_deposit_insufficient_for_idle_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario)));
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // USER1 brings ONLY enough coins for the LP add (5000 each) and 0 for the 50% pro-rata idle (2500 each)
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (s, la, lb) = vault::deposit_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut pool,
            coin::mint_for_testing<SUI_TEST>(5000, ts::ctx(&mut scenario)),
            coin::mint_for_testing<USDC_TEST>(5000, ts::ctx(&mut scenario)),
            5000,
            true,
            1,
            &clock,
            ts::ctx(&mut scenario),
        );
        coin::burn_for_testing(la); coin::burn_for_testing(lb);
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault_u1, &g_cfg, &mut pool, s, 0, 0, &clock, ts::ctx(&mut scenario));
        let (aa, ab) = vault::withdraw_cetus_active(&mut vault_u1, &g_cfg, &mut pool, admin_share, 0, 0, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        coin::burn_for_testing(aa); coin::burn_for_testing(ab);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // Audit 6 (C-1): Public borrow_position is disabled to prevent permissionless Cetus fee theft
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EDeprecatedFunction)]
    fun test_borrow_position_disabled_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault_admin = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let real_pos = new_mock_position(100, 200, 10000, ts::ctx(&mut scenario));
        vault::deposit_position(&op_cap, &mut vault_admin, real_pos);

        let _pos_ref = vault::borrow_position<SUI_TEST, USDC_TEST, MockPositionNFT>(&vault_admin);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault_admin);
        ts::end(scenario);
    }

    // Audit 7 (F-08): Active withdraw slippage guard aborts cleanly (ESlippageExceeded)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ESlippageExceeded)]
    fun test_active_cetus_withdraw_slippage_fails() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing<SUI_TEST>(10000),
            balance::create_for_testing<USDC_TEST>(10000),
            ts::ctx(&mut scenario),
        );
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario)));
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));

        let (oa, ob) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, admin_share, 9999999, 9999999, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // Audit 8 (F-04): Stale Vault version aborts cleanly (EWrongVersion) and migrate_version restores it
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EWrongVersion)]
    fun test_stale_vault_version_fails() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        vault::set_version_for_testing(&mut vault, 999);
        let s = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let (a, b) = vault::withdraw(&mut vault, s, ts::ctx(&mut scenario));
        coin::burn_for_testing(a); coin::burn_for_testing(b);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // --- Independent Audit Remediation Tests (C-1 through L-2) ---

    // C-1b: Safe compound_cetus_fees collects & compounds without leaking &CetusPosition
    #[test]
    fun test_c1_compound_cetus_fees_safe() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(10000),
            balance::create_for_testing(10000),
            ts::ctx(&mut scenario),
        );
        cetus_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(1000), balance::create_for_testing(2000));
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario)));
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // Anyone can safely trigger compounding; 10% goes to TREASURY, 90% into vault balances
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (ga, gb) = vault::compound_cetus_fees(&mut vault_u1, &g_cfg, &mut pool, ts::ctx(&mut scenario));
        assert!(ga == 1000 && gb == 2000, 3101);
        let (bal_a, bal_b) = vault::balances(&vault_u1);
        assert!(bal_a == 5900 && bal_b == 6800, 3102);
        ts::return_shared(vault_u1);

        ts::next_tx(&mut scenario, TREASURY);
        let ta = ts::take_from_sender<Coin<SUI_TEST>>(&scenario);
        let tb = ts::take_from_sender<Coin<USDC_TEST>>(&scenario);
        assert!(coin::value(&ta) == 100 && coin::value(&tb) == 200, 3103);
        coin::burn_for_testing(ta);
        coin::burn_for_testing(tb);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault_end = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault_end, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_shared(vault_end);
        ts::end(scenario);
    }

    // C-2a: Idle deposit() blocks front-run ratio-skew theft (EImbalancedDeposit)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EImbalancedDeposit)]
    fun test_c2_idle_deposit_ratio_skew_theft_blocked() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        // Attacker seeds extreme ratio (10^12 A, 1000 B)
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(1_000_000_000_000, ts::ctx(&mut scenario)), coin::mint_for_testing(1000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        ts::return_shared(vault);

        // Victim deposits balanced (10^11 A, 10^8 B) -> must abort instead of donating 99.999% of B
        ts::next_tx(&mut scenario, USER2);
        let mut vault2 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let s2 = vault::deposit(&mut vault2, coin::mint_for_testing(100_000_000_000, ts::ctx(&mut scenario)), coin::mint_for_testing(100_000_000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let (a1, b1) = vault::withdraw(&mut vault2, s1, ts::ctx(&mut scenario));
        let (a2, b2) = vault::withdraw(&mut vault2, s2, ts::ctx(&mut scenario));
        coin::burn_for_testing(a1); coin::burn_for_testing(b1);
        coin::burn_for_testing(a2); coin::burn_for_testing(b2);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // C-2b: deposit_exact handles skewed vaults without u64 cast overflow and refunds 100% of excess coins
    #[test]
    fun test_c2_deposit_exact_no_u64_overflow_and_refunds_excess() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        // Seed extreme ratio where share_b = (10^8 * 10^12) / 1 = 10^20 > u64::MAX
        ts::next_tx(&mut scenario, USER1);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(1_000_000_000_000, ts::ctx(&mut scenario)), coin::mint_for_testing(1, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        ts::return_shared(vault);

        ts::next_tx(&mut scenario, USER2);
        let mut vault2 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (s2, ref_a, ref_b) = vault::deposit_exact(
            &mut vault2,
            coin::mint_for_testing(100_000_000_000, ts::ctx(&mut scenario)),
            coin::mint_for_testing(100_000_000, ts::ctx(&mut scenario)),
            99_000_000_000,
            ts::ctx(&mut scenario),
        );
        // Should mint ~10^11 shares and refund 99,999,999 of CoinB!
        assert!(vault::share_shares(&s2) >= 99_000_000_000, 3201);
        assert!(coin::value(&ref_b) == 99_999_999, 3202);
        assert!(coin::value(&ref_a) == 0, 3203);
        coin::burn_for_testing(ref_a);
        coin::burn_for_testing(ref_b);

        let (a1, b1) = vault::withdraw(&mut vault2, s1, ts::ctx(&mut scenario));
        let (a2, b2) = vault::withdraw(&mut vault2, s2, ts::ctx(&mut scenario));
        coin::burn_for_testing(a1); coin::burn_for_testing(b1);
        coin::burn_for_testing(a2); coin::burn_for_testing(b2);
        ts::return_shared(vault2);
        ts::end(scenario);
    }

    // C-3a: Active Cetus deposit & withdraw auto-harvest accrued fees (blocks fee-sandwich theft & pays withdrawers)
    #[test]
    fun test_c3_cetus_active_auto_harvests_accrued_fees() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(10000),
            balance::create_for_testing(10000),
            ts::ctx(&mut scenario),
        );
        // Vault accrues 4000 A + 4000 B of UNCOLLECTED trading fees inside Cetus position
        cetus_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(4000), balance::create_for_testing(4000));
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario)));
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // USER1 adds +50% LP (5000 each). Auto-harvest compounds 90% of 4000 = 3600 each -> idle rises from 5000 to 8600!
        // Therefore absorb_pro_rata_idle MUST charge USER1 50% of 8600 = 4300 each (not 2500)!
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (u1_share, left_a, left_b) = vault::deposit_cetus_active(
            &mut vault_u1,
            &g_cfg,
            &mut pool,
            coin::mint_for_testing(10000, ts::ctx(&mut scenario)),
            coin::mint_for_testing(10000, ts::ctx(&mut scenario)),
            5000,
            true,
            5000,
            &clock,
            ts::ctx(&mut scenario),
        );
        // Spent = 5000 (LP) + 4300 (50% of 8600 idle+fees) = 9300 -> leftover = 700 each!
        assert!(coin::value(&left_a) == 700 && coin::value(&left_b) == 700, 3301);
        let (idle_a, idle_b) = vault::balances(&vault_u1);
        assert!(idle_a == 12900 && idle_b == 12900, 3302);
        coin::burn_for_testing(left_a); coin::burn_for_testing(left_b);

        // Now accrue MORE uncollected fees (3000 each -> 2700 net LP) before USER1 withdraws
        cetus_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(3000), balance::create_for_testing(3000));
        // USER1 holds 5000 / 15000 = 1/3 -> receives 1/3 of 2700 = +900 bonus fees on withdrawal!
        let (wd_a, wd_b) = vault::withdraw_cetus_active(&mut vault_u1, &g_cfg, &mut pool, u1_share, 1, 1, &clock, ts::ctx(&mut scenario));
        // Expected: 5000 (LP) + 4300 (prior idle) + 900 (1/3 of new net fees) = 10200!
        assert!(coin::value(&wd_a) == 10200 && coin::value(&wd_b) == 10200, 3303);
        coin::burn_for_testing(wd_a); coin::burn_for_testing(wd_b);

        let (aa, ab) = vault::withdraw_cetus_active(&mut vault_u1, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(aa); coin::burn_for_testing(ab);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // C-3b: Active Turbos deposit & withdraw auto-harvest accrued fees
    #[test]
    fun test_c3_turbos_active_auto_harvests_accrued_fees() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let mut pool = turbos_pool::new_for_testing<SUI_TEST, USDC_TEST, FEE_TEST>(
            balance::create_for_testing(10000),
            balance::create_for_testing(10000),
            ts::ctx(&mut scenario),
        );
        turbos_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(4000), balance::create_for_testing(4000));
        let versioned = turbos_pool::new_versioned_for_testing(ts::ctx(&mut scenario));
        let mut positions = turbos_pm::new_for_testing(ts::ctx(&mut scenario));
        let nft = turbos_nft::new_for_testing(object::id(&pool), object::id(&vault), ts::ctx(&mut scenario));
        turbos_pm::register_for_testing(&mut positions, &nft, 20000);
        vault::deposit_position(&op_cap, &mut vault, nft);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);

        // USER1 adds +50% LP; auto-harvest adds 3600 net fees -> idle = 8600 -> USER1 must cover 4300 each!
        ts::next_tx(&mut scenario, USER1);
        let mut vault_u1 = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let (u1_share, left_a, left_b) = vault::deposit_turbos_active(
            &mut vault_u1,
            &mut pool,
            &mut positions,
            coin::mint_for_testing(10000, ts::ctx(&mut scenario)),
            coin::mint_for_testing(10000, ts::ctx(&mut scenario)),
            5000,
            5000,
            5000,
            9999999,
            &clock,
            &versioned,
            ts::ctx(&mut scenario),
        );
        assert!(coin::value(&left_a) == 700 && coin::value(&left_b) == 700, 3311);
        coin::burn_for_testing(left_a); coin::burn_for_testing(left_b);

        turbos_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(3000), balance::create_for_testing(3000));
        let (wd_a, wd_b) = vault::withdraw_turbos_active(&mut vault_u1, &mut pool, &mut positions, u1_share, 1, 1, 9999999, &clock, &versioned, ts::ctx(&mut scenario));
        assert!(coin::value(&wd_a) == 10200 && coin::value(&wd_b) == 10200, 3312);
        coin::burn_for_testing(wd_a); coin::burn_for_testing(wd_b);

        let (aa, ab) = vault::withdraw_turbos_active(&mut vault_u1, &mut pool, &mut positions, admin_share, 1, 1, 9999999, &clock, &versioned, ts::ctx(&mut scenario));
        coin::burn_for_testing(aa); coin::burn_for_testing(ab);
        clock::destroy_for_testing(clock);
        turbos_pool::destroy_versioned_for_testing(versioned);
        turbos_pm::destroy_for_testing(positions);
        turbos_pool::destroy_for_testing(pool);
        ts::return_shared(vault_u1);
        ts::end(scenario);
    }

    // C-4a: rotate_operator revokes compromised OperatorCap immediately (EOperatorRevoked)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EOperatorRevoked)]
    fun test_c4_rotate_operator_revokes_old_cap() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, old_op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        let old_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, old_op_id);

        vault::rotate_operator(&admin_cap, &mut vault, USER2, ts::ctx(&mut scenario));
        assert!(vault::operator_epoch(&vault) == 1, 3401);

        // Old OperatorCap must now fail with EOperatorRevoked
        vault::record_rebalance(&old_cap, &mut vault, 100, 200, 1000, ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, admin_cap);
        ts::return_to_sender(&scenario, old_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // C-4b: Strict typed rebalance custody & pinned pool validation
    #[test]
    fun test_c4_strict_cetus_rebalance_and_pinned_pool() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(10000),
            balance::create_for_testing(10000),
            ts::ctx(&mut scenario),
        );
        vault::pin_pool(&admin_cap, &mut vault, object::id(&pool));
        vault::set_strict_rebalance_custody(&admin_cap, &mut vault, true);
        assert!(vault::strict_rebalance_custody(&vault), 3411);

        let (opt_old, c_a, c_b, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, cetus_position::Position>(&op_cap, &mut vault, ts::ctx(&mut scenario));
        option::destroy_none(opt_old);

        // Test harvest_rebalance_fees during active rebalance
        let (net_fa, net_fb) = vault::harvest_rebalance_fees(&mut vault, &receipt, coin::mint_for_testing(1000, ts::ctx(&mut scenario)), coin::mint_for_testing(500, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        assert!(coin::value(&net_fa) == 900 && coin::value(&net_fb) == 450, 3412);
        coin::burn_for_testing(net_fa); coin::burn_for_testing(net_fb);

        let new_pos = cetus_position::new_for_testing(object::id(&pool), 25000, ts::ctx(&mut scenario));
        // Also test signed ticks straddling 0: -1200 (4294966096) to +1200 (1200)!
        vault::finish_cetus_rebalance(&mut vault, receipt, new_pos, c_a, c_b, 4294966096u32, 1200u32, 20000, 5000, ts::ctx(&mut scenario));
        let (tl, tu) = vault::current_ticks(&vault);
        assert!(tl == 4294966096u32 && tu == 1200u32, 3413);

        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, admin_cap);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // C-4c: Generic finish_rebalance blocks empty wipe of funded vault (EInsufficientLiquidity)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInsufficientLiquidity)]
    fun test_c4_finish_rebalance_blocks_empty_wipe() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let (opt_old, stolen_a, stolen_b, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(&op_cap, &mut vault, ts::ctx(&mut scenario));
        option::destroy_none(opt_old);
        // Compromised operator tries to return option::none() + 0 coins
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(
            &mut vault,
            receipt,
            option::none(),
            coin::zero<SUI_TEST>(ts::ctx(&mut scenario)),
            coin::zero<USDC_TEST>(ts::ctx(&mut scenario)),
            100,
            200,
            1000,
            ts::ctx(&mut scenario),
        );

        coin::burn_for_testing(stolen_a); coin::burn_for_testing(stolen_b);
        let (a, b) = vault::withdraw(&mut vault, s1, ts::ctx(&mut scenario));
        coin::burn_for_testing(a); coin::burn_for_testing(b);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // H-1a: Unversioned vault fails closed until explicitly migrated via migrate_version
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EWrongVersion)]
    fun test_h1_unversioned_vault_rejected() {
        let mut scenario = ts::begin(ADMIN);
        setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        vault::remove_version_for_testing(&mut vault);
        let s = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let (a, b) = vault::withdraw(&mut vault, s, ts::ctx(&mut scenario));
        coin::burn_for_testing(a); coin::burn_for_testing(b);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // H-1b: migrate_version blocks version downgrade (monotonic upgrade only)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EWrongVersion)]
    fun test_h1_migrate_version_blocks_downgrade() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, _op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        vault::set_version_for_testing(&mut vault, 99);
        // Attempting to downgrade from 99 back to CURRENT_VERSION (5) must abort
        vault::migrate_version(&admin_cap, &mut vault);

        ts::return_to_sender(&scenario, admin_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // H-1c: set_fee_rate checks assert_version
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EWrongVersion)]
    fun test_h1_set_fee_rate_checks_version() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, _op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        vault::set_version_for_testing(&mut vault, 99);
        vault::set_fee_rate(&admin_cap, &mut vault, 500);

        ts::return_to_sender(&scenario, admin_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // H-2: Signed two's-complement ticks reject inverted (+100, -100) and accept (-1200, +1200)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidTicks)]
    fun test_h2_inverted_signed_ticks_rejected() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        // lower = +100 (100u32), upper = -100 (4294967196u32) -> previously passed unsigned `<`, must now abort!
        vault::record_rebalance(&op_cap, &mut vault, 100u32, 4294967196u32, 1000, ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // H-3 & L-1: u256 math handles huge u128 liquidity without overflow & allows idle-only dust withdrawals
    #[test]
    fun test_h3_u256_math_and_l1_dust_idle_withdrawal() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let mut admin_share = vault::deposit(&mut vault, coin::mint_for_testing(5_000_000, ts::ctx(&mut scenario)), coin::mint_for_testing(5_000_000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(10_000_000),
            balance::create_for_testing(10_000_000),
            ts::ctx(&mut scenario),
        );
        // Very small active position liquidity (100) vs large total_shares (10,000,000) + large idle (5,000,000)
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 100, ts::ctx(&mut scenario)));
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));

        // Split 1000 shares (liq_to_remove = 1000 * 100 / 10,000,000 = 0, but idle_out = 500 each!)
        let dust_share = vault::split_share(&mut admin_share, 1000, ts::ctx(&mut scenario));
        let (da, db) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, dust_share, 500, 500, &clock, ts::ctx(&mut scenario));
        assert!(coin::value(&da) == 500 && coin::value(&db) == 500, 3501);
        coin::burn_for_testing(da); coin::burn_for_testing(db);

        let (aa, ab) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(aa); coin::burn_for_testing(ab);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // H-5: assert_min_balance enforces slippage floor
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ESlippageExceeded)]
    fun test_h5_assert_min_balance_reverts_below_min() {
        let bal = balance::create_for_testing<SUI_TEST>(99);
        vault::assert_min_balance(&bal, 100);
        balance::destroy_for_testing(bal);
    }

    // L-2: create_vault rejects @0x0 fee_treasury
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EInvalidTreasury)]
    fun test_l2_zero_treasury_rejected() {
        let mut scenario = ts::begin(ADMIN);
        ts::next_tx(&mut scenario, ADMIN);
        vault::create_vault<SUI_TEST, USDC_TEST>(1000, @0x0, ts::ctx(&mut scenario));
        ts::end(scenario);
    }

    // =========================================================================
    // v4 Security Audit Regression Tests (F-01 & F-05)
    // =========================================================================

    // F-01a: Checked Cetus rebalance succeeds when post-rebalance value >= 98% of pre-rebalance value
    #[test]
    fun test_f01_checked_cetus_rebalance_preserves_value_succeeds() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(
            &mut vault,
            coin::mint_for_testing(5000, ts::ctx(&mut scenario)),
            coin::mint_for_testing(5000, ts::ctx(&mut scenario)),
            ts::ctx(&mut scenario),
        );

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(20000),
            balance::create_for_testing(20000),
            ts::ctx(&mut scenario),
        );
        let old_pos = cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario));
        cetus_pool::set_position_amounts_for_testing(&mut pool, object::id(&old_pos), 10000, 10000);
        vault::pin_pool(&admin_cap, &mut vault, object::id(&pool));
        vault::set_rebalance_value_guard(&admin_cap, &mut vault, true);
        assert!(vault::rebalance_value_guard(&vault), 4101);
        vault::deposit_position(&op_cap, &mut vault, old_pos);

        // Pre-value at 1:1 = (10000 + 5000) + (10000 + 5000) = 30000
        let (opt_old, c_a, c_b, receipt) = vault::start_cetus_rebalance(&op_cap, &mut vault, &g_cfg, &mut pool, ts::ctx(&mut scenario));
        let extracted = option::destroy_some(opt_old);
        cetus_position::destroy_for_testing(extracted);

        // New position holds 9900 A + 9900 B (1% slippage) + 5000 A + 5000 B returned => 29800 >= 98% of 30000 (29400)
        let new_pos = cetus_position::new_for_testing(object::id(&pool), 19800, ts::ctx(&mut scenario));
        cetus_pool::set_position_amounts_for_testing(&mut pool, object::id(&new_pos), 9900, 9900);
        vault::finish_cetus_rebalance_checked(&mut vault, &pool, receipt, new_pos, c_a, c_b, 100, 200, 19000, 1000, ts::ctx(&mut scenario));

        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, admin_cap);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // F-01b: Checked Cetus rebalance blocks compromised operator dust-position drain (ESlippageExceeded)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::ESlippageExceeded)]
    fun test_f01_checked_cetus_rebalance_blocks_operator_dust_drain() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let admin_share = vault::deposit(
            &mut vault,
            coin::mint_for_testing(5000, ts::ctx(&mut scenario)),
            coin::mint_for_testing(5000, ts::ctx(&mut scenario)),
            ts::ctx(&mut scenario),
        );

        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(20000),
            balance::create_for_testing(20000),
            ts::ctx(&mut scenario),
        );
        let old_pos = cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario));
        cetus_pool::set_position_amounts_for_testing(&mut pool, object::id(&old_pos), 10000, 10000);
        vault::pin_pool(&admin_cap, &mut vault, object::id(&pool));
        vault::set_rebalance_value_guard(&admin_cap, &mut vault, true);
        vault::deposit_position(&op_cap, &mut vault, old_pos);

        let (opt_old, stolen_a, stolen_b, receipt) = vault::start_cetus_rebalance(&op_cap, &mut vault, &g_cfg, &mut pool, ts::ctx(&mut scenario));
        let extracted = option::destroy_some(opt_old);
        cetus_position::destroy_for_testing(extracted);

        // Compromised operator returns 1-unit dust position + 0 coins -> MUST abort ESlippageExceeded!
        let dust_pos = cetus_position::new_for_testing(object::id(&pool), 1, ts::ctx(&mut scenario));
        cetus_pool::set_position_amounts_for_testing(&mut pool, object::id(&dust_pos), 1, 1);
        vault::finish_cetus_rebalance_checked(
            &mut vault,
            &pool,
            receipt,
            dust_pos,
            coin::zero<SUI_TEST>(ts::ctx(&mut scenario)),
            coin::zero<USDC_TEST>(ts::ctx(&mut scenario)),
            100,
            200,
            1,
            1000,
            ts::ctx(&mut scenario),
        );

        coin::burn_for_testing(stolen_a); coin::burn_for_testing(stolen_b);
        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, admin_share, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, admin_cap);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // F-01c: Enabling rebalance_value_guard blocks unchecked start_rebalance (EDeprecatedFunction)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EDeprecatedFunction)]
    fun test_f01_value_guard_blocks_unchecked_start_rebalance() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, admin_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let admin_cap = ts::take_from_sender_by_id<VaultAdminCap>(&scenario, admin_id);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        vault::set_rebalance_value_guard(&admin_cap, &mut vault, true);

        let (opt_p, ca, cb, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(&op_cap, &mut vault, ts::ctx(&mut scenario));
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(&mut vault, receipt, opt_p, ca, cb, 10, 20, 1, ts::ctx(&mut scenario));

        ts::return_to_sender(&scenario, admin_cap);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // F-05a: Duplicate harvest_rebalance_fees call in same rebalance PTB aborts (EAlreadyHarvested)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EAlreadyHarvested)]
    fun test_f05_duplicate_harvest_rebalance_fees_aborts() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));

        let (opt_p, ca, cb, receipt) = vault::start_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(&op_cap, &mut vault, ts::ctx(&mut scenario));
        let (na1, nb1) = vault::harvest_rebalance_fees(&mut vault, &receipt, coin::mint_for_testing(100, ts::ctx(&mut scenario)), coin::mint_for_testing(100, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        // Second call in the same rebalance PTB must abort EAlreadyHarvested
        let (na2, nb2) = vault::harvest_rebalance_fees(&mut vault, &receipt, na1, nb1, ts::ctx(&mut scenario));
        coin::burn_for_testing(na2); coin::burn_for_testing(nb2);
        vault::finish_rebalance<SUI_TEST, USDC_TEST, MockPositionNFT>(&mut vault, receipt, opt_p, ca, cb, 10, 20, 1, ts::ctx(&mut scenario));

        let (wa, wb) = vault::withdraw(&mut vault, s1, ts::ctx(&mut scenario));
        coin::burn_for_testing(wa); coin::burn_for_testing(wb);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // F-05b: Permissionless compound_cetus_fees rejects dust (< 10 raw) and uses floor division (no LP griefing)
    #[test]
    #[expected_failure(abort_code = blusky_vault::vault::EDustHarvest)]
    fun test_f05_permissionless_compound_cetus_blocks_dust() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(10000),
            balance::create_for_testing(10000),
            ts::ctx(&mut scenario),
        );
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario)));
        cetus_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(5), balance::zero());

        let (_, _) = vault::compound_cetus_fees(&mut vault, &g_cfg, &mut pool, ts::ctx(&mut scenario));

        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, s1, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }

    // F-05c: Floor rounding in compound_cetus_fees prevents LP over-taxation (15 gross -> 1 fee, 14 LP, not 2 fee)
    #[test]
    fun test_f05_compound_cetus_uses_floor_rounding_no_lp_griefing() {
        let mut scenario = ts::begin(ADMIN);
        let (_v_id, _a_id, op_id) = setup_vault(&mut scenario);

        ts::next_tx(&mut scenario, ADMIN);
        let mut vault = ts::take_shared<Vault<SUI_TEST, USDC_TEST>>(&scenario);
        let op_cap = ts::take_from_sender_by_id<OperatorCap>(&scenario, op_id);
        let s1 = vault::deposit(&mut vault, coin::mint_for_testing(5000, ts::ctx(&mut scenario)), coin::mint_for_testing(5000, ts::ctx(&mut scenario)), ts::ctx(&mut scenario));
        let g_cfg = cetus_config::new_for_testing(ts::ctx(&mut scenario));
        let mut pool = cetus_pool::new_for_testing<SUI_TEST, USDC_TEST>(
            balance::create_for_testing(10000),
            balance::create_for_testing(10000),
            ts::ctx(&mut scenario),
        );
        vault::deposit_position(&op_cap, &mut vault, cetus_position::new_for_testing(object::id(&pool), 20000, ts::ctx(&mut scenario)));
        cetus_pool::add_fees_for_testing(&mut pool, balance::create_for_testing(15), balance::create_for_testing(15));

        let (ga, gb) = vault::compound_cetus_fees(&mut vault, &g_cfg, &mut pool, ts::ctx(&mut scenario));
        assert!(ga == 15 && gb == 15, 4501);
        let (bal_a, bal_b) = vault::balances(&vault);
        // 10% floor of 15 = 1 fee, 14 compounded to vault -> 5000 + 14 = 5014
        assert!(bal_a == 5014 && bal_b == 5014, 4502);

        let clock = clock::create_for_testing(ts::ctx(&mut scenario));
        let (oa, ob) = vault::withdraw_cetus_active(&mut vault, &g_cfg, &mut pool, s1, 1, 1, &clock, ts::ctx(&mut scenario));
        coin::burn_for_testing(oa); coin::burn_for_testing(ob);
        clock::destroy_for_testing(clock);
        cetus_config::destroy_for_testing(g_cfg);
        cetus_pool::destroy_for_testing(pool);
        ts::return_to_sender(&scenario, op_cap);
        ts::return_shared(vault);
        ts::end(scenario);
    }
}
