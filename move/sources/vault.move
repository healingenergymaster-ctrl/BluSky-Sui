// move/sources/vault.move
// BluSky-Sui Non-Custodial Concentrated Liquidity Vault (v5 — Security Hardened)

module blusky_vault::vault {
    use std::type_name::{Self, TypeName};
    use sui::balance::{Self, Balance};
    use sui::clock::Clock;
    use sui::coin::{Self, Coin};
    use sui::dynamic_field as df;
    use sui::dynamic_object_field as dof;
    use sui::event;
    use cetusclmm::config::GlobalConfig as CetusGlobalConfig;
    use cetusclmm::pool::{Self as cetus_pool, Pool as CetusPool};
    use cetusclmm::position::{Self as cetus_position, Position as CetusPosition};
    use turbos_clmm::pool::{Pool as TurbosPool, Versioned as TurbosVersioned};
    use turbos_clmm::position_manager::{Self as turbos_pm, Positions as TurbosPositions};
    use turbos_clmm::position_nft::{Self as turbos_nft, TurbosPositionNFT};

    // --- Events ---
    public struct DepositEvent has copy, drop {
        vault_id: ID,
        depositor: address,
        shares_minted: u64,
        amount_a: u64,
        amount_b: u64,
    }

    public struct WithdrawEvent has copy, drop {
        vault_id: ID,
        withdrawer: address,
        shares_burned: u64,
        amount_a_returned: u64,
        amount_b_returned: u64,
    }

    public struct RebalanceEvent has copy, drop {
        vault_id: ID,
        operator: address,
        old_lower_tick: u32,
        old_upper_tick: u32,
        new_lower_tick: u32,
        new_upper_tick: u32,
        timestamp_ms: u64,
    }

    public struct FeeHarvestedEvent has copy, drop {
        vault_id: ID,
        gross_fee_a: u64,
        gross_fee_b: u64,
        performance_fee_a: u64,
        performance_fee_b: u64,
        compounded_amount_a: u64,
        compounded_amount_b: u64,
    }

    public struct PerformanceFeePaidEvent has copy, drop {
        vault_id: ID,
        treasury: address,
        fee_a: u64,
        fee_b: u64,
    }

    public struct OperatorUpdatedEvent has copy, drop {
        vault_id: ID,
        new_operator: address,
    }

    // --- Error Codes ---
    const EZeroDeposit: u64 = 1;
    const EZeroShares: u64 = 2;
    const EInvalidShareVault: u64 = 3;
    const EFeeRateTooHigh: u64 = 4;
    const EInvalidTicks: u64 = 5;
    const EInsufficientShares: u64 = 6;
    const EInvalidOperatorCap: u64 = 7;
    const EInvalidAdminCap: u64 = 8;
    const ERebalanceInProgress: u64 = 9;
    const ENotRebalancing: u64 = 10;
    const EPositionAlreadyExists: u64 = 11;
    const EInvalidReceipt: u64 = 12;
    const EInsufficientLiquidity: u64 = 13;
    const EInvalidPool: u64 = 14;
    const ESlippageExceeded: u64 = 15;
    const EWrongVersion: u64 = 16;
    const EDeprecatedFunction: u64 = 17;
    const EInvalidTreasury: u64 = 18;
    const EMathOverflow: u64 = 19;
    const EOperatorRevoked: u64 = 20;
    const EImbalancedDeposit: u64 = 21;
    const EAlreadyHarvested: u64 = 22;
    const EDustHarvest: u64 = 23;

    // --- Constants ---
    const MAX_FEE_BPS: u64 = 2500; // Maximum allowed performance fee: 25.0%
    const DEFAULT_FEE_BPS: u64 = 1000; // 10.0% performance fee on trading profits
    const MINIMUM_LIQUIDITY: u64 = 1000; // Minimum liquidity burned permanently on first deposit
    const CURRENT_VERSION: u64 = 5;
    const E18: u256 = 1_000_000_000_000_000_000;
    const MAX_REBALANCE_LOSS_BPS: u64 = 200; // Max 2.0% value drop permitted across checked Cetus rebalance
    const MIN_PERMISSIONLESS_HARVEST_RAW: u64 = 10; // Prevents 1..9 raw-unit 0%-fee dodging on permissionless harvest
    const U64_MAX: u64 = 18446744073709551615;
    const U64_MAX_U256: u256 = 18446744073709551615;
    const U128_MAX_U256: u256 = 340282366920938463463374607431768211455;
    const MAX_IDLE_DEPOSIT_EXCESS_BPS: u64 = 100; // Max 1% excess tolerance on non-refunding legacy deposit()

    /// Dynamic field key storing package compatibility version
    public struct VersionKey has copy, drop, store {}

    /// Dynamic field key locking the extracted CLMM Position ID during legacy start/finish custody
    public struct ExpectedPosKey has copy, drop, store {}

    /// Dynamic object field key for storing generic CLMM position NFT
    public struct PositionKey has copy, drop, store {}

    /// Dynamic field key storing active OperatorCap epoch on Vault and issued epoch on OperatorCap
    public struct OperatorEpochKey has copy, drop, store {}

    /// Dynamic field key pinning the authorized CLMM pool ID on a Vault
    public struct PinnedPoolKey has copy, drop, store {}

    /// Dynamic field key locking the extracted Position Move type during atomic rebalance
    public struct ExpectedPosTypeKey has copy, drop, store {}

    /// Dynamic field key enabling strict typed rebalance custody (blocks generic finish_rebalance)
    public struct StrictCustodyKey has copy, drop, store {}

    /// Dynamic field key enforcing single-use `harvest_rebalance_fees` per rebalance PTB
    public struct RebalanceFeesHarvestedKey has copy, drop, store {}

    /// Dynamic field key storing pre-rebalance Cetus value snapshot during checked rebalance
    public struct RebalanceSnapshotKey has copy, drop, store {}

    /// Dynamic field key enforcing checked value-guarded Cetus rebalance (blocks unchecked start/finish)
    public struct ValueGuardKey has copy, drop, store {}

    /// Pre-rebalance Cetus value snapshot stored on Vault UID during `start_cetus_rebalance`
    public struct RebalanceSnapshot has copy, drop, store {
        pool_id: ID,
        pre_value_b: u256,
        pre_sqrt_price: u128,
    }

    /// Hot-potato receipt guaranteeing rebalance completion within the same atomic transaction
    /// Has NO abilities: no `copy`, no `drop`, no `store`, no `key`
    public struct RebalanceReceipt<phantom CoinA, phantom CoinB> {
        vault_id: ID,
    }

    /// Hot-potato receipt (deprecated in v5)
    public struct DepositLiquidityReceipt<phantom CoinA, phantom CoinB> {
        vault_id: ID,
    }

    /// Hot-potato receipt (deprecated in v5)
    public struct WithdrawLiquidityReceipt<phantom CoinA, phantom CoinB> {
        vault_id: ID,
        shares_burned: u64,
    }

    /// Core Shared Vault Object
    public struct Vault<phantom CoinA, phantom CoinB> has key {
        id: UID,
        balance_a: Balance<CoinA>,
        balance_b: Balance<CoinB>,
        total_shares: u64,
        fee_rate_bps: u64,
        fee_treasury: address,
        clmm_position_id: Option<ID>,
        current_lower_tick: u32,
        current_upper_tick: u32,
        is_rebalancing: bool,
    }

    /// Transferable Vault LP Share Object
    public struct VaultShare<phantom CoinA, phantom CoinB> has key, store {
        id: UID,
        vault_id: ID,
        shares: u64,
    }

    /// Admin Capability (Protocol Owner)
    public struct VaultAdminCap has key, store {
        id: UID,
        vault_id: ID,
    }

    /// Operator Capability (Delegated to Automated Bot Daemon)
    public struct OperatorCap has key, store {
        id: UID,
        vault_id: ID,
    }

    // --- Internal Math & Security Helpers ---

    /// Compares two two's-complement signed 32-bit CLMM ticks encoded in u32.
    fun tick_lt(lower: u32, upper: u32): bool {
        (lower ^ 0x8000_0000u32) < (upper ^ 0x8000_0000u32)
    }

    fun mul_div_u256(a: u256, b: u256, denom: u256): u256 {
        assert!(denom > 0, EInsufficientLiquidity);
        (a * b) / denom
    }

    fun mul_div_ceil_u256(a: u256, b: u256, denom: u256): u256 {
        assert!(denom > 0, EInsufficientLiquidity);
        let prod = a * b;
        if (prod == 0) {
            0
        } else {
            ((prod - 1) / denom) + 1
        }
    }

    fun to_u64_checked(v: u256): u64 {
        assert!(v <= U64_MAX_U256, EMathOverflow);
        (v as u64)
    }

    fun to_u128_checked(v: u256): u128 {
        assert!(v <= U128_MAX_U256, EMathOverflow);
        (v as u128)
    }

    fun checked_add_u64(a: u64, b: u64): u64 {
        assert!(a <= U64_MAX - b, EMathOverflow);
        a + b
    }

    /// Fail-closed package version assertion. Unversioned vaults must be explicitly migrated first.
    fun assert_version<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>) {
        assert!(df::exists(&vault.id, VersionKey {}), EWrongVersion);
        assert!(*df::borrow<VersionKey, u64>(&vault.id, VersionKey {}) == CURRENT_VERSION, EWrongVersion);
    }

    fun vault_operator_epoch<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): u64 {
        if (df::exists(&vault.id, OperatorEpochKey {})) {
            *df::borrow<OperatorEpochKey, u64>(&vault.id, OperatorEpochKey {})
        } else {
            0
        }
    }

    fun cap_operator_epoch(cap: &OperatorCap): u64 {
        if (df::exists(&cap.id, OperatorEpochKey {})) {
            *df::borrow<OperatorEpochKey, u64>(&cap.id, OperatorEpochKey {})
        } else {
            0
        }
    }

    fun assert_operator_cap<CoinA, CoinB>(cap: &OperatorCap, vault: &Vault<CoinA, CoinB>) {
        assert!(cap.vault_id == object::uid_to_inner(&vault.id), EInvalidOperatorCap);
        assert!(cap_operator_epoch(cap) == vault_operator_epoch(vault), EOperatorRevoked);
    }

    fun assert_pinned_pool<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>, pool_id: ID) {
        if (df::exists(&vault.id, PinnedPoolKey {})) {
            assert!(*df::borrow<PinnedPoolKey, ID>(&vault.id, PinnedPoolKey {}) == pool_id, EInvalidPool);
        };
    }

    fun is_strict_custody<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): bool {
        if (df::exists(&vault.id, StrictCustodyKey {})) {
            *df::borrow<StrictCustodyKey, bool>(&vault.id, StrictCustodyKey {})
        } else {
            false
        }
    }

    fun is_value_guard_enabled<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): bool {
        if (df::exists(&vault.id, ValueGuardKey {})) {
            *df::borrow<ValueGuardKey, bool>(&vault.id, ValueGuardKey {})
        } else {
            false
        }
    }

    fun clear_rebalance_flags<CoinA, CoinB>(vault: &mut Vault<CoinA, CoinB>) {
        if (df::exists(&vault.id, RebalanceFeesHarvestedKey {})) {
            let _ = df::remove<RebalanceFeesHarvestedKey, bool>(&mut vault.id, RebalanceFeesHarvestedKey {});
        };
    }

    /// Computes total `(amt_a, amt_b)` value denominated in `CoinB` units using Q64.64 `sqrt_price`.
    /// Uses overflow-safe `u256` math: `price_b_per_a_e18 = ((sp^2 >> 64) * 1e18) >> 64`.
    fun value_in_coin_b(amt_a: u256, amt_b: u256, sqrt_price: u128): u256 {
        let sp = (sqrt_price as u256);
        let ratio_e18 = (((sp * sp) >> 64) * E18) >> 64;
        let a_in_b = if (amt_a == 0 || ratio_e18 == 0) {
            0
        } else {
            mul_div_u256(amt_a, ratio_e18, E18)
        };
        a_in_b + amt_b
    }

    /// Computes treasury performance fee (rounded DOWN so permissionless callers cannot grief LPs at 100% on dust),
    /// transfers treasury share, joins remainder into vault balances, and emits events.
    fun compound_fee_balances<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        mut fee_bal_a: Balance<CoinA>,
        mut fee_bal_b: Balance<CoinB>,
        emit_when_zero: bool,
        ctx: &mut TxContext
    ): (u64, u64) {
        let gross_a = balance::value(&fee_bal_a);
        let gross_b = balance::value(&fee_bal_b);

        if (gross_a == 0 && gross_b == 0) {
            balance::destroy_zero(fee_bal_a);
            balance::destroy_zero(fee_bal_b);
            if (emit_when_zero) {
                let vault_id = object::uid_to_inner(&vault.id);
                event::emit(PerformanceFeePaidEvent {
                    vault_id,
                    treasury: vault.fee_treasury,
                    fee_a: 0,
                    fee_b: 0,
                });
                event::emit(FeeHarvestedEvent {
                    vault_id,
                    gross_fee_a: 0,
                    gross_fee_b: 0,
                    performance_fee_a: 0,
                    performance_fee_b: 0,
                    compounded_amount_a: 0,
                    compounded_amount_b: 0,
                });
            };
            return (0, 0)
        };

        let bps = vault.fee_rate_bps;
        let perf_fee_a = if (gross_a == 0 || bps == 0) {
            0
        } else {
            to_u64_checked(mul_div_u256((gross_a as u256), (bps as u256), 10000))
        };
        let perf_fee_b = if (gross_b == 0 || bps == 0) {
            0
        } else {
            to_u64_checked(mul_div_u256((gross_b as u256), (bps as u256), 10000))
        };

        if (perf_fee_a > 0) {
            let treasury_coin_a = coin::from_balance(balance::split(&mut fee_bal_a, perf_fee_a), ctx);
            transfer::public_transfer(treasury_coin_a, vault.fee_treasury);
        };
        if (perf_fee_b > 0) {
            let treasury_coin_b = coin::from_balance(balance::split(&mut fee_bal_b, perf_fee_b), ctx);
            transfer::public_transfer(treasury_coin_b, vault.fee_treasury);
        };

        let compounded_a = balance::value(&fee_bal_a);
        let compounded_b = balance::value(&fee_bal_b);

        balance::join(&mut vault.balance_a, fee_bal_a);
        balance::join(&mut vault.balance_b, fee_bal_b);

        let vault_id = object::uid_to_inner(&vault.id);
        event::emit(PerformanceFeePaidEvent {
            vault_id,
            treasury: vault.fee_treasury,
            fee_a: perf_fee_a,
            fee_b: perf_fee_b,
        });
        event::emit(FeeHarvestedEvent {
            vault_id,
            gross_fee_a: gross_a,
            gross_fee_b: gross_b,
            performance_fee_a: perf_fee_a,
            performance_fee_b: perf_fee_b,
            compounded_amount_a: compounded_a,
            compounded_amount_b: compounded_b,
        });

        (gross_a, gross_b)
    }

    fun collect_and_compound_cetus_fees_internal<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        config: &CetusGlobalConfig,
        pool: &mut CetusPool<CoinA, CoinB>,
        ctx: &mut TxContext
    ): (u64, u64) {
        let (fee_bal_a, fee_bal_b) = {
            let pos = dof::borrow<PositionKey, CetusPosition>(&vault.id, PositionKey {});
            assert!(object::id(pool) == cetus_position::pool_id(pos), EInvalidPool);
            assert_pinned_pool(vault, object::id(pool));
            cetus_pool::collect_fee(config, pool, pos, true)
        };
        compound_fee_balances(vault, fee_bal_a, fee_bal_b, false, ctx)
    }

    fun collect_and_compound_turbos_fees_internal<CoinA, CoinB, FeeType>(
        vault: &mut Vault<CoinA, CoinB>,
        pool: &mut TurbosPool<CoinA, CoinB, FeeType>,
        positions: &mut TurbosPositions,
        deadline: u64,
        clock: &Clock,
        versioned: &TurbosVersioned,
        ctx: &mut TxContext
    ): (u64, u64) {
        let recipient = vault.fee_treasury;
        assert_pinned_pool(vault, object::id(pool));
        let (fee_coin_a, fee_coin_b) = {
            let nft = dof::borrow_mut<PositionKey, TurbosPositionNFT>(&mut vault.id, PositionKey {});
            assert!(object::id(pool) == turbos_nft::pool_id(nft), EInvalidPool);
            turbos_pm::collect_with_return_(
                pool,
                positions,
                nft,
                U64_MAX,
                U64_MAX,
                recipient,
                deadline,
                clock,
                versioned,
                ctx
            )
        };
        compound_fee_balances(vault, coin::into_balance(fee_coin_a), coin::into_balance(fee_coin_b), false, ctx)
    }

    /// Absorbs pro-rata idle vault balances (rounded up via u256) when minting active-LP shares
    /// so idle dust/reserves cannot be diluted or siphoned via deposit_*_active.
    fun absorb_pro_rata_idle<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        bal_a: &mut Balance<CoinA>,
        bal_b: &mut Balance<CoinB>,
        delta_liq: u128,
        liq_before: u128
    ): (u64, u64) {
        assert!(liq_before > 0, EInsufficientLiquidity);
        let idle_a = balance::value(&vault.balance_a);
        let idle_b = balance::value(&vault.balance_b);
        let need_idle_a = if (idle_a == 0) {
            0
        } else {
            to_u64_checked(mul_div_ceil_u256((delta_liq as u256), (idle_a as u256), (liq_before as u256)))
        };
        let need_idle_b = if (idle_b == 0) {
            0
        } else {
            to_u64_checked(mul_div_ceil_u256((delta_liq as u256), (idle_b as u256), (liq_before as u256)))
        };
        assert!(
            balance::value(bal_a) >= need_idle_a && balance::value(bal_b) >= need_idle_b,
            EInsufficientLiquidity
        );
        if (need_idle_a > 0) {
            balance::join(&mut vault.balance_a, balance::split(bal_a, need_idle_a));
        };
        if (need_idle_b > 0) {
            balance::join(&mut vault.balance_b, balance::split(bal_b, need_idle_b));
        };
        (need_idle_a, need_idle_b)
    }

    // --- Initializer & Factory ---

    /// Creates a new public non-custodial liquidity vault for CoinA/CoinB
    public fun create_vault<CoinA, CoinB>(
        fee_rate_bps: u64,
        fee_treasury: address,
        ctx: &mut TxContext
    ) {
        assert!(fee_rate_bps <= MAX_FEE_BPS, EFeeRateTooHigh);
        assert!(fee_treasury != @0x0, EInvalidTreasury);

        let vault_uid = object::new(ctx);
        let vault_id = object::uid_to_inner(&vault_uid);

        let mut vault = Vault<CoinA, CoinB> {
            id: vault_uid,
            balance_a: balance::zero<CoinA>(),
            balance_b: balance::zero<CoinB>(),
            total_shares: 0,
            fee_rate_bps,
            fee_treasury,
            clmm_position_id: option::none(),
            current_lower_tick: 0,
            current_upper_tick: 0,
            is_rebalancing: false,
        };
        df::add(&mut vault.id, VersionKey {}, CURRENT_VERSION);

        let admin_cap = VaultAdminCap {
            id: object::new(ctx),
            vault_id,
        };

        let operator_cap = OperatorCap {
            id: object::new(ctx),
            vault_id,
        };

        let sender = tx_context::sender(ctx);
        transfer::transfer(admin_cap, sender);
        transfer::transfer(operator_cap, sender);
        transfer::share_object(vault);
    }

    /// Creates a new vault using default fee rate (10%)
    public fun create_vault_default<CoinA, CoinB>(
        fee_treasury: address,
        ctx: &mut TxContext
    ) {
        create_vault<CoinA, CoinB>(DEFAULT_FEE_BPS, fee_treasury, ctx);
    }

    // --- User Actions: Deposit & Withdraw ---

    /// Deposits CoinA and CoinB into an idle vault (before a CLMM position is active), minting transferable VaultShares.
    /// Locks MINIMUM_LIQUIDITY permanently on the initial deposit to prevent share inflation attacks.
    /// Enforces proportional ratio bounds to prevent silent excess donation / front-run ratio-skew theft;
    /// callers wanting automatic excess coin refunds + slippage protection should use `deposit_exact`.
    public fun deposit<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        coin_a: Coin<CoinA>,
        coin_b: Coin<CoinB>,
        ctx: &mut TxContext
    ): VaultShare<CoinA, CoinB> {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);

        let amount_a = coin::value(&coin_a);
        let amount_b = coin::value(&coin_b);
        assert!(amount_a > 0 || amount_b > 0, EZeroDeposit);

        let cur_val_a = balance::value(&vault.balance_a);
        let cur_val_b = balance::value(&vault.balance_b);

        let shares_to_mint: u64;

        if (vault.total_shares == 0) {
            let initial_sum_u256 = (amount_a as u256) + (amount_b as u256);
            assert!(initial_sum_u256 > (MINIMUM_LIQUIDITY as u256), EInsufficientLiquidity);
            let initial_sum = to_u64_checked(initial_sum_u256);
            vault.total_shares = MINIMUM_LIQUIDITY;
            shares_to_mint = initial_sum - MINIMUM_LIQUIDITY;
        } else if (cur_val_a > 0 && cur_val_b > 0) {
            assert!(amount_a > 0 && amount_b > 0, EZeroDeposit);
            let share_a_u256 = mul_div_u256((amount_a as u256), (vault.total_shares as u256), (cur_val_a as u256));
            let share_b_u256 = mul_div_u256((amount_b as u256), (vault.total_shares as u256), (cur_val_b as u256));
            let min_share_u256 = if (share_a_u256 < share_b_u256) { share_a_u256 } else { share_b_u256 };
            shares_to_mint = to_u64_checked(min_share_u256);
            assert!(shares_to_mint > 0, EZeroShares);

            // Prevent ratio-skew theft / silent excess donation on non-refunding legacy deposit()
            let req_a = to_u64_checked(mul_div_ceil_u256((shares_to_mint as u256), (cur_val_a as u256), (vault.total_shares as u256)));
            let req_b = to_u64_checked(mul_div_ceil_u256((shares_to_mint as u256), (cur_val_b as u256), (vault.total_shares as u256)));
            let tol_a = {
                let t = to_u64_checked(mul_div_u256((req_a as u256), (MAX_IDLE_DEPOSIT_EXCESS_BPS as u256), 10000));
                if (t == 0) { 1 } else { t }
            };
            let tol_b = {
                let t = to_u64_checked(mul_div_u256((req_b as u256), (MAX_IDLE_DEPOSIT_EXCESS_BPS as u256), 10000));
                if (t == 0) { 1 } else { t }
            };
            assert!(amount_a <= checked_add_u64(req_a, tol_a), EImbalancedDeposit);
            assert!(amount_b <= checked_add_u64(req_b, tol_b), EImbalancedDeposit);
        } else if (cur_val_a > 0) {
            assert!(amount_b == 0, EImbalancedDeposit);
            shares_to_mint = to_u64_checked(mul_div_u256((amount_a as u256), (vault.total_shares as u256), (cur_val_a as u256)));
        } else if (cur_val_b > 0) {
            assert!(amount_a == 0, EImbalancedDeposit);
            shares_to_mint = to_u64_checked(mul_div_u256((amount_b as u256), (vault.total_shares as u256), (cur_val_b as u256)));
        } else {
            // total_shares > 0 while both balances are 0 -> cannot price shares safely
            abort EInsufficientLiquidity
        };

        assert!(shares_to_mint > 0, EZeroShares);

        balance::join(&mut vault.balance_a, coin::into_balance(coin_a));
        balance::join(&mut vault.balance_b, coin::into_balance(coin_b));
        vault.total_shares = checked_add_u64(vault.total_shares, shares_to_mint);

        let vault_id = object::uid_to_inner(&vault.id);
        let depositor = tx_context::sender(ctx);

        event::emit(DepositEvent {
            vault_id,
            depositor,
            shares_minted: shares_to_mint,
            amount_a,
            amount_b,
        });

        VaultShare<CoinA, CoinB> {
            id: object::new(ctx),
            vault_id,
            shares: shares_to_mint,
        }
    }

    /// Idle-vault deposit with exact proportional consumption, full refund of unused coins, and min_shares guard.
    public fun deposit_exact<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        coin_a: Coin<CoinA>,
        coin_b: Coin<CoinB>,
        min_shares: u64,
        ctx: &mut TxContext
    ): (VaultShare<CoinA, CoinB>, Coin<CoinA>, Coin<CoinB>) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);

        let amount_a = coin::value(&coin_a);
        let amount_b = coin::value(&coin_b);
        assert!(amount_a > 0 || amount_b > 0, EZeroDeposit);

        let mut bal_a = coin::into_balance(coin_a);
        let mut bal_b = coin::into_balance(coin_b);
        let cur_val_a = balance::value(&vault.balance_a);
        let cur_val_b = balance::value(&vault.balance_b);

        let shares_to_mint: u64;
        let used_a: u64;
        let used_b: u64;

        if (vault.total_shares == 0) {
            let initial_sum_u256 = (amount_a as u256) + (amount_b as u256);
            assert!(initial_sum_u256 > (MINIMUM_LIQUIDITY as u256), EInsufficientLiquidity);
            let initial_sum = to_u64_checked(initial_sum_u256);
            vault.total_shares = MINIMUM_LIQUIDITY;
            shares_to_mint = initial_sum - MINIMUM_LIQUIDITY;
            used_a = amount_a;
            used_b = amount_b;
        } else if (cur_val_a > 0 && cur_val_b > 0) {
            assert!(amount_a > 0 && amount_b > 0, EZeroDeposit);
            let share_a_u256 = mul_div_u256((amount_a as u256), (vault.total_shares as u256), (cur_val_a as u256));
            let share_b_u256 = mul_div_u256((amount_b as u256), (vault.total_shares as u256), (cur_val_b as u256));
            let min_share_u256 = if (share_a_u256 < share_b_u256) { share_a_u256 } else { share_b_u256 };
            shares_to_mint = to_u64_checked(min_share_u256);
            assert!(shares_to_mint > 0, EZeroShares);

            let req_a = to_u64_checked(mul_div_ceil_u256((shares_to_mint as u256), (cur_val_a as u256), (vault.total_shares as u256)));
            let req_b = to_u64_checked(mul_div_ceil_u256((shares_to_mint as u256), (cur_val_b as u256), (vault.total_shares as u256)));
            used_a = if (req_a > amount_a) { amount_a } else { req_a };
            used_b = if (req_b > amount_b) { amount_b } else { req_b };
        } else if (cur_val_a > 0) {
            assert!(amount_a > 0, EZeroDeposit);
            shares_to_mint = to_u64_checked(mul_div_u256((amount_a as u256), (vault.total_shares as u256), (cur_val_a as u256)));
            used_a = amount_a;
            used_b = 0;
        } else if (cur_val_b > 0) {
            assert!(amount_b > 0, EZeroDeposit);
            shares_to_mint = to_u64_checked(mul_div_u256((amount_b as u256), (vault.total_shares as u256), (cur_val_b as u256)));
            used_a = 0;
            used_b = amount_b;
        } else {
            abort EInsufficientLiquidity
        };

        assert!(shares_to_mint > 0, EZeroShares);
        assert!(shares_to_mint >= min_shares, ESlippageExceeded);

        if (used_a > 0) {
            balance::join(&mut vault.balance_a, balance::split(&mut bal_a, used_a));
        };
        if (used_b > 0) {
            balance::join(&mut vault.balance_b, balance::split(&mut bal_b, used_b));
        };
        vault.total_shares = checked_add_u64(vault.total_shares, shares_to_mint);

        let vault_id = object::uid_to_inner(&vault.id);
        event::emit(DepositEvent {
            vault_id,
            depositor: tx_context::sender(ctx),
            shares_minted: shares_to_mint,
            amount_a: used_a,
            amount_b: used_b,
        });

        let share = VaultShare<CoinA, CoinB> {
            id: object::new(ctx),
            vault_id,
            shares: shares_to_mint,
        };
        (share, coin::from_balance(bal_a, ctx), coin::from_balance(bal_b, ctx))
    }

    /// Redeems VaultShares for the underlying CoinA and CoinB pro-rata.
    /// Blocked while vault is rebalancing or while an active CLMM position is held.
    public fun withdraw<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        share: VaultShare<CoinA, CoinB>,
        ctx: &mut TxContext
    ): (Coin<CoinA>, Coin<CoinB>) {
        let VaultShare { id, vault_id, shares } = share;
        object::delete(id);

        assert!(vault_id == object::uid_to_inner(&vault.id), EInvalidShareVault);
        assert!(shares > 0, EZeroShares);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);
        assert!(vault.total_shares > shares, EInsufficientShares);

        let total_val_a = balance::value(&vault.balance_a);
        let total_val_b = balance::value(&vault.balance_b);

        let amount_a_out = to_u64_checked(mul_div_u256((shares as u256), (total_val_a as u256), (vault.total_shares as u256)));
        let amount_b_out = to_u64_checked(mul_div_u256((shares as u256), (total_val_b as u256), (vault.total_shares as u256)));

        vault.total_shares = vault.total_shares - shares;

        let coin_a = coin::take(&mut vault.balance_a, amount_a_out, ctx);
        let coin_b = coin::take(&mut vault.balance_b, amount_b_out, ctx);

        let withdrawer = tx_context::sender(ctx);
        event::emit(WithdrawEvent {
            vault_id,
            withdrawer,
            shares_burned: shares,
            amount_a_returned: amount_a_out,
            amount_b_returned: amount_b_out,
        });

        (coin_a, coin_b)
    }

    /// Splits an existing VaultShare into two separate VaultShare objects.
    public fun split_share<CoinA, CoinB>(
        share: &mut VaultShare<CoinA, CoinB>,
        split_shares: u64,
        ctx: &mut TxContext
    ): VaultShare<CoinA, CoinB> {
        assert!(split_shares > 0, EZeroShares);
        assert!(share.shares > split_shares, EInsufficientShares);

        share.shares = share.shares - split_shares;

        VaultShare<CoinA, CoinB> {
            id: object::new(ctx),
            vault_id: share.vault_id,
            shares: split_shares,
        }
    }

    /// Merges two VaultShare objects belonging to the same vault.
    public fun merge_shares<CoinA, CoinB>(
        share_to_keep: &mut VaultShare<CoinA, CoinB>,
        share_to_burn: VaultShare<CoinA, CoinB>
    ) {
        let VaultShare { id, vault_id, shares } = share_to_burn;
        object::delete(id);

        assert!(share_to_keep.vault_id == vault_id, EInvalidShareVault);
        share_to_keep.shares = checked_add_u64(share_to_keep.shares, shares);
    }

    // --- On-Chain Slippage Guard Helper for PTBs ---

    /// Asserts that a PTB swap output Balance meets `min_amount` (prevents MEV sandwiching on Cetus flash_swap).
    public fun assert_min_balance<CoinType>(bal: &Balance<CoinType>, min_amount: u64) {
        assert!(balance::value(bal) >= min_amount, ESlippageExceeded);
    }

    // --- Operator & Permissionless Yield Harvesting & Rebalancing ---

    /// Operator harvests trading fees, deducts the performance fee for treasury,
    /// and auto-compounds the remaining fees directly into vault balances.
    /// Blocked when strict custody is enabled (use `compound_cetus_fees` / `compound_turbos_fees`).
    public fun harvest_and_compound<CoinA, CoinB>(
        cap: &OperatorCap,
        vault: &mut Vault<CoinA, CoinB>,
        fee_coin_a: Coin<CoinA>,
        fee_coin_b: Coin<CoinB>,
        ctx: &mut TxContext
    ) {
        assert_operator_cap(cap, vault);
        assert_version(vault);
        assert!(!is_strict_custody(vault), EDeprecatedFunction);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(vault.total_shares > 0, EInsufficientLiquidity);

        compound_fee_balances(
            vault,
            coin::into_balance(fee_coin_a),
            coin::into_balance(fee_coin_b),
            true,
            ctx
        );
    }

    /// Deducts treasury performance fee from harvested CLMM fees during an active rebalance PTB
    /// and returns the net compounded fee coins to be redeployed directly into the new CLMM position.
    /// Single-use per rebalance PTB to prevent duplicate fee taxation of principal.
    public fun harvest_rebalance_fees<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        receipt: &RebalanceReceipt<CoinA, CoinB>,
        fee_coin_a: Coin<CoinA>,
        fee_coin_b: Coin<CoinB>,
        ctx: &mut TxContext
    ): (Coin<CoinA>, Coin<CoinB>) {
        assert_version(vault);
        assert!(receipt.vault_id == object::uid_to_inner(&vault.id), EInvalidReceipt);
        assert!(vault.is_rebalancing, ENotRebalancing);
        assert!(vault.total_shares > 0, EInsufficientLiquidity);
        assert!(!df::exists(&vault.id, RebalanceFeesHarvestedKey {}), EAlreadyHarvested);
        df::add(&mut vault.id, RebalanceFeesHarvestedKey {}, true);

        let mut fee_bal_a = coin::into_balance(fee_coin_a);
        let mut fee_bal_b = coin::into_balance(fee_coin_b);
        let gross_a = balance::value(&fee_bal_a);
        let gross_b = balance::value(&fee_bal_b);
        let bps = vault.fee_rate_bps;

        let perf_fee_a = if (gross_a == 0 || bps == 0) {
            0
        } else {
            to_u64_checked(mul_div_u256((gross_a as u256), (bps as u256), 10000))
        };
        let perf_fee_b = if (gross_b == 0 || bps == 0) {
            0
        } else {
            to_u64_checked(mul_div_u256((gross_b as u256), (bps as u256), 10000))
        };

        if (perf_fee_a > 0) {
            let treasury_coin_a = coin::from_balance(balance::split(&mut fee_bal_a, perf_fee_a), ctx);
            transfer::public_transfer(treasury_coin_a, vault.fee_treasury);
        };
        if (perf_fee_b > 0) {
            let treasury_coin_b = coin::from_balance(balance::split(&mut fee_bal_b, perf_fee_b), ctx);
            transfer::public_transfer(treasury_coin_b, vault.fee_treasury);
        };

        let compounded_a = balance::value(&fee_bal_a);
        let compounded_b = balance::value(&fee_bal_b);
        let vault_id = object::uid_to_inner(&vault.id);

        if (gross_a > 0 || gross_b > 0) {
            event::emit(PerformanceFeePaidEvent {
                vault_id,
                treasury: vault.fee_treasury,
                fee_a: perf_fee_a,
                fee_b: perf_fee_b,
            });
            event::emit(FeeHarvestedEvent {
                vault_id,
                gross_fee_a: gross_a,
                gross_fee_b: gross_b,
                performance_fee_a: perf_fee_a,
                performance_fee_b: perf_fee_b,
                compounded_amount_a: compounded_a,
                compounded_amount_b: compounded_b,
            });
        };

        (coin::from_balance(fee_bal_a, ctx), coin::from_balance(fee_bal_b, ctx))
    }

    /// Safely collects Cetus trading fees directly inside the Vault module (without leaking `&CetusPosition`),
    /// deducts performance fee to treasury, compounds the remainder into Vault balances, and returns `(gross_a, gross_b)`.
    public fun compound_cetus_fees<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        config: &CetusGlobalConfig,
        pool: &mut CetusPool<CoinA, CoinB>,
        ctx: &mut TxContext
    ): (u64, u64) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(dof::exists(&vault.id, PositionKey {}), EInsufficientLiquidity);
        assert!(vault.total_shares > 0, EInsufficientLiquidity);

        let (gross_a, gross_b) = collect_and_compound_cetus_fees_internal(vault, config, pool, ctx);
        if (gross_a > 0 || gross_b > 0) {
            assert!(
                gross_a >= MIN_PERMISSIONLESS_HARVEST_RAW || gross_b >= MIN_PERMISSIONLESS_HARVEST_RAW,
                EDustHarvest
            );
        };
        (gross_a, gross_b)
    }

    /// Safely collects Turbos trading fees directly inside the Vault module, deducts performance fee to treasury,
    /// compounds the remainder into Vault balances, and returns `(gross_a, gross_b)`.
    public fun compound_turbos_fees<CoinA, CoinB, FeeType>(
        vault: &mut Vault<CoinA, CoinB>,
        pool: &mut TurbosPool<CoinA, CoinB, FeeType>,
        positions: &mut TurbosPositions,
        deadline: u64,
        clock: &Clock,
        versioned: &TurbosVersioned,
        ctx: &mut TxContext
    ): (u64, u64) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(dof::exists(&vault.id, PositionKey {}), EInsufficientLiquidity);
        assert!(vault.total_shares > 0, EInsufficientLiquidity);

        let (gross_a, gross_b) = collect_and_compound_turbos_fees_internal(vault, pool, positions, deadline, clock, versioned, ctx);
        if (gross_a > 0 || gross_b > 0) {
            assert!(
                gross_a >= MIN_PERMISSIONLESS_HARVEST_RAW || gross_b >= MIN_PERMISSIONLESS_HARVEST_RAW,
                EDustHarvest
            );
        };
        (gross_a, gross_b)
    }

    /// Operator updates the active tick range bounds (signed two's-complement u32 comparison)
    public fun record_rebalance<CoinA, CoinB>(
        cap: &OperatorCap,
        vault: &mut Vault<CoinA, CoinB>,
        new_lower_tick: u32,
        new_upper_tick: u32,
        timestamp_ms: u64,
        ctx: &mut TxContext
    ) {
        assert_operator_cap(cap, vault);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);

        let old_lower = vault.current_lower_tick;
        let old_upper = vault.current_upper_tick;

        vault.current_lower_tick = new_lower_tick;
        vault.current_upper_tick = new_upper_tick;

        event::emit(RebalanceEvent {
            vault_id: object::uid_to_inner(&vault.id),
            operator: tx_context::sender(ctx),
            old_lower_tick: old_lower,
            old_upper_tick: old_upper,
            new_lower_tick,
            new_upper_tick,
            timestamp_ms,
        });
    }

    /// Seeding or depositing initial generic CLMM position NFT into the vault
    public fun deposit_position<CoinA, CoinB, Pos: key + store>(
        cap: &OperatorCap,
        vault: &mut Vault<CoinA, CoinB>,
        pos: Pos
    ) {
        assert_operator_cap(cap, vault);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);

        vault.clmm_position_id = option::some(object::id(&pos));
        dof::add(&mut vault.id, PositionKey {}, pos);
    }

    /// Initiates an atomic PTB rebalance.
    /// Extracts the held CLMM position NFT (if any), extracts vault coin balances, sets `is_rebalancing = true`,
    /// locks the extracted Position Move type, and issues a non-storable, non-droppable `RebalanceReceipt` hot potato.
    public fun start_rebalance<CoinA, CoinB, Pos: key + store>(
        cap: &OperatorCap,
        vault: &mut Vault<CoinA, CoinB>,
        ctx: &mut TxContext
    ): (Option<Pos>, Coin<CoinA>, Coin<CoinB>, RebalanceReceipt<CoinA, CoinB>) {
        assert_operator_cap(cap, vault);
        assert_version(vault);
        assert!(!is_value_guard_enabled(vault), EDeprecatedFunction);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);

        vault.is_rebalancing = true;

        let pos_opt = if (dof::exists(&vault.id, PositionKey {})) {
            let pos = dof::remove<PositionKey, Pos>(&mut vault.id, PositionKey {});
            vault.clmm_position_id = option::none();
            df::add(&mut vault.id, ExpectedPosTypeKey {}, type_name::with_defining_ids<Pos>());
            option::some(pos)
        } else {
            option::none()
        };

        let val_a = balance::value(&vault.balance_a);
        let val_b = balance::value(&vault.balance_b);

        let coin_a = coin::take(&mut vault.balance_a, val_a, ctx);
        let coin_b = coin::take(&mut vault.balance_b, val_b, ctx);

        let receipt = RebalanceReceipt<CoinA, CoinB> {
            vault_id: object::uid_to_inner(&vault.id),
        };

        (pos_opt, coin_a, coin_b, receipt)
    }

    /// Completes an atomic PTB rebalance by consuming the `RebalanceReceipt` hot potato.
    /// Blocked when strict typed rebalance custody is enabled; preserves Position Move type and prevents empty vault wipes.
    public fun finish_rebalance<CoinA, CoinB, Pos: key + store>(
        vault: &mut Vault<CoinA, CoinB>,
        receipt: RebalanceReceipt<CoinA, CoinB>,
        new_pos: Option<Pos>,
        return_a: Coin<CoinA>,
        return_b: Coin<CoinB>,
        new_lower_tick: u32,
        new_upper_tick: u32,
        timestamp_ms: u64,
        ctx: &mut TxContext
    ) {
        let RebalanceReceipt { vault_id } = receipt;
        assert_version(vault);
        assert!(!is_strict_custody(vault), EDeprecatedFunction);
        assert!(!is_value_guard_enabled(vault), EDeprecatedFunction);
        assert!(!df::exists(&vault.id, RebalanceSnapshotKey {}), EInvalidReceipt);
        assert!(vault_id == object::uid_to_inner(&vault.id), EInvalidReceipt);
        assert!(vault.is_rebalancing, ENotRebalancing);
        assert!(tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);
        clear_rebalance_flags(vault);

        if (df::exists(&vault.id, ExpectedPosTypeKey {})) {
            let expected_type = df::remove<ExpectedPosTypeKey, TypeName>(&mut vault.id, ExpectedPosTypeKey {});
            if (option::is_some(&new_pos)) {
                assert!(type_name::with_defining_ids<Pos>() == expected_type, EInvalidReceipt);
            };
        };

        vault.is_rebalancing = false;

        if (option::is_some(&new_pos)) {
            let pos = option::destroy_some(new_pos);
            assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);
            vault.clmm_position_id = option::some(object::id(&pos));
            dof::add(&mut vault.id, PositionKey {}, pos);
        } else {
            option::destroy_none(new_pos);
            // Prevent draining a funded vault down to zero position + zero balances
            if (vault.total_shares > 0) {
                assert!(coin::value(&return_a) > 0 || coin::value(&return_b) > 0, EInsufficientLiquidity);
            };
            vault.clmm_position_id = option::none();
        };

        balance::join(&mut vault.balance_a, coin::into_balance(return_a));
        balance::join(&mut vault.balance_b, coin::into_balance(return_b));

        let old_lower = vault.current_lower_tick;
        let old_upper = vault.current_upper_tick;

        vault.current_lower_tick = new_lower_tick;
        vault.current_upper_tick = new_upper_tick;

        event::emit(RebalanceEvent {
            vault_id: object::uid_to_inner(&vault.id),
            operator: tx_context::sender(ctx),
            old_lower_tick: old_lower,
            old_upper_tick: old_upper,
            new_lower_tick,
            new_upper_tick,
            timestamp_ms,
        });
    }

    /// Typed Cetus rebalance completion: validates pinned pool ID, non-zero & minimum liquidity, and signed ticks.
    public fun finish_cetus_rebalance<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        receipt: RebalanceReceipt<CoinA, CoinB>,
        new_pos: CetusPosition,
        return_a: Coin<CoinA>,
        return_b: Coin<CoinB>,
        new_lower_tick: u32,
        new_upper_tick: u32,
        min_new_liquidity: u128,
        timestamp_ms: u64,
        ctx: &mut TxContext
    ) {
        let RebalanceReceipt { vault_id } = receipt;
        assert_version(vault);
        assert!(!is_value_guard_enabled(vault), EDeprecatedFunction);
        assert!(!df::exists(&vault.id, RebalanceSnapshotKey {}), EInvalidReceipt);
        assert!(vault_id == object::uid_to_inner(&vault.id), EInvalidReceipt);
        assert!(vault.is_rebalancing, ENotRebalancing);
        assert!(tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);
        clear_rebalance_flags(vault);

        if (df::exists(&vault.id, ExpectedPosTypeKey {})) {
            let expected_type = df::remove<ExpectedPosTypeKey, TypeName>(&mut vault.id, ExpectedPosTypeKey {});
            assert!(type_name::with_defining_ids<CetusPosition>() == expected_type, EInvalidReceipt);
        };

        assert_pinned_pool(vault, cetus_position::pool_id(&new_pos));
        let new_liq = cetus_position::liquidity(&new_pos);
        assert!(new_liq > 0, EInsufficientLiquidity);
        assert!(new_liq >= min_new_liquidity, ESlippageExceeded);

        vault.is_rebalancing = false;
        vault.clmm_position_id = option::some(object::id(&new_pos));
        dof::add(&mut vault.id, PositionKey {}, new_pos);

        balance::join(&mut vault.balance_a, coin::into_balance(return_a));
        balance::join(&mut vault.balance_b, coin::into_balance(return_b));

        let old_lower = vault.current_lower_tick;
        let old_upper = vault.current_upper_tick;
        vault.current_lower_tick = new_lower_tick;
        vault.current_upper_tick = new_upper_tick;

        event::emit(RebalanceEvent {
            vault_id,
            operator: tx_context::sender(ctx),
            old_lower_tick: old_lower,
            old_upper_tick: old_upper,
            new_lower_tick,
            new_upper_tick,
            timestamp_ms,
        });
    }

    /// Typed Turbos rebalance completion: validates pinned pool ID, non-zero & minimum liquidity, and signed ticks.
    public fun finish_turbos_rebalance<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        receipt: RebalanceReceipt<CoinA, CoinB>,
        positions: &TurbosPositions,
        new_pos: TurbosPositionNFT,
        return_a: Coin<CoinA>,
        return_b: Coin<CoinB>,
        new_lower_tick: u32,
        new_upper_tick: u32,
        min_new_liquidity: u128,
        timestamp_ms: u64,
        ctx: &mut TxContext
    ) {
        let RebalanceReceipt { vault_id } = receipt;
        assert_version(vault);
        assert!(!df::exists(&vault.id, RebalanceSnapshotKey {}), EInvalidReceipt);
        assert!(vault_id == object::uid_to_inner(&vault.id), EInvalidReceipt);
        assert!(vault.is_rebalancing, ENotRebalancing);
        assert!(tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);
        clear_rebalance_flags(vault);

        if (df::exists(&vault.id, ExpectedPosTypeKey {})) {
            let expected_type = df::remove<ExpectedPosTypeKey, TypeName>(&mut vault.id, ExpectedPosTypeKey {});
            assert!(type_name::with_defining_ids<TurbosPositionNFT>() == expected_type, EInvalidReceipt);
        };

        assert_pinned_pool(vault, turbos_nft::pool_id(&new_pos));
        let nft_addr = object::id_to_address(&object::id(&new_pos));
        let (_, _, new_liq) = turbos_pm::get_position_info(positions, nft_addr);
        assert!(new_liq > 0, EInsufficientLiquidity);
        assert!(new_liq >= min_new_liquidity, ESlippageExceeded);

        vault.is_rebalancing = false;
        vault.clmm_position_id = option::some(object::id(&new_pos));
        dof::add(&mut vault.id, PositionKey {}, new_pos);

        balance::join(&mut vault.balance_a, coin::into_balance(return_a));
        balance::join(&mut vault.balance_b, coin::into_balance(return_b));

        let old_lower = vault.current_lower_tick;
        let old_upper = vault.current_upper_tick;
        vault.current_lower_tick = new_lower_tick;
        vault.current_upper_tick = new_upper_tick;

        event::emit(RebalanceEvent {
            vault_id,
            operator: tx_context::sender(ctx),
            old_lower_tick: old_lower,
            old_upper_tick: old_upper,
            new_lower_tick,
            new_upper_tick,
            timestamp_ms,
        });
    }

    /// Value-guarded Cetus rebalance initiation:
    /// Auto-compounds pending fees, snapshots pre-rebalance LP + idle value in `CoinB` terms
    /// at current Cetus `sqrt_price`, and locks `RebalanceSnapshotKey` so the receipt can ONLY
    /// be closed by `finish_cetus_rebalance_checked` with <= `MAX_REBALANCE_LOSS_BPS` (2.0%) value drop.
    public fun start_cetus_rebalance<CoinA, CoinB>(
        cap: &OperatorCap,
        vault: &mut Vault<CoinA, CoinB>,
        config: &CetusGlobalConfig,
        pool: &mut CetusPool<CoinA, CoinB>,
        ctx: &mut TxContext
    ): (Option<CetusPosition>, Coin<CoinA>, Coin<CoinB>, RebalanceReceipt<CoinA, CoinB>) {
        assert_operator_cap(cap, vault);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        let pool_id = object::id(pool);
        assert_pinned_pool(vault, pool_id);

        // Compound pending Cetus fees first before snapshotting pre-rebalance vault value
        if (dof::exists(&vault.id, PositionKey {}) && vault.total_shares > 0) {
            let (_, _) = collect_and_compound_cetus_fees_internal(vault, config, pool, ctx);
        };

        let pre_sqrt_price = cetus_pool::current_sqrt_price(pool);
        let (pos_a, pos_b) = if (dof::exists(&vault.id, PositionKey {})) {
            let pos = dof::borrow<PositionKey, CetusPosition>(&vault.id, PositionKey {});
            assert!(cetus_position::pool_id(pos) == pool_id, EInvalidPool);
            cetus_pool::get_position_amounts_v2(pool, object::id(pos))
        } else {
            (0, 0)
        };
        let idle_a = balance::value(&vault.balance_a);
        let idle_b = balance::value(&vault.balance_b);
        let pre_value_b = value_in_coin_b(
            (pos_a as u256) + (idle_a as u256),
            (pos_b as u256) + (idle_b as u256),
            pre_sqrt_price,
        );

        vault.is_rebalancing = true;
        df::add(
            &mut vault.id,
            RebalanceSnapshotKey {},
            RebalanceSnapshot { pool_id, pre_value_b, pre_sqrt_price },
        );

        let pos_opt = if (dof::exists(&vault.id, PositionKey {})) {
            let pos = dof::remove<PositionKey, CetusPosition>(&mut vault.id, PositionKey {});
            vault.clmm_position_id = option::none();
            df::add(&mut vault.id, ExpectedPosTypeKey {}, type_name::with_defining_ids<CetusPosition>());
            option::some(pos)
        } else {
            option::none()
        };

        let coin_a = coin::take(&mut vault.balance_a, idle_a, ctx);
        let coin_b = coin::take(&mut vault.balance_b, idle_b, ctx);
        let receipt = RebalanceReceipt<CoinA, CoinB> {
            vault_id: object::uid_to_inner(&vault.id),
        };
        (pos_opt, coin_a, coin_b, receipt)
    }

    /// Value-guarded Cetus rebalance completion:
    /// Verifies that the returned `CetusPosition` + leftover `(return_a, return_b)` preserves at least
    /// `(10_000 - MAX_REBALANCE_LOSS_BPS) / 10_000` (98.0%) of the pre-rebalance vault value,
    /// defeating compromised-operator dust-position drain attacks.
    public fun finish_cetus_rebalance_checked<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        pool: &CetusPool<CoinA, CoinB>,
        receipt: RebalanceReceipt<CoinA, CoinB>,
        new_pos: CetusPosition,
        return_a: Coin<CoinA>,
        return_b: Coin<CoinB>,
        new_lower_tick: u32,
        new_upper_tick: u32,
        min_new_liquidity: u128,
        timestamp_ms: u64,
        ctx: &mut TxContext
    ) {
        let RebalanceReceipt { vault_id } = receipt;
        assert_version(vault);
        assert!(vault_id == object::uid_to_inner(&vault.id), EInvalidReceipt);
        assert!(vault.is_rebalancing, ENotRebalancing);
        assert!(tick_lt(new_lower_tick, new_upper_tick), EInvalidTicks);
        assert!(!dof::exists(&vault.id, PositionKey {}), EPositionAlreadyExists);
        assert!(df::exists(&vault.id, RebalanceSnapshotKey {}), EInvalidReceipt);
        clear_rebalance_flags(vault);

        let snap = df::remove<RebalanceSnapshotKey, RebalanceSnapshot>(&mut vault.id, RebalanceSnapshotKey {});
        let pool_id = object::id(pool);
        assert!(pool_id == snap.pool_id, EInvalidPool);
        assert_pinned_pool(vault, pool_id);
        assert!(cetus_position::pool_id(&new_pos) == pool_id, EInvalidPool);

        if (df::exists(&vault.id, ExpectedPosTypeKey {})) {
            let expected_type = df::remove<ExpectedPosTypeKey, TypeName>(&mut vault.id, ExpectedPosTypeKey {});
            assert!(type_name::with_defining_ids<CetusPosition>() == expected_type, EInvalidReceipt);
        };

        let new_liq = cetus_position::liquidity(&new_pos);
        assert!(new_liq > 0, EInsufficientLiquidity);
        assert!(new_liq >= min_new_liquidity, ESlippageExceeded);

        // Enforce on-chain value preservation at pre-rebalance pool price
        let (post_pos_a, post_pos_b) = cetus_pool::get_position_amounts_v2(pool, object::id(&new_pos));
        let post_value_b = value_in_coin_b(
            (post_pos_a as u256) + (coin::value(&return_a) as u256),
            (post_pos_b as u256) + (coin::value(&return_b) as u256),
            snap.pre_sqrt_price,
        );
        let min_allowed_b = mul_div_u256(
            snap.pre_value_b,
            ((10000 - MAX_REBALANCE_LOSS_BPS) as u256),
            10000,
        );
        assert!(post_value_b >= min_allowed_b, ESlippageExceeded);

        vault.is_rebalancing = false;
        vault.clmm_position_id = option::some(object::id(&new_pos));
        dof::add(&mut vault.id, PositionKey {}, new_pos);

        balance::join(&mut vault.balance_a, coin::into_balance(return_a));
        balance::join(&mut vault.balance_b, coin::into_balance(return_b));

        let old_lower = vault.current_lower_tick;
        let old_upper = vault.current_upper_tick;
        vault.current_lower_tick = new_lower_tick;
        vault.current_upper_tick = new_upper_tick;

        event::emit(RebalanceEvent {
            vault_id,
            operator: tx_context::sender(ctx),
            old_lower_tick: old_lower,
            old_upper_tick: old_upper,
            new_lower_tick,
            new_upper_tick,
            timestamp_ms,
        });
    }

    // --- Deprecated Legacy Active-LP Entrypoints (Disabled in v5 for Non-Custodial Safety) ---

    /// Permanently disabled in v5; use permissionless `deposit_cetus_active` / `deposit_turbos_active`.
    public fun start_deposit_liquidity<CoinA, CoinB, Pos: key + store>(
        _cap: &OperatorCap,
        _vault: &mut Vault<CoinA, CoinB>,
    ): (Pos, DepositLiquidityReceipt<CoinA, CoinB>) {
        abort EDeprecatedFunction
    }

    /// Permanently disabled in v5; use permissionless `deposit_cetus_active` / `deposit_turbos_active`.
    public fun finish_deposit_liquidity<CoinA, CoinB, Pos: key + store>(
        _vault: &mut Vault<CoinA, CoinB>,
        _receipt: DepositLiquidityReceipt<CoinA, CoinB>,
        _pos: Pos,
        _leftover_a: Coin<CoinA>,
        _leftover_b: Coin<CoinB>,
        _deposited_a_est: u64,
        _deposited_b_est: u64,
        _shares_to_mint: u64,
        _ctx: &mut TxContext
    ): VaultShare<CoinA, CoinB> {
        abort EDeprecatedFunction
    }

    /// Permanently disabled in v5; use permissionless `withdraw_cetus_active` / `withdraw_turbos_active`.
    public fun start_withdraw_liquidity<CoinA, CoinB, Pos: key + store>(
        _cap: &OperatorCap,
        _vault: &mut Vault<CoinA, CoinB>,
        _share: VaultShare<CoinA, CoinB>,
        _ctx: &mut TxContext
    ): (Pos, Coin<CoinA>, Coin<CoinB>, WithdrawLiquidityReceipt<CoinA, CoinB>) {
        abort EDeprecatedFunction
    }

    /// Permanently disabled in v5; use permissionless `withdraw_cetus_active` / `withdraw_turbos_active`.
    public fun finish_withdraw_liquidity<CoinA, CoinB, Pos: key + store>(
        _vault: &mut Vault<CoinA, CoinB>,
        _receipt: WithdrawLiquidityReceipt<CoinA, CoinB>,
        _pos: Pos,
        _returned_a_est: u64,
        _returned_b_est: u64,
        _ctx: &mut TxContext
    ) {
        abort EDeprecatedFunction
    }

    // --- Permissionless Active-LP Deposit & Withdraw (On-Chain Liquidity & Auto-Fee-Harvest Invariants) ---

    /// Permissionlessly deposits CoinA/CoinB directly into the vault's active Cetus CLMM Position
    /// without transferring custody of the Position NFT or requiring OperatorCap.
    /// Automatically harvests & compounds accrued Cetus fees first so uncollected fees cannot be sandwiched.
    public fun deposit_cetus_active<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        config: &CetusGlobalConfig,
        pool: &mut CetusPool<CoinA, CoinB>,
        coin_a: Coin<CoinA>,
        coin_b: Coin<CoinB>,
        fix_amount: u64,
        fix_amount_a: bool,
        min_shares: u64,
        clock: &Clock,
        ctx: &mut TxContext
    ): (VaultShare<CoinA, CoinB>, Coin<CoinA>, Coin<CoinB>) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(dof::exists(&vault.id, PositionKey {}), EInsufficientLiquidity);
        assert!(vault.total_shares > 0, EInsufficientLiquidity);
        assert!(fix_amount > 0, EZeroDeposit);

        // Harvest accrued Cetus trading fees into vault idle reserves BEFORE pricing new shares
        collect_and_compound_cetus_fees_internal(vault, config, pool, ctx);

        let (liq_before, delta_liq, pay_a, pay_b, mut bal_a, mut bal_b) = {
            let mut bal_a = coin::into_balance(coin_a);
            let mut bal_b = coin::into_balance(coin_b);
            let pos = dof::borrow_mut<PositionKey, CetusPosition>(&mut vault.id, PositionKey {});
            assert!(object::id(pool) == cetus_position::pool_id(pos), EInvalidPool);

            let liq_before = cetus_position::liquidity(pos);
            assert!(liq_before > 0, EInsufficientLiquidity);

            let add_receipt = cetus_pool::add_liquidity_fix_coin(
                config,
                pool,
                pos,
                fix_amount,
                fix_amount_a,
                clock
            );
            let (pay_a, pay_b) = cetus_pool::add_liquidity_pay_amount(&add_receipt);
            let pay_bal_a = balance::split(&mut bal_a, pay_a);
            let pay_bal_b = balance::split(&mut bal_b, pay_b);
            cetus_pool::repay_add_liquidity(config, pool, pay_bal_a, pay_bal_b, add_receipt);

            let liq_after = cetus_position::liquidity(pos);
            assert!(liq_after > liq_before, EZeroDeposit);
            (liq_before, liq_after - liq_before, pay_a, pay_b, bal_a, bal_b)
        };

        let (idle_in_a, idle_in_b) = absorb_pro_rata_idle(vault, &mut bal_a, &mut bal_b, delta_liq, liq_before);
        let shares_to_mint = to_u64_checked(
            mul_div_u256((delta_liq as u256), (vault.total_shares as u256), (liq_before as u256))
        );
        assert!(shares_to_mint > 0, EZeroShares);
        assert!(shares_to_mint >= min_shares, ESlippageExceeded);

        vault.total_shares = checked_add_u64(vault.total_shares, shares_to_mint);
        let vault_id = object::uid_to_inner(&vault.id);

        event::emit(DepositEvent {
            vault_id,
            depositor: tx_context::sender(ctx),
            shares_minted: shares_to_mint,
            amount_a: pay_a + idle_in_a,
            amount_b: pay_b + idle_in_b,
        });

        let share = VaultShare<CoinA, CoinB> {
            id: object::new(ctx),
            vault_id,
            shares: shares_to_mint,
        };
        (share, coin::from_balance(bal_a, ctx), coin::from_balance(bal_b, ctx))
    }

    /// Permissionlessly redeems a user's VaultShare against the vault's active Cetus Position.
    /// Automatically harvests accrued Cetus fees first so withdrawing LPs receive their pro-rata share of yield.
    public fun withdraw_cetus_active<CoinA, CoinB>(
        vault: &mut Vault<CoinA, CoinB>,
        config: &CetusGlobalConfig,
        pool: &mut CetusPool<CoinA, CoinB>,
        share: VaultShare<CoinA, CoinB>,
        min_amount_a: u64,
        min_amount_b: u64,
        clock: &Clock,
        ctx: &mut TxContext
    ): (Coin<CoinA>, Coin<CoinB>) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(dof::exists(&vault.id, PositionKey {}), EInsufficientLiquidity);

        let VaultShare { id, vault_id: share_vault_id, shares } = share;
        object::delete(id);

        let v_id = object::uid_to_inner(&vault.id);
        assert!(share_vault_id == v_id, EInvalidShareVault);
        assert!(shares > 0, EZeroShares);
        assert!(vault.total_shares > shares, EInsufficientShares);

        // Harvest accrued Cetus trading fees BEFORE computing pro-rata idle payout
        collect_and_compound_cetus_fees_internal(vault, config, pool, ctx);

        let total_shares_before = vault.total_shares;
        let total_a = balance::value(&vault.balance_a);
        let total_b = balance::value(&vault.balance_b);
        let idle_out_a = to_u64_checked(mul_div_u256((shares as u256), (total_a as u256), (total_shares_before as u256)));
        let idle_out_b = to_u64_checked(mul_div_u256((shares as u256), (total_b as u256), (total_shares_before as u256)));

        let (rem_bal_a, rem_bal_b) = {
            let pos = dof::borrow_mut<PositionKey, CetusPosition>(&mut vault.id, PositionKey {});
            assert!(object::id(pool) == cetus_position::pool_id(pos), EInvalidPool);

            let liq_before = cetus_position::liquidity(pos);
            assert!(liq_before > 0, EInsufficientLiquidity);
            let liq_to_remove = to_u128_checked(
                mul_div_u256((shares as u256), (liq_before as u256), (total_shares_before as u256))
            );
            assert!(liq_to_remove > 0 || idle_out_a > 0 || idle_out_b > 0, EInsufficientLiquidity);

            if (liq_to_remove > 0) {
                cetus_pool::remove_liquidity(
                    config,
                    pool,
                    pos,
                    liq_to_remove,
                    clock
                )
            } else {
                (balance::zero<CoinA>(), balance::zero<CoinB>())
            }
        };

        vault.total_shares = total_shares_before - shares;

        let mut out_bal_a = balance::split(&mut vault.balance_a, idle_out_a);
        let mut out_bal_b = balance::split(&mut vault.balance_b, idle_out_b);
        balance::join(&mut out_bal_a, rem_bal_a);
        balance::join(&mut out_bal_b, rem_bal_b);

        let total_out_a = balance::value(&out_bal_a);
        let total_out_b = balance::value(&out_bal_b);
        assert!(total_out_a >= min_amount_a && total_out_b >= min_amount_b, ESlippageExceeded);

        event::emit(WithdrawEvent {
            vault_id: v_id,
            withdrawer: tx_context::sender(ctx),
            shares_burned: shares,
            amount_a_returned: total_out_a,
            amount_b_returned: total_out_b,
        });

        (coin::from_balance(out_bal_a, ctx), coin::from_balance(out_bal_b, ctx))
    }

    /// Permissionlessly deposits CoinA/CoinB directly into the vault's active Turbos CLMM Position.
    /// Automatically collects & compounds Turbos fees checkpointed on `liq_before` prior to `absorb_pro_rata_idle`.
    public fun deposit_turbos_active<CoinA, CoinB, FeeType>(
        vault: &mut Vault<CoinA, CoinB>,
        pool: &mut TurbosPool<CoinA, CoinB, FeeType>,
        positions: &mut TurbosPositions,
        coin_a: Coin<CoinA>,
        coin_b: Coin<CoinB>,
        amount_a_desired: u64,
        amount_b_desired: u64,
        min_shares: u64,
        deadline: u64,
        clock: &Clock,
        versioned: &TurbosVersioned,
        ctx: &mut TxContext
    ): (VaultShare<CoinA, CoinB>, Coin<CoinA>, Coin<CoinB>) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(dof::exists(&vault.id, PositionKey {}), EInsufficientLiquidity);
        assert!(vault.total_shares > 0, EInsufficientLiquidity);

        let in_a_val = coin::value(&coin_a);
        let in_b_val = coin::value(&coin_b);
        assert!(in_a_val > 0 || in_b_val > 0, EZeroDeposit);

        assert_pinned_pool(vault, object::id(pool));
        let (liq_before, delta_liq, mut left_bal_a, mut left_bal_b) = {
            let nft = dof::borrow_mut<PositionKey, TurbosPositionNFT>(&mut vault.id, PositionKey {});
            assert!(object::id(pool) == turbos_nft::pool_id(nft), EInvalidPool);

            let nft_addr = object::id_to_address(&object::id(nft));
            let (_, _, liq_before) = turbos_pm::get_position_info(positions, nft_addr);
            assert!(liq_before > 0, EInsufficientLiquidity);

            // increase_liquidity checkpoints accrued fees on `liq_before` into tokens_owed before adding delta_liq
            let (left_a, left_b) = turbos_pm::increase_liquidity_with_return_(
                pool,
                positions,
                vector[coin_a],
                vector[coin_b],
                nft,
                amount_a_desired,
                amount_b_desired,
                0,
                0,
                deadline,
                clock,
                versioned,
                ctx
            );

            let (_, _, liq_after) = turbos_pm::get_position_info(positions, nft_addr);
            assert!(liq_after > liq_before, EZeroDeposit);
            (liq_before, liq_after - liq_before, coin::into_balance(left_a), coin::into_balance(left_b))
        };

        // Collect checkpointed Turbos fees into vault idle reserves BEFORE absorb_pro_rata_idle
        collect_and_compound_turbos_fees_internal(vault, pool, positions, deadline, clock, versioned, ctx);

        let (_idle_in_a, _idle_in_b) = absorb_pro_rata_idle(vault, &mut left_bal_a, &mut left_bal_b, delta_liq, liq_before);
        let shares_to_mint = to_u64_checked(
            mul_div_u256((delta_liq as u256), (vault.total_shares as u256), (liq_before as u256))
        );
        assert!(shares_to_mint > 0, EZeroShares);
        assert!(shares_to_mint >= min_shares, ESlippageExceeded);

        vault.total_shares = checked_add_u64(vault.total_shares, shares_to_mint);
        let vault_id = object::uid_to_inner(&vault.id);
        let left_a_val = balance::value(&left_bal_a);
        let left_b_val = balance::value(&left_bal_b);
        let used_a = if (in_a_val >= left_a_val) { in_a_val - left_a_val } else { 0 };
        let used_b = if (in_b_val >= left_b_val) { in_b_val - left_b_val } else { 0 };

        event::emit(DepositEvent {
            vault_id,
            depositor: tx_context::sender(ctx),
            shares_minted: shares_to_mint,
            amount_a: used_a,
            amount_b: used_b,
        });

        let share = VaultShare<CoinA, CoinB> {
            id: object::new(ctx),
            vault_id,
            shares: shares_to_mint,
        };
        (share, coin::from_balance(left_bal_a, ctx), coin::from_balance(left_bal_b, ctx))
    }

    /// Permissionlessly redeems a user's VaultShare against the vault's active Turbos Position.
    /// Automatically collects & compounds Turbos fees checkpointed by decrease_liquidity before computing idle payout.
    public fun withdraw_turbos_active<CoinA, CoinB, FeeType>(
        vault: &mut Vault<CoinA, CoinB>,
        pool: &mut TurbosPool<CoinA, CoinB, FeeType>,
        positions: &mut TurbosPositions,
        share: VaultShare<CoinA, CoinB>,
        min_amount_a: u64,
        min_amount_b: u64,
        deadline: u64,
        clock: &Clock,
        versioned: &TurbosVersioned,
        ctx: &mut TxContext
    ): (Coin<CoinA>, Coin<CoinB>) {
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(dof::exists(&vault.id, PositionKey {}), EInsufficientLiquidity);

        let VaultShare { id, vault_id: share_vault_id, shares } = share;
        object::delete(id);

        let v_id = object::uid_to_inner(&vault.id);
        assert!(share_vault_id == v_id, EInvalidShareVault);
        assert!(shares > 0, EZeroShares);
        assert!(vault.total_shares > shares, EInsufficientShares);

        let total_shares_before = vault.total_shares;
        assert_pinned_pool(vault, object::id(pool));

        let (mut rem_coin_a, mut rem_coin_b, liq_to_remove) = {
            let nft = dof::borrow_mut<PositionKey, TurbosPositionNFT>(&mut vault.id, PositionKey {});
            assert!(object::id(pool) == turbos_nft::pool_id(nft), EInvalidPool);

            let nft_addr = object::id_to_address(&object::id(nft));
            let (_, _, liq_before) = turbos_pm::get_position_info(positions, nft_addr);
            assert!(liq_before > 0, EInsufficientLiquidity);
            let liq_to_remove = to_u128_checked(
                mul_div_u256((shares as u256), (liq_before as u256), (total_shares_before as u256))
            );

            if (liq_to_remove > 0) {
                let (ra, rb) = turbos_pm::decrease_liquidity_with_return_(
                    pool,
                    positions,
                    nft,
                    liq_to_remove,
                    0,
                    0,
                    deadline,
                    clock,
                    versioned,
                    ctx
                );
                (ra, rb, liq_to_remove)
            } else {
                (coin::zero<CoinA>(ctx), coin::zero<CoinB>(ctx), 0u128)
            }
        };

        // Collect checkpointed Turbos trading fees into vault idle reserves BEFORE computing idle payout
        collect_and_compound_turbos_fees_internal(vault, pool, positions, deadline, clock, versioned, ctx);

        let total_a = balance::value(&vault.balance_a);
        let total_b = balance::value(&vault.balance_b);
        let idle_out_a = to_u64_checked(mul_div_u256((shares as u256), (total_a as u256), (total_shares_before as u256)));
        let idle_out_b = to_u64_checked(mul_div_u256((shares as u256), (total_b as u256), (total_shares_before as u256)));
        assert!(liq_to_remove > 0 || idle_out_a > 0 || idle_out_b > 0, EInsufficientLiquidity);

        vault.total_shares = total_shares_before - shares;

        let idle_coin_a = coin::take(&mut vault.balance_a, idle_out_a, ctx);
        let idle_coin_b = coin::take(&mut vault.balance_b, idle_out_b, ctx);
        coin::join(&mut rem_coin_a, idle_coin_a);
        coin::join(&mut rem_coin_b, idle_coin_b);

        let total_out_a = coin::value(&rem_coin_a);
        let total_out_b = coin::value(&rem_coin_b);
        assert!(total_out_a >= min_amount_a && total_out_b >= min_amount_b, ESlippageExceeded);

        event::emit(WithdrawEvent {
            vault_id: v_id,
            withdrawer: tx_context::sender(ctx),
            shares_burned: shares,
            amount_a_returned: total_out_a,
            amount_b_returned: total_out_b,
        });

        (rem_coin_a, rem_coin_b)
    }

    // --- Admin Setters & Governance ---

    public fun set_fee_rate<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>,
        new_fee_rate_bps: u64
    ) {
        assert!(admin.vault_id == object::uid_to_inner(&vault.id), EInvalidAdminCap);
        assert_version(vault);
        assert!(new_fee_rate_bps <= MAX_FEE_BPS, EFeeRateTooHigh);
        vault.fee_rate_bps = new_fee_rate_bps;
    }

    public fun set_treasury<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>,
        new_treasury: address
    ) {
        assert!(admin.vault_id == object::uid_to_inner(&vault.id), EInvalidAdminCap);
        assert_version(vault);
        assert!(new_treasury != @0x0, EInvalidTreasury);
        vault.fee_treasury = new_treasury;
    }

    /// Monotonically upgrades the vault's compatibility version to CURRENT_VERSION (never downgrades).
    public fun migrate_version<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>
    ) {
        assert!(admin.vault_id == object::uid_to_inner(&vault.id), EInvalidAdminCap);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        if (df::exists(&vault.id, VersionKey {})) {
            let v = df::borrow_mut<VersionKey, u64>(&mut vault.id, VersionKey {});
            assert!(*v < CURRENT_VERSION, EWrongVersion);
            *v = CURRENT_VERSION;
        } else {
            df::add(&mut vault.id, VersionKey {}, CURRENT_VERSION);
        };
    }

    /// Rotates the authorized OperatorCap by incrementing the vault's operator epoch (instantly revoking prior caps)
    /// and issuing a new OperatorCap to `new_operator`.
    public fun rotate_operator<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>,
        new_operator: address,
        ctx: &mut TxContext
    ) {
        let vault_id = object::uid_to_inner(&vault.id);
        assert!(admin.vault_id == vault_id, EInvalidAdminCap);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        assert!(new_operator != @0x0, EInvalidTreasury);

        let next_epoch = checked_add_u64(vault_operator_epoch(vault), 1);
        if (df::exists(&vault.id, OperatorEpochKey {})) {
            let e = df::borrow_mut<OperatorEpochKey, u64>(&mut vault.id, OperatorEpochKey {});
            *e = next_epoch;
        } else {
            df::add(&mut vault.id, OperatorEpochKey {}, next_epoch);
        };

        let mut new_cap = OperatorCap {
            id: object::new(ctx),
            vault_id,
        };
        df::add(&mut new_cap.id, OperatorEpochKey {}, next_epoch);

        event::emit(OperatorUpdatedEvent {
            vault_id,
            new_operator,
        });
        transfer::transfer(new_cap, new_operator);
    }

    /// Pins the authorized CLMM Pool ID on the vault so active deposits, withdrawals, and typed rebalances
    /// can never target a spoofed or unauthorized pool.
    public fun pin_pool<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>,
        pool_id: ID
    ) {
        assert!(admin.vault_id == object::uid_to_inner(&vault.id), EInvalidAdminCap);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        if (df::exists(&vault.id, PinnedPoolKey {})) {
            let p = df::borrow_mut<PinnedPoolKey, ID>(&mut vault.id, PinnedPoolKey {});
            *p = pool_id;
        } else {
            df::add(&mut vault.id, PinnedPoolKey {}, pool_id);
        };
    }

    /// Enables or disables strict typed rebalance custody (blocks generic `finish_rebalance` in favor of
    /// `finish_cetus_rebalance` / `finish_turbos_rebalance`).
    public fun set_strict_rebalance_custody<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>,
        enabled: bool
    ) {
        assert!(admin.vault_id == object::uid_to_inner(&vault.id), EInvalidAdminCap);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        if (df::exists(&vault.id, StrictCustodyKey {})) {
            let s = df::borrow_mut<StrictCustodyKey, bool>(&mut vault.id, StrictCustodyKey {});
            *s = enabled;
        } else {
            df::add(&mut vault.id, StrictCustodyKey {}, enabled);
        };
    }

    /// Enables or disables on-chain value-guarded Cetus rebalance (`start_cetus_rebalance` +
    /// `finish_cetus_rebalance_checked`), blocking unchecked `start_rebalance` / `finish_cetus_rebalance`.
    public fun set_rebalance_value_guard<CoinA, CoinB>(
        admin: &VaultAdminCap,
        vault: &mut Vault<CoinA, CoinB>,
        enabled: bool
    ) {
        assert!(admin.vault_id == object::uid_to_inner(&vault.id), EInvalidAdminCap);
        assert_version(vault);
        assert!(!vault.is_rebalancing, ERebalanceInProgress);
        if (df::exists(&vault.id, ValueGuardKey {})) {
            let v = df::borrow_mut<ValueGuardKey, bool>(&mut vault.id, ValueGuardKey {});
            *v = enabled;
        } else {
            df::add(&mut vault.id, ValueGuardKey {}, enabled);
        };
    }

    public fun rebalance_value_guard<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): bool {
        is_value_guard_enabled(vault)
    }

    public fun current_version(): u64 {
        CURRENT_VERSION
    }

    public fun vault_version<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): u64 {
        if (df::exists(&vault.id, VersionKey {})) {
            *df::borrow<VersionKey, u64>(&vault.id, VersionKey {})
        } else {
            0
        }
    }

    public fun operator_epoch<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): u64 {
        vault_operator_epoch(vault)
    }

    public fun pinned_pool<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): Option<ID> {
        if (df::exists(&vault.id, PinnedPoolKey {})) {
            option::some(*df::borrow<PinnedPoolKey, ID>(&vault.id, PinnedPoolKey {}))
        } else {
            option::none()
        }
    }

    public fun strict_rebalance_custody<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): bool {
        is_strict_custody(vault)
    }

    // --- Public Getters ---

    public fun total_shares<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): u64 {
        vault.total_shares
    }

    public fun balances<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): (u64, u64) {
        (balance::value(&vault.balance_a), balance::value(&vault.balance_b))
    }

    public fun fee_rate<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): u64 {
        vault.fee_rate_bps
    }

    public fun fee_treasury<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): address {
        vault.fee_treasury
    }

    public fun current_ticks<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): (u32, u32) {
        (vault.current_lower_tick, vault.current_upper_tick)
    }

    public fun has_position<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): bool {
        dof::exists(&vault.id, PositionKey {})
    }

    public fun position_id<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): Option<ID> {
        vault.clmm_position_id
    }

    public fun clmm_position_id<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): Option<ID> {
        vault.clmm_position_id
    }

    public fun is_rebalancing<CoinA, CoinB>(vault: &Vault<CoinA, CoinB>): bool {
        vault.is_rebalancing
    }

    /// Permanently disabled in v5 to prevent permissionless Cetus `collect_fee` / `collect_reward` theft.
    /// Use `compound_cetus_fees` / `compound_turbos_fees` instead.
    public fun borrow_position<CoinA, CoinB, Pos: key + store>(_vault: &Vault<CoinA, CoinB>): &Pos {
        abort EDeprecatedFunction
    }

    public fun receipt_vault_id<CoinA, CoinB>(receipt: &RebalanceReceipt<CoinA, CoinB>): ID {
        receipt.vault_id
    }

    public fun share_shares<CoinA, CoinB>(share: &VaultShare<CoinA, CoinB>): u64 {
        share.shares
    }

    public fun share_vault_id<CoinA, CoinB>(share: &VaultShare<CoinA, CoinB>): ID {
        share.vault_id
    }

    public fun operator_cap_vault_id(cap: &OperatorCap): ID {
        cap.vault_id
    }

    public fun admin_cap_vault_id(cap: &VaultAdminCap): ID {
        cap.vault_id
    }

    public fun default_fee_bps(): u64 {
        DEFAULT_FEE_BPS
    }

    public fun max_fee_bps(): u64 {
        MAX_FEE_BPS
    }

    public fun minimum_liquidity(): u64 {
        MINIMUM_LIQUIDITY
    }

    // --- Error Code Getters for Testing ---
    #[test_only]
    public fun err_zero_deposit(): u64 { EZeroDeposit }
    #[test_only]
    public fun err_zero_shares(): u64 { EZeroShares }
    #[test_only]
    public fun err_invalid_share_vault(): u64 { EInvalidShareVault }
    #[test_only]
    public fun err_fee_rate_too_high(): u64 { EFeeRateTooHigh }
    #[test_only]
    public fun err_invalid_ticks(): u64 { EInvalidTicks }
    #[test_only]
    public fun err_insufficient_shares(): u64 { EInsufficientShares }
    #[test_only]
    public fun err_invalid_operator_cap(): u64 { EInvalidOperatorCap }
    #[test_only]
    public fun err_invalid_admin_cap(): u64 { EInvalidAdminCap }
    #[test_only]
    public fun err_rebalance_in_progress(): u64 { ERebalanceInProgress }
    #[test_only]
    public fun err_not_rebalancing(): u64 { ENotRebalancing }
    #[test_only]
    public fun err_position_already_exists(): u64 { EPositionAlreadyExists }
    #[test_only]
    public fun err_invalid_receipt(): u64 { EInvalidReceipt }
    #[test_only]
    public fun err_insufficient_liquidity(): u64 { EInsufficientLiquidity }
    #[test_only]
    public fun err_invalid_pool(): u64 { EInvalidPool }
    #[test_only]
    public fun err_slippage_exceeded(): u64 { ESlippageExceeded }
    #[test_only]
    public fun err_wrong_version(): u64 { EWrongVersion }
    #[test_only]
    public fun err_deprecated_function(): u64 { EDeprecatedFunction }
    #[test_only]
    public fun err_invalid_treasury(): u64 { EInvalidTreasury }
    #[test_only]
    public fun err_math_overflow(): u64 { EMathOverflow }
    #[test_only]
    public fun err_operator_revoked(): u64 { EOperatorRevoked }
    #[test_only]
    public fun err_imbalanced_deposit(): u64 { EImbalancedDeposit }
    #[test_only]
    public fun err_already_harvested(): u64 { EAlreadyHarvested }
    #[test_only]
    public fun err_dust_harvest(): u64 { EDustHarvest }
    #[test_only]
    public fun set_version_for_testing<CoinA, CoinB>(vault: &mut Vault<CoinA, CoinB>, version: u64) {
        if (df::exists(&vault.id, VersionKey {})) {
            let v = df::borrow_mut<VersionKey, u64>(&mut vault.id, VersionKey {});
            *v = version;
        } else {
            df::add(&mut vault.id, VersionKey {}, version);
        };
    }
    #[test_only]
    public fun remove_version_for_testing<CoinA, CoinB>(vault: &mut Vault<CoinA, CoinB>) {
        if (df::exists(&vault.id, VersionKey {})) {
            let _ = df::remove<VersionKey, u64>(&mut vault.id, VersionKey {});
        };
    }
}
