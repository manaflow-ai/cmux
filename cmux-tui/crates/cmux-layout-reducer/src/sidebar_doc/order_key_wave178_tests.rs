use std::time::Instant;

use super::*;

const OLD_DIGITS: &[u8; 62] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

fn old_digit(byte: u8) -> usize {
    OLD_DIGITS.iter().position(|&c| c == byte).unwrap_or(0)
}
fn old_char_of(value: usize) -> char {
    OLD_DIGITS[value] as char
}
fn old_after(a: &str) -> String {
    if a.is_empty() {
        return "V".into();
    }
    let first = old_digit(a.as_bytes()[0]);
    if first + 1 < 62 {
        return old_char_of(first + 1).to_string();
    }
    format!("{}{}", old_char_of(first), old_after(&a[1..]))
}
fn old_before(b: &str) -> String {
    let first = old_digit(b.as_bytes()[0]);
    if first >= 2 {
        return old_char_of(first - 1).to_string();
    }
    if first == 1 {
        return if b.len() > 1 { "1".into() } else { "0z".into() };
    }
    format!("0{}", old_before(&b[1..]))
}
fn old_midpoint(a: &str, b: &str) -> String {
    let (a_bytes, b_bytes) = (a.as_bytes(), b.as_bytes());
    let mut shared = 0;
    while shared < b_bytes.len() && a_bytes.get(shared).copied().unwrap_or(b'0') == b_bytes[shared]
    {
        shared += 1;
    }
    if shared > 0 {
        let rest_a = if shared <= a.len() { &a[shared..] } else { "" };
        return format!("{}{}", &b[..shared], old_midpoint(rest_a, &b[shared..]));
    }
    let low = a_bytes.first().map_or(0, |&byte| old_digit(byte));
    let high = old_digit(b_bytes[0]);
    if high - low > 1 {
        return old_char_of((low + high).div_ceil(2)).to_string();
    }
    if b.len() > 1 {
        return b[..1].to_string();
    }
    let rest_a = if a.is_empty() { "" } else { &a[1..] };
    format!("{}{}", old_char_of(low), old_after(rest_a))
}
fn old_between(low: Option<&str>, high: Option<&str>) -> String {
    let valid =
        |k: &str| !k.is_empty() && !k.ends_with('0') && k.bytes().all(|b| OLD_DIGITS.contains(&b));
    let low = low.filter(|k| valid(k));
    let high = high.filter(|k| valid(k));
    match (low, high) {
        (None, None) => "V".into(),
        (Some(l), None) => old_after(l),
        (None, Some(h)) => old_before(h),
        (Some(l), Some(h)) if l < h => old_midpoint(l, h),
        (Some(l), Some(_)) => old_after(l),
    }
}
fn old_spread(count: usize) -> Vec<String> {
    if count == 0 {
        return Vec::new();
    }
    let mut width = 1;
    let mut space = 62u128;
    while space <= (count as u128) * 2 {
        width += 1;
        space *= 62;
    }
    let step = space / (count as u128 + 1);
    (1..=count as u128)
        .map(|index| {
            let mut value = index * step;
            let mut digits = vec![b'0'; width];
            for slot in (0..width).rev() {
                digits[slot] = OLD_DIGITS[(value % 62) as usize];
                value /= 62;
            }
            let text = String::from_utf8(digits).unwrap_or_default();
            text.trim_end_matches('0').to_string()
        })
        .collect()
}

#[test]
fn order_key_iterative_and_lut_match_recursive_reference_exactly() {
    let keys = [
        "00001", "0001", "001", "01", "0z", "1", "11", "1z", "V", "Va", "Vz", "z", "zz", "zzzz",
        "zzzzzV", "zzzzzz",
    ];
    for a in &keys {
        assert_eq!(between(Some(a), None), old_between(Some(a), None));
        assert_eq!(between(None, Some(a)), old_between(None, Some(a)));
        for b in &keys {
            assert_eq!(
                between(Some(a), Some(b)),
                old_between(Some(a), Some(b)),
                "mismatch for ({a:?}, {b:?})"
            );
        }
    }
    for n in [0usize, 1, 2, 10, 61, 62, 100, 500, 4000] {
        assert_eq!(spread(n), old_spread(n), "spread mismatch for n={n}");
    }
    // Verify sequence produces strictly increasing valid keys
    let seq = sequence(Some("zzzz"), Some("zzzzzz"), 64);
    assert_eq!(seq.len(), 64);
    for w in seq.windows(2) {
        assert!(is_valid(&w[0]) && is_valid(&w[1]));
        assert!(w[0] < w[1]);
    }
}

#[test]
#[ignore = "manual microbenchmark"]
fn bench_wave178_order_key() {
    let pairs = [
        (Some("zzzzzzzz"), None),
        (None, Some("00000001")),
        (Some("0000zzzzz"), Some("0001")),
        (Some("ABCDEFGH1"), Some("ABCDEFGH2")),
        (Some("zzzzzV"), Some("zzzzzW")),
    ];
    let mut acc = 0usize;
    let t0 = Instant::now();
    for _ in 0..200_000 {
        for &(a, b) in &pairs {
            acc = acc.wrapping_add(old_between(a, b).len());
        }
    }
    let old_between_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let t1 = Instant::now();
    for _ in 0..200_000 {
        for &(a, b) in &pairs {
            acc = acc.wrapping_add(between(a, b).len());
        }
    }
    let new_between_ms = t1.elapsed().as_secs_f64() * 1000.0;

    let t2 = Instant::now();
    for _ in 0..2_000 {
        acc = acc.wrapping_add(old_spread(500).len());
    }
    let old_spread_ms = t2.elapsed().as_secs_f64() * 1000.0;
    let t3 = Instant::now();
    for _ in 0..2_000 {
        acc = acc.wrapping_add(spread(500).len());
    }
    let new_spread_ms = t3.elapsed().as_secs_f64() * 1000.0;

    println!(
        "BENCH order_key_between: old={old_between_ms:.2}ms new={new_between_ms:.2}ms speedup={:.2}x",
        old_between_ms / new_between_ms
    );
    println!(
        "BENCH order_key_spread_500: old={old_spread_ms:.2}ms new={new_spread_ms:.2}ms speedup={:.2}x (acc={acc})",
        old_spread_ms / new_spread_ms
    );
}
