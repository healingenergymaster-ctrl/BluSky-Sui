// move_dn/sources/dn_core.move
// BluSky-Sui DEX-Agnostic Delta-Neutral Core Engine (NAVI Protocol + Oracle NAV + Share Accounting)
// Designed so both `dn_cetus` (Phase 1) and `dn_turbos` (Phase 2) share one audited core.

module blusky_dn_vault::dn_core {
    use std::ascii::String;
    use sui::balance::{Self, Balance};
    use sui::clock::{Self, Clock};
    use sui::coin::{Self, Coin};
    use sui::dynamic_field as df;
    use sui::event;
    use sui_system::sui_system::SuiSystemState;
    use oracle::oracle::{Self as navi_oracle, PriceOracle as NaviPriceOracle};
    use lending_core::account::{Self as navi_account, AccountCap as NaviAccountCap};
    use lending_core::incentive_v2::Incentive as NaviIncentiveV2;
    use lending_core::incentive_v3::{Self as navi_inc_v3, Incentive as NaviIncentiveV3, RewardFund as NaviRewardFund};
    use lending_core::lending as navi_lending;
    use lending_core::logic as navi_logic;
    use lending_core::pool::{Self as navi_pool, Pool as NaviPool};
    use lending_core::storage::Storage as NaviStorage;

    // --- Error Codes ---
    const EWrongVersion: u64 = 100;
    const EVaultPaused: u64 = 101;
    const EInvalidAdminCap: u64 = 102;
    const EInvalidOperatorCap: u64 = 103;
    const EOperatorRevoked: u64 = 104;
    const EInvalidShareVault: u64 = 105;
    const EInsufficientShares: u64 = 106;
    const EZeroShares: u64 = 107;
    const EZeroAmount: u64 = 108;
    const EDepositTooSmall: u64 = 109;
    const ETvlCapExceeded: u64 = 110;
    const EInvalidNaviObject: u64 = 111;
    const EOraclePriceStale: u64 = 112;
    const ESpotOracleDivergence: u64 = 113;
    const EHealthFactorTooLow: u64 = 114;
    const EHealthFactorNotCritical: u64 = 115;
    const EHealthFactorDidNotImprove: u64 = 116;
    const EVaultInsolvent: u64 = 117;
    const EOperatorNavDropExceeded: u64 = 118;
    const ESlippageExceeded: u64 = 119;
    const EInvalidConfig: u64 = 120;
    const EFeeRateTooHigh: u64 = 121;
    const EInvalidTreasury: u64 = 122;
    const EMathOverflow: u64 = 123;
    const EInvalidDecimals: u64 = 124;
    const ECooldownActive: u64 = 125;
    const EDustHarvest: u64 = 126;
    const EUnauthorizedSender: u64 = 127;

    // --- Protocol Constants ---
    const CURRENT_VERSION: u64 = 6;
    const RAY: u256 = 1_000_000_000_000_000_000_000_000_000; // 1e27 (NAVI Health Factor scale)
    const E18: u256 = 1_000_000_000_000_000_000;
    const BPS_DENOM: u256 = 10_000;
    const U64_MAX_U256: u256 = 18_446_744_073_709_551_615;

    /// Minimum liquidity permanently burned on first deposit (defeats ERC-4626 inflation attack)
    const MINIMUM_LIQUIDITY: u64 = 1_000;
    /// Hard safety floor for min_health_factor_ray (1.30)
    const HARD_MIN_HF_RAY: u256 = 1_300_000_000_000_000_000_000_000_000;
    /// Hard safety bounds for emergency_hf_threshold_ray (1.10 .. 1.45)
    const MIN_EMERGENCY_HF_RAY: u256 = 1_100_000_000_000_000_000_000_000_000;
    const MAX_EMERGENCY_HF_RAY: u256 = 1_450_000_000_000_000_000_000_000_000;
    /// Default risk parameters
    const DEFAULT_TARGET_LTV_BPS: u64 = 5_000; // 50% LTV -> ~1.70 HF with USDC 85% liq threshold
    const DEFAULT_MIN_HF_RAY: u256 = 1_500_000_000_000_000_000_000_000_000; // 1.50
    const DEFAULT_EMERGENCY_HF_RAY: u256 = 1_250_000_000_000_000_000_000_000_000; // 1.25
    const DEFAULT_MAX_SPOT_ORACLE_DIFF_BPS: u64 = 150; // 1.50%
    const DEFAULT_MAX_OPERATOR_NAV_DROP_BPS: u64 = 50; // 0.50%
    const MAX_PERFORMANCE_FEE_BPS: u64 = 2_500; // 25.0%
    const MAX_OPERATOR_NAV_DROP_CAP_BPS: u64 = 200; // 2.0% hard admin ceiling
    const MAX_SPOT_ORACLE_DIFF_CAP_BPS: u64 = 500; // 5.0% hard admin ceiling
    /// Default on-chain cooldown between operator `rehedge_delta` / `rebalance_range` calls (60s)
    const DEFAULT_OPERATOR_COOLDOWN_MS: u64 = 60_000;
    const MAX_OPERATOR_COOLDOWN_MS: u64 = 86_400_000; // 24h hard admin ceiling
    /// Emergency spot-vs-oracle max divergence floor (2.50%)
    const DEFAULT_EMERGENCY_MAX_SPOT_ORACLE_DIFF_BPS: u64 = 250;
    /// Max oracle-anchored swap slippage ceiling for operator swaps (1.00%)
    const MAX_OPERATOR_SWAP_LIMIT_BPS: u64 = 100;
    /// Minimum gross harvest required for permissionless `harvest_and_supply_fees` (defeats dust fee-dodging)
    const MIN_PERMISSIONLESS_HARVEST_RAW: u64 = 100;

    // --- Upgrade-Safe Dynamic Field Keys (Stored on Vault UID) ---
    public struct LastOperatorActionMsKey has copy, drop, store {}
    public struct MinOperatorCooldownMsKey has copy, drop, store {}
    public struct AccessRestrictedKey has copy, drop, store {}
    public struct AllowedAddressKey has copy, drop, store { addr: address }

    // --- Events ---
    public struct AccessRestrictionUpdatedEvent has copy, drop {
        vault_id: ID,
        restricted: bool,
    }

    public struct AllowedAddressUpdatedEvent has copy, drop {
        vault_id: ID,
        addr: address,
        allowed: bool,
    }

    public struct ProtocolFeeClaimedEvent has copy, drop {
        vault_id: ID,
        treasury: address,
        quote_amount: u64,
        base_amount: u64,
    }

    public struct YieldDonatedEvent has copy, drop {
        vault_id: ID,
        donor: address,
        quote_amount: u64,
    }

    public struct OperatorRotatedEvent has copy, drop {
        vault_id: ID,
        new_operator: address,
        new_epoch: u64,
    }

    public struct VaultConfigUpdatedEvent has copy, drop {
        vault_id: ID,
        target_ltv_bps: u64,
        min_health_factor_ray: u256,
        emergency_hf_threshold_ray: u256,
        max_oracle_spot_diff_bps: u64,
        max_operator_nav_drop_bps: u64,
        max_tvl_quote: u64,
        paused: bool,
    }

    // --- Shared Capability & Share Objects ---

    public struct DnAdminCap has key, store {
        id: UID,
        vault_id: ID,
    }

    public struct DnOperatorCap has key, store {
        id: UID,
        vault_id: ID,
        epoch: u64,
    }

    public struct DnVaultShare<phantom QuoteCoin, phantom BaseCoin> has key, store {
        id: UID,
        vault_id: ID,
        shares: u64,
    }

    /// Snapshot of vault NAV and NAVI state at a point in time (all USD values in USD-9: 1e9 = $1.00)
    public struct NavSnapshot has copy, drop {
        nav_usd9: u256,
        gross_assets_usd9: u256,
        navi_coll_quote_raw: u64,
        navi_debt_base_raw: u64,
        navi_coll_usd9: u256,
        navi_debt_usd9: u256,
        lp_quote_usd9: u256,
        lp_base_usd9: u256,
        idle_quote_usd9: u256,
        idle_base_usd9: u256,
        health_factor_ray: u256,
        quote_price: u256,
        quote_price_dec: u8,
        base_price: u256,
        base_price_dec: u8,
    }

    /// Embedded DEX-agnostic delta-neutral core state (owned by DnCetusVault or DnTurbosVault)
    public struct DnCoreState<phantom QuoteCoin, phantom BaseCoin> has store {
        version: u64,
        vault_id: ID,
        navi_account_cap: NaviAccountCap,
        navi_storage_id: ID,
        navi_price_oracle_id: ID,
        navi_quote_pool_id: ID,
        navi_base_pool_id: ID,
        quote_asset_id: u8,
        base_asset_id: u8,
        quote_oracle_id: u8,
        base_oracle_id: u8,
        quote_decimals: u8,
        base_decimals: u8,
        total_shares: u64,
        idle_quote: Balance<QuoteCoin>,
        idle_base: Balance<BaseCoin>,
        accrued_fee_quote: Balance<QuoteCoin>,
        accrued_fee_base: Balance<BaseCoin>,
        target_ltv_bps: u64,
        min_health_factor_ray: u256,
        emergency_hf_threshold_ray: u256,
        max_oracle_spot_diff_bps: u64,
        max_operator_nav_drop_bps: u64,
        max_tvl_quote: u64,
        performance_fee_bps: u64,
        fee_treasury: address,
        operator_epoch: u64,
        paused: bool,
    }

    // =========================================================================
    // Constructor & Cap Creation (Package-only, invoked by DEX vault modules)
    // =========================================================================

    public(package) fun new_core_state<QuoteCoin, BaseCoin>(
        vault_id: ID,
        navi_storage_id: ID,
        navi_price_oracle_id: ID,
        navi_quote_pool_id: ID,
        navi_base_pool_id: ID,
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
    ): (DnCoreState<QuoteCoin, BaseCoin>, DnAdminCap, DnOperatorCap) {
        assert!(quote_decimals <= 9 && base_decimals <= 9, EInvalidDecimals);
        assert!(performance_fee_bps <= MAX_PERFORMANCE_FEE_BPS, EFeeRateTooHigh);
        assert!(fee_treasury != @0x0, EInvalidTreasury);
        assert!(max_tvl_quote > 0, EInvalidConfig);

        let navi_account_cap = navi_lending::create_account(ctx);
        let core = DnCoreState<QuoteCoin, BaseCoin> {
            version: CURRENT_VERSION,
            vault_id,
            navi_account_cap,
            navi_storage_id,
            navi_price_oracle_id,
            navi_quote_pool_id,
            navi_base_pool_id,
            quote_asset_id,
            base_asset_id,
            quote_oracle_id,
            base_oracle_id,
            quote_decimals,
            base_decimals,
            total_shares: 0,
            idle_quote: balance::zero<QuoteCoin>(),
            idle_base: balance::zero<BaseCoin>(),
            accrued_fee_quote: balance::zero<QuoteCoin>(),
            accrued_fee_base: balance::zero<BaseCoin>(),
            target_ltv_bps: DEFAULT_TARGET_LTV_BPS,
            min_health_factor_ray: DEFAULT_MIN_HF_RAY,
            emergency_hf_threshold_ray: DEFAULT_EMERGENCY_HF_RAY,
            max_oracle_spot_diff_bps: DEFAULT_MAX_SPOT_ORACLE_DIFF_BPS,
            max_operator_nav_drop_bps: DEFAULT_MAX_OPERATOR_NAV_DROP_BPS,
            max_tvl_quote,
            performance_fee_bps,
            fee_treasury,
            operator_epoch: 1,
            paused: false,
        };
        let admin_cap = DnAdminCap { id: object::new(ctx), vault_id };
        let operator_cap = DnOperatorCap { id: object::new(ctx), vault_id, epoch: 1 };
        (core, admin_cap, operator_cap)
    }

    // =========================================================================
    // Public Share Token Utilities
    // =========================================================================

    public fun split_share<QuoteCoin, BaseCoin>(
        share: &mut DnVaultShare<QuoteCoin, BaseCoin>,
        amount: u64,
        ctx: &mut TxContext,
    ): DnVaultShare<QuoteCoin, BaseCoin> {
        assert!(amount > 0, EZeroShares);
        assert!(share.shares > amount, EInsufficientShares);
        share.shares = share.shares - amount;
        DnVaultShare<QuoteCoin, BaseCoin> {
            id: object::new(ctx),
            vault_id: share.vault_id,
            shares: amount,
        }
    }

    public fun join_share<QuoteCoin, BaseCoin>(
        target: &mut DnVaultShare<QuoteCoin, BaseCoin>,
        other: DnVaultShare<QuoteCoin, BaseCoin>,
    ) {
        let DnVaultShare { id, vault_id, shares } = other;
        assert!(target.vault_id == vault_id, EInvalidShareVault);
        let sum = (target.shares as u128) + (shares as u128);
        assert!(sum <= (U64_MAX_U256 as u128), EMathOverflow);
        target.shares = (sum as u64);
        object::delete(id);
    }

    public fun share_amount<QuoteCoin, BaseCoin>(share: &DnVaultShare<QuoteCoin, BaseCoin>): u64 {
        share.shares
    }

    public fun share_vault_id<QuoteCoin, BaseCoin>(share: &DnVaultShare<QuoteCoin, BaseCoin>): ID {
        share.vault_id
    }

    public fun admin_cap_vault_id(cap: &DnAdminCap): ID {
        cap.vault_id
    }

    public fun operator_cap_vault_id(cap: &DnOperatorCap): ID {
        cap.vault_id
    }

    public fun operator_cap_epoch(cap: &DnOperatorCap): u64 {
        cap.epoch
    }

    // =========================================================================
    // Access, Version, Pause & Object Pinning Guards
    // =========================================================================

    public(package) fun assert_version<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>) {
        assert!(core.version == CURRENT_VERSION, EWrongVersion);
    }

    public(package) fun assert_not_paused<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>) {
        assert!(!core.paused, EVaultPaused);
    }

    public(package) fun assert_admin<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
    ) {
        assert!(cap.vault_id == core.vault_id, EInvalidAdminCap);
    }

    public(package) fun assert_operator<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnOperatorCap,
    ) {
        assert!(cap.vault_id == core.vault_id, EInvalidOperatorCap);
        assert!(cap.epoch == core.operator_epoch, EOperatorRevoked);
    }

    public(package) fun assert_pinned_navi<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        storage: &NaviStorage,
        price_oracle: &NaviPriceOracle,
        quote_pool: &NaviPool<QuoteCoin>,
        base_pool: &NaviPool<BaseCoin>,
    ) {
        assert!(object::id(storage) == core.navi_storage_id, EInvalidNaviObject);
        assert!(object::id(price_oracle) == core.navi_price_oracle_id, EInvalidNaviObject);
        assert!(object::id(quote_pool) == core.navi_quote_pool_id, EInvalidNaviObject);
        assert!(object::id(base_pool) == core.navi_base_pool_id, EInvalidNaviObject);
    }

    // =========================================================================
    // Math & Tick Utilities (u256 overflow-safe, reusable across DEXs)
    // =========================================================================

    public fun pow10_u256(exp: u8): u256 {
        let mut r: u256 = 1;
        let mut i: u8 = 0;
        while (i < exp) {
            r = r * 10;
            i = i + 1;
        };
        r
    }

    public fun mul_div_down(a: u256, b: u256, denom: u256): u256 {
        assert!(denom > 0, EMathOverflow);
        (a * b) / denom
    }

    public fun mul_div_up(a: u256, b: u256, denom: u256): u256 {
        assert!(denom > 0, EMathOverflow);
        if (a == 0 || b == 0) return 0;
        ((a * b) + denom - 1) / denom
    }

    public fun to_u64_checked(v: u256): u64 {
        assert!(v <= U64_MAX_U256, EMathOverflow);
        (v as u64)
    }

    /// Integer floor square root of a `u256` using bit-seeded Newton's method (<= 9 iterations).
    public fun isqrt_u256(n: u256): u256 {
        if (n == 0) return 0;
        let mut bit: u8 = 0;
        let mut tmp = n;
        while (tmp > 0) {
            tmp = tmp >> 1;
            bit = bit + 1;
        };
        let mut x: u256 = 1u256 << ((bit + 1) / 2);
        let mut y = (x + n / x) / 2;
        while (y < x) {
            x = y;
            y = (x + n / x) / 2;
        };
        x
    }

    /// Converts a 9-decimal NAVI normalized amount back to raw token decimals, rounded UP.
    /// Ensures debt raw amounts never under-estimate repayment obligations for <9-decimal assets.
    fun unnormal_amount_up(norm_amount: u256, token_decimals: u8): u64 {
        if (norm_amount == 0) return 0;
        let scale = pow10_u256(9 - token_decimals);
        to_u64_checked(mul_div_up(norm_amount, 1, scale))
    }

    /// Two's-complement signed 32-bit tick ordering: returns true iff signed(a) < signed(b).
    public fun tick_lt(a: u32, b: u32): bool {
        (a ^ 0x80000000u32) < (b ^ 0x80000000u32)
    }

    /// Verifies signed 32-bit tick `t` is aligned to `spacing`.
    public fun tick_aligned(t: u32, spacing: u32): bool {
        if (spacing == 0) return false;
        let abs_t: u64 = if (t < 0x80000000u32) {
            (t as u64)
        } else {
            0x100000000u64 - (t as u64)
        };
        (abs_t % (spacing as u64)) == 0
    }

    /// Converts raw token amount into USD-9 (1e9 = $1.00) using oracle price & decimals.
    public fun raw_to_usd9(raw_amount: u64, token_decimals: u8, price: u256, price_dec: u8): u256 {
        if (raw_amount == 0) return 0;
        let scale_to_9 = pow10_u256(9 - token_decimals);
        let norm9 = (raw_amount as u256) * scale_to_9;
        (norm9 * price) / pow10_u256(price_dec)
    }

    /// Converts USD-9 value into raw token amount (rounded down).
    public fun usd9_to_raw_down(usd9: u256, token_decimals: u8, price: u256, price_dec: u8): u64 {
        if (usd9 == 0) return 0;
        assert!(price > 0, EOraclePriceStale);
        let norm9 = (usd9 * pow10_u256(price_dec)) / price;
        let raw = norm9 / pow10_u256(9 - token_decimals);
        to_u64_checked(raw)
    }

    /// Converts USD-9 value into raw token amount (rounded up).
    public fun usd9_to_raw_up(usd9: u256, token_decimals: u8, price: u256, price_dec: u8): u64 {
        if (usd9 == 0) return 0;
        assert!(price > 0, EOraclePriceStale);
        let denom = price * pow10_u256(9 - token_decimals);
        let raw = mul_div_up(usd9, pow10_u256(price_dec), denom);
        to_u64_checked(raw)
    }

    // =========================================================================
    // Oracle Verification & Spot-vs-Oracle Divergence Guard
    // =========================================================================

    /// Reads both QuoteCoin and BaseCoin prices from NAVI PriceOracle, aborting if stale or zero.
    public(package) fun read_verified_prices<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        price_oracle: &NaviPriceOracle,
    ): (u256, u8, u256, u8) {
        let (q_valid, q_price, q_dec) = navi_oracle::get_token_price(clock, price_oracle, core.quote_oracle_id);
        assert!(q_valid && q_price > 0, EOraclePriceStale);
        let (b_valid, b_price, b_dec) = navi_oracle::get_token_price(clock, price_oracle, core.base_oracle_id);
        assert!(b_valid && b_price > 0, EOraclePriceStale);
        (q_price, q_dec, b_price, b_dec)
    }

    /// Checks that a CLMM pool's instantaneous Q64.64 `sqrt_price_x64` matches NAVI's oracle price ratio
    /// within `max_diff_bps`. Defeats single-tx flash-loan spot manipulation!
    /// - If `is_base_coin_a == false` (Cetus Pool<QuoteCoin, BaseCoin>): pool price = raw_Base / raw_Quote
    /// - If `is_base_coin_a == true`  (Turbos Pool<BaseCoin, QuoteCoin, Fee>): pool price = raw_Quote / raw_Base
    public(package) fun assert_spot_oracle_within_bounds<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        pool_sqrt_price_x64: u128,
        q_price: u256,
        q_dec: u8,
        b_price: u256,
        b_dec: u8,
        is_base_coin_a: bool,
        max_diff_bps: u64,
    ) {
        assert!(pool_sqrt_price_x64 > 0, ESpotOracleDivergence);
        let sp = (pool_sqrt_price_x64 as u256);
        // pool_ratio_e18 = (sp^2 / 2^128) * 1e18, computed without u256 overflow
        let pool_ratio_e18 = (((sp * sp) >> 64) * E18) >> 64;
        assert!(pool_ratio_e18 > 0, ESpotOracleDivergence);

        // Fair raw_B / raw_A ratio scaled by 1e18:
        let oracle_ratio_e18 = if (!is_base_coin_a) {
            // CoinA = QuoteCoin, CoinB = BaseCoin => raw_Base / raw_Quote = (q_price * 10^(b_dec + base_dec)) / (b_price * 10^(q_dec + quote_dec))
            let num = q_price * pow10_u256(b_dec + core.base_decimals) * E18;
            let den = b_price * pow10_u256(q_dec + core.quote_decimals);
            num / den
        } else {
            // CoinA = BaseCoin, CoinB = QuoteCoin => raw_Quote / raw_Base = (b_price * 10^(q_dec + quote_dec)) / (q_price * 10^(b_dec + base_dec))
            let num = b_price * pow10_u256(q_dec + core.quote_decimals) * E18;
            let den = q_price * pow10_u256(b_dec + core.base_decimals);
            num / den
        };
        assert!(oracle_ratio_e18 > 0, EOraclePriceStale);

        let diff = if (pool_ratio_e18 >= oracle_ratio_e18) {
            pool_ratio_e18 - oracle_ratio_e18
        } else {
            oracle_ratio_e18 - pool_ratio_e18
        };
        assert!(diff * BPS_DENOM <= oracle_ratio_e18 * (max_diff_bps as u256), ESpotOracleDivergence);
    }

    /// Computes an oracle-anchored Q64.64 `sqrt_price_limit` for internal CLMM `flash_swap` calls,
    /// replacing unbounded `MIN_SQRT_PRICE_X64` / `MAX_SQRT_PRICE_X64` limits.
    /// - `a2b == true`: price (`raw_B / raw_A`) decreases -> lower bound `oracle * (1 - max_slippage_bps / 10_000)`.
    /// - `a2b == false`: price (`raw_B / raw_A`) increases -> upper bound `oracle * (1 + max_slippage_bps / 10_000)`.
    public(package) fun compute_oracle_sqrt_price_limit<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        q_price: u256,
        q_dec: u8,
        b_price: u256,
        b_dec: u8,
        is_base_coin_a: bool,
        a2b: bool,
        max_slippage_bps: u64,
        min_sqrt_price: u128,
        max_sqrt_price: u128,
    ): u128 {
        let oracle_ratio_e18 = if (!is_base_coin_a) {
            let num = q_price * pow10_u256(b_dec + core.base_decimals) * E18;
            let den = b_price * pow10_u256(q_dec + core.quote_decimals);
            num / den
        } else {
            let num = b_price * pow10_u256(q_dec + core.quote_decimals) * E18;
            let den = q_price * pow10_u256(b_dec + core.base_decimals);
            num / den
        };
        assert!(oracle_ratio_e18 > 0, EOraclePriceStale);

        let slip = if ((max_slippage_bps as u256) >= BPS_DENOM) {
            BPS_DENOM - 1
        } else {
            (max_slippage_bps as u256)
        };
        let limit_ratio_e18 = if (a2b) {
            mul_div_down(oracle_ratio_e18, BPS_DENOM - slip, BPS_DENOM)
        } else {
            mul_div_up(oracle_ratio_e18, BPS_DENOM + slip, BPS_DENOM)
        };
        if (limit_ratio_e18 == 0) {
            return min_sqrt_price
        };

        // Convert ratio_e18 to Q128.128 without u256 overflow, then take integer sqrt -> Q64.64
        let p_x128 = if (limit_ratio_e18 <= (1u256 << 124)) {
            (limit_ratio_e18 << 128) / E18
        } else {
            (limit_ratio_e18 / E18) << 128
        };
        let sqrt_lim = isqrt_u256(p_x128);
        if (sqrt_lim <= (min_sqrt_price as u256)) {
            min_sqrt_price
        } else if (sqrt_lim >= (max_sqrt_price as u256)) {
            max_sqrt_price
        } else {
            (sqrt_lim as u128)
        }
    }

    public(package) fun emergency_max_spot_oracle_diff_bps<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
    ): u64 {
        if (core.max_oracle_spot_diff_bps > DEFAULT_EMERGENCY_MAX_SPOT_ORACLE_DIFF_BPS) {
            core.max_oracle_spot_diff_bps
        } else {
            DEFAULT_EMERGENCY_MAX_SPOT_ORACLE_DIFF_BPS
        }
    }

    public(package) fun operator_swap_limit_bps<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
    ): u64 {
        if (core.max_oracle_spot_diff_bps < MAX_OPERATOR_SWAP_LIMIT_BPS) {
            core.max_oracle_spot_diff_bps
        } else {
            MAX_OPERATOR_SWAP_LIMIT_BPS
        }
    }

    // =========================================================================
    // NAVI Protocol Operations (Encapsulated via Vault's Owned AccountCap)
    // =========================================================================

    public(package) fun navi_account_owner<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
    ): address {
        navi_account::account_owner(&core.navi_account_cap)
    }

    public(package) fun navi_deposit_quote<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        storage: &mut NaviStorage,
        quote_pool: &mut NaviPool<QuoteCoin>,
        inc_v2: &mut NaviIncentiveV2,
        inc_v3: &mut NaviIncentiveV3,
        bal: Balance<QuoteCoin>,
        ctx: &mut TxContext,
    ) {
        if (balance::value(&bal) == 0) {
            balance::destroy_zero(bal);
            return
        };
        navi_inc_v3::deposit_with_account_cap(
            clock,
            storage,
            quote_pool,
            core.quote_asset_id,
            coin::from_balance(bal, ctx),
            inc_v2,
            inc_v3,
            &core.navi_account_cap,
        );
    }

    public(package) fun navi_borrow_base<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        price_oracle: &NaviPriceOracle,
        storage: &mut NaviStorage,
        base_pool: &mut NaviPool<BaseCoin>,
        inc_v2: &mut NaviIncentiveV2,
        inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        amount_raw: u64,
        ctx: &mut TxContext,
    ): Balance<BaseCoin> {
        if (amount_raw == 0) {
            return balance::zero<BaseCoin>()
        };
        navi_inc_v3::borrow_with_account_cap_v2(
            clock,
            price_oracle,
            storage,
            base_pool,
            core.base_asset_id,
            amount_raw,
            inc_v2,
            inc_v3,
            &core.navi_account_cap,
            system_state,
            ctx,
        )
    }

    /// Repays up to `bal` of BaseCoin debt to NAVI, returning any overpayment refund as `Balance<BaseCoin>`.
    public(package) fun navi_repay_base<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        price_oracle: &NaviPriceOracle,
        storage: &mut NaviStorage,
        base_pool: &mut NaviPool<BaseCoin>,
        inc_v2: &mut NaviIncentiveV2,
        inc_v3: &mut NaviIncentiveV3,
        bal: Balance<BaseCoin>,
        ctx: &mut TxContext,
    ): Balance<BaseCoin> {
        if (balance::value(&bal) == 0) {
            balance::destroy_zero(bal);
            return balance::zero<BaseCoin>()
        };
        navi_inc_v3::repay_with_account_cap(
            clock,
            price_oracle,
            storage,
            base_pool,
            core.base_asset_id,
            coin::from_balance(bal, ctx),
            inc_v2,
            inc_v3,
            &core.navi_account_cap,
        )
    }

    public(package) fun navi_withdraw_quote<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        price_oracle: &NaviPriceOracle,
        storage: &mut NaviStorage,
        quote_pool: &mut NaviPool<QuoteCoin>,
        inc_v2: &mut NaviIncentiveV2,
        inc_v3: &mut NaviIncentiveV3,
        system_state: &mut SuiSystemState,
        amount_raw: u64,
        ctx: &mut TxContext,
    ): Balance<QuoteCoin> {
        if (amount_raw == 0) {
            return balance::zero<QuoteCoin>()
        };
        navi_inc_v3::withdraw_with_account_cap_v2(
            clock,
            price_oracle,
            storage,
            quote_pool,
            core.quote_asset_id,
            amount_raw,
            inc_v2,
            inc_v3,
            &core.navi_account_cap,
            system_state,
            ctx,
        )
    }

    public(package) fun navi_health_factor<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        storage: &mut NaviStorage,
        price_oracle: &NaviPriceOracle,
    ): u256 {
        let owner = navi_account::account_owner(&core.navi_account_cap);
        navi_lending::update_state_of_user(clock, storage, owner);
        navi_logic::user_health_factor(clock, storage, price_oracle, owner)
    }

    // =========================================================================
    // 4-Leg Oracle NAV Accounting & Share Minting/Burning
    // =========================================================================

    /// Syncs NAVI accrued interest and computes canonical 4-leg vault NAV (USD-9).
    /// Excludes `accrued_fee_quote` and `accrued_fee_base` (which belong to protocol treasury).
    public(package) fun compute_nav_snapshot<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        storage: &mut NaviStorage,
        price_oracle: &NaviPriceOracle,
        quote_pool: &NaviPool<QuoteCoin>,
        base_pool: &NaviPool<BaseCoin>,
        lp_quote_raw: u64,
        lp_base_raw: u64,
    ): NavSnapshot {
        let (q_price, q_dec, b_price, b_dec) = read_verified_prices(core, clock, price_oracle);
        let owner = navi_account::account_owner(&core.navi_account_cap);
        let _ = base_pool;

        // Compound NAVI reserve indices up to current clock timestamp before reading balances
        navi_lending::update_state_of_user(clock, storage, owner);

        let coll_norm = navi_logic::user_collateral_balance(storage, core.quote_asset_id, owner);
        let debt_norm = navi_logic::user_loan_balance(storage, core.base_asset_id, owner);
        let hf_ray = navi_logic::user_health_factor(clock, storage, price_oracle, owner);

        let navi_coll_quote_raw = navi_pool::unnormal_amount(quote_pool, to_u64_checked(coll_norm));
        let navi_debt_base_raw = unnormal_amount_up(debt_norm, core.base_decimals);

        let navi_coll_usd9 = (coll_norm * q_price) / pow10_u256(q_dec);
        let navi_debt_usd9 = (debt_norm * b_price) / pow10_u256(b_dec);

        let lp_quote_usd9 = raw_to_usd9(lp_quote_raw, core.quote_decimals, q_price, q_dec);
        let lp_base_usd9 = raw_to_usd9(lp_base_raw, core.base_decimals, b_price, b_dec);
        let idle_quote_usd9 = raw_to_usd9(balance::value(&core.idle_quote), core.quote_decimals, q_price, q_dec);
        let idle_base_usd9 = raw_to_usd9(balance::value(&core.idle_base), core.base_decimals, b_price, b_dec);

        let gross_assets_usd9 = navi_coll_usd9 + lp_quote_usd9 + lp_base_usd9 + idle_quote_usd9 + idle_base_usd9;
        assert!(gross_assets_usd9 >= navi_debt_usd9, EVaultInsolvent);
        let nav_usd9 = gross_assets_usd9 - navi_debt_usd9;

        NavSnapshot {
            nav_usd9,
            gross_assets_usd9,
            navi_coll_quote_raw,
            navi_debt_base_raw,
            navi_coll_usd9,
            navi_debt_usd9,
            lp_quote_usd9,
            lp_base_usd9,
            idle_quote_usd9,
            idle_base_usd9,
            health_factor_ray: hf_ray,
            quote_price: q_price,
            quote_price_dec: q_dec,
            base_price: b_price,
            base_price_dec: b_dec,
        }
    }

    /// Saturating variant of `compute_nav_snapshot` used exclusively by `emergency_deleverage`
    /// so brief insolvency during an extreme SUI spike never bricks the liquidation backstop.
    public(package) fun compute_nav_snapshot_saturating<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        clock: &Clock,
        storage: &mut NaviStorage,
        price_oracle: &NaviPriceOracle,
        quote_pool: &NaviPool<QuoteCoin>,
        base_pool: &NaviPool<BaseCoin>,
        lp_quote_raw: u64,
        lp_base_raw: u64,
    ): NavSnapshot {
        let (q_price, q_dec, b_price, b_dec) = read_verified_prices(core, clock, price_oracle);
        let owner = navi_account::account_owner(&core.navi_account_cap);
        let _ = base_pool;

        navi_lending::update_state_of_user(clock, storage, owner);

        let coll_norm = navi_logic::user_collateral_balance(storage, core.quote_asset_id, owner);
        let debt_norm = navi_logic::user_loan_balance(storage, core.base_asset_id, owner);
        let hf_ray = navi_logic::user_health_factor(clock, storage, price_oracle, owner);

        let navi_coll_quote_raw = navi_pool::unnormal_amount(quote_pool, to_u64_checked(coll_norm));
        let navi_debt_base_raw = unnormal_amount_up(debt_norm, core.base_decimals);

        let navi_coll_usd9 = (coll_norm * q_price) / pow10_u256(q_dec);
        let navi_debt_usd9 = (debt_norm * b_price) / pow10_u256(b_dec);

        let lp_quote_usd9 = raw_to_usd9(lp_quote_raw, core.quote_decimals, q_price, q_dec);
        let lp_base_usd9 = raw_to_usd9(lp_base_raw, core.base_decimals, b_price, b_dec);
        let idle_quote_usd9 = raw_to_usd9(balance::value(&core.idle_quote), core.quote_decimals, q_price, q_dec);
        let idle_base_usd9 = raw_to_usd9(balance::value(&core.idle_base), core.base_decimals, b_price, b_dec);

        let gross_assets_usd9 = navi_coll_usd9 + lp_quote_usd9 + lp_base_usd9 + idle_quote_usd9 + idle_base_usd9;
        let nav_usd9 = if (gross_assets_usd9 > navi_debt_usd9) {
            gross_assets_usd9 - navi_debt_usd9
        } else {
            0
        };

        NavSnapshot {
            nav_usd9,
            gross_assets_usd9,
            navi_coll_quote_raw,
            navi_debt_base_raw,
            navi_coll_usd9,
            navi_debt_usd9,
            lp_quote_usd9,
            lp_base_usd9,
            idle_quote_usd9,
            idle_base_usd9,
            health_factor_ray: hf_ray,
            quote_price: q_price,
            quote_price_dec: q_dec,
            base_price: b_price,
            base_price_dec: b_dec,
        }
    }

    /// Computes optimal (coll_quote, lp_quote) split for a new QuoteCoin deposit `deposit_raw`,
    /// given the active CLMM position's current USD values `(lp_q_usd9, lp_b_usd9)` and `target_ltv_bps`.
    /// Formula:
    ///   r = lp_b_usd9 / lp_q_usd9, L = target_ltv_bps / 10_000
    ///   lp_quote = deposit_raw * L / (L + r) = (deposit_raw * L * lp_q_usd9) / (L * lp_q_usd9 + 10_000 * lp_b_usd9)
    ///   coll_quote = deposit_raw - lp_quote
    /// Special cases:
    ///   - Out-of-range below (`lp_q_usd9 == 0 && lp_b_usd9 > 0`): 100% to NAVI coll (single-sided Base LP funded by borrow)
    ///   - Out-of-range above (`lp_b_usd9 == 0`): 100% to NAVI coll (earns supply APY until keeper re-centers)
    public(package) fun compute_deposit_split<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        deposit_raw: u64,
        lp_q_usd9: u256,
        lp_b_usd9: u256,
    ): (u64, u64) {
        if (lp_q_usd9 == 0 || lp_b_usd9 == 0) {
            return (deposit_raw, 0)
        };
        let l = (core.target_ltv_bps as u256);
        let num = (deposit_raw as u256) * l * lp_q_usd9;
        let den = (l * lp_q_usd9) + (BPS_DENOM * lp_b_usd9);
        let lp_quote = to_u64_checked(num / den);
        let coll_quote = deposit_raw - lp_quote;
        (coll_quote, lp_quote)
    }

    /// Computes initial deposit split assuming a centered 50/50 LP range (`r = 1.0`):
    ///   lp_quote = deposit_raw * target_ltv_bps / (target_ltv_bps + 10_000)
    ///   coll_quote = deposit_raw - lp_quote
    public(package) fun compute_centered_deposit_split<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        deposit_raw: u64,
    ): (u64, u64) {
        let l = (core.target_ltv_bps as u256);
        let lp_quote = to_u64_checked(((deposit_raw as u256) * l) / (l + BPS_DENOM));
        (deposit_raw - lp_quote, lp_quote)
    }

    /// Mints `DnVaultShare` strictly proportional to `net_value_added = nav_after - nav_before`,
    /// guaranteeing existing LPs are never diluted by a depositor's NAVI borrow fee or rounding.
    public(package) fun mint_shares_from_nav_delta<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        min_shares_out: u64,
        ctx: &mut TxContext,
    ): DnVaultShare<QuoteCoin, BaseCoin> {
        assert!(nav_after_usd9 > nav_before_usd9, EZeroShares);
        let value_added_usd9 = nav_after_usd9 - nav_before_usd9;

        let user_shares = if (core.total_shares == 0) {
            // 1 share = 1e-6 USD (1 micro-USD) on initial mint
            let total_minted = to_u64_checked(value_added_usd9 / 1_000);
            assert!(total_minted > MINIMUM_LIQUIDITY, EDepositTooSmall);
            core.total_shares = total_minted;
            total_minted - MINIMUM_LIQUIDITY
        } else {
            assert!(nav_before_usd9 > 0, EVaultInsolvent);
            let minted = to_u64_checked(mul_div_down(value_added_usd9, (core.total_shares as u256), nav_before_usd9));
            assert!(minted > 0, EZeroShares);
            let new_total = (core.total_shares as u256) + (minted as u256);
            core.total_shares = to_u64_checked(new_total);
            minted
        };

        assert!(user_shares >= min_shares_out, ESlippageExceeded);
        DnVaultShare<QuoteCoin, BaseCoin> {
            id: object::new(ctx),
            vault_id: core.vault_id,
            shares: user_shares,
        }
    }

    public(package) fun burn_share<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        share: DnVaultShare<QuoteCoin, BaseCoin>,
    ): (u64, u64) {
        let DnVaultShare { id, vault_id, shares } = share;
        assert!(vault_id == core.vault_id, EInvalidShareVault);
        assert!(shares > 0, EZeroShares);
        assert!(core.total_shares > shares, EInsufficientShares); // dead MINIMUM_LIQUIDITY remains
        let total_before = core.total_shares;
        core.total_shares = total_before - shares;
        object::delete(id);
        (shares, total_before)
    }

    // =========================================================================
    // Fee Harvesting & Idle Balance Management
    // =========================================================================

    /// Deducts performance fee from harvested LP fees into `accrued_fee_*` (excluded from NAV),
    /// and joins remaining LP yield into `idle_quote` / `idle_base`.
    /// Returns `(gross_quote, gross_base, perf_fee_quote, perf_fee_base)`.
    public(package) fun absorb_harvested_fees<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        mut fee_quote: Balance<QuoteCoin>,
        mut fee_base: Balance<BaseCoin>,
    ): (u64, u64, u64, u64) {
        let gross_q = balance::value(&fee_quote);
        let gross_b = balance::value(&fee_base);
        let perf_q = if (gross_q > 0 && core.performance_fee_bps > 0) {
            to_u64_checked(((gross_q as u256) * (core.performance_fee_bps as u256)) / BPS_DENOM)
        } else {
            0
        };
        let perf_b = if (gross_b > 0 && core.performance_fee_bps > 0) {
            to_u64_checked(((gross_b as u256) * (core.performance_fee_bps as u256)) / BPS_DENOM)
        } else {
            0
        };
        if (perf_q > 0) {
            balance::join(&mut core.accrued_fee_quote, balance::split(&mut fee_quote, perf_q));
        };
        if (perf_b > 0) {
            balance::join(&mut core.accrued_fee_base, balance::split(&mut fee_base, perf_b));
        };
        balance::join(&mut core.idle_quote, fee_quote);
        balance::join(&mut core.idle_base, fee_base);
        (gross_q, gross_b, perf_q, perf_b)
    }

    public(package) fun join_idle_quote<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        bal: Balance<QuoteCoin>,
    ) {
        balance::join(&mut core.idle_quote, bal);
    }

    public(package) fun join_idle_base<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        bal: Balance<BaseCoin>,
    ) {
        balance::join(&mut core.idle_base, bal);
    }

    public(package) fun take_idle_quote<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        amount: u64,
    ): Balance<QuoteCoin> {
        if (amount == 0) return balance::zero<QuoteCoin>();
        balance::split(&mut core.idle_quote, amount)
    }

    public(package) fun take_idle_base<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        amount: u64,
    ): Balance<BaseCoin> {
        if (amount == 0) return balance::zero<BaseCoin>();
        balance::split(&mut core.idle_base, amount)
    }

    public(package) fun take_all_idle_quote<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
    ): Balance<QuoteCoin> {
        balance::withdraw_all(&mut core.idle_quote)
    }

    public(package) fun take_all_idle_base<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
    ): Balance<BaseCoin> {
        balance::withdraw_all(&mut core.idle_base)
    }

    // =========================================================================
    // Safety Invariant Assertions
    // =========================================================================

    public(package) fun assert_tvl_cap<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        nav_after_usd9: u256,
        q_price: u256,
        q_dec: u8,
    ) {
        let max_tvl_usd9 = raw_to_usd9(core.max_tvl_quote, core.quote_decimals, q_price, q_dec);
        assert!(nav_after_usd9 <= max_tvl_usd9, ETvlCapExceeded);
    }

    public(package) fun assert_min_deposit<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        deposit_raw: u64,
    ) {
        // Require at least 1.00 QuoteCoin (e.g. $1.00 USDC) to prevent dust griefing
        let min_dep = to_u64_checked(pow10_u256(core.quote_decimals));
        assert!(deposit_raw >= min_dep, EDepositTooSmall);
    }

    public(package) fun assert_health_factor_ok<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        hf_ray: u256,
    ) {
        assert!(hf_ray >= core.min_health_factor_ray, EHealthFactorTooLow);
    }

    /// On user withdrawal, HF must stay >= min(min_health_factor_ray, hf_before).
    /// This ensures withdrawals never worsen HF AND never lock out users if HF temporarily dipped below target.
    public(package) fun assert_withdraw_hf_ok<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        hf_before_ray: u256,
        hf_after_ray: u256,
    ) {
        let required = if (hf_before_ray < core.min_health_factor_ray) {
            hf_before_ray
        } else {
            core.min_health_factor_ray
        };
        assert!(hf_after_ray >= required, EHealthFactorTooLow);
    }

    /// On operator operations (`rehedge_delta`, `rebalance_range`), enforces bounded NAV loss
    /// so even a compromised operator key cannot drain or sandwich-bleed the vault.
    public(package) fun assert_operator_nav_preserved<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
    ) {
        let min_nav = mul_div_down(
            nav_before_usd9,
            BPS_DENOM - (core.max_operator_nav_drop_bps as u256),
            BPS_DENOM,
        );
        assert!(nav_after_usd9 >= min_nav, EOperatorNavDropExceeded);
    }

    public(package) fun assert_emergency_eligible<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        hf_before_ray: u256,
    ) {
        assert!(hf_before_ray < core.emergency_hf_threshold_ray, EHealthFactorNotCritical);
    }

    public(package) fun assert_emergency_result(
        hf_before_ray: u256,
        hf_after_ray: u256,
        nav_before_usd9: u256,
        nav_after_usd9: u256,
        max_emergency_nav_drop_bps: u64,
    ) {
        assert!(hf_after_ray > hf_before_ray, EHealthFactorDidNotImprove);
        let min_nav = mul_div_down(
            nav_before_usd9,
            BPS_DENOM - (max_emergency_nav_drop_bps as u256),
            BPS_DENOM,
        );
        assert!(nav_after_usd9 >= min_nav, EOperatorNavDropExceeded);
    }

    /// Prevents repeated 25% partial-slice extraction inside a single PTB by requiring
    /// partial emergency deleverages to restore HF back to `>= emergency_hf_threshold_ray`
    /// (unless 100% of LP is unwound).
    public(package) fun assert_emergency_completion<QuoteCoin, BaseCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        deleverage_bps: u64,
        max_deleverage_bps: u64,
        hf_after_ray: u256,
    ) {
        assert!(
            deleverage_bps == max_deleverage_bps || hf_after_ray >= core.emergency_hf_threshold_ray,
            EHealthFactorTooLow,
        );
    }

    /// Enforces a minimum gross harvest threshold on standalone permissionless harvests
    /// so callers cannot loop 1-wei harvests to dodge the protocol performance fee.
    public(package) fun assert_permissionless_harvest_non_dust(gross_q: u64, gross_b: u64) {
        assert!(
            gross_q >= MIN_PERMISSIONLESS_HARVEST_RAW || gross_b >= MIN_PERMISSIONLESS_HARVEST_RAW,
            EDustHarvest,
        );
    }

    /// Returns the active on-chain cooldown (ms) between operator `rehedge_delta` / `rebalance_range` calls.
    public(package) fun min_operator_cooldown_ms(vault_uid: &UID): u64 {
        if (df::exists(vault_uid, MinOperatorCooldownMsKey {})) {
            *df::borrow<MinOperatorCooldownMsKey, u64>(vault_uid, MinOperatorCooldownMsKey {})
        } else {
            DEFAULT_OPERATOR_COOLDOWN_MS
        }
    }

    /// Enforces on-chain cooldown between operator `rehedge_delta` / `rebalance_range` calls
    /// to prevent single-PTB compromised-operator sandwich-bleed loops.
    public(package) fun assert_and_touch_operator_cooldown(vault_uid: &mut UID, clock: &Clock) {
        let now = clock::timestamp_ms(clock);
        let min_cd = min_operator_cooldown_ms(vault_uid);
        if (df::exists(vault_uid, LastOperatorActionMsKey {})) {
            let last = df::borrow_mut<LastOperatorActionMsKey, u64>(vault_uid, LastOperatorActionMsKey {});
            assert!(now >= *last + min_cd, ECooldownActive);
            *last = now;
        } else {
            df::add(vault_uid, LastOperatorActionMsKey {}, now);
        };
    }

    public(package) fun set_operator_cooldown_internal<QuoteCoin, BaseCoin>(
        vault_uid: &mut UID,
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        cooldown_ms: u64,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(cooldown_ms <= MAX_OPERATOR_COOLDOWN_MS, EInvalidConfig);
        if (df::exists(vault_uid, MinOperatorCooldownMsKey {})) {
            let slot = df::borrow_mut<MinOperatorCooldownMsKey, u64>(vault_uid, MinOperatorCooldownMsKey {});
            *slot = cooldown_ms;
        } else {
            df::add(vault_uid, MinOperatorCooldownMsKey {}, cooldown_ms);
        };
    }

    // =========================================================================
    // Personal / Allowlist Access Control (Upgrade-Safe Dynamic Fields on Vault UID)
    // =========================================================================

    public(package) fun is_access_restricted(vault_uid: &UID): bool {
        if (df::exists(vault_uid, AccessRestrictedKey {})) {
            *df::borrow<AccessRestrictedKey, bool>(vault_uid, AccessRestrictedKey {})
        } else {
            false
        }
    }

    public(package) fun is_address_allowlisted(vault_uid: &UID, addr: address): bool {
        df::exists(vault_uid, AllowedAddressKey { addr })
    }

    public(package) fun is_address_allowed(vault_uid: &UID, addr: address): bool {
        !is_access_restricted(vault_uid) || is_address_allowlisted(vault_uid, addr)
    }

    public(package) fun assert_sender_allowed(vault_uid: &UID, ctx: &TxContext) {
        if (is_access_restricted(vault_uid)) {
            assert!(is_address_allowlisted(vault_uid, tx_context::sender(ctx)), EUnauthorizedSender);
        };
    }

    public(package) fun set_access_restricted_internal<QuoteCoin, BaseCoin>(
        vault_uid: &mut UID,
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        restricted: bool,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        if (df::exists(vault_uid, AccessRestrictedKey {})) {
            let slot = df::borrow_mut<AccessRestrictedKey, bool>(vault_uid, AccessRestrictedKey {});
            *slot = restricted;
        } else {
            df::add(vault_uid, AccessRestrictedKey {}, restricted);
        };
        event::emit(AccessRestrictionUpdatedEvent {
            vault_id: core.vault_id,
            restricted,
        });
    }

    public(package) fun add_allowed_address_internal<QuoteCoin, BaseCoin>(
        vault_uid: &mut UID,
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        addr: address,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(addr != @0x0, EInvalidConfig);
        let key = AllowedAddressKey { addr };
        if (!df::exists(vault_uid, key)) {
            df::add(vault_uid, key, true);
        };
        event::emit(AllowedAddressUpdatedEvent {
            vault_id: core.vault_id,
            addr,
            allowed: true,
        });
    }

    public(package) fun remove_allowed_address_internal<QuoteCoin, BaseCoin>(
        vault_uid: &mut UID,
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        addr: address,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        let key = AllowedAddressKey { addr };
        if (df::exists(vault_uid, key)) {
            let _: bool = df::remove(vault_uid, key);
        };
        event::emit(AllowedAddressUpdatedEvent {
            vault_id: core.vault_id,
            addr,
            allowed: false,
        });
    }

    // =========================================================================
    // Admin, Governance, Fee Claim & Yield Donation Helpers
    // =========================================================================

    public(package) fun set_paused_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        paused: bool,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        core.paused = paused;
        emit_config_event(core);
    }

    public(package) fun set_max_tvl_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        max_tvl_quote: u64,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(max_tvl_quote > 0, EInvalidConfig);
        core.max_tvl_quote = max_tvl_quote;
        emit_config_event(core);
    }

    public(package) fun set_risk_params_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        target_ltv_bps: u64,
        min_health_factor_ray: u256,
        emergency_hf_threshold_ray: u256,
        max_oracle_spot_diff_bps: u64,
        max_operator_nav_drop_bps: u64,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(target_ltv_bps >= 2_000 && target_ltv_bps <= 6_500, EInvalidConfig);
        assert!(min_health_factor_ray >= HARD_MIN_HF_RAY, EInvalidConfig);
        assert!(
            emergency_hf_threshold_ray >= MIN_EMERGENCY_HF_RAY
                && emergency_hf_threshold_ray <= MAX_EMERGENCY_HF_RAY
                && emergency_hf_threshold_ray < min_health_factor_ray,
            EInvalidConfig,
        );
        assert!(max_oracle_spot_diff_bps >= 25 && max_oracle_spot_diff_bps <= MAX_SPOT_ORACLE_DIFF_CAP_BPS, EInvalidConfig);
        assert!(max_operator_nav_drop_bps >= 5 && max_operator_nav_drop_bps <= MAX_OPERATOR_NAV_DROP_CAP_BPS, EInvalidConfig);

        core.target_ltv_bps = target_ltv_bps;
        core.min_health_factor_ray = min_health_factor_ray;
        core.emergency_hf_threshold_ray = emergency_hf_threshold_ray;
        core.max_oracle_spot_diff_bps = max_oracle_spot_diff_bps;
        core.max_operator_nav_drop_bps = max_operator_nav_drop_bps;
        emit_config_event(core);
    }

    public(package) fun set_performance_fee_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        fee_bps: u64,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(fee_bps <= MAX_PERFORMANCE_FEE_BPS, EFeeRateTooHigh);
        core.performance_fee_bps = fee_bps;
    }

    public(package) fun set_fee_treasury_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        new_treasury: address,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(new_treasury != @0x0, EInvalidTreasury);
        core.fee_treasury = new_treasury;
    }

    public(package) fun rotate_operator_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        new_operator: address,
        ctx: &mut TxContext,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        assert!(new_operator != @0x0, EInvalidConfig);
        core.operator_epoch = core.operator_epoch + 1;
        let new_cap = DnOperatorCap {
            id: object::new(ctx),
            vault_id: core.vault_id,
            epoch: core.operator_epoch,
        };
        event::emit(OperatorRotatedEvent {
            vault_id: core.vault_id,
            new_operator,
            new_epoch: core.operator_epoch,
        });
        transfer::public_transfer(new_cap, new_operator);
    }

    public(package) fun claim_protocol_fees_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        ctx: &mut TxContext,
    ) {
        assert_admin(core, cap);
        assert_version(core);
        let q_bal = balance::withdraw_all(&mut core.accrued_fee_quote);
        let b_bal = balance::withdraw_all(&mut core.accrued_fee_base);
        let q_amt = balance::value(&q_bal);
        let b_amt = balance::value(&b_bal);
        if (q_amt > 0) {
            transfer::public_transfer(coin::from_balance(q_bal, ctx), core.fee_treasury);
        } else {
            balance::destroy_zero(q_bal);
        };
        if (b_amt > 0) {
            transfer::public_transfer(coin::from_balance(b_bal, ctx), core.fee_treasury);
        } else {
            balance::destroy_zero(b_bal);
        };
        event::emit(ProtocolFeeClaimedEvent {
            vault_id: core.vault_id,
            treasury: core.fee_treasury,
            quote_amount: q_amt,
            base_amount: b_amt,
        });
    }

    /// Allows donating QuoteCoin yield directly to LP holders (increases NAV/share without minting shares).
    public(package) fun donate_yield_quote_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        donation: Coin<QuoteCoin>,
        ctx: &TxContext,
    ) {
        assert_version(core);
        let amt = coin::value(&donation);
        assert!(amt > 0, EZeroAmount);
        balance::join(&mut core.idle_quote, coin::into_balance(donation));
        event::emit(YieldDonatedEvent {
            vault_id: core.vault_id,
            donor: tx_context::sender(ctx),
            quote_amount: amt,
        });
    }

    /// Claims NAVI incentive_v3 rewards denominated in `RewardCoin` for the vault's AccountCap.
    /// Sends non-Quote rewards to `fee_treasury` (or callers can compound Quote rewards via `claim_navi_quote_reward`).
    public(package) fun claim_navi_reward_internal<QuoteCoin, BaseCoin, RewardCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        clock: &Clock,
        inc_v3: &mut NaviIncentiveV3,
        storage: &mut NaviStorage,
        reward_fund: &mut NaviRewardFund<RewardCoin>,
        coin_types: vector<String>,
        rule_ids: vector<address>,
        ctx: &mut TxContext,
    ): Coin<RewardCoin> {
        assert_admin(core, cap);
        assert_version(core);
        assert!(object::id(storage) == core.navi_storage_id, EInvalidNaviObject);
        let bal = navi_inc_v3::claim_reward_with_account_cap(
            clock,
            inc_v3,
            storage,
            reward_fund,
            coin_types,
            rule_ids,
            &core.navi_account_cap,
        );
        coin::from_balance(bal, ctx)
    }

    /// Claims NAVI incentive_v3 rewards and routes any non-zero reward directly to `core.fee_treasury`,
    /// ensuring consistent treasury recipient enforcement alongside DEX rewarder claims.
    public(package) fun claim_navi_reward_to_treasury_internal<QuoteCoin, BaseCoin, RewardCoin>(
        core: &DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
        clock: &Clock,
        inc_v3: &mut NaviIncentiveV3,
        storage: &mut NaviStorage,
        reward_fund: &mut NaviRewardFund<RewardCoin>,
        coin_types: vector<String>,
        rule_ids: vector<address>,
        ctx: &mut TxContext,
    ): u64 {
        let reward_coin = claim_navi_reward_internal(
            core,
            cap,
            clock,
            inc_v3,
            storage,
            reward_fund,
            coin_types,
            rule_ids,
            ctx,
        );
        let amt = coin::value(&reward_coin);
        if (amt > 0) {
            transfer::public_transfer(reward_coin, core.fee_treasury);
        } else {
            coin::destroy_zero(reward_coin);
        };
        amt
    }

    public(package) fun migrate_version_internal<QuoteCoin, BaseCoin>(
        core: &mut DnCoreState<QuoteCoin, BaseCoin>,
        cap: &DnAdminCap,
    ) {
        assert_admin(core, cap);
        assert!(core.version < CURRENT_VERSION, EWrongVersion);
        core.version = CURRENT_VERSION;
    }

    fun emit_config_event<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>) {
        event::emit(VaultConfigUpdatedEvent {
            vault_id: core.vault_id,
            target_ltv_bps: core.target_ltv_bps,
            min_health_factor_ray: core.min_health_factor_ray,
            emergency_hf_threshold_ray: core.emergency_hf_threshold_ray,
            max_oracle_spot_diff_bps: core.max_oracle_spot_diff_bps,
            max_operator_nav_drop_bps: core.max_operator_nav_drop_bps,
            max_tvl_quote: core.max_tvl_quote,
            paused: core.paused,
        });
    }

    // =========================================================================
    // View Getters (Public & Package)
    // =========================================================================

    public fun total_shares<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.total_shares }
    public fun idle_quote_value<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { balance::value(&core.idle_quote) }
    public fun idle_base_value<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { balance::value(&core.idle_base) }
    public fun accrued_fee_quote_value<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { balance::value(&core.accrued_fee_quote) }
    public fun accrued_fee_base_value<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { balance::value(&core.accrued_fee_base) }
    public fun version<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.version }
    public fun is_paused<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): bool { core.paused }
    public fun target_ltv_bps<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.target_ltv_bps }
    public fun min_health_factor_ray<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u256 { core.min_health_factor_ray }
    public fun emergency_hf_threshold_ray<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u256 { core.emergency_hf_threshold_ray }
    public fun max_oracle_spot_diff_bps<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.max_oracle_spot_diff_bps }
    public fun max_operator_nav_drop_bps<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.max_operator_nav_drop_bps }
    public fun max_tvl_quote<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.max_tvl_quote }
    public fun performance_fee_bps<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.performance_fee_bps }
    public fun fee_treasury<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): address { core.fee_treasury }
    public fun operator_epoch<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u64 { core.operator_epoch }
    public fun quote_decimals<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u8 { core.quote_decimals }
    public fun base_decimals<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u8 { core.base_decimals }
    public fun quote_asset_id<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u8 { core.quote_asset_id }
    public fun base_asset_id<QuoteCoin, BaseCoin>(core: &DnCoreState<QuoteCoin, BaseCoin>): u8 { core.base_asset_id }

    // NavSnapshot field accessors
    public fun snap_nav_usd9(s: &NavSnapshot): u256 { s.nav_usd9 }
    public fun snap_gross_assets_usd9(s: &NavSnapshot): u256 { s.gross_assets_usd9 }
    public fun snap_navi_coll_quote_raw(s: &NavSnapshot): u64 { s.navi_coll_quote_raw }
    public fun snap_navi_debt_base_raw(s: &NavSnapshot): u64 { s.navi_debt_base_raw }
    public fun snap_lp_quote_usd9(s: &NavSnapshot): u256 { s.lp_quote_usd9 }
    public fun snap_lp_base_usd9(s: &NavSnapshot): u256 { s.lp_base_usd9 }
    public fun snap_health_factor_ray(s: &NavSnapshot): u256 { s.health_factor_ray }
    public fun snap_quote_price(s: &NavSnapshot): (u256, u8) { (s.quote_price, s.quote_price_dec) }
    public fun snap_base_price(s: &NavSnapshot): (u256, u8) { (s.base_price, s.base_price_dec) }
    public fun ray(): u256 { RAY }
}

