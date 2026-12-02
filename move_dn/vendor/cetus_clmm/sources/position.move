#[allow(unused_field)]
module cetusclmm::position {
    use integer_mate::i32::I32;

    public struct Position has key, store {
        id: UID,
        pool: ID,
        liquidity: u128,
        tick_lower: u32,
        tick_upper: u32,
        dummy: vector<I32>,
    }

    public fun pool_id(pos: &Position): ID {
        pos.pool
    }

    public fun liquidity(pos: &Position): u128 {
        pos.liquidity
    }

    public(package) fun new_position(
        pool: ID,
        tick_lower: u32,
        tick_upper: u32,
        ctx: &mut TxContext,
    ): Position {
        Position {
            id: object::new(ctx),
            pool,
            liquidity: 0,
            tick_lower,
            tick_upper,
            dummy: vector[],
        }
    }

    public(package) fun destroy_position(pos: Position) {
        let Position { id, pool: _, liquidity, tick_lower: _, tick_upper: _, dummy: _ } = pos;
        assert!(liquidity == 0, 100);
        object::delete(id);
    }

    public(package) fun add_liq(pos: &mut Position, delta: u128) {
        pos.liquidity = pos.liquidity + delta;
    }

    public(package) fun sub_liq(pos: &mut Position, delta: u128) {
        pos.liquidity = pos.liquidity - delta;
    }

    #[test_only]
    public fun new_for_testing(pool: ID, liquidity: u128, ctx: &mut TxContext): Position {
        Position {
            id: object::new(ctx),
            pool,
            liquidity,
            tick_lower: 0,
            tick_upper: 100,
            dummy: vector[],
        }
    }

    #[test_only]
    public fun destroy_for_testing(pos: Position) {
        let Position { id, pool: _, liquidity: _, tick_lower: _, tick_upper: _, dummy: _ } = pos;
        object::delete(id);
    }
}

