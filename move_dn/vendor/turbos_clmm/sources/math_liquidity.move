module turbos_clmm::math_liquidity {
    const Q64: u256 = 18446744073709551616;

    public fun get_liquidity_for_amount_a(
        mut sqrt_price_a: u128,
        mut sqrt_price_b: u128,
        amount_a: u128,
    ): u128 {
        if (sqrt_price_a > sqrt_price_b) {
            let tmp = sqrt_price_a;
            sqrt_price_a = sqrt_price_b;
            sqrt_price_b = tmp;
        };
        let diff = (sqrt_price_b - sqrt_price_a) as u256;
        if (diff == 0 || amount_a == 0) return 0;
        let intermediate = ((sqrt_price_a as u256) * (sqrt_price_b as u256)) / Q64;
        (((amount_a as u256) * intermediate) / diff) as u128
    }

    public fun get_liquidity_for_amount_b(
        mut sqrt_price_a: u128,
        mut sqrt_price_b: u128,
        amount_b: u128,
    ): u128 {
        if (sqrt_price_a > sqrt_price_b) {
            let tmp = sqrt_price_a;
            sqrt_price_a = sqrt_price_b;
            sqrt_price_b = tmp;
        };
        let diff = (sqrt_price_b - sqrt_price_a) as u256;
        if (diff == 0 || amount_b == 0) return 0;
        (((amount_b as u256) * Q64) / diff) as u128
    }

    public fun get_liquidity_for_amounts(
        sqrt_price: u128,
        mut sqrt_price_a: u128,
        mut sqrt_price_b: u128,
        amount_a: u128,
        amount_b: u128,
    ): u128 {
        if (sqrt_price_a > sqrt_price_b) {
            let tmp = sqrt_price_a;
            sqrt_price_a = sqrt_price_b;
            sqrt_price_b = tmp;
        };
        if (sqrt_price <= sqrt_price_a) {
            get_liquidity_for_amount_a(sqrt_price_a, sqrt_price_b, amount_a)
        } else if (sqrt_price < sqrt_price_b) {
            let liq_a = get_liquidity_for_amount_a(sqrt_price, sqrt_price_b, amount_a);
            let liq_b = get_liquidity_for_amount_b(sqrt_price_a, sqrt_price, amount_b);
            if (liq_a < liq_b) { liq_a } else { liq_b }
        } else {
            get_liquidity_for_amount_b(sqrt_price_a, sqrt_price_b, amount_b)
        }
    }

    public fun get_amount_a_for_liquidity(
        mut sqrt_price_a: u128,
        mut sqrt_price_b: u128,
        liquidity: u128,
    ): u128 {
        if (sqrt_price_a > sqrt_price_b) {
            let tmp = sqrt_price_a;
            sqrt_price_a = sqrt_price_b;
            sqrt_price_b = tmp;
        };
        if (liquidity == 0 || sqrt_price_a == 0 || sqrt_price_b == 0) return 0;
        let num = ((liquidity as u256) << 64) * ((sqrt_price_b - sqrt_price_a) as u256);
        let den = (sqrt_price_b as u256) * (sqrt_price_a as u256);
        (num / den) as u128
    }

    public fun get_amount_b_for_liquidity(
        mut sqrt_price_a: u128,
        mut sqrt_price_b: u128,
        liquidity: u128,
    ): u128 {
        if (sqrt_price_a > sqrt_price_b) {
            let tmp = sqrt_price_a;
            sqrt_price_a = sqrt_price_b;
            sqrt_price_b = tmp;
        };
        if (liquidity == 0) return 0;
        (((liquidity as u256) * ((sqrt_price_b - sqrt_price_a) as u256)) >> 64) as u128
    }

    public fun get_amount_for_liquidity(
        sqrt_price: u128,
        mut sqrt_price_a: u128,
        mut sqrt_price_b: u128,
        liquidity: u128,
    ): (u128, u128) {
        if (sqrt_price_a > sqrt_price_b) {
            let tmp = sqrt_price_a;
            sqrt_price_a = sqrt_price_b;
            sqrt_price_b = tmp;
        };
        if (sqrt_price <= sqrt_price_a) {
            (get_amount_a_for_liquidity(sqrt_price_a, sqrt_price_b, liquidity), 0)
        } else if (sqrt_price < sqrt_price_b) {
            (
                get_amount_a_for_liquidity(sqrt_price, sqrt_price_b, liquidity),
                get_amount_b_for_liquidity(sqrt_price_a, sqrt_price, liquidity),
            )
        } else {
            (0, get_amount_b_for_liquidity(sqrt_price_a, sqrt_price_b, liquidity))
        }
    }
}
