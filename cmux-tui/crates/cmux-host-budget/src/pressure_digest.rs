//! `pressure_digest`: a digest of only the readings that decide the shadow
//! verdict (cmuxterm-hq#7342), so two placers that read the same host the same
//! way log the same digest even though each keeps its own clock and hysteresis.
//!
//! `inputs_digest` covers the whole input, `health_at_ms` and `previous`
//! included, so it matches only when two callers judged one sample with one
//! previous state. The daemon and lane-place each keep their own state and
//! sample on their own clocks, so in the first 24 h no row pair shared it.
//! This digest leaves those out and keeps the pressure readings.
//!
//! The canonical text is one compact JSON object, keys sorted, with these
//! members, each left out when it is missing or cannot move the verdict:
//! - `host`: the short host name ([`host_short`]), always present.
//! - `cores`: when over 0 (the formula ignores 0).
//! - `load1`, `psi_cpu_some_avg10`, `available_fraction`,
//!   `swap_growth_mb_per_min`: when finite.
//! - `mem_pressure`: when present and not `unknown` (the formula reads
//!   `unknown` as no reading).
//! - `swap_used_fraction`: used / total, clamped to 0..=1, when the total is
//!   over 0. The formula reads swap only as this fraction, so a probe's bytes
//!   and the daemon's bytes digest alike when their fraction does.
//!
//! Rounding: every non-integer is written with exactly three decimals
//! (`{:.3}` here, `%.3f` in Python; both round the exact binary value half to
//! even), then its trailing zeros and point are dropped, and `-0` reads `0`.
//! Three decimals: load averages carry two, and the formula's lines sit at two
//! (`0.90`, `0.15`, `1.25`). Integers are written as integers, strings as JSON
//! strings with non-ASCII kept. Left out on purpose: `now_ms`,
//! `health_at_ms`, `previous`, `ram_total_bytes` (only `fits` reads it),
//! `sessions` and `new_session` (only the cost reads them).
//!
//! The hash is FNV-1a 64 over the text's UTF-8 bytes, written `fnv1a64:` and
//! 16 hex digits, as `inputs_digest` is. lane-place's
//! `shadow_admission.pressure_digest` is the same function;
//! `testdata/pressure-digest-v1.json` pins both to the same digests.

use crate::shadow::ShadowInputs;
use std::fmt::Write as _;

/// Streaming byte/UTF-8 sink shared by canonical digest writers (zero intermediate DOM/String).
pub(crate) trait CanonicalSink {
    fn push_str(&mut self, s: &str);
    fn push_byte(&mut self, b: u8);
}

impl CanonicalSink for String {
    #[inline]
    fn push_str(&mut self, s: &str) {
        String::push_str(self, s);
    }

    #[inline]
    fn push_byte(&mut self, b: u8) {
        self.push(char::from(b));
    }
}

/// Streaming 64-bit FNV-1a hasher implementing [`CanonicalSink`].
pub(crate) struct Fnv1a(u64);

impl Fnv1a {
    #[inline]
    pub(crate) fn new() -> Self {
        Self(0xcbf2_9ce4_8422_2325)
    }

    #[inline]
    pub(crate) fn finish_digest(self) -> String {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let mut out = String::with_capacity(24);
        out.push_str("fnv1a64:");
        for byte in self.0.to_be_bytes() {
            if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
                out.push(char::from(hi));
            }
            if let Some(&lo) = HEX.get(usize::from(byte & 0xf)) {
                out.push(char::from(lo));
            }
        }
        out
    }
}

impl CanonicalSink for Fnv1a {
    #[inline]
    fn push_str(&mut self, s: &str) {
        let mut h = self.0;
        for &b in s.as_bytes() {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        self.0 = h;
    }

    #[inline]
    fn push_byte(&mut self, b: u8) {
        self.0 ^= u64::from(b);
        self.0 = self.0.wrapping_mul(0x0000_0100_0000_01b3);
    }
}

struct StackFmt {
    buf: [u8; 64],
    len: usize,
}

impl StackFmt {
    fn new() -> Self {
        Self { buf: [0u8; 64], len: 0 }
    }

    fn as_str(&self) -> Option<&str> {
        std::str::from_utf8(self.buf.get(..self.len)?).ok()
    }
}

impl std::fmt::Write for StackFmt {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        let bytes = s.as_bytes();
        let end = self.len.checked_add(bytes.len()).ok_or(std::fmt::Error)?;
        let dst = self.buf.get_mut(self.len..end).ok_or(std::fmt::Error)?;
        dst.copy_from_slice(bytes);
        self.len = end;
        Ok(())
    }
}

/// Writes a `u64` in base-10 ASCII with zero heap allocations.
#[inline]
pub(crate) fn write_u64(mut n: u64, out: &mut impl CanonicalSink) {
    if n == 0 {
        out.push_byte(b'0');
        return;
    }
    let mut buf = [0u8; 20];
    let mut i = buf.len();
    while n > 0 && i > 0 {
        i = i.saturating_sub(1);
        if let Some(slot) = buf.get_mut(i) {
            *slot = b'0'.saturating_add(u8::try_from(n.wrapping_rem(10)).unwrap_or(0));
        }
        n = n.wrapping_div(10);
    }
    if let Some(digits) = buf.get(i..)
        && let Ok(s) = std::str::from_utf8(digits)
    {
        out.push_str(s);
    }
}

/// Writes `{v:.prec$}` with trailing zeros and decimal point dropped (`-0` -> `0`),
/// stack-buffered for all ordinary magnitudes.
#[inline]
pub(crate) fn write_fixed_decimals(v: f64, prec: usize, out: &mut impl CanonicalSink) {
    let mut stack = StackFmt::new();
    if write!(&mut stack, "{v:.prec$}").is_ok()
        && let Some(raw) = stack.as_str()
    {
        let trimmed = raw.trim_end_matches('0').trim_end_matches('.');
        out.push_str(if trimmed == "-0" { "0" } else { trimmed });
        return;
    }
    let owned = format!("{v:.prec$}");
    let trimmed = owned.trim_end_matches('0').trim_end_matches('.');
    out.push_str(if trimmed == "-0" { "0" } else { trimmed });
}

/// Writes `s` as a JSON string identical to `serde_json::to_string`, with a fast zero-escape path.
#[inline]
pub(crate) fn write_json_str(s: &str, out: &mut impl CanonicalSink) {
    out.push_byte(b'"');
    if !s.as_bytes().iter().any(|&b| b < 0x20 || b == b'"' || b == b'\\') {
        out.push_str(s);
        out.push_byte(b'"');
        return;
    }
    write_json_escaped_chars(s.chars(), out);
    out.push_byte(b'"');
}

fn write_json_escaped_chars(chars: impl Iterator<Item = char>, out: &mut impl CanonicalSink) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut utf8 = [0u8; 4];
    for ch in chars {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let b = c as usize;
                out.push_str("\\u00");
                if let Some(&hi) = HEX.get((b >> 4) & 0xf) {
                    out.push_byte(hi);
                }
                if let Some(&lo) = HEX.get(b & 0xf) {
                    out.push_byte(lo);
                }
            }
            c => out.push_str(c.encode_utf8(&mut utf8)),
        }
    }
}

fn write_json_host_short(host: &str, out: &mut impl CanonicalSink) {
    let short = host.trim().split('.').next().unwrap_or_default();
    out.push_byte(b'"');
    if !short
        .as_bytes()
        .iter()
        .any(|&b| b < 0x20 || b == b'"' || b == b'\\' || b.is_ascii_uppercase())
    {
        out.push_str(short);
        out.push_byte(b'"');
        return;
    }
    write_json_escaped_chars(short.chars().map(|c| c.to_ascii_lowercase()), out);
    out.push_byte(b'"');
}

/// A host name as both logs carry it: trimmed, up to its first dot, ASCII
/// letters lowercased, so a full DNS name and the short name read the same.
pub fn host_short(host: &str) -> String {
    let host = host.trim();
    host.split('.').next().unwrap_or_default().to_ascii_lowercase()
}

fn write_canonical_pressure<S: CanonicalSink>(inputs: &ShadowInputs, out: &mut S) {
    out.push_byte(b'{');
    let mut first = true;
    let mut sep = |out: &mut S, key: &str| {
        if !first {
            out.push_byte(b',');
        }
        first = false;
        out.push_str(key);
    };
    // Exact alphabetical key order:
    // available_fraction, cores, host, load1, mem_pressure,
    // psi_cpu_some_avg10, swap_growth_mb_per_min, swap_used_fraction
    if let Some(v) = inputs.available_fraction.filter(|v| v.is_finite()) {
        sep(out, "\"available_fraction\":");
        write_fixed_decimals(v, 3, out);
    }
    if let Some(cores) = inputs.cores.filter(|c| *c > 0) {
        sep(out, "\"cores\":");
        write_u64(u64::from(cores), out);
    }
    sep(out, "\"host\":");
    write_json_host_short(&inputs.host, out);
    if let Some(v) = inputs.load1.filter(|v| v.is_finite()) {
        sep(out, "\"load1\":");
        write_fixed_decimals(v, 3, out);
    }
    if let Some(p) = inputs.mem_pressure.as_deref().filter(|p| *p != "unknown") {
        sep(out, "\"mem_pressure\":");
        write_json_str(p, out);
    }
    if let Some(v) = inputs.psi_cpu_some_avg10.filter(|v| v.is_finite()) {
        sep(out, "\"psi_cpu_some_avg10\":");
        write_fixed_decimals(v, 3, out);
    }
    if let Some(v) = inputs.swap_growth_mb_per_min.filter(|v| v.is_finite()) {
        sep(out, "\"swap_growth_mb_per_min\":");
        write_fixed_decimals(v, 3, out);
    }
    if let (Some(used), Some(total)) = (inputs.swap_used_bytes, inputs.swap_total_bytes)
        && total > 0
    {
        sep(out, "\"swap_used_fraction\":");
        let fraction = (used as f64 / total as f64).clamp(0.0, 1.0);
        write_fixed_decimals(fraction, 3, out);
    }
    out.push_byte(b'}');
}

/// The canonical text [`pressure_digest`] hashes (module docs).
pub fn canonical_pressure(inputs: &ShadowInputs) -> String {
    let mut out = String::with_capacity(192);
    write_canonical_pressure(inputs, &mut out);
    out
}

/// FNV-1a 64 over [`canonical_pressure`] (module docs).
pub fn pressure_digest(inputs: &ShadowInputs) -> String {
    let mut h = Fnv1a::new();
    write_canonical_pressure(inputs, &mut h);
    h.finish_digest()
}

#[cfg(test)]
#[path = "pressure_digest_tests.rs"]
mod tests;
