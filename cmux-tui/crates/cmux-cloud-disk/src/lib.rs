//! The disk bar of a Cloud machine (RFD 0068 "What to build next" 3): used over
//! allocated, "13.2 / 20 GB", as a bar of system, project and caches with the
//! free rest. Sans-I/O: the guest's report in, the view out. The machine card
//! (the Cloud page, through the Cloud app server's relay) draws [`DiskView`] as it is; `cmux cloud machine-status`
//! and `cmux cloud list-machines` print its [`DiskView::label`].
//!
//! A guest too old to report its use has only its allocation: the view is
//! [`DiskState::Allocated`] with no segments, and the label is the allocation
//! alone ("20 GB"), as the card and the CLI showed before.
//!
//! Units: bytes in, GB out, where a GB is 1024³ bytes (the unit the machine
//! sizes and `formatMegabytes` already show as "GB"), rounded to one place,
//! with a trailing ".0" dropped ("20 GB", "13.2 GB").

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

const GIB: u64 = 1024 * 1024 * 1024;
const HALF_GIB: u64 = GIB / 2;
const MIB: u64 = 1024 * 1024;
const MAX_SEGMENTS: usize = 4;

/// Under this much free, or under [`ALMOST_FULL_FREE_SHARE`] of the disk free when that is more,
/// the disk is almost full: the budget cmux Cloud grows the disk at (cmux-platform `DISK_GROW`,
/// RFD 0068 "What to build next" 2) and the guest evicts caches at (acpmux `disk_evict.rs`).
pub const ALMOST_FULL_FREE_BYTES: u64 = 4 * GIB;

/// The share of the disk under which free space is almost full, on a disk where it is more than
/// [`ALMOST_FULL_FREE_BYTES`] (a disk over 26.7 GiB).
pub const ALMOST_FULL_FREE_SHARE: f64 = 0.15;

/// The free bytes under which a disk of `total` bytes is almost full.
pub fn almost_full_under(total: u64) -> u64 {
    // 0.15 == 3 / 20, computed in u128 so there is no float precision loss or truncation cast.
    let share = u128::from(total)
        .saturating_mul(3)
        .checked_div(20)
        .and_then(|v| u64::try_from(v).ok())
        .unwrap_or(u64::MAX);
    ALMOST_FULL_FREE_BYTES.max(share)
}

/// One chat's share of the disk: `~/chats/<id>` and the worktrees inside it (acpmux's disk walk).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatDisk {
    pub id: String,
    pub bytes: u64,
}

/// What the guest cleared the last time its disk ran low: re-creatable caches and idle build
/// output, never a user's files. The event a machine card can show.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiskEviction {
    /// When, milliseconds since the epoch.
    pub at: u64,
    #[serde(alias = "freedBytes")]
    pub freed_bytes: u64,
    pub paths: Vec<String>,
}

/// The bar's width in parts; the segments' `width` sum to it.
pub const BAR_PARTS: u32 = 1000;

/// The fewest parts a segment with any bytes is drawn with, so a small cache
/// still shows as a sliver (1%).
pub const MIN_SEGMENT_PARTS: u32 = 10;

/// What the guest reports about its root disk, every field optional: an older
/// guest reports none of them, one between reports totals but no split.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiskReport {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_bytes: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub free_bytes: Option<u64>,
    /// Everything used outside the project and the caches: the OS, the tools
    /// in the image, logs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub system_bytes: Option<u64>,
    /// The checkouts and their build output.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_bytes: Option<u64>,
    /// Package and compiler caches: safe to wipe.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caches_bytes: Option<u64>,
}

impl DiskReport {
    /// A report from MiB values (the Cloud records' `*_mb` unit).
    pub fn from_mib(total: Option<f64>, used: Option<f64>, free: Option<f64>) -> Self {
        Self {
            total_bytes: mib(total),
            used_bytes: mib(used),
            free_bytes: mib(free),
            ..Self::default()
        }
    }

    /// The same report with its system, project and caches split, in MiB.
    pub fn with_split_mib(
        self,
        system: Option<f64>,
        project: Option<f64>,
        caches: Option<f64>,
    ) -> Self {
        Self {
            system_bytes: mib(system),
            project_bytes: mib(project),
            caches_bytes: mib(caches),
            ..self
        }
    }
}

#[inline]
fn lookup_u64_pair(object: &Map<String, Value>, camel: &str, snake: &str) -> Option<u64> {
    object.get(camel).or_else(|| object.get(snake)).and_then(Value::as_u64)
}

#[inline]
fn lookup_root_field(
    object: &Map<String, Value>,
    root_camel: &str,
    root_snake: &str,
    plain_bytes: &str,
    plain_mb: &str,
) -> Option<u64> {
    lookup_u64_pair(object, root_camel, root_snake)
        .or_else(|| object.get(plain_bytes).and_then(Value::as_u64))
        .or_else(|| mib(object.get(plain_mb).and_then(Value::as_f64)))
}

#[inline]
fn lookup_split_part(
    split: Option<&Map<String, Value>>,
    object: &Map<String, Value>,
    split_camel: &str,
    split_snake: &str,
    root_camel: &str,
    root_snake: &str,
    plain_mb: &str,
) -> Option<u64> {
    split
        .and_then(|s| lookup_u64_pair(s, split_camel, split_snake))
        .or_else(|| lookup_root_field(object, root_camel, root_snake, split_snake, plain_mb))
}

impl DiskReport {
    /// A machine record's `disk_health` (cmux-platform's last guest sample, `publicMachine`) as a
    /// report: each field in bytes (the guest's own `rootTotalBytes` and `diskSplit.systemBytes`
    /// from acpmux `machine load` first, then `total_bytes`), else in MiB (`total_mb`, the relay's
    /// unit). None when the value is not an object or names none of the six.
    pub fn from_health(value: &Value) -> Option<Self> {
        let object = value.as_object()?;
        let split =
            object.get("diskSplit").or_else(|| object.get("disk_split")).and_then(Value::as_object);
        let report = Self {
            total_bytes: lookup_root_field(
                object,
                "rootTotalBytes",
                "root_total_bytes",
                "total_bytes",
                "total_mb",
            ),
            used_bytes: lookup_root_field(
                object,
                "rootUsedBytes",
                "root_used_bytes",
                "used_bytes",
                "used_mb",
            ),
            free_bytes: lookup_root_field(
                object,
                "rootFreeBytes",
                "root_free_bytes",
                "free_bytes",
                "free_mb",
            ),
            system_bytes: lookup_split_part(
                split,
                object,
                "systemBytes",
                "system_bytes",
                "rootSystemBytes",
                "root_system_bytes",
                "system_mb",
            ),
            project_bytes: lookup_split_part(
                split,
                object,
                "projectBytes",
                "project_bytes",
                "rootProjectBytes",
                "root_project_bytes",
                "project_mb",
            ),
            caches_bytes: lookup_split_part(
                split,
                object,
                "cachesBytes",
                "caches_bytes",
                "rootCachesBytes",
                "root_caches_bytes",
                "caches_mb",
            ),
        };
        (report != Self::default()).then_some(report)
    }
}

/// The chats in a `disk_health` (the guest's `diskSplit.chats`), largest first; empty when the
/// guest does not report them.
pub fn chats_from_health(value: &Value) -> Vec<ChatDisk> {
    let split = value.get("diskSplit").or_else(|| value.get("disk_split"));
    let Some(items) = split.and_then(|s| s.get("chats")).and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut chats = Vec::with_capacity(items.len());
    for item in items {
        let Some(obj) = item.as_object() else {
            return Vec::new();
        };
        let (Some(id), Some(bytes)) =
            (obj.get("id").and_then(Value::as_str), obj.get("bytes").and_then(Value::as_u64))
        else {
            return Vec::new();
        };
        chats.push(ChatDisk { id: id.to_owned(), bytes });
    }
    chats.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.id.cmp(&b.id)));
    chats
}

/// The guest's last eviction in a `disk_health` (`diskSplit.evicted`), if it reports one.
pub fn eviction_from_health(value: &Value) -> Option<DiskEviction> {
    let split = value.get("diskSplit").or_else(|| value.get("disk_split"))?;
    let e = split.get("evicted")?;
    let paths = e
        .get("paths")
        .and_then(Value::as_array)
        .and_then(|arr| {
            arr.iter().map(|v| v.as_str().map(str::to_owned)).collect::<Option<Vec<_>>>()
        })
        .unwrap_or_default();
    Some(DiskEviction {
        at: e.get("at")?.as_u64()?,
        freed_bytes: e.get("freedBytes").or_else(|| e.get("freed_bytes"))?.as_u64()?,
        paths,
    })
}

/// Converts a non-negative finite rounded `f64` to `u64` via IEEE-754 bit
/// extraction, saturating at `u64::MAX`, with no truncating float cast.
#[inline]
fn rounded_nonneg_f64_to_u64(v: f64) -> u64 {
    if !v.is_finite() || v <= 0.0 {
        return 0;
    }
    let bits = v.to_bits();
    let exp_biased = (bits >> 52) & 0x7ff;
    let Some(exp) = exp_biased.checked_sub(1023) else {
        return 0;
    };
    if exp >= 64 {
        return u64::MAX;
    }
    let mantissa = (bits & ((1u64 << 52) - 1)) | (1u64 << 52);
    if exp >= 52 {
        let shift = u32::try_from(exp.saturating_sub(52)).unwrap_or(64);
        mantissa.checked_shl(shift).unwrap_or(u64::MAX)
    } else {
        mantissa >> 52u64.saturating_sub(exp)
    }
}

/// MiB as bytes; none for a value that is not a finite, non-negative number.
pub fn mib(value: Option<f64>) -> Option<u64> {
    value
        .filter(|v| v.is_finite() && *v >= 0.0)
        .map(|v| rounded_nonneg_f64_to_u64((v * MIB as f64).round()))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiskState {
    /// No use reported: the allocation alone.
    Allocated,
    /// Use reported, at least [`almost_full_under`] free.
    Ok,
    /// Under [`almost_full_under`] free: cmux Cloud is growing the disk.
    AlmostFull,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SegmentKind {
    System,
    Project,
    Caches,
    /// Used, with no split reported: the one coloured segment.
    Used,
    Free,
}

/// One part of the bar, left to right: system, project, caches (or used), free.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Segment {
    pub kind: SegmentKind,
    pub bytes: u64,
    /// GB to one place.
    pub gb: f64,
    /// Its width in [`BAR_PARTS`]; the bar's widths sum to [`BAR_PARTS`].
    pub width: u32,
}

/// The disk bar as the card and the CLI draw it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DiskView {
    pub state: DiskState,
    /// The disk's size in GB to one place.
    pub total_gb: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_gb: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub free_gb: Option<f64>,
    /// Empty when no use is reported.
    pub segments: Vec<Segment>,
    /// "13.2 / 20 GB", or "20 GB" with no use reported.
    pub label: String,
    /// "13.2 of 20 GB, 6.8 free", or "20 GB" with no use reported.
    pub text: String,
}

/// Stack buffer holding one formatted tenths-of-GB value ("20", "13.2", "0.4").
struct NumBuf {
    bytes: [u8; 24],
    start: usize,
}

impl NumBuf {
    #[inline]
    fn from_tenths(tenths: u64) -> Self {
        let whole = tenths / 10;
        let frac = tenths % 10;
        let mut bytes = [0u8; 24];
        let mut pos = bytes.len();
        if frac != 0 {
            pos = pos.saturating_sub(1);
            if let Some(slot) = bytes.get_mut(pos) {
                *slot = b'0'.saturating_add(u8::try_from(frac).unwrap_or(0));
            }
            pos = pos.saturating_sub(1);
            if let Some(slot) = bytes.get_mut(pos) {
                *slot = b'.';
            }
        }
        let mut n = whole;
        loop {
            pos = pos.saturating_sub(1);
            if let Some(slot) = bytes.get_mut(pos) {
                *slot = b'0'.saturating_add(u8::try_from(n % 10).unwrap_or(0));
            }
            n /= 10;
            if n == 0 {
                break;
            }
        }
        Self { bytes, start: pos }
    }

    #[inline]
    fn as_str(&self) -> &str {
        self.bytes.get(self.start..).and_then(|s| std::str::from_utf8(s).ok()).unwrap_or("0")
    }
}

#[inline]
fn gb_tenths(bytes: u64) -> u64 {
    u128::from(bytes)
        .saturating_mul(10)
        .saturating_add(u128::from(HALF_GIB))
        .checked_div(u128::from(GIB))
        .and_then(|v| u64::try_from(v).ok())
        .unwrap_or(u64::MAX)
}

/// The view of a disk of `allocated_bytes` (the machine's size) and the
/// guest's `report`. The report's total wins over the allocation: a grown disk
/// shows its new size before the record catches up. None when neither says
/// how big the disk is.
pub fn view(allocated_bytes: Option<u64>, report: &DiskReport) -> Option<DiskView> {
    let total = report.total_bytes.filter(|t| *t > 0).or(allocated_bytes.filter(|t| *t > 0))?;
    let total_tenths = gb_tenths(total);
    let total_gb = total_tenths as f64 / 10.0;
    let used =
        report.used_bytes.or_else(|| report.free_bytes.map(|free| total.saturating_sub(free)));
    let Some(used) = used else {
        return Some(allocated_only(total_tenths, total_gb));
    };
    let used = used.min(total);
    let rest = total.saturating_sub(used);
    // The guest's free is what a write can use (it leaves out the reserved
    // blocks); without it, the rest of the disk.
    let free = report.free_bytes.map_or(rest, |free| free.min(rest));
    let state = if free < almost_full_under(total) { DiskState::AlmostFull } else { DiskState::Ok };
    let segments = segments(total, used, rest, report);
    let used_tenths = gb_tenths(used);
    let free_tenths = gb_tenths(free);
    let used_gb = used_tenths as f64 / 10.0;
    let free_gb = free_tenths as f64 / 10.0;

    let used_num = NumBuf::from_tenths(used_tenths);
    let total_num = NumBuf::from_tenths(total_tenths);
    let free_num = NumBuf::from_tenths(free_tenths);
    let u_s = used_num.as_str();
    let t_s = total_num.as_str();
    let f_s = free_num.as_str();

    let mut label = String::with_capacity(u_s.len().saturating_add(t_s.len()).saturating_add(6));
    label.push_str(u_s);
    label.push_str(" / ");
    label.push_str(t_s);
    label.push_str(" GB");

    let mut text = String::with_capacity(
        u_s.len().saturating_add(t_s.len()).saturating_add(f_s.len()).saturating_add(16),
    );
    text.push_str(u_s);
    text.push_str(" of ");
    text.push_str(t_s);
    text.push_str(" GB, ");
    text.push_str(f_s);
    text.push_str(" free");

    Some(DiskView {
        state,
        total_gb,
        used_gb: Some(used_gb),
        free_gb: Some(free_gb),
        segments,
        label,
        text,
    })
}

fn allocated_only(total_tenths: u64, total_gb: f64) -> DiskView {
    let total_num = NumBuf::from_tenths(total_tenths);
    let t_s = total_num.as_str();
    let mut label = String::with_capacity(t_s.len().saturating_add(3));
    label.push_str(t_s);
    label.push_str(" GB");
    DiskView {
        state: DiskState::Allocated,
        total_gb,
        used_gb: None,
        free_gb: None,
        segments: Vec::new(),
        text: label.clone(),
        label,
    }
}

/// System, project and caches when the guest split its use, else one used
/// segment; then the free rest. Used bytes the split leaves out count as
/// system (everything outside the project and the caches is), and a split that
/// adds up past the used total is scaled down to it.
fn segments(total: u64, used: u64, free_rest: u64, report: &DiskReport) -> Vec<Segment> {
    let mut parts = [(SegmentKind::Free, 0u64); MAX_SEGMENTS];
    let len = match (report.project_bytes, report.caches_bytes) {
        (None, None) => {
            parts[0] = (SegmentKind::Used, used);
            parts[1] = (SegmentKind::Free, free_rest);
            2
        }
        (project, caches) => {
            let (project, caches) = (project.unwrap_or(0), caches.unwrap_or(0));
            let named = u128::from(project)
                .saturating_add(u128::from(caches))
                .saturating_add(u128::from(report.system_bytes.unwrap_or(0)));
            let used_128 = u128::from(used);
            let scale = |b: u64| {
                if named > used_128 {
                    u128::from(b)
                        .saturating_mul(used_128)
                        .checked_div(named)
                        .and_then(|v| u64::try_from(v).ok())
                        .unwrap_or(0)
                } else {
                    b
                }
            };
            let (project, caches) = (scale(project), scale(caches));
            let system = used.saturating_sub(project).saturating_sub(caches);
            parts[0] = (SegmentKind::System, system);
            parts[1] = (SegmentKind::Project, project);
            parts[2] = (SegmentKind::Caches, caches);
            parts[3] = (SegmentKind::Free, free_rest);
            4
        }
    };
    let slice = parts.get(..len).unwrap_or(&[]);
    let widths = stack_widths(total, slice);
    let mut out = Vec::with_capacity(len);
    for (idx, &(kind, bytes)) in slice.iter().enumerate() {
        let width = widths.get(idx).copied().unwrap_or(0);
        out.push(Segment { kind, bytes, gb: gb(bytes), width });
    }
    out
}

/// Each part's share of [`BAR_PARTS`] by largest remainder, every part with
/// bytes at least [`MIN_SEGMENT_PARTS`] (taken from the widest), summing to
/// [`BAR_PARTS`] exactly. Computed entirely on the stack (`MAX_SEGMENTS == 4`).
fn stack_widths(total: u64, parts: &[(SegmentKind, u64)]) -> [u32; MAX_SEGMENTS] {
    let total_128 = u128::from(total);
    let len = parts.len().min(MAX_SEGMENTS);
    let mut widths = [0u32; MAX_SEGMENTS];
    let mut rem = [0u128; MAX_SEGMENTS];
    let mut sum = 0u32;
    for (i, &(_, bytes)) in parts.iter().take(len).enumerate() {
        let exact = u128::from(bytes).saturating_mul(u128::from(BAR_PARTS));
        let w =
            exact.checked_div(total_128).and_then(|v| u32::try_from(v).ok()).unwrap_or(BAR_PARTS);
        if let Some(slot) = widths.get_mut(i) {
            *slot = w;
        }
        if let Some(slot) = rem.get_mut(i) {
            *slot = exact.checked_rem(total_128).unwrap_or(0);
        }
        sum = sum.saturating_add(w);
    }
    let mut short = BAR_PARTS.saturating_sub(sum);
    if short > 0 && len > 0 {
        // Insertion-sort indices 0..len by descending remainder (stable tie-break by index).
        let mut order = [0usize, 1, 2, 3];
        for i in 1..len {
            let key = order.get(i).copied().unwrap_or(0);
            let key_rem = rem.get(key).copied().unwrap_or(0);
            let mut j = i;
            while j > 0 {
                let prev_idx = j.saturating_sub(1);
                let prev = order.get(prev_idx).copied().unwrap_or(0);
                if rem.get(prev).copied().unwrap_or(0) >= key_rem {
                    break;
                }
                if let Some(slot) = order.get_mut(j) {
                    *slot = prev;
                }
                j = prev_idx;
            }
            if let Some(slot) = order.get_mut(j) {
                *slot = key;
            }
        }
        let mut idx = 0usize;
        while short > 0 {
            let target = order.get(idx).copied().unwrap_or(0);
            if let Some(slot) = widths.get_mut(target) {
                *slot = slot.saturating_add(1);
            }
            short = short.saturating_sub(1);
            let next = idx.saturating_add(1);
            idx = if next < len { next } else { 0 };
        }
    }
    for (i, &(_, byte_count)) in parts.iter().take(len).enumerate() {
        while byte_count > 0 && widths.get(i).copied().unwrap_or(0) < MIN_SEGMENT_PARTS {
            let mut widest_idx = None;
            let mut widest_val = 0u32;
            for j in 0..len {
                if j == i {
                    continue;
                }
                let w = widths.get(j).copied().unwrap_or(0);
                // Matches `Iterator::max_by_key` tie-break (last maximum wins).
                if widest_idx.is_none() || w >= widest_val {
                    widest_idx = Some(j);
                    widest_val = w;
                }
            }
            let Some(widest) = widest_idx else {
                break;
            };
            if widest_val <= MIN_SEGMENT_PARTS {
                break;
            }
            if let Some(slot) = widths.get_mut(widest) {
                *slot = slot.saturating_sub(1);
            }
            if let Some(slot) = widths.get_mut(i) {
                *slot = slot.saturating_add(1);
            }
        }
    }
    widths
}

/// Bytes as GB to one place.
pub fn gb(bytes: u64) -> f64 {
    gb_tenths(bytes) as f64 / 10.0
}

/// GB as the label writes it: one place, without a trailing ".0" (20, 13.2, 0.4).
pub fn number(gb: f64) -> String {
    if gb.is_finite() && (0.0..=1e14).contains(&gb) {
        let scaled = gb * 10.0;
        if scaled.fract() == 0.0 {
            return NumBuf::from_tenths(rounded_nonneg_f64_to_u64(scaled)).as_str().to_owned();
        }
    }
    if gb.fract() == 0.0 { format!("{gb:.0}") } else { format!("{gb:.1}") }
}

#[cfg(test)]
#[path = "tests.rs"]
mod tests;
