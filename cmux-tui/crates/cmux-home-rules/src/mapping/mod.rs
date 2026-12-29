//! The `mapping` area: the owners' wire rows (local daemon, cloud, live frames) as Home rows, and the
//! decisions the Mac's Home sources make around them. This is the projection the Mac and iOS share.
//!
//! The Swift it replaces lives in `Packages/macOS/CmuxNext/Sources/CmuxNextHomeEngine`: `HomeCoreMapping`
//! ([`core`]), `CloudHomeMapping` and `CloudHomeState` ([`cloud`]), `HomeInboxMapping` and
//! `HomeInboxSource` ([`inbox`]), `HomeLiveMapping` and `HomeAgentRunMapping` ([`live`]),
//! `DaemonHomeSource` and `HomeConversationSession` ([`source`]). I/O stays in Swift: every op takes the
//! rows it reads and answers the rows or decisions it makes.
//!
//! Wire rows come in as the daemon sends them (snake_case). Home core rows (`Participant`, `Message`,
//! `ConversationSummary`, ...) go out in the shape Swift's synthesized `Codable` reads ([`home`]), with
//! dates as seconds since 1970 (`JSONDecoder.dateDecodingStrategy = .secondsSince1970`).

pub mod cloud;
pub mod core;
mod core_owned;
pub mod home;
pub mod inbox;
pub mod live;
mod live_tool;
pub mod sha256;
pub mod source;
pub mod wire;
mod wire_part;

use crate::ops::Cost::{Constant, Derived};
use crate::ops::OpError;
use crate::ops::{Op, op};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// This area's op names (without the `mapping.` prefix).
pub const OPS: &[Op] = &[
    op("agentRun", Derived),
    op("cloudIdentity", Derived),
    op("cloudMessage", Derived),
    op("cloudParticipant", Derived),
    op("cloudParticipantRecord", Derived),
    op("cloudParts", Derived),
    op("cloudSnapshot", Derived),
    op("cloudSummary", Derived),
    op("cloudMissingHeads", Derived),
    op("conversationEvent", Derived),
    op("conversationPage", Derived),
    op("date", Derived),
    op("historyPage", Derived),
    op("inboxAccept", Derived),
    op("inboxEdit", Derived),
    op("inboxEntrySummary", Derived),
    op("inboxNote", Derived),
    op("inboxOrdered", Derived),
    op("inboxRows", Derived),
    op("inboxSeed", Derived),
    op("liveEvent", Derived),
    op("message", Derived),
    op("op", Derived),
    op("part", Derived),
    op("participant", Derived),
    op("parts", Derived),
    op("refStoredAs", Constant),
    op("rejection", Derived),
    op("requestLimits", Derived),
    op("runChanged", Derived),
    op("searchHits", Derived),
    op("sessionStep", Derived),
    op("summary", Derived),
    op("talkRows", Derived),
    op("thread", Derived),
    op("threadPage", Derived),
    op("timeKey", Derived),
];

/// Runs `mapping.NAME` from request bytes to reply bytes where the op has a typed path;
/// `None` sends the caller to [`call`].
pub fn call_bytes(name: &str, bytes: &[u8]) -> Option<Result<Vec<u8>, OpError>> {
    core::call_bytes(name, bytes)
        .or_else(|| cloud::call_bytes(name, bytes))
        .or_else(|| inbox::call_bytes(name, bytes))
        .or_else(|| live::call_bytes(name, bytes))
        .or_else(|| source::call_bytes(name, bytes))
}

/// Runs `mapping.NAME`.
pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "date" => core::date_op(request),
        "participant" => core::participant_op(request),
        "part" => core::part_op(request),
        "message" => core::message_op(request),
        "summary" => core::summary_op(request),
        "thread" => core::thread_op(request),
        "threadPage" => core::thread_page_op(request),
        "conversationPage" => core::conversation_page_op(request),
        "historyPage" => core::history_page_op(request),
        "parts" => core::parts_op(request),
        "op" => core::op_op(request),
        "refStoredAs" => core::ref_stored_as_op(request),
        "cloudIdentity" => cloud::identity_op(request),
        "cloudParticipant" => cloud::participant_op(request),
        "cloudMessage" => cloud::message_op(request),
        "cloudSummary" => cloud::summary_op(request),
        "inboxEntrySummary" => cloud::entry_summary_op(request),
        "cloudParts" => cloud::parts_op(request),
        "cloudSnapshot" => cloud::snapshot_op(request),
        "cloudMissingHeads" => cloud::missing_heads_op(request),
        "cloudParticipantRecord" => cloud::participant_record_op(request),
        "inboxRows" => inbox::rows_op(request),
        "inboxOrdered" => inbox::ordered_op(request),
        "timeKey" => inbox::time_key_op(request),
        "inboxNote" => inbox::note_op(request),
        "inboxAccept" => inbox::accept_op(request),
        "inboxSeed" => inbox::seed_op(request),
        "inboxEdit" => inbox::edit_op(request),
        "liveEvent" => live::live_event_op(request),
        "runChanged" => live::run_changed_op(request),
        "talkRows" => live::talk_rows_op(request),
        "agentRun" => live::agent_run_op(request),
        "conversationEvent" => source::conversation_event_op(request),
        "rejection" => source::rejection_op(request),
        "requestLimits" => source::request_limits_op(request),
        "searchHits" => source::search_hits_op(request),
        "sessionStep" => source::session_step_op(request),
        _ => Err(OpError::Unknown),
    }
}

/// The account's ids, when a row comes from a cloud owner: the cloud names the user by its Worker id
/// (`participantId`) or `user_<stack id>` (`cloudId`); Home names it `localId` (`CloudIdentity`).
/// Without one, every id is itself (the local owner).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Identity {
    pub cloud_id: String,
    pub local_id: String,
    #[serde(default)]
    pub display_name: String,
    pub participant_id: String,
}

impl Identity {
    /// An owner's participant id as Home's (`CloudIdentity.toHome`).
    pub fn to_home(&self, id: &str) -> String {
        if id == self.participant_id || id == self.cloud_id {
            self.local_id.clone()
        } else {
            id.to_string()
        }
    }

    /// Home's participant id as the cloud's (`CloudIdentity.toCloud`).
    pub fn to_cloud(&self, id: &str) -> String {
        if id == self.local_id { self.participant_id.clone() } else { id.to_string() }
    }
}

/// `to_home` through an optional identity (the local owner maps every id to itself).
pub(crate) fn author(identity: Option<&Identity>, id: &str) -> String {
    identity.map_or_else(|| id.to_string(), |identity| identity.to_home(id))
}

/// Owned version of [`author`]: moves `id` without allocating when unchanged.
pub(crate) fn author_owned(identity: Option<&Identity>, id: String) -> String {
    match identity {
        Some(identity) if id == identity.participant_id || id == identity.cloud_id => {
            identity.local_id.clone()
        }
        _ => id,
    }
}

/// `Date.distantPast` in seconds since 1970 (0001-01-01T00:00:00Z).
pub const DISTANT_PAST: f64 = -62_135_769_600.0;

/// `HomeCoreMapping.date`: an `ISO8601DateFormatter` with `.withInternetDateTime` and
/// `.withFractionalSeconds`, in seconds since 1970. A time without its fraction does not parse
/// (the formatter requires it); the fraction counts to the millisecond, as Foundation's does.
#[inline]
fn digit2(a: u8, b: u8) -> Option<i64> {
    let da = a.checked_sub(b'0')?;
    let db = b.checked_sub(b'0')?;
    if da > 9 || db > 9 {
        return None;
    }
    Some(i64::from(da).saturating_mul(10).saturating_add(i64::from(db)))
}

#[inline]
fn digit4(a: u8, b: u8, c: u8, d: u8) -> Option<i64> {
    let hi = digit2(a, b)?;
    let lo = digit2(c, d)?;
    Some(hi.saturating_mul(100).saturating_add(lo))
}

pub fn parse_date(text: &str) -> Option<f64> {
    let b = text.as_bytes();
    let head: &[u8; 20] = b.get(..20)?.try_into().ok()?;
    if head[4] != b'-'
        || head[7] != b'-'
        || head[10] != b'T'
        || head[13] != b':'
        || head[16] != b':'
        || head[19] != b'.'
    {
        return None;
    }
    let year = digit4(head[0], head[1], head[2], head[3])?;
    let month = digit2(head[5], head[6])?;
    let day = digit2(head[8], head[9])?;
    let hour = digit2(head[11], head[12])?;
    let minute = digit2(head[14], head[15])?;
    let second = digit2(head[17], head[18])?;
    if !(1..=12).contains(&month) || day < 1 || day > days_in_month(year, month) {
        return None;
    }
    if hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let tail = b.get(20..)?;
    let count = tail.iter().take_while(|d| d.is_ascii_digit()).count();
    if count == 0 {
        return None;
    }
    let fraction = tail.get(..count)?;
    let d0 = i64::from(fraction.first().copied().unwrap_or(b'0').saturating_sub(b'0'));
    let d1 = i64::from(fraction.get(1).copied().unwrap_or(b'0').saturating_sub(b'0'));
    let d2 = i64::from(fraction.get(2).copied().unwrap_or(b'0').saturating_sub(b'0'));
    let millis = d0.saturating_mul(100).saturating_add(d1.saturating_mul(10)).saturating_add(d2);
    let offset = match tail.get(count..)? {
        [b'Z'] => 0,
        [sign @ (b'+' | b'-'), h0, h1, b':', m0, m1] => {
            let hours = digit2(*h0, *h1)?;
            let minutes = digit2(*m0, *m1)?;
            if hours > 23 || minutes > 59 {
                return None;
            }
            let total = hours.saturating_mul(3600).saturating_add(minutes.saturating_mul(60));
            if *sign == b'+' { total } else { total.saturating_neg() }
        }
        _ => return None,
    };
    let days = days_from_civil(year, month, day);
    let seconds = days
        .saturating_mul(86_400)
        .saturating_add(hour.saturating_mul(3600))
        .saturating_add(minute.saturating_mul(60))
        .saturating_add(second)
        .saturating_sub(offset);
    Some(seconds as f64 + millis as f64 / 1000.0)
}

fn days_in_month(year: i64, month: i64) -> i64 {
    match month {
        2 if (year.rem_euclid(4) == 0 && year.rem_euclid(100) != 0)
            || year.rem_euclid(400) == 0 =>
        {
            29
        }
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Howard Hinnant's `days_from_civil`).
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year.saturating_sub(1) } else { year };
    let era = y.div_euclid(400);
    let yoe = y.saturating_sub(era.saturating_mul(400));
    let mp = month.saturating_add(9).rem_euclid(12);
    let doy = mp
        .saturating_mul(153)
        .saturating_add(2)
        .div_euclid(5)
        .saturating_add(day)
        .saturating_sub(1);
    let doe = yoe
        .saturating_mul(365)
        .saturating_add(yoe.div_euclid(4))
        .saturating_sub(yoe.div_euclid(100))
        .saturating_add(doy);
    era.saturating_mul(146_097).saturating_add(doe).saturating_sub(719_468)
}

/// Swift's `trimmingCharacters(in: .whitespacesAndNewlines)`.
pub(crate) fn trimmed(text: &str) -> &str {
    text.trim()
}

/// Swift's `String.isHomeInternalID` (CmuxHomeCore `String+HomeInternalID.swift`): an owner's raw id
/// (`conv_…`, `user_…`, `agent_…`), never a name.
pub fn is_home_internal_id(text: &str) -> bool {
    const PREFIXES: &[&str] =
        &["addr", "user", "agent", "conv", "inv", "msg", "team", "inst", "grant", "task", "vm"];
    let Some((prefix, rest)) = text.split_once('_') else {
        return false;
    };
    PREFIXES.contains(&prefix)
        && !rest.is_empty()
        && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}
