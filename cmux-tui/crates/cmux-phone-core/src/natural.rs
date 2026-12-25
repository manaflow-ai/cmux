//! A Finder-like order (`localizedStandardCompare`): case-insensitive, with
//! digit runs compared as numbers ("iPhone 9" before "iPhone 17").
use std::cmp::Ordering;

fn next_chunk<'a>(rest: &mut &'a str) -> Option<(bool, &'a str)> {
    let first = rest.as_bytes().first()?;
    let is_digit = first.is_ascii_digit();
    // ASCII digits (0x30..=0x39) are single-byte UTF-8 and never appear as
    // multi-byte continuation bytes, so transitions always land on char boundaries.
    let split = rest
        .as_bytes()
        .iter()
        .position(|byte| byte.is_ascii_digit() != is_digit)
        .unwrap_or(rest.len());
    let head = rest.get(..split)?;
    *rest = rest.get(split..).unwrap_or("");
    Some((is_digit, head))
}

fn compare_digits(lhs: &str, rhs: &str) -> Ordering {
    let lhs_trim = lhs.trim_start_matches('0');
    let rhs_trim = rhs.trim_start_matches('0');
    lhs_trim.len().cmp(&rhs_trim.len()).then_with(|| lhs_trim.cmp(rhs_trim))
}

fn compare_text(lhs: &str, rhs: &str) -> Ordering {
    if lhs.is_ascii() && rhs.is_ascii() {
        lhs.bytes()
            .map(|byte| byte.to_ascii_lowercase())
            .cmp(rhs.bytes().map(|byte| byte.to_ascii_lowercase()))
    } else {
        lhs.to_lowercase().cmp(&rhs.to_lowercase())
    }
}

/// `lhs` against `rhs` in the Finder's order; exact text breaks a tie.
pub(crate) fn compare(lhs: &str, rhs: &str) -> Ordering {
    let (mut l_rest, mut r_rest) = (lhs, rhs);
    loop {
        match (next_chunk(&mut l_rest), next_chunk(&mut r_rest)) {
            (Some((l_dig, l)), Some((r_dig, r))) => {
                let order = match (l_dig, r_dig) {
                    (true, true) => compare_digits(l, r),
                    (false, false) => compare_text(l, r),
                    (true, false) => Ordering::Less,
                    (false, true) => Ordering::Greater,
                };
                if order != Ordering::Equal {
                    return order;
                }
            }
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (None, None) => return lhs.cmp(rhs),
        }
    }
}

#[cfg(test)]
#[path = "natural_tests.rs"]
mod tests;
