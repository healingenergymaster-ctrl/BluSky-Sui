#[allow(unused_field, unused_type_parameter, unused_variable)]
module turbos_clmm::pool {
    use sui::balance::{Self, Balance};
    use sui::clock::Clock;
    use sui::coin::{Self, Coin};

    const E18: u256 = 1_000_000_000_000_000_000;
    const FEE_DENOM: u256 = 1_000_000;

    public struct Versioned has key, store {
        id: UID,
        version: u64,
    }

    public struct PoolRewardVault<phantom CoinType> has key, store {
        id: UID,
        coin: Balance<CoinType>,
    }

    public struct Pool<phantom CoinTypeA, phantom CoinTypeB, phantom FeeType> has key, store {
        id: UID,
        bal_a: Balance<CoinTypeA>,
        bal_b: Balance<CoinTypeB>,
        fee_a: Balance<CoinTypeA>,
        fee_b: Balance<CoinTypeB>,
        sqrt_price: u128,
        tick_spacing: u32,
        fee_rate: u32,
    }

    public struct FlashSwapReceipt<phantom CoinTypeA, phantom CoinTypeB> {
        pool_id: ID,
        a_to_b: bool,
        pay_amount: u64,
    }

    fun sqrt_price_to_ratio_e18(sqrt_price: u128): u256 {
        let sp = (sqrt_price as u256);
        (((sp * sp) >> 64) * E18) >> 64
    }

    public fun get_pool_sqrt_price<CoinTypeA, CoinTypeB, FeeType>(
        pool: &Pool<CoinTypeA, CoinTypeB, FeeType>,
    ): u128 {
        pool.sqrt_price
    }

    public fun get_pool_tick_spacing<CoinTypeA, CoinTypeB, FeeType>(
        pool: &Pool<CoinTypeA, CoinTypeB, FeeType>,
    ): u32 {
        pool.tick_spacing
    }

    public fun flash_swap<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        _recipient: address,
        a_to_b: bool,
        amount_specified: u128,
        amount_specified_is_input: bool,
        sqrt_price_limit: u128,
        _clock: &Clock,
        _versioned: &Versioned,
        ctx: &mut TxContext,
    ): (Coin<CoinTypeA>, Coin<CoinTypeB>, FlashSwapReceipt<CoinTypeA, CoinTypeB>) {
        // Mirror Mainnet Turbos sqrt_price_limit directional guard
        if (a_to_b) {
            assert!(sqrt_price_limit < pool.sqrt_price, 26);
        } else {
            assert!(sqrt_price_limit > pool.sqrt_price, 26);
        };
        let ratio_e18 = sqrt_price_to_ratio_e18(pool.sqrt_price);
        let fee_num = FEE_DENOM - (pool.fee_rate as u256);
        let amount = (amount_specified as u64);
        if (a_to_b) {
            if (amount_specified_is_input) {
                let net_a = ((amount as u256) * fee_num) / FEE_DENOM;
                let out_b = ((net_a * ratio_e18) / E18) as u64;
                (
                    coin::zero<CoinTypeA>(ctx),
                    coin::from_balance(balance::split(&mut pool.bal_b, out_b), ctx),
                    FlashSwapReceipt { pool_id: object::id(pool), a_to_b: true, pay_amount: amount },
                )
            } else {
                let out_b = amount;
                let net_a = (((out_b as u256) * E18) + ratio_e18 - 1) / ratio_e18;
                let pay_a = (((net_a * FEE_DENOM) + fee_num - 1) / fee_num) as u64;
                (
                    coin::zero<CoinTypeA>(ctx),
                    coin::from_balance(balance::split(&mut pool.bal_b, out_b), ctx),
                    FlashSwapReceipt { pool_id: object::id(pool), a_to_b: true, pay_amount: pay_a },
                )
            }
        } else {
            if (amount_specified_is_input) {
                let net_b = ((amount as u256) * fee_num) / FEE_DENOM;
                let out_a = ((net_b * E18) / ratio_e18) as u64;
                (
                    coin::from_balance(balance::split(&mut pool.bal_a, out_a), ctx),
                    coin::zero<CoinTypeB>(ctx),
                    FlashSwapReceipt { pool_id: object::id(pool), a_to_b: false, pay_amount: amount },
                )
            } else {
                let out_a = amount;
                let net_b = (((out_a as u256) * ratio_e18) + E18 - 1) / E18;
                let pay_b = (((net_b * FEE_DENOM) + fee_num - 1) / fee_num) as u64;
                (
                    coin::from_balance(balance::split(&mut pool.bal_a, out_a), ctx),
                    coin::zero<CoinTypeB>(ctx),
                    FlashSwapReceipt { pool_id: object::id(pool), a_to_b: false, pay_amount: pay_b },
                )
            }
        }
    }

    public fun get_flash_swap_receipt_info<CoinTypeA, CoinTypeB>(
        receipt: &FlashSwapReceipt<CoinTypeA, CoinTypeB>,
    ): (ID, bool, u64) {
        (receipt.pool_id, receipt.a_to_b, receipt.pay_amount)
    }

    public fun repay_flash_swap<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        coin_a: Coin<CoinTypeA>,
        coin_b: Coin<CoinTypeB>,
        receipt: FlashSwapReceipt<CoinTypeA, CoinTypeB>,
        _versioned: &Versioned,
    ) {
        let FlashSwapReceipt { pool_id, a_to_b, pay_amount } = receipt;
        assert!(pool_id == object::id(pool), 24);
        let bal_a = coin::into_balance(coin_a);
        let bal_b = coin::into_balance(coin_b);
        if (a_to_b) {
            assert!(balance::value(&bal_a) == pay_amount, 25);
            balance::destroy_zero(bal_b);
            balance::join(&mut pool.bal_a, bal_a);
        } else {
            assert!(balance::value(&bal_b) == pay_amount, 25);
            balance::destroy_zero(bal_a);
            balance::join(&mut pool.bal_b, bal_b);
        };
    }

    public(package) fun deposit_balances<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        a: Balance<CoinTypeA>,
        b: Balance<CoinTypeB>,
    ) {
        balance::join(&mut pool.bal_a, a);
        balance::join(&mut pool.bal_b, b);
    }

    public(package) fun take_balances<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        out_a: u64,
        out_b: u64,
        ctx: &mut TxContext,
    ): (Coin<CoinTypeA>, Coin<CoinTypeB>) {
        (
            coin::from_balance(balance::split(&mut pool.bal_a, out_a), ctx),
            coin::from_balance(balance::split(&mut pool.bal_b, out_b), ctx),
        )
    }

    public(package) fun take_fees<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        amount_a_max: u64,
        amount_b_max: u64,
        ctx: &mut TxContext,
    ): (Coin<CoinTypeA>, Coin<CoinTypeB>) {
        let avail_a = balance::value(&pool.fee_a);
        let avail_b = balance::value(&pool.fee_b);
        let take_a = if (avail_a < amount_a_max) { avail_a } else { amount_a_max };
        let take_b = if (avail_b < amount_b_max) { avail_b } else { amount_b_max };
        (
            coin::from_balance(balance::split(&mut pool.fee_a, take_a), ctx),
            coin::from_balance(balance::split(&mut pool.fee_b, take_b), ctx),
        )
    }

    public(package) fun take_reward_from_vault<RewardCoin>(
        vault: &mut PoolRewardVault<RewardCoin>,
        amount: u64,
        ctx: &mut TxContext,
    ): Coin<RewardCoin> {
        let avail = balance::value(&vault.coin);
        let take = if (avail < amount) { avail } else { amount };
        coin::from_balance(balance::split(&mut vault.coin, take), ctx)
    }

    #[test_only]
    public fun new_versioned_for_testing(ctx: &mut TxContext): Versioned {
        Versioned { id: object::new(ctx), version: 1 }
    }

    #[test_only]
    public fun destroy_versioned_for_testing(v: Versioned) {
        let Versioned { id, version: _ } = v;
        object::delete(id);
    }

    #[test_only]
    public fun new_reward_vault_for_testing<RewardCoin>(
        coin: Balance<RewardCoin>,
        ctx: &mut TxContext,
    ): PoolRewardVault<RewardCoin> {
        PoolRewardVault { id: object::new(ctx), coin }
    }

    #[test_only]
    public fun destroy_reward_vault_for_testing<RewardCoin>(v: PoolRewardVault<RewardCoin>) {
        let PoolRewardVault { id, coin } = v;
        balance::destroy_for_testing(coin);
        object::delete(id);
    }

    #[test_only]
    public fun new_for_testing<CoinTypeA, CoinTypeB, FeeType>(
        bal_a: Balance<CoinTypeA>,
        bal_b: Balance<CoinTypeB>,
        sqrt_price: u128,
        tick_spacing: u32,
        fee_rate: u32,
        ctx: &mut TxContext,
    ): Pool<CoinTypeA, CoinTypeB, FeeType> {
        Pool {
            id: object::new(ctx),
            bal_a,
            bal_b,
            fee_a: balance::zero<CoinTypeA>(),
            fee_b: balance::zero<CoinTypeB>(),
            sqrt_price,
            tick_spacing,
            fee_rate,
        }
    }

    #[test_only]
    public fun set_sqrt_price_for_testing<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        new_sqrt_price: u128,
    ) {
        pool.sqrt_price = new_sqrt_price;
    }

    #[test_only]
    public fun add_fees_for_testing<CoinTypeA, CoinTypeB, FeeType>(
        pool: &mut Pool<CoinTypeA, CoinTypeB, FeeType>,
        fee_a: Balance<CoinTypeA>,
        fee_b: Balance<CoinTypeB>,
    ) {
        balance::join(&mut pool.fee_a, fee_a);
        balance::join(&mut pool.fee_b, fee_b);
    }

    #[test_only]
    public fun destroy_for_testing<CoinTypeA, CoinTypeB, FeeType>(
        pool: Pool<CoinTypeA, CoinTypeB, FeeType>,
    ) {
        let Pool { id, bal_a, bal_b, fee_a, fee_b, sqrt_price: _, tick_spacing: _, fee_rate: _ } = pool;
        balance::destroy_for_testing(bal_a);
        balance::destroy_for_testing(bal_b);
        balance::destroy_for_testing(fee_a);
        balance::destroy_for_testing(fee_b);
        object::delete(id);
    }
}
