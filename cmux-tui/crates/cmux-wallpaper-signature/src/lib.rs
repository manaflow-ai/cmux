//! An agent's dot signature: a small particle glyph made from its session id,
//! drawn on sidebar rows and the running line.
//!
//! It is built on the first-party `particles` wallpaper (no second schema):
//! its variants give the accent and name, its `size` param scales the dots
//! and its `speed` param is the drift. The same id always gives the same
//! glyph, on every machine: the math is integer hashing, `+ - * /` and
//! `sqrt`, all exact in IEEE 754, and every output is rounded to 4 places.
//!
//! Pure: no I/O, no globals, no threads, and no shader compiler (`naga`).

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6), as in cmux-wallpaper.
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit,
        clippy::indexing_slicing
    )
)]

use std::fmt;
use std::sync::{Arc, OnceLock};

use serde::de::{self, IgnoredAny, MapAccess, SeqAccess, Visitor};

/// The wallpaper the glyph is made from.
pub const PARTICLES_ID: &str = "particles";
/// The fewest dots in a glyph.
pub const MIN_DOTS: usize = 5;
/// The most dots in a glyph.
pub const MAX_DOTS: usize = 9;
/// The smallest dot radius, a fraction of the glyph box.
pub const MIN_RADIUS: f32 = 0.06;
/// The largest dot radius, a fraction of the glyph box.
pub const MAX_RADIUS: f32 = 0.16;
/// Every dot lies inside this circle around the box's center (0.5, 0.5).
pub const DISK_RADIUS: f32 = 0.42;
/// The least space between two dots' edges.
pub const MIN_GAP: f32 = 0.02;

/// The accent of a variant that names none.
const FALLBACK_ACCENT: &str = "#3D7BFF";
/// The sampler's tries per dot.
const CANDIDATES: usize = 24;
/// How often a dot that does not fit is shrunk and tried again.
const SHRINKS: usize = 6;
/// The dots cover at most this share of the circle, so they always fit.
const AREA_SHARE: f32 = 0.30;
/// Exact IEEE-754 reciprocal of 2^24 (`1u32 << 24`), bit-identical to `/ (1u32 << 24) as f32`.
const INV_2_24_F32: f32 = 1.0 / (1u32 << 24) as f32;
/// Exact IEEE-754 reciprocal of 2^24 in f64.
const INV_2_24_F64: f64 = 1.0 / (1u32 << 24) as f64;

/// Single source of truth: the first-party `particles` wallpaper manifest.
const PARTICLES_MANIFEST_JSON: &str =
    include_str!("../../cmux-wallpaper/wallpapers/particles/wallpaper.json");

/// Streaming visitor for the `params` array: extracts only the first `"size"` and `"speed"`
/// defaults without allocating a `Vec` or per-param `String` names.
#[derive(Default)]
struct ParamDefaults {
    size: Option<f32>,
    speed: Option<f32>,
}

enum ParamName {
    Size,
    Speed,
    Other,
}

impl<'de> de::Deserialize<'de> for ParamName {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: de::Deserializer<'de>,
    {
        struct NameVisitor;
        impl Visitor<'_> for NameVisitor {
            type Value = ParamName;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a param name string")
            }
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(match v {
                    "size" => ParamName::Size,
                    "speed" => ParamName::Speed,
                    _ => ParamName::Other,
                })
            }
        }
        deserializer.deserialize_str(NameVisitor)
    }
}

#[derive(serde::Deserialize)]
struct ParamEntry {
    name: ParamName,
    default: f32,
}

impl<'de> de::Deserialize<'de> for ParamDefaults {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: de::Deserializer<'de>,
    {
        struct ParamsVisitor;
        impl<'de> Visitor<'de> for ParamsVisitor {
            type Value = ParamDefaults;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a params sequence")
            }
            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut defaults = ParamDefaults::default();
                while let Some(entry) = seq.next_element::<ParamEntry>()? {
                    match entry.name {
                        ParamName::Size if defaults.size.is_none() => {
                            defaults.size = Some(entry.default);
                        }
                        ParamName::Speed if defaults.speed.is_none() => {
                            defaults.speed = Some(entry.default);
                        }
                        _ => {}
                    }
                }
                Ok(defaults)
            }
        }
        deserializer.deserialize_seq(ParamsVisitor)
    }
}

#[derive(Default)]
struct VariantParams {
    size: Option<f32>,
    speed: Option<f32>,
}

impl<'de> de::Deserialize<'de> for VariantParams {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: de::Deserializer<'de>,
    {
        struct VpVisitor;
        impl<'de> Visitor<'de> for VpVisitor {
            type Value = VariantParams;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a variant params map")
            }
            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut out = VariantParams::default();
                while let Some(key) = map.next_key::<ParamName>()? {
                    match key {
                        ParamName::Size => out.size = Some(map.next_value()?),
                        ParamName::Speed => out.speed = Some(map.next_value()?),
                        ParamName::Other => {
                            let _: IgnoredAny = map.next_value()?;
                        }
                    }
                }
                Ok(out)
            }
        }
        deserializer.deserialize_map(VpVisitor)
    }
}

#[derive(serde::Deserialize)]
struct VariantDoc {
    name: String,
    accent: Option<String>,
    #[serde(default)]
    params: VariantParams,
}

#[derive(serde::Deserialize)]
struct ManifestDoc {
    #[serde(default)]
    params: ParamDefaults,
    #[serde(default)]
    variants: Vec<VariantDoc>,
}

/// One dot as the sampler places it: centered on the origin, unrounded.
#[derive(Clone, Copy, Debug)]
struct Placed {
    x: f32,
    y: f32,
    r: f32,
    phase: f32,
}

// The wire carries every float as an f64 rounded to 4 places, so a JSON
// reader gets exactly the short decimal, not an f32's widening.
/// One dot. `x`, `y` and `r` are fractions of the glyph box, top left origin.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct Dot {
    pub x: f64,
    pub y: f64,
    /// The radius.
    pub r: f64,
    /// Where the dot starts on its drift circle, 0..1 of a turn.
    pub phase: f64,
}

/// A session's glyph.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
#[cfg_attr(feature = "schema", derive(schemars::JsonSchema))]
#[serde(rename_all = "camelCase")]
pub struct Glyph {
    /// 0..1, the meaning `Frame.size.w` has for a wallpaper.
    pub seed: f64,
    /// The particles variant's name.
    pub variant: String,
    /// The variant's accent, `#RRGGBB`.
    pub accent: String,
    /// The variant's `speed`: how far the running line's dots drift.
    pub drift: f64,
    /// 5 to 9 dots, none overlapping.
    pub dots: Vec<Dot>,
}

/// What a glyph takes from one variant.
#[derive(Clone, Debug, PartialEq)]
struct Look {
    name: String,
    accent: String,
    size: f32,
    speed: f32,
    drift: f64,
}

/// Makes glyphs from one manifest's variants. Build it once and reuse it:
/// [`Signer::glyph`] reads no manifest.
#[derive(Clone, Debug, PartialEq)]
pub struct Signer {
    looks: Arc<[Look]>,
}

impl Signer {
    /// The first-party `particles` wallpaper's signer.
    pub fn particles() -> Self {
        Self::cached_particles().clone()
    }

    fn cached_particles() -> &'static Self {
        static PARTICLES: OnceLock<Signer> = OnceLock::new();
        PARTICLES.get_or_init(|| {
            Self::from_manifest_json(PARTICLES_MANIFEST_JSON.as_bytes())
                .unwrap_or_else(Self::fallback)
        })
    }

    /// A signer parsed from a wallpaper manifest's JSON (`params` defaults and `variants`).
    /// A param a variant does not set takes the manifest's default; one the manifest lacks is 1.
    pub fn from_manifest_json(json: &[u8]) -> Option<Self> {
        let doc: ManifestDoc = serde_json::from_slice(json).ok()?;
        let default_size = doc.params.size.unwrap_or(1.0);
        let default_speed = doc.params.speed.unwrap_or(1.0);
        let mut looks = Vec::with_capacity(doc.variants.len());
        for v in doc.variants {
            let speed = v.params.speed.unwrap_or(default_speed);
            looks.push(Look {
                name: v.name,
                accent: v.accent.unwrap_or_else(|| FALLBACK_ACCENT.to_owned()),
                size: v.params.size.unwrap_or(default_size),
                speed,
                drift: round4(speed),
            });
        }
        Some(if looks.is_empty() { Self::fallback() } else { Self { looks: looks.into() } })
    }

    /// Used only when the manifest cannot be read, which its tests rule out.
    fn fallback() -> Self {
        Self {
            looks: Arc::from([Look {
                name: "Dust".to_owned(),
                accent: FALLBACK_ACCENT.to_owned(),
                size: 1.0,
                speed: 1.0,
                drift: 1.0,
            }]),
        }
    }

    /// The glyph of `session_id`. Any string works, the empty one too.
    pub fn glyph(&self, session_id: &str) -> Glyph {
        let seed64 = fnv1a64(session_id.as_bytes());
        let len = u64::try_from(self.looks.len()).unwrap_or(1).max(1);
        let idx = usize::try_from(seed64.checked_rem(len).unwrap_or(0)).unwrap_or(0);
        let (variant, accent, size, drift) = match self.looks.get(idx) {
            Some(look) => (look.name.as_str(), look.accent.as_str(), look.size, look.drift),
            None => ("", FALLBACK_ACCENT, 1.0, 1.0),
        };
        let mut rng = Rng(seed64);
        Glyph {
            seed: (seed64 >> 40) as f64 * INV_2_24_F64,
            variant: variant.to_owned(),
            accent: accent.to_owned(),
            drift,
            dots: dots(&mut rng, size),
        }
    }
}

/// The glyph of `session_id` from the first-party `particles` wallpaper.
/// It parses the manifest each call: for many ids, keep a [`Signer`].
pub fn glyph(session_id: &str) -> Glyph {
    Signer::cached_particles().glyph(session_id)
}

/// FNV-1a, 64 bits.
pub fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in bytes {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

/// SplitMix64.
struct Rng(u64);

impl Rng {
    #[inline]
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    /// 0..1, 24 bits.
    #[inline]
    fn unit(&mut self) -> f32 {
        (self.next() >> 40) as f32 * INV_2_24_F32
    }

    /// A point in the disk of radius `reach` around the origin.
    #[inline]
    fn in_disk(&mut self, reach: f32) -> (f32, f32) {
        let reach_sq = reach * reach;
        let mut last = (0.0, 0.0);
        for _ in 0..4 {
            let p = ((self.unit() * 2.0 - 1.0) * reach, (self.unit() * 2.0 - 1.0) * reach);
            if p.0 * p.0 + p.1 * p.1 <= reach_sq {
                return p;
            }
            last = p;
        }
        // Four misses (1 in 400): pull the last one inside.
        let len = (last.0 * last.0 + last.1 * last.1).sqrt();
        if len > 0.0 { (last.0 * reach / len * 0.99, last.1 * reach / len * 0.99) } else { last }
    }
}

/// The dots: radii from `size`, then each placed by best candidate, the
/// largest first.
fn dots(rng: &mut Rng, size: f32) -> Vec<Dot> {
    const DOT_SPAN: u64 = MAX_DOTS.saturating_sub(MIN_DOTS).saturating_add(1) as u64;
    let extra = usize::try_from(rng.next() % DOT_SPAN).unwrap_or(0);
    let count = MIN_DOTS.saturating_add(extra);
    let mut radii_buf = [0.0_f32; MAX_DOTS];
    let Some(radii) = radii_buf.get_mut(..count) else {
        return Vec::new();
    };
    let mut area = 0.0_f32;
    for r in radii.iter_mut() {
        let radius = ((MIN_RADIUS + 0.05 * rng.unit()) * size).clamp(MIN_RADIUS, MAX_RADIUS);
        *r = radius;
        area += radius * radius;
    }
    let cap = AREA_SHARE * DISK_RADIUS * DISK_RADIUS;
    if area > cap {
        let k = (cap / area).sqrt();
        for r in radii.iter_mut() {
            *r = (*r * k).max(MIN_RADIUS);
        }
    }
    radii.sort_unstable_by(|a, b| b.total_cmp(a));
    let mut placed_buf = [Placed { x: 0.0, y: 0.0, r: 0.0, phase: 0.0 }; MAX_DOTS];
    let mut placed_len = 0_usize;
    for &r0 in radii.iter() {
        let phase = rng.unit();
        let mut r = r0;
        let placed_slice = placed_buf.get(..placed_len).unwrap_or(&[]);
        for _ in 0..SHRINKS {
            if let Some((x, y)) = best_candidate(rng, placed_slice, r) {
                if let Some(slot) = placed_buf.get_mut(placed_len) {
                    *slot = Placed { x, y, r, phase };
                    placed_len = placed_len.saturating_add(1);
                }
                break;
            }
            r = (r * 0.85).max(MIN_RADIUS);
        }
    }
    let mut out = Vec::with_capacity(placed_len);
    for d in placed_buf.get(..placed_len).unwrap_or(&[]) {
        out.push(Dot {
            x: round4(0.5 + d.x),
            y: round4(0.5 + d.y),
            r: round4_down(d.r),
            phase: round4(d.phase),
        });
    }
    out
}

/// The candidate farthest from every placed dot, centered on the origin,
/// or none when even it is nearer than [`MIN_GAP`].
#[inline]
fn best_candidate(rng: &mut Rng, placed: &[Placed], r: f32) -> Option<(f32, f32)> {
    let reach = DISK_RADIUS - r;
    if placed.is_empty() {
        let first = rng.in_disk(reach);
        for _ in 1..CANDIDATES {
            let _ = rng.in_disk(reach);
        }
        return Some(first);
    }
    let mut best_pt = (0.0_f32, 0.0_f32);
    let mut best_gap = f32::NEG_INFINITY;
    let mut has_best = false;
    for _ in 0..CANDIDATES {
        let c = rng.in_disk(reach);
        let mut gap = f32::INFINITY;
        for d in placed {
            let dx = c.0 - d.x;
            let dy = c.1 - d.y;
            let d_gap = (dx * dx + dy * dy).sqrt() - r - d.r;
            gap = gap.min(d_gap);
            if gap < MIN_GAP || (has_best && gap <= best_gap) {
                break;
            }
        }
        if !has_best || gap > best_gap {
            best_pt = c;
            best_gap = gap;
            has_best = true;
        }
    }
    (has_best && best_gap >= MIN_GAP).then_some(best_pt)
}

#[inline]
fn round4(v: f32) -> f64 {
    (f64::from(v) * 10_000.0).round() / 10_000.0
}

/// Rounded down, so a rounded radius never grows into a neighbor (by more
/// than the 1e-7 that keeps an f32 0.06, 0.0599999986, at 0.06).
#[inline]
fn round4_down(v: f32) -> f64 {
    (f64::from(v) * 10_000.0 + 1e-3).floor() / 10_000.0
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
