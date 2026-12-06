//! What a chat's pack reuses of the packs before it (`transfer_history.rs`): the check that a
//! log line is the bytes its record writes without writing its message again, the switch that
//! turns reuse off (a bench's before), and what a pack that found nothing to do reports.
//!
//! Leo, 2026-11-30: his computer was lagging badly, and the app has plenty of room to go before
//! it is immaculately performant. A profile of his daemon had a fifth of its CPU in chat packs
//! writing whole logs' messages again to compare them, and two packing threads at a core each.

use super::LoggedLine;
use cmux_session_pack as pack;
use serde_json::value::RawValue;

impl LoggedLine<'_> {
    /// Whether `line`, which this was read from, is the bytes `serde_json` writes for it, as
    /// `serde_json::to_writer(self) == line` asks, without writing the message again: only the
    /// fields around it are written (into `scratch`, the message a one-byte stand-in) and
    /// compared, and the message is the line's own bytes where they stand. Writing and
    /// comparing every message was most of a whole pack's time (cosmic-gray, 2026-11-30: 3,036
    /// samples in `LoggedLine::serialize`, 3,125 in `serde_json::ser::to_writer`).
    pub(super) fn writes_back(&self, line: &[u8], scratch: &mut Vec<u8>) -> bool {
        static STAND_IN: std::sync::LazyLock<Option<Box<RawValue>>> =
            std::sync::LazyLock::new(|| RawValue::from_string("0".to_owned()).ok());
        let Some(stand_in_msg) = STAND_IN.as_deref() else { return false };
        let msg = self.msg.get().as_bytes();
        let Some(at) = (msg.as_ptr() as usize).checked_sub(line.as_ptr() as usize) else {
            return false;
        };
        let end = at.saturating_add(msg.len());
        if end > line.len() {
            return false;
        }
        let around = LoggedLine {
            seq: self.seq,
            at: self.at,
            dir: std::borrow::Cow::Borrowed(&self.dir),
            kind: std::borrow::Cow::Borrowed(&self.kind),
            msg: stand_in_msg,
            host_seq: self.host_seq,
        };
        scratch.clear();
        if serde_json::to_writer(&mut *scratch, &around).is_err() {
            return false;
        }
        // The stand-in follows the message's key: a `,"msg":` outside a string, as no string
        // `serde_json` writes holds an unescaped quote.
        const KEY: &[u8] = b",\"msg\":";
        let Some(key) = scratch.windows(KEY.len()).position(|w| w == KEY) else { return false };
        let stand_in = key + KEY.len();
        stand_in == at
            && scratch.get(stand_in) == Some(&b'0')
            && line.get(..at) == scratch.get(..at)
            && line.get(end..) == scratch.get(stand_in + 1..)
    }
}

/// What a pack that found `manifest` already through its seq did: kept every segment,
/// encoded nothing.
pub(in crate::hub) fn unchanged_stats(manifest: &pack::Manifest) -> pack::PackStats {
    pack::PackStats {
        raw_bytes: manifest.raw_bytes,
        stored_bytes: manifest.stored_bytes(),
        manifest_bytes: manifest.to_json().map_or(0, |j| j.len() as u64),
        kept_segments: manifest.segments.len() as u64,
        ..pack::PackStats::default()
    }
}

/// Whether a pack may reuse what an earlier one did (`ACPMUX_PACK_REUSE`, on unless `0`,
/// `false` or `off`): a pack already through the asked seq is not made again, a kept trust
/// holds across builds that write the same lines ([`pack_trust::PACK_LINE_RULES`]), and a whole
/// pack keeps its trust piece by piece. Off, every pack does what it did before them (a bench's
/// before, on the same build).
pub(in crate::hub) fn pack_reuse() -> bool {
    !matches!(
        std::env::var("ACPMUX_PACK_REUSE").ok().as_deref().map(str::trim),
        Some("0" | "false" | "off")
    )
}
