//! JSON value helpers with the semantics of the Swift `JSONValue`: every
//! number is a double, so `1` and `1.0` are the same value.

use serde_json::{Map, Number, Value};

const EXACT_INT_LIMIT: f64 = 1e15;
const EXACT_INT_LIMIT_I64: i64 = 1_000_000_000_000_000;
const EXACT_INT_LIMIT_U64: u64 = 1_000_000_000_000_000;

/// Saturating truncation of `f64` toward zero into `i64` (matching Rust `as i64`
/// semantics for all IEEE-754 inputs, including `NaN`, infinities, and out-of-range
/// magnitudes), without a float-to-int truncation cast.
#[inline]
pub(crate) fn f64_to_i64_saturating(x: f64) -> i64 {
    if x.is_nan() {
        return 0;
    }
    let bits = x.to_bits();
    let neg = (bits >> 63) != 0;
    let biased_exp = (bits >> 52) & 0x7FF;
    let Some(exp) = biased_exp.checked_sub(1023) else {
        return 0;
    };
    if exp >= 63 {
        return if neg { i64::MIN } else { i64::MAX };
    }
    let mantissa = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000;
    let mag = if exp <= 52 {
        let shift = u32::try_from(52_u64.saturating_sub(exp)).unwrap_or(64);
        mantissa.checked_shr(shift).unwrap_or(0)
    } else {
        let shift = u32::try_from(exp.saturating_sub(52)).unwrap_or(64);
        mantissa.checked_shl(shift).unwrap_or(u64::MAX)
    };
    let signed = i64::try_from(mag).unwrap_or(i64::MAX);
    if neg { signed.saturating_neg() } else { signed }
}

/// Exact integer value of `x` when `is_exact_integer(x)` holds, without float-to-int
/// truncation casts.
#[inline]
pub(crate) fn exact_f64_to_i64(x: f64) -> Option<i64> {
    is_exact_integer(x).then(|| f64_to_i64_saturating(x))
}

/// Canonicalizes `value` in place so arrays and objects are not reallocated.
pub fn canonical_in_place(value: &mut Value) {
    match value {
        Value::Number(number) => {
            // Fast path: integers strictly within (-1e15, 1e15) are already canonical.
            if let Some(i) = number.as_i64() {
                if i > EXACT_INT_LIMIT_I64.saturating_neg() && i < EXACT_INT_LIMIT_I64 {
                    return;
                }
            } else if let Some(u) = number.as_u64()
                && u < EXACT_INT_LIMIT_U64
            {
                return;
            }
            *value = number_value(number.as_f64().unwrap_or(0.0));
        }
        Value::Array(items) => {
            for item in items {
                canonical_in_place(item);
            }
        }
        Value::Object(members) => {
            for item in members.values_mut() {
                canonical_in_place(item);
            }
        }
        _ => {}
    }
}

/// `value` with every number in the one form Swift's `JSONValue` would give
/// it: an exact integer below 1e15 as an integer, anything else as a double.
/// Every value that enters the crate passes through here, so `==` agrees
/// with Swift's equality.
pub fn canonical(mut value: Value) -> Value {
    canonical_in_place(&mut value);
    value
}

/// A JSON number for `x` in canonical form (null for a non-finite value).
pub fn number_value(x: f64) -> Value {
    if let Some(int_val) = exact_f64_to_i64(x) {
        Value::Number(Number::from(int_val))
    } else {
        Number::from_f64(x).map_or(Value::Null, Value::Number)
    }
}

pub(crate) fn is_exact_integer(x: f64) -> bool {
    x.is_finite() && x.fract() == 0.0 && x.abs() < EXACT_INT_LIMIT
}

/// The value at a key path, or `None` when any step is missing.
pub fn value_at<'a, S: AsRef<str>>(root: &'a Value, path: &[S]) -> Option<&'a Value> {
    let mut current = root;
    for key in path {
        current = current.as_object()?.get(key.as_ref())?;
    }
    Some(current)
}

/// `value` wrapped in one object per path component.
pub fn nest(value: Value, path: &[String]) -> Value {
    path.iter().rev().fold(value, |inner, key| {
        let mut members = Map::new();
        members.insert(key.clone(), inner);
        Value::Object(members)
    })
}

/// Sets `value` at `path` inside `root` in place, creating objects along the
/// way and replacing any non-object in the way (same semantics as [`with_value`]).
pub fn set_value_in_place<S: AsRef<str>>(root: &mut Value, value: Value, path: &[S]) {
    let Some((head, rest)) = path.split_first() else {
        *root = value;
        return;
    };
    if !root.is_object() {
        *root = Value::Object(Map::new());
    }
    let Some(members) = root.as_object_mut() else {
        return;
    };
    let key = head.as_ref();
    if rest.is_empty() {
        if let Some(slot) = members.get_mut(key) {
            *slot = value;
        } else {
            members.insert(key.to_owned(), value);
        }
        return;
    }
    if let Some(child) = members.get_mut(key) {
        set_value_in_place(child, value, rest);
    } else {
        let mut child = Value::Object(Map::new());
        set_value_in_place(&mut child, value, rest);
        members.insert(key.to_owned(), child);
    }
}

/// A copy of `root` with `value` at `path`, creating objects along the way;
/// a non-object in the way is replaced (Swift `JSONValue.setting`).
pub fn with_value(root: &Value, value: Value, path: &[String]) -> Value {
    let mut out = root.clone();
    set_value_in_place(&mut out, value, path);
    out
}

/// Whether `value` is an object with no members.
#[cfg(feature = "schema")]
pub(crate) fn is_empty_object(value: Option<&Value>) -> bool {
    matches!(value, Some(Value::Object(members)) if members.is_empty())
}

/// Number of characters, as Swift's `String.count` (scalar count; the
/// settings keys and names this measures are not composed graphemes).
#[inline]
pub(crate) fn char_count(text: &str) -> usize {
    if text.is_ascii() { text.len() } else { text.chars().count() }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::{canonical, canonical_in_place, exact_f64_to_i64, f64_to_i64_saturating};

    #[test]
    fn f64_to_i64_saturating_matches_cast_across_ieee754_edges() {
        let cases: &[(f64, i64)] = &[
            (0.0, 0),
            (-0.0, 0),
            (0.5, 0),
            (-0.5, 0),
            (0.999_999_999, 0),
            (-0.999_999_999, 0),
            (1.0, 1),
            (-1.0, -1),
            (1.9, 1),
            (-1.9, -1),
            (42.0, 42),
            (-42.0, -42),
            (f64::MIN_POSITIVE, 0),
            (-f64::MIN_POSITIVE, 0),
            (1e-320, 0),
            (-1e-320, 0),
            (999_999_999_999_999.0, 999_999_999_999_999),
            (-999_999_999_999_999.0, -999_999_999_999_999),
            (1e15, 1_000_000_000_000_000),
            (-1e15, -1_000_000_000_000_000),
            (4_503_599_627_370_495.0, 4_503_599_627_370_495),
            (-4_503_599_627_370_495.0, -4_503_599_627_370_495),
            (9_007_199_254_740_992.0, 9_007_199_254_740_992),
            (-9_007_199_254_740_992.0, -9_007_199_254_740_992),
            (9_223_372_036_854_774_784.0, 9_223_372_036_854_774_784),
            (-9_223_372_036_854_774_784.0, -9_223_372_036_854_774_784),
            (9_223_372_036_854_775_808.0, i64::MAX),
            (-9_223_372_036_854_775_808.0, i64::MIN),
            (1e30, i64::MAX),
            (-1e30, i64::MIN),
            (f64::INFINITY, i64::MAX),
            (f64::NEG_INFINITY, i64::MIN),
            (f64::NAN, 0),
        ];
        for &(x, expected) in cases {
            assert_eq!(f64_to_i64_saturating(x), expected, "mismatch for {x:?}");
        }
        assert_eq!(exact_f64_to_i64(42.0), Some(42));
        assert_eq!(exact_f64_to_i64(-0.0), Some(0));
        assert_eq!(exact_f64_to_i64(1.5), None);
        assert_eq!(exact_f64_to_i64(1e15), None);
    }

    #[test]
    fn canonical_in_place_matches_canonical() {
        let input = json!({
            "small_int": 14,
            "neg_int": -7,
            "float_whole": 14.0,
            "float_frac": 1.25,
            "big_int": 1_000_000_000_000_000_i64,
            "nested": [{"a": 0.0, "b": -0.0, "c": [1.0, 2, 3.5]}],
        });
        let expected = canonical(input.clone());
        let mut actual = input;
        canonical_in_place(&mut actual);
        assert_eq!(actual, expected);
    }
}
