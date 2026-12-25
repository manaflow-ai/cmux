//! What to do with scheduled times a sleeping or switched-off machine missed.

use serde::{Deserialize, Serialize};

use crate::trigger::{ScheduleError, Trigger};

/// A fire this close to its scheduled time is on time, not a catch-up. The
/// runner ticks every 30 s, so a normal fire is well inside it.
pub const ON_TIME_SECONDS: i64 = 120;

/// Skip rows kept per tick; older skips are only counted.
const MAX_SKIP_ROWS: usize = 50;

/// Due times looked at per tick before the oldest are only counted (a
/// one-minute schedule asleep for about two years).
const MAX_SCAN: usize = 1_000_000;

/// The catch-up policy of one automation.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "policy", rename_all = "snake_case")]
pub enum CatchUp {
    /// One run for the newest missed time when it is within `window_seconds`;
    /// the older ones are recorded as `superseded`, a newest one outside the
    /// window as `stale`.
    Latest { window_seconds: u64 },
    /// One run per missed time, the newest `max`, oldest first.
    All { max: u32 },
    /// Late times are recorded as `machine_asleep` and never run.
    None,
}

impl Default for CatchUp {
    fn default() -> Self {
        CatchUp::Latest { window_seconds: 24 * 3_600 }
    }
}

impl CatchUp {
    /// The Cloud schema's word for the policy: `latest`, `all` or `none`.
    pub fn name(self) -> &'static str {
        match self {
            CatchUp::Latest { .. } => "latest",
            CatchUp::All { .. } => "all",
            CatchUp::None => "none",
        }
    }

    /// The policy a Cloud word names, with this machine's defaults (24 h, 10 runs).
    pub fn from_name(name: &str) -> Option<CatchUp> {
        match name {
            "latest" => Some(CatchUp::default()),
            "all" => Some(CatchUp::All { max: 10 }),
            "none" => Some(CatchUp::None),
            _ => None,
        }
    }
}

/// The plan for one tick of one automation.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FirePlan {
    /// Scheduled times to run, oldest first.
    pub run: Vec<i64>,
    /// Scheduled times recorded as skipped, with the reason, oldest first.
    pub skipped: Vec<(i64, String)>,
    /// Skipped times beyond the rows kept.
    pub skipped_uncounted: u64,
    /// The cursor to store: every time up to here is handled.
    pub handled_through: i64,
}

fn plan_every(seconds: u64, anchor: i64, since: i64, now: i64, policy: CatchUp) -> FirePlan {
    let mut plan = FirePlan { handled_through: now.max(since), ..FirePlan::default() };
    let step = seconds as i64;
    let first = if since < anchor { anchor } else { anchor + ((since - anchor) / step + 1) * step };
    if first > now {
        return plan;
    }
    let total = ((now - first) / step) as u64 + 1;
    let at = |idx: u64| first + (idx as i64) * step;
    match policy {
        CatchUp::Latest { window_seconds } => {
            let newest = at(total - 1);
            let older_count = total - 1;
            let run_newest =
                now - newest <= window_seconds as i64 || now - newest <= ON_TIME_SECONDS;
            if run_newest {
                let keep_skipped = older_count.min(MAX_SKIP_ROWS as u64);
                plan.skipped_uncounted = older_count - keep_skipped;
                let start = older_count - keep_skipped;
                plan.skipped.reserve(keep_skipped as usize);
                for i in start..older_count {
                    plan.skipped.push((at(i), "superseded".to_owned()));
                }
                plan.run.push(newest);
            } else {
                let total_skipped = total;
                let keep_skipped = total_skipped.min(MAX_SKIP_ROWS as u64);
                plan.skipped_uncounted = total_skipped - keep_skipped;
                let start = total_skipped - keep_skipped;
                plan.skipped.reserve(keep_skipped as usize);
                for i in start..older_count {
                    plan.skipped.push((at(i), "superseded".to_owned()));
                }
                plan.skipped.push((newest, "stale".to_owned()));
            }
        }
        CatchUp::All { max } => {
            let capped = total.min(MAX_SCAN as u64);
            let pre_uncounted = total - capped;
            let window_start = total - capped;
            let run_count = capped.min(u64::from(max));
            let skip_in_window = capped - run_count;
            let keep_skipped = skip_in_window.min(MAX_SKIP_ROWS as u64);
            plan.skipped_uncounted = pre_uncounted + (skip_in_window - keep_skipped);
            let skip_start = window_start + (skip_in_window - keep_skipped);
            let run_start = total - run_count;
            plan.skipped.reserve(keep_skipped as usize);
            for i in skip_start..run_start {
                plan.skipped.push((at(i), "superseded".to_owned()));
            }
            plan.run.reserve(run_count as usize);
            for i in run_start..total {
                plan.run.push(at(i));
            }
        }
        CatchUp::None => {
            let capped = total.min(MAX_SCAN as u64);
            let pre_uncounted = total - capped;
            let window_start = total - capped;
            let cutoff = now - ON_TIME_SECONDS;
            let skip_in_window = if at(window_start) >= cutoff {
                0
            } else if at(total - 1) < cutoff {
                capped
            } else {
                let last_skip_rel = ((cutoff - 1 - at(window_start)) / step) as u64;
                (last_skip_rel + 1).min(capped)
            };
            let keep_skipped = skip_in_window.min(MAX_SKIP_ROWS as u64);
            plan.skipped_uncounted = pre_uncounted + (skip_in_window - keep_skipped);
            let skip_start = window_start + (skip_in_window - keep_skipped);
            let run_start = window_start + skip_in_window;
            plan.skipped.reserve(keep_skipped as usize);
            for i in skip_start..run_start {
                plan.skipped.push((at(i), "machine_asleep".to_owned()));
            }
            plan.run.reserve((total - run_start) as usize);
            for i in run_start..total {
                plan.run.push(at(i));
            }
        }
    }
    plan
}

/// The due times in `(since, now]` and what to do with each.
pub fn plan_fires(
    trigger: &Trigger,
    since: i64,
    now: i64,
    policy: CatchUp,
) -> Result<FirePlan, ScheduleError> {
    if let Trigger::Every { seconds, anchor } = trigger {
        trigger.validate()?;
        return Ok(plan_every(*seconds, *anchor, since, now, policy));
    }
    let mut due = std::collections::VecDeque::new();
    let mut uncounted = 0u64;
    let mut cursor = since;
    if let Trigger::Cron { expr, tz } = trigger {
        let zone = crate::clock::Zone::parse(tz).map_err(ScheduleError)?;
        let parsed = crate::cron::CronExpr::parse(expr).map_err(ScheduleError)?;
        while let Some(t) = parsed.next_after(cursor, zone) {
            if t > now {
                break;
            }
            due.push_back(t);
            if due.len() > MAX_SCAN {
                due.pop_front();
                uncounted += 1;
            }
            cursor = t;
        }
    } else {
        while let Some(t) = trigger.next_after(cursor)? {
            if t > now {
                break;
            }
            due.push_back(t);
            if due.len() > MAX_SCAN {
                due.pop_front();
                uncounted += 1;
            }
            cursor = t;
        }
    }
    let due: Vec<i64> = due.into();
    let mut plan = FirePlan { handled_through: now.max(since), ..FirePlan::default() };
    match policy {
        CatchUp::Latest { window_seconds } => {
            if let Some((&newest, older)) = due.split_last() {
                let run_newest =
                    now - newest <= window_seconds as i64 || now - newest <= ON_TIME_SECONDS;
                if run_newest {
                    let drop = older.len().saturating_sub(MAX_SKIP_ROWS);
                    uncounted += drop as u64;
                    if let Some(tail) = older.get(drop..) {
                        plan.skipped.reserve(tail.len());
                        for &t in tail {
                            plan.skipped.push((t, "superseded".to_owned()));
                        }
                    }
                    plan.run.push(newest);
                } else {
                    let total_skipped = older.len() + 1;
                    let drop = total_skipped.saturating_sub(MAX_SKIP_ROWS);
                    uncounted += drop as u64;
                    if let Some(tail) = older.get(drop..) {
                        plan.skipped.reserve(tail.len() + 1);
                        for &t in tail {
                            plan.skipped.push((t, "superseded".to_owned()));
                        }
                    }
                    plan.skipped.push((newest, "stale".to_owned()));
                }
            }
        }
        CatchUp::All { max } => {
            let keep = due.len().saturating_sub(max as usize);
            let drop = keep.saturating_sub(MAX_SKIP_ROWS);
            uncounted += drop as u64;
            if let Some(skipped_tail) = due.get(drop..keep) {
                plan.skipped.reserve(skipped_tail.len());
                for &t in skipped_tail {
                    plan.skipped.push((t, "superseded".to_owned()));
                }
            }
            if let Some(runs) = due.get(keep..) {
                plan.run.extend_from_slice(runs);
            }
        }
        CatchUp::None => {
            let mut skipped_all: Vec<i64> = Vec::new();
            for &t in &due {
                if now - t <= ON_TIME_SECONDS {
                    plan.run.push(t);
                } else {
                    skipped_all.push(t);
                }
            }
            let drop = skipped_all.len().saturating_sub(MAX_SKIP_ROWS);
            uncounted += drop as u64;
            if let Some(tail) = skipped_all.get(drop..) {
                plan.skipped.reserve(tail.len());
                for &t in tail {
                    plan.skipped.push((t, "machine_asleep".to_owned()));
                }
            }
        }
    }
    plan.skipped_uncounted = uncounted;
    Ok(plan)
}
