#[allow(unused_field, unused_variable)]
module oracle::oracle {
    use sui::clock::{Self, Clock};
    use sui::table::{Self, Table};

    public struct Price has store, copy, drop {
        value: u256,
        decimal: u8,
        timestamp: u64,
    }

    public struct PriceOracle has key {
        id: UID,
        update_interval: u64,
        prices: Table<u8, Price>,
    }

    /// Exact Mainnet signature: oracle::oracle::get_token_price(&Clock, &PriceOracle, u8) -> (bool, u256, u8)
    public fun get_token_price(
        clock: &Clock,
        price_oracle: &PriceOracle,
        oracle_id: u8,
    ): (bool, u256, u8) {
        if (!table::contains(&price_oracle.prices, oracle_id)) {
            return (false, 0, 0)
        };
        let p = table::borrow(&price_oracle.prices, oracle_id);
        let now = clock::timestamp_ms(clock);
        let is_valid = if (now >= p.timestamp) {
            (now - p.timestamp) <= price_oracle.update_interval
        } else {
            true
        };
        (is_valid, p.value, p.decimal)
    }

    /// Exact Mainnet signature: oracle::oracle::safe_decimal(&PriceOracle, u8) -> u8
    public fun safe_decimal(price_oracle: &PriceOracle, oracle_id: u8): u8 {
        if (!table::contains(&price_oracle.prices, oracle_id)) {
            return 0
        };
        table::borrow(&price_oracle.prices, oracle_id).decimal
    }

    #[test_only]
    public fun new_for_testing(update_interval: u64, ctx: &mut TxContext): PriceOracle {
        PriceOracle {
            id: object::new(ctx),
            update_interval,
            prices: table::new<u8, Price>(ctx),
        }
    }

    #[test_only]
    public fun set_price_for_testing(
        price_oracle: &mut PriceOracle,
        oracle_id: u8,
        value: u256,
        decimal: u8,
        timestamp: u64,
    ) {
        if (table::contains(&price_oracle.prices, oracle_id)) {
            let p = table::borrow_mut(&mut price_oracle.prices, oracle_id);
            p.value = value;
            p.decimal = decimal;
            p.timestamp = timestamp;
        } else {
            table::add(&mut price_oracle.prices, oracle_id, Price { value, decimal, timestamp });
        };
    }

    #[test_only]
    public fun destroy_for_testing(price_oracle: PriceOracle) {
        let PriceOracle { id, update_interval: _, prices } = price_oracle;
        table::drop(prices);
        object::delete(id);
    }
}

