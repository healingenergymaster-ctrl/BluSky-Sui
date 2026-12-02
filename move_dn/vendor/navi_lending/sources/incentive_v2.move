module lending_core::incentive_v2 {
    public struct Incentive has key, store {
        id: UID,
    }

    #[test_only]
    public fun new_for_testing(ctx: &mut TxContext): Incentive {
        Incentive { id: object::new(ctx) }
    }

    #[test_only]
    public fun destroy_for_testing(inc: Incentive) {
        let Incentive { id } = inc;
        object::delete(id);
    }
}

