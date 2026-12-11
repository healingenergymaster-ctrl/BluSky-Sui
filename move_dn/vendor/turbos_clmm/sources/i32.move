module turbos_clmm::i32 {
    public struct I32 has copy, drop, store {
        bits: u32,
    }

    public fun zero(): I32 {
        I32 { bits: 0 }
    }

    public fun from_u32(v: u32): I32 {
        I32 { bits: v }
    }

    public fun from_u32_neg(v: u32, is_neg: bool): I32 {
        if (!is_neg || v == 0) {
            I32 { bits: v }
        } else {
            let bits = ((0x100000000u64 - (v as u64)) as u32);
            I32 { bits }
        }
    }

    public fun is_neg(v: I32): bool {
        (v.bits & 0x80000000u32) != 0
    }

    public(package) fun bits_of(v: I32): u32 {
        v.bits
    }

    public(package) fun abs_val(v: I32): u32 {
        if (v.bits < 0x80000000u32) {
            v.bits
        } else {
            ((0x100000000u64 - (v.bits as u64)) as u32)
        }
    }
}
