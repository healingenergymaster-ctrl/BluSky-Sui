module lending_core::pool {
    use sui::balance::{Self, Balance};

    public struct Pool<phantom CoinType> has key, store {
        id: UID,
        balance: Balance<CoinType>,
        decimal: u8,
    }

    public fun get_coin_decimal<CoinType>(pool: &Pool<CoinType>): u8 {
        pool.decimal
    }

    public fun convert_amount(amount: u64, from_decimal: u8, to_decimal: u8): u64 {
        if (from_decimal == to_decimal) {
            return amount
        };
        let mut factor: u128 = 1;
        if (to_decimal > from_decimal) {
            let mut diff = to_decimal - from_decimal;
            while (diff > 0) {
                factor = factor * 10;
                diff = diff - 1;
            };
            (((amount as u128) * factor) as u64)
        } else {
            let mut diff = from_decimal - to_decimal;
            while (diff > 0) {
                factor = factor * 10;
                diff = diff - 1;
            };
            (((amount as u128) / factor) as u64)
        }
    }

    public fun normal_amount<CoinType>(pool: &Pool<CoinType>, amount: u64): u64 {
        convert_amount(amount, pool.decimal, 9)
    }

    public fun unnormal_amount<CoinType>(pool: &Pool<CoinType>, amount: u64): u64 {
        convert_amount(amount, 9, pool.decimal)
    }

    public(package) fun deposit_balance<CoinType>(pool: &mut Pool<CoinType>, bal: Balance<CoinType>) {
        balance::join(&mut pool.balance, bal);
    }

    public(package) fun withdraw_balance<CoinType>(pool: &mut Pool<CoinType>, amount: u64): Balance<CoinType> {
        if (amount == 0) {
            return balance::zero<CoinType>()
        };
        balance::split(&mut pool.balance, amount)
    }

    #[test_only]
    public fun new_for_testing<CoinType>(
        initial_balance: Balance<CoinType>,
        decimal: u8,
        ctx: &mut TxContext,
    ): Pool<CoinType> {
        Pool {
            id: object::new(ctx),
            balance: initial_balance,
            decimal,
        }
    }

    #[test_only]
    public fun destroy_for_testing<CoinType>(pool: Pool<CoinType>) {
        let Pool { id, balance, decimal: _ } = pool;
        balance::destroy_for_testing(balance);
        object::delete(id);
    }
}

