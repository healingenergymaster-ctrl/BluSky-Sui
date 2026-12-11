module turbos_clmm::math_tick {
    use turbos_clmm::i32::{Self, I32};

    const MAX_TICK: u32 = 443636;
    const MAX_U256: u256 = 0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff;

    /// Exact Q64.64 sqrt(1.0001^tick) implementation matching Turbos CLMM / Uniswap v3 tick math.
    public fun sqrt_price_from_tick_index(tick: I32): u128 {
        let abs_tick = i32::abs_val(tick);
        assert!(abs_tick <= MAX_TICK, 1);

        let mut ratio: u256 = if ((abs_tick & 0x1) != 0) {
            0xfffcb933bd6fad37aa2d162d1a594001u256
        } else {
            0x100000000000000000000000000000000u256
        };
        if ((abs_tick & 0x2) != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213au256) >> 128;
        if ((abs_tick & 0x4) != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdccu256) >> 128;
        if ((abs_tick & 0x8) != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0u256) >> 128;
        if ((abs_tick & 0x10) != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644u256) >> 128;
        if ((abs_tick & 0x20) != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0u256) >> 128;
        if ((abs_tick & 0x40) != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861u256) >> 128;
        if ((abs_tick & 0x80) != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053u256) >> 128;
        if ((abs_tick & 0x100) != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4u256) >> 128;
        if ((abs_tick & 0x200) != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54u256) >> 128;
        if ((abs_tick & 0x400) != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3u256) >> 128;
        if ((abs_tick & 0x800) != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9u256) >> 128;
        if ((abs_tick & 0x1000) != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825u256) >> 128;
        if ((abs_tick & 0x2000) != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5u256) >> 128;
        if ((abs_tick & 0x4000) != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7u256) >> 128;
        if ((abs_tick & 0x8000) != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6u256) >> 128;
        if ((abs_tick & 0x10000) != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9u256) >> 128;
        if ((abs_tick & 0x20000) != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604u256) >> 128;
        if ((abs_tick & 0x40000) != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98u256) >> 128;

        if (!i32::is_neg(tick) && abs_tick > 0) {
            ratio = MAX_U256 / ratio;
        };

        let rem = ratio % (1u256 << 64);
        let q64 = (ratio >> 64) + if (rem == 0) { 0 } else { 1 };
        (q64 as u128)
    }
}
