//! AutoCloud's local share (`autocloud.localShare`, 1 to 99 percent, default 50): how much of
//! this machine's CPU, RAM and disk cmux and its agents may use before new work goes to the
//! AutoCloud VM instead. It is read only while AutoCloud is on (`cloud.autoCloud`, default off);
//! off, placement is what it was.
//!
//! The budget on each axis is the share of this machine's capacity, less what cmux and its
//! agents use now (measured from their process trees where a reading exists, else modeled from
//! the live sessions), less the starts still in flight. A new chat or build has room here while
//! every axis keeps one lane's worth of it; otherwise `placement::weigh` refuses this machine
//! ("over its AutoCloud share") and Auto's start goes to the VM (`place_mode`).
//!
//! The settings row, the CLI (`cmux config set autocloud.localShare N`) and the Session Info
//! slider all write the one key; a value out of range is clamped with a message ([`clamp`]).

use serde_json::{Value, json};

/// The setting's key.
pub const KEY: &str = "autocloud.localShare";
/// The least and most share, in percent.
pub const MIN: u8 = 1;
pub const MAX: u8 = 99;
/// The share with no setting.
pub const DEFAULT: u8 = 50;
/// A session made this long ago or less that runs no agent yet is a start in flight: it counts
/// one lane against the budget, so two starts in a row do not both see the same room.
pub const STARTING_WINDOW_MS: u64 = 120_000;
/// The cores one build takes against the share (an agent lane takes `cores_per_lane`).
pub const BUILD_CORES: f64 = 4.0;

const GB: f64 = 1e9;
const GIB: f64 = 1_073_741_824.0;

/// A share read from a value, and what was changed to fit it in range.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Clamped {
    pub percent: u8,
    /// Set when the value was moved into 1..=99 or rounded: the CLI and Settings show it.
    pub note: Option<String>,
}

/// The share `v` names: a number, or a string such as `"50"` or `"50%"`. Out of range is
/// clamped to 1 or 99 with a note saying so; a fraction is rounded with a note. Anything else
/// (not a number, NaN) is an error naming the range.
pub fn clamp(v: &Value) -> Result<Clamped, String> {
    let n = match v {
        Value::Number(n) => n.as_f64(),
        Value::String(s) => s.trim().trim_end_matches('%').trim().parse::<f64>().ok(),
        _ => None,
    }
    .filter(|n| n.is_finite())
    .ok_or_else(|| format!("{KEY} is a percent from {MIN} to {MAX}; {v} is not a number"))?;
    let rounded = n.round().clamp(f64::from(MIN), f64::from(MAX));
    let percent = u8::try_from(crate::clock_text::f64_to_u64_sat(rounded)).unwrap_or(MAX);
    let note = (rounded != n).then(|| {
        let why = if n.round() < f64::from(MIN) || n.round() > f64::from(MAX) {
            format!("{KEY} is {MIN} to {MAX} percent")
        } else {
            format!("{KEY} is a whole percent")
        };
        format!("{why}; {} became {percent}", trim_number(n))
    });
    Ok(Clamped { percent, note })
}

fn trim_number(n: f64) -> String {
    if n.fract() == 0.0 && n.abs() < 1e15 {
        format!("{}", crate::clock_text::f64_to_i64_sat(n))
    } else {
        format!("{n}")
    }
}

/// The share a parsed settings document sets, clamped; [`DEFAULT`] with none or a bad one.
pub fn percent_in(doc: &Value) -> u8 {
    crate::user_settings::value(doc, KEY)
        .and_then(|v| clamp(&v).ok())
        .map_or(DEFAULT, |c| c.percent)
}

/// The share placement uses now: `None` while AutoCloud is off (or the settings file does not
/// parse), so nothing changes.
pub fn read_now() -> Option<u8> {
    use crate::user_settings::{self, Settings};
    match user_settings::read() {
        Settings::Parsed(doc) if super::auto_cloud_in(&doc) => Some(percent_in(&doc)),
        _ => None,
    }
}

/// What this machine's cmux and its agents use now, as its health reading carries it
/// (`localShare`). Measured terms are `None` when there was no reading; [`budget`] then models
/// them from the live count.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Usage {
    pub percent: u8,
    /// Cores busy with cmux and its agents' processes, averaged since the last reading.
    pub used_cores: Option<f64>,
    /// Resident memory of cmux and its agents' processes.
    pub used_ram_bytes: Option<f64>,
    /// Sessions whose agent runs.
    pub live: u64,
    /// Starts in flight ([`STARTING_WINDOW_MS`]).
    pub starting: u64,
}

impl Usage {
    pub fn to_json(&self) -> Value {
        json!({
            "percent": self.percent,
            "usedCores": self.used_cores,
            "usedRamBytes": self.used_ram_bytes,
            "live": self.live,
            "starting": self.starting,
        })
    }

    /// The `localShare` block of a health reading; `None` without one (AutoCloud off, or an
    /// older build), which leaves placement as it was.
    pub fn of_health(h: &Value) -> Option<Self> {
        let b = h.get("localShare").filter(|b| b.is_object())?;
        let num = |k: &str| b.get(k).and_then(Value::as_f64).filter(|n| n.is_finite() && *n >= 0.0);
        let percent = clamp(b.get("percent")?).ok()?.percent;
        Some(Self {
            percent,
            used_cores: num("usedCores"),
            used_ram_bytes: num("usedRamBytes"),
            live: b.get("live").and_then(Value::as_u64).unwrap_or(0),
            starting: b.get("starting").and_then(Value::as_u64).unwrap_or(0),
        })
    }
}

/// An amount on each axis the share covers. Missing capacity is `None`: that axis is not judged.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Axes {
    pub cores: Option<f64>,
    pub ram_gb: Option<f64>,
    pub disk_gb: Option<f64>,
}

impl Axes {
    /// This machine's capacity from its health reading.
    pub fn capacity_of(h: &Value) -> Self {
        let read =
            |p: &str| h.pointer(p).and_then(Value::as_f64).filter(|n| n.is_finite() && *n > 0.0);
        Self {
            cores: read("/pressure/cores").or_else(|| read("/cpus")),
            ram_gb: read("/ram/totalBytes").map(|b| b / GB),
            disk_gb: read("/disk/totalBytes").map(|b| b / GB),
        }
    }

    fn json(&self) -> Value {
        json!({
            "cores": self.cores,
            "ramBytes": self.ram_gb.map(|g| g * GB),
            "diskBytes": self.disk_gb.map(|g| g * GB),
        })
    }
}

/// One lane's worth on each axis: what a live session counts when it was not measured, and
/// (for `need`) what the new work must find left.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Lane {
    pub cores: f64,
    pub ram_gb: f64,
    pub disk_gb: f64,
}

/// The share's budget on this machine now.
#[derive(Clone, Debug, PartialEq)]
pub struct Budget {
    pub percent: u8,
    pub limit: Axes,
    pub used: Axes,
    /// `limit - used` on each axis (negative when over).
    pub left: Axes,
    /// How many of the new work fit in what is left, on the tightest axis (not floored, may be
    /// negative); `None` when no axis has a capacity reading.
    pub room: Option<f64>,
    /// The tightest axis: "CPU", "RAM" or "disk".
    pub tightest: Option<&'static str>,
    /// Whether the cores and RAM used came from process readings (else the live-count model).
    pub measured: bool,
    pub starting: u64,
}

/// The budget for one more `need` on a machine of `capacity`, at `usage`. A live session not
/// measured counts `per_lane`; each start in flight counts `per_lane` on top of any reading,
/// since its processes may not show yet.
pub fn budget(usage: &Usage, capacity: Axes, per_lane: Lane, need: Lane) -> Budget {
    let share = f64::from(usage.percent) / 100.0;
    let live = usage.live as f64;
    let starting = usage.starting as f64;
    let used = Axes {
        cores: Some(usage.used_cores.unwrap_or(live * per_lane.cores) + starting * per_lane.cores),
        ram_gb: Some(
            usage.used_ram_bytes.map(|b| b / GB).unwrap_or(live * per_lane.ram_gb)
                + starting * per_lane.ram_gb,
        ),
        disk_gb: Some((live + starting) * per_lane.disk_gb),
    };
    let limit = Axes {
        cores: capacity.cores.map(|c| c * share),
        ram_gb: capacity.ram_gb.map(|g| g * share),
        disk_gb: capacity.disk_gb.map(|g| g * share),
    };
    let sub = |l: Option<f64>, u: Option<f64>| Some(l? - u.unwrap_or(0.0));
    let left = Axes {
        cores: sub(limit.cores, used.cores),
        ram_gb: sub(limit.ram_gb, used.ram_gb),
        disk_gb: sub(limit.disk_gb, used.disk_gb),
    };
    let rooms = [
        ("CPU", left.cores.map(|l| l / need.cores.max(0.01))),
        ("RAM", left.ram_gb.map(|l| l / need.ram_gb.max(0.01))),
        ("disk", left.disk_gb.map(|l| l / need.disk_gb.max(0.01))),
    ];
    let tight = rooms
        .iter()
        .filter_map(|(what, r)| r.map(|r| (*what, r)))
        .min_by(|a, b| a.1.total_cmp(&b.1));
    Budget {
        percent: usage.percent,
        limit,
        used,
        left,
        room: tight.map(|t| t.1),
        tightest: tight.map(|t| t.0),
        measured: usage.used_cores.is_some() && usage.used_ram_bytes.is_some(),
        starting: usage.starting,
    }
}

impl Budget {
    /// Whether one more of the work fits in the share.
    pub fn fits(&self) -> bool {
        self.room.is_none_or(|r| r >= 1.0)
    }

    /// Its line in a host's `why`: "AutoCloud share 50%: 1.2/5.0 cores, 3/16 GB RAM, 9/250 GB
    /// disk used".
    pub fn line(&self) -> String {
        let pair = |u: Option<f64>, l: Option<f64>, unit: &str, digits: usize| {
            l.map(|l| format!("{:.digits$}/{l:.digits$} {unit}", u.unwrap_or(0.0)))
        };
        let parts: Vec<String> = [
            pair(self.used.cores, self.limit.cores, "cores", 1),
            pair(self.used.ram_gb, self.limit.ram_gb, "GB RAM", 0),
            pair(self.used.disk_gb, self.limit.disk_gb, "GB disk", 0),
        ]
        .into_iter()
        .flatten()
        .collect();
        format!("AutoCloud share {}%: {} used", self.percent, parts.join(", "))
    }

    /// Why this machine is refused for the share, when it is.
    pub fn refusal(&self) -> Option<String> {
        if self.fits() {
            return None;
        }
        Some(format!(
            "over its AutoCloud share: {} is the limit ({})",
            self.tightest.unwrap_or("share"),
            self.line()
        ))
    }

    /// What is left as the work placer weighs it (`work_place::Host::share_left`); `None` without
    /// a cores or RAM reading.
    pub fn work_left(&self) -> Option<super::work_place::ShareLeft> {
        Some(super::work_place::ShareLeft {
            cores: self.left.cores?,
            mem_gib: self.left.ram_gb? * GB / GIB,
        })
    }

    /// The `share` block of this machine's host row: the Session Info slider and
    /// `cmux machine status` read it.
    pub fn to_json(&self) -> Value {
        json!({
            "percent": self.percent,
            "limit": self.limit.json(),
            "used": self.used.json(),
            "left": self.left.json(),
            "room": self.room.map(|r| r.max(0.0).floor()),
            "tightest": self.tightest,
            "fits": self.fits(),
            "measured": self.measured,
            "starting": self.starting,
        })
    }
}

/// The share's budget for `work` on candidate `c`: only this machine, and only when its reading
/// carries the block (`server/place.rs` adds it while `cloud.autoCloud` is on). Off, `None`.
pub(super) fn of_candidate(
    c: &super::Candidate,
    lanes: &super::Lanes,
    work: super::Work,
) -> Option<Budget> {
    if !c.local {
        return None;
    }
    let usage = Usage::of_health(&c.health)?;
    let per_lane = Lane {
        cores: lanes.cores_per_lane,
        ram_gb: lanes.per_lane_gb,
        disk_gb: lanes.disk_per_lane_gb,
    };
    let need = match work {
        super::Work::Agent => per_lane,
        super::Work::Build => Lane {
            cores: BUILD_CORES.max(lanes.cores_per_lane),
            ram_gb: lanes.build_peak_gb,
            disk_gb: lanes.disk_per_lane_gb,
        },
    };
    Some(budget(&usage, Axes::capacity_of(&c.health), per_lane, need))
}

#[cfg(test)]
#[path = "local_share_tests.rs"]
mod tests;
