//! Session Info's AutoCloud row (RFD 0072, Auto on reserve): the slider for how much of this
//! computer Auto keeps free before it moves chats to Cloud, and back, read against what the
//! agents use now.
//!
//! Pure: the app sends the person's `cloud.autoReservePercent` and the daemon's
//! `host_pressure.reserve` (cmux-host-budget `ShadowLine` plus acpmux's `enabled` and `out`);
//! [`row`] answers the snapped stop, the slider's stops, the share agents may use, the share they
//! use now, and whether this chat is held out. The words are the UI's. Served over the app FFI's
//! JSON channel as `cloud_hybrid_reserve_row`.

use serde::{Deserialize, Serialize};

/// The reserve stops, in percent (cmux-host-budget `RESERVE_STOPS`).
pub const STOPS: [u8; 4] = [0, 25, 50, 75];

/// The reserve with no setting (cmux-host-budget `DEFAULT_RESERVE_PERCENT`).
pub const DEFAULT_KEEP: u8 = 50;

/// The agents' share of their budget, from the daemon's reading.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Budget {
    pub cores: f64,
    pub rss_bytes: u64,
}

/// One chat the reserve rule holds out (acpmux `reserve_shadow.rs`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Out {
    pub session: String,
    pub reason: String,
}

/// The part of `host_pressure.reserve` the row reads. Every key is optional: an older daemon's
/// object, or none, reads as "not measured".
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Reading {
    pub reserve_percent: Option<u8>,
    pub budget: Option<Budget>,
    pub agents_cpu_cores: Option<f64>,
    pub agents_rss_bytes: Option<u64>,
    pub out: Vec<Out>,
}

/// What the app sends.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Facts {
    /// The chat the row is for.
    pub session: String,
    /// `cloud.autoReservePercent` as set, any number; `None` for unset.
    pub keep: Option<f64>,
    /// The daemon's `host_pressure.reserve`, when it has one.
    pub reading: Option<Reading>,
    /// Or the whole `host_pressure` (Auto's last verdict, as the app holds it): its `reserve` stands in for `reading`.
    pub verdict: Option<HostPressure>,
}

/// The part of `host_pressure` the row reads.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default)]
pub struct HostPressure {
    pub reserve: Option<Reading>,
}

/// The row: the slider's stops and position, and the live reading against it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Row {
    /// The reserve kept free, snapped to a stop, in percent.
    pub keep: u8,
    pub stops: Vec<u8>,
    /// `keep`'s index in `stops`.
    pub index: usize,
    /// The share of this computer the agents may use: `100 - keep`.
    pub limit: u8,
    /// The share the agents use now, in percent of this computer (the larger of CPU and RAM);
    /// absent before the daemon measures.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub used: Option<u8>,
    /// `used` is past `limit`: Auto would move busy chats to Cloud.
    pub over: bool,
    /// Why the reserve rule holds this chat on Cloud (`cpu`, `memory`, ...), when it does.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub out: Option<String>,
}

/// The stop nearest `percent`; the default for none or not a number. A tie goes to the larger
/// reserve (the safer one).
pub fn snap(percent: Option<f64>) -> u8 {
    let Some(p) = percent.filter(|p| p.is_finite()) else { return DEFAULT_KEEP };
    let mut best = STOPS[0];
    for stop in STOPS {
        if (f64::from(stop) - p).abs() <= (f64::from(best) - p).abs() {
            best = stop;
        }
    }
    best
}

/// The agents' use as a share of this computer, in percent: their use of the budget times the
/// budget's share. `None` when the reading lacks a number or the budget is empty.
#[allow(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_precision_loss,
    reason = "a share clamped to [0, 100] fits a u8; byte counts lose no meaningful precision"
)]
fn used(reading: &Reading) -> Option<u8> {
    let budget = reading.budget?;
    let rest = f64::from(100 - reading.reserve_percent?.min(100)) / 100.0;
    let cpu = (budget.cores > 0.0)
        .then(|| reading.agents_cpu_cores.map(|c| c.max(0.0) / budget.cores))
        .flatten();
    let ram = (budget.rss_bytes > 0)
        .then(|| reading.agents_rss_bytes.map(|b| b as f64 / budget.rss_bytes as f64))
        .flatten();
    let share = match (cpu, ram) {
        (Some(c), Some(r)) => c.max(r),
        (Some(s), None) | (None, Some(s)) => s,
        (None, None) => return None,
    };
    Some((share * rest * 100.0).round().clamp(0.0, 100.0) as u8)
}

/// The row for `facts`.
pub fn row(facts: &Facts) -> Row {
    let keep = snap(facts.keep);
    let limit = 100 - keep;
    let reading =
        facts.reading.as_ref().or(facts.verdict.as_ref().and_then(|v| v.reserve.as_ref()));
    let used = reading.and_then(used);
    let out = reading
        .and_then(|r| r.out.iter().find(|o| o.session == facts.session))
        .map(|o| o.reason.clone());
    Row {
        keep,
        stops: STOPS.to_vec(),
        index: STOPS.iter().position(|s| *s == keep).unwrap_or(0),
        limit,
        used,
        over: used.is_some_and(|u| u > limit),
        out,
    }
}

#[cfg(test)]
mod tests;
