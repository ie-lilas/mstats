// Round before formatting so equal labels do not trigger a redraw. The
// integer quotient keeps half-way cases consistent across both views.
#[repr(C)]
#[derive(Debug, PartialEq, Eq)]
pub struct Rate {
    digits: i64,
    style: u8,
}

#[unsafe(no_mangle)]
pub extern "C" fn ms_rate(bytes: i64) -> Rate {
    let (unit, style) = match bytes {
        0..1_000 => (1, 0),
        1_000..999_500 => (1_000, 1),
        999_500..99_950_000 => (100_000, 2),
        99_950_000..999_500_000 => (1_000_000, 3),
        _ => (100_000_000, 4),
    };
    let quotient = bytes / unit;
    let remainder = (bytes % unit) * 2;
    let up = remainder > unit || (remainder == unit && quotient % 2 != 0);
    Rate {
        digits: quotient + i64::from(up),
        style,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn speed_labels_obey_decimal_boundaries_and_ties_to_even() {
        for (bytes, digits, style) in [
            (0, 0, 0),
            (1, 1, 0),
            (999, 999, 0),
            (1_000, 1, 1),
            (1_500, 2, 1),
            (2_500, 2, 1),
            (999_499, 999, 1),
            (999_500, 10, 2),
            (1_050_000, 10, 2),
            (99_950_000, 100, 3),
            (999_500_000, 10, 4),
            (1_150_000_000, 12, 4),
        ] {
            assert_eq!(ms_rate(bytes), Rate { digits, style });
        }
    }
}
