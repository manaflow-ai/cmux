//! The two halves of `cmux billing usage` past its meters: how usage counts (the rates the server
//! bills at, in the standard machine the plan's hours are counted in) and the usage itself, for
//! this period and day by day.
//!
//! Every number is the server's: `cloud.usage.current` (its `rates`, its `plan` minutes and the
//! period's vCPU, memory and paused-disk seconds) and `cloud.machine.board` (`usage.intervals`, each
//! stretch a machine was awake over the last 30 days). This module only converts units and splits
//! the stretches at UTC midnight, so the page draws and computes nothing (new logic in Rust).
//!
//! Leo, 2026-12-01: "and billing in teh settings page. and usage meters. we can build this out if
//! it isn't already there. because we know what numbers to show, we need to at least put that
//! first pass in"

use serde_json::Value;

const SECONDS_PER_HOUR: f64 = 3600.0;
/// Hours in an average month (365 days / 12), as `cmux vm usage` quotes stored GiB-months.
const MONTH_HOURS: f64 = 730.0;
const DAY_MS: i64 = 86_400_000;
/// GiB of memory per vCPU on the standard machine (4 vCPU / 16 GiB).
const STANDARD_GIB_PER_VCPU: f64 = 4.0;

fn number(value: Option<&Value>) -> Option<f64> {
    value.and_then(Value::as_f64).filter(|value| value.is_finite() && *value >= 0.0)
}

/// How usage counts: the units and the server's rates, for the page's "How usage counts" table.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(crate) struct Rates {
    /// The standard machine the plan's hours are counted in.
    pub standard_vcpus: f64,
    pub standard_memory_gib: f64,
    /// Plan hours this period, in standard machines; None without a plan allowance.
    pub included_hours: Option<f64>,
    /// Of those, released so far (the pool is released through the period), and the next release.
    pub released_hours: Option<f64>,
    pub next_release_ms: Option<i64>,
    /// One standard machine hour past the plan, USD; None when the server does not say.
    pub overage_hour_usd: Option<f64>,
    /// One awake vCPU-hour and one awake GiB-hour of memory at the list rate, USD.
    pub vcpu_hour_usd: Option<f64>,
    pub memory_gib_hour_usd: Option<f64>,
    /// One GiB-month of disk held (running or paused), USD.
    pub stored_gib_month_usd: Option<f64>,
}

/// This period's usage as the server metered it.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(crate) struct Period {
    /// The period's name as the server gives it (`2026-12`).
    pub name: String,
    pub vcpu_hours: f64,
    /// The same awake vCPU time in standard machine hours.
    pub standard_hours: f64,
    pub memory_gib_hours: f64,
    /// Disk held, running or paused, in GiB-months.
    pub stored_gib_months: f64,
    /// The server's own total for the period, USD, when it sent one.
    pub usd: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(crate) struct Day {
    /// The UTC day's start, Unix milliseconds.
    pub day_ms: i64,
    /// Hours machines were awake that day, summed over machines.
    pub machine_hours: f64,
    /// What those hours cost at each machine's hourly rate, USD.
    pub usd: f64,
}

/// Machine hours by UTC day over the board's window, oldest first, every day present.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(crate) struct ByDay {
    pub since_ms: i64,
    pub until_ms: i64,
    pub days: Vec<Day>,
    /// Every machine of the team and all its recorded history are counted; false: some are hidden
    /// from this account or older stretches were left out, so the days may read low.
    pub complete: bool,
}

/// The rates of `usage` (`cloud.usage.current`), in the standard machine of `machine_vcpus`.
pub(super) fn rates(usage: Option<&Value>, machine_vcpus: f64) -> Option<Rates> {
    let usage = usage?;
    let listed = usage.get("rates").filter(|rates| rates.is_object());
    let plan = usage.get("plan").filter(|plan| plan.is_object());
    if listed.is_none() && plan.is_none() {
        return None;
    }
    let rate = |key: &str| number(listed.and_then(|rates| rates.get(key)));
    let minutes = |key: &str| number(plan.and_then(|plan| plan.get(key)));
    let per_hour = machine_vcpus * 60.0;
    Some(Rates {
        standard_vcpus: machine_vcpus,
        standard_memory_gib: machine_vcpus * STANDARD_GIB_PER_VCPU,
        included_hours: minutes("included_minutes").map(|m| m / per_hour),
        released_hours: minutes("released_minutes").map(|m| m / per_hour),
        next_release_ms: number(plan.and_then(|plan| plan.get("next_release_at")))
            .map(|at| if at < 1e12 { at * 1000.0 } else { at } as i64),
        overage_hour_usd: minutes("overage_vcpu_hour_usd").map(|usd| usd * machine_vcpus),
        vcpu_hour_usd: rate("vcpu_hour_usd"),
        memory_gib_hour_usd: rate("memory_gib_hour_usd"),
        stored_gib_month_usd: rate("stored_gib_month_usd"),
    })
}

/// This period's usage of `usage` (`cloud.usage.current`).
pub(super) fn period(usage: Option<&Value>, machine_vcpus: f64) -> Option<Period> {
    let usage = usage?;
    let seconds = |key: &str| number(usage.get(key));
    let vcpu = seconds("vcpu_seconds")?;
    Some(Period {
        name: usage.get("period").and_then(Value::as_str).unwrap_or_default().to_owned(),
        vcpu_hours: vcpu / SECONDS_PER_HOUR,
        standard_hours: vcpu / SECONDS_PER_HOUR / machine_vcpus,
        memory_gib_hours: seconds("memory_gib_seconds").unwrap_or(0.0) / SECONDS_PER_HOUR,
        stored_gib_months: seconds("stored_gib_seconds").unwrap_or(0.0)
            / (MONTH_HOURS * SECONDS_PER_HOUR),
        usd: number(usage.get("usd").and_then(|usd| usd.get("total"))),
    })
}

fn utc_day(ms: i64) -> i64 {
    ms.div_euclid(DAY_MS) * DAY_MS
}

/// Machine hours by UTC day from `board` (`cloud.machine.board`): each interval split at midnight,
/// a stretch with no end still awake at the window's `until`.
pub(super) fn by_day(board: &Value) -> Option<ByDay> {
    let usage = board.get("usage").filter(|usage| usage.is_object())?;
    let millis = |value: Option<&Value>| value.and_then(Value::as_i64);
    let until = millis(usage.get("until"))?;
    let since = millis(usage.get("since")).unwrap_or(until - 30 * DAY_MS).min(until);
    let first = utc_day(since);
    let count = ((utc_day(until) - first) / DAY_MS + 1) as usize;
    let mut days: Vec<Day> = (0..count)
        .map(|index| Day { day_ms: first + index as i64 * DAY_MS, machine_hours: 0.0, usd: 0.0 })
        .collect();
    let mut complete = true;
    for interval in usage.get("intervals").and_then(Value::as_array).into_iter().flatten() {
        let Some(start) = millis(interval.get("startedAt")) else {
            complete = false;
            continue;
        };
        let start = start.max(since);
        let end = millis(interval.get("endedAt")).unwrap_or(until).min(until);
        let hourly = number(interval.get("hourlyUsd")).unwrap_or(0.0);
        let mut day = utc_day(start);
        while day < end {
            let span = (end.min(day + DAY_MS) - start.max(day)).max(0) as f64 / 3_600_000.0;
            if let Some(slot) = days.get_mut(((day - first) / DAY_MS) as usize) {
                slot.machine_hours += span;
                slot.usd += span * hourly;
            }
            day += DAY_MS;
        }
    }
    let coverage = usage.get("coverage");
    let says = |key: &str, want: &str| {
        coverage.and_then(|c| c.get(key)).and_then(Value::as_str).is_none_or(|got| got == want)
    };
    complete &= says("scope", "team") && says("recordedHistory", "all");
    Some(ByDay { since_ms: since, until_ms: until, days, complete })
}

fn usd(value: Option<f64>) -> String {
    value.map_or_else(|| "not reported".to_owned(), |usd| format!("${usd:.2}"))
}

/// The terminal's lines for the three: how usage counts, this period, the last 30 days.
pub(super) fn render(
    rates: Option<&Rates>,
    period: Option<&Period>,
    by_day: Option<&ByDay>,
) -> String {
    let mut out = String::new();
    if let Some(rates) = rates {
        out.push_str(&format!(
            "How usage counts (a standard machine is {:.0} vCPU / {:.0} GiB; counted by the second):\n",
            rates.standard_vcpus, rates.standard_memory_gib
        ));
        if let Some(hours) = rates.included_hours {
            out.push_str(&format!(
                "  Plan hours        {hours:.1} standard machine hours this period\n"
            ));
        }
        out.push_str(&format!(
            "  Past the plan     {} per standard machine hour\n",
            usd(rates.overage_hour_usd)
        ));
        out.push_str(&format!(
            "  Disk              {} per GiB-month, running or paused\n",
            usd(rates.stored_gib_month_usd)
        ));
    }
    if let Some(period) = period {
        out.push_str(&format!(
            "This period ({}): {:.1} vCPU-hours ({:.1} standard machine hours), {:.1} GiB-hours of memory, {:.2} GiB-months of disk\n",
            period.name, period.vcpu_hours, period.standard_hours, period.memory_gib_hours, period.stored_gib_months
        ));
    }
    if let Some(by_day) = by_day {
        let total: f64 = by_day.days.iter().map(|day| day.machine_hours).sum();
        let busiest = by_day.days.iter().map(|day| day.machine_hours).fold(0.0, f64::max);
        out.push_str(&format!(
            "Last {} days: {total:.1} machine hours, busiest day {busiest:.1} h{}\n",
            by_day.days.len(),
            if by_day.complete { "" } else { " (some machines or history not visible)" }
        ));
    }
    out
}

#[cfg(test)]
#[path = "billing_breakdown_tests.rs"]
mod tests;
