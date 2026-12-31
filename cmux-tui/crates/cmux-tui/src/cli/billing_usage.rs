//! `cmux billing usage`: this period's plan and usage as meters, the one summary Settings >
//! Accounts > Billing draws and the terminal prints.
//!
//! Every number is the server's: `cloud.plan.get` (the plan, its limits, the machines running and
//! saved, the period's end and the spending cap) and `cloud.usage.current` (the plan's machine
//! minutes, the card on file), plus the machines awake now from `cloud.machine.list` for the
//! memory in use. This module only puts them side by side as "used of limit" meters, so the page
//! renders and computes nothing (language-boundaries: new logic in Rust). A read that fails leaves
//! its meters out and names itself in `missing`; a failed plan read is the whole answer's failure.
//!
//! The reads go where `cmux vm usage` sends them ([`super::Reader`]): the signed-in
//! app's Cloud ops, or the cmux API with `CMUX_CLOUD_ACCESS_TOKEN` and `CMUX_CLOUD_API_URL`.
//!
//! The AI models included with the plan (`ai_models`) come from the cmux platform's model router,
//! `GET <platform>/v1/inference/included`, signed with the person's own cmux token the way the
//! cmux models harness signs its calls ([`read_included`]). Austin, 2026-12-04: "bundle some
//! inference for some of the models into the pro plans and max plans and plus plans ... it should
//! come with it." The router decides every amount; a plan with no allowance, or a router where the
//! allowance is off, answers no meter.
//!
//! Leo, 2026-12-01: "and billing in teh settings page. and usage meters. we can build this out if
//! it isn't already there. because we know what numbers to show, we need to at least put that
//! first pass in"

use crate::block_on::BlockOnErased as _;
use serde_json::{Value, json};

use super::{Awake, Reader, read_awake};
use crate::cli::OutputMode;
use breakdown::{ByDay, Period, Rates};

pub(super) const USAGE: &str = "\
usage: cmux billing usage [--json]

Your Cloud plan this period and how much of it is used: machine hours of the
plan's allowance, machines running and saved against the plan's limits, memory
in use, and spend past the plan against the spending cap. Then how usage
counts (the standard machine and its rates), this period's vCPU, memory and
paused-disk usage, and machine hours by day over the last 30 days.

Options:
  --json  the summary as JSON (Settings > Accounts > Billing reads the same shape)
";

/// A limit at or above this is \"no limit\" (the platform's UNLIMITED is 2^53 - 1).
const NO_LIMIT: f64 = (1_u64 << 50) as f64;
/// A meter this full is near its limit.
const NEAR: f64 = 0.8;
/// vCPUs of the standard machine hours are counted in (cmux-platform Plan.ts NEXT_STANDARD_MACHINE_VCPUS).
const DEFAULT_STANDARD_VCPUS: f64 = 4.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum MeterState {
    /// Under 80% of its limit.
    Ok,
    /// 80% or more of its limit.
    Near,
    /// At or past its limit.
    Over,
    /// The plan sets no limit on it.
    NoLimit,
}

#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(super) struct Meter {
    /// `machine_hours`, `machines_running`, `memory`, `saved_machines`, `spend_past_plan` or
    /// `ai_models`.
    pub id: &'static str,
    /// `hours`, `machines`, `gib` or `usd`.
    pub unit: &'static str,
    pub used: f64,
    /// None: no limit on this plan, or none reported.
    pub limit: Option<f64>,
    /// `limit - used`, never below zero; None with no limit.
    pub left: Option<f64>,
    /// `used / limit`, 0 to 1 (clamped); None with no limit. The page's bar width.
    pub fraction: Option<f64>,
    pub state: MeterState,
}

#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(super) struct Payment {
    pub attached: bool,
    pub brand: Option<String>,
    pub last4: Option<String>,
}

/// What `cmux billing usage --json` prints and Settings draws.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(super) struct Summary {
    /// The plan id as the server names it (`next_pro`, `max`, `free`, ...).
    pub plan_id: String,
    /// The plan's name to show (`Pro`, `Max`, ...); the id itself for one this build does not know.
    pub plan_name: String,
    /// False on the free plan or none: the page shows "No plan".
    pub has_plan: bool,
    /// The plan that lifts these limits, when there is one.
    pub upgrade_plan: Option<String>,
    /// When this period ends and its allowance resets, Unix milliseconds.
    pub period_end_ms: Option<i64>,
    pub meters: Vec<Meter>,
    pub payment: Option<Payment>,
    /// Payments run in Stripe's test mode.
    pub test_mode: bool,
    /// Reads that failed, so their meters are missing: `usage`, `machines`, `models`, `board`.
    pub missing: Vec<&'static str>,
    /// How usage counts: the standard machine and the server's rates (None without `cloud.usage.current`).
    pub rates: Option<Rates>,
    /// This period's vCPU, memory and paused-disk usage (None without `cloud.usage.current`).
    pub period: Option<Period>,
    /// Machine hours by UTC day over the last 30 days (None without `cloud.machine.board`).
    pub by_day: Option<ByDay>,
}

fn number(value: Option<&Value>) -> Option<f64> {
    value.and_then(Value::as_f64).filter(|value| value.is_finite())
}

fn text(value: Option<&Value>) -> Option<String> {
    value.and_then(Value::as_str).map(str::to_owned).filter(|text| !text.is_empty())
}

/// Seconds or milliseconds (the platform has both) as milliseconds.
fn millis(value: Option<&Value>) -> Option<i64> {
    let value = number(value)?;
    let ms = if value < 1e12 { value * 1000.0 } else { value };
    (ms > 0.0).then_some(ms as i64)
}

fn limit_of(value: Option<f64>) -> Option<f64> {
    value.filter(|limit| *limit >= 0.0 && *limit < NO_LIMIT)
}

pub(super) fn meter(id: &'static str, unit: &'static str, used: f64, limit: Option<f64>) -> Meter {
    let used = used.max(0.0);
    let limit = limit_of(limit);
    let fraction = limit.map(|limit| if limit > 0.0 { (used / limit).min(1.0) } else { 1.0 });
    let state = match (limit, fraction) {
        (Some(limit), _) if used >= limit && (limit > 0.0 || used > 0.0) => MeterState::Over,
        (Some(0.0), _) => MeterState::Ok,
        (Some(_), Some(fraction)) if fraction >= NEAR => MeterState::Near,
        (Some(_), _) => MeterState::Ok,
        (None, _) => MeterState::NoLimit,
    };
    Meter {
        id,
        unit,
        used,
        limit,
        left: limit.map(|limit| (limit - used).max(0.0)),
        fraction,
        state,
    }
}

/// `cloud.plan.get` answers the plan at the top, under `value` or under `plan`.
fn plan_body(raw: &Value) -> &Value {
    let raw = raw.get("value").filter(|value| value.is_object()).unwrap_or(raw);
    raw.get("plan").filter(|plan| plan.is_object()).unwrap_or(raw)
}

/// The summary of the three reads (`usage` and `awake` None when their read failed).
pub(super) fn summarize(plan: &Value, usage: Option<&Value>, awake: Option<&Awake>) -> Summary {
    let plan = plan_body(plan);
    let limits = plan.get("limits").unwrap_or(&Value::Null);
    let used = plan.get("usage").unwrap_or(&Value::Null);
    let pool = plan.get("pool").filter(|pool| pool.is_object());
    let cap = plan.get("spend_cap").filter(|cap| cap.is_object());
    let minutes = usage.and_then(|usage| usage.get("plan")).filter(|plan| plan.is_object());
    let plan_id = text(plan.get("plan_id")).unwrap_or_else(|| "free".to_owned());
    let mut meters = Vec::new();

    // Machine hours: `pool` (cloud.plan.get) and `plan` (cloud.usage.current) report awake
    // vCPU-minutes (9,000 / 225,000 / 900,000), converted to standard-machine hours (4 vCPU = 240
    // vCPU-minutes/hr, matching PoolPanel.tsx); else plan.get's own hours.
    let pool_num = |key: &str| number(pool.and_then(|pool| pool.get(key)));
    let minute = |key: &str| number(minutes.and_then(|plan| plan.get(key)));
    let standard_vcpus =
        pool_num("machine_vcpus").filter(|v| *v > 0.0).unwrap_or(DEFAULT_STANDARD_VCPUS);
    let minutes_per_hour = standard_vcpus * 60.0;
    match (
        pool_num("used_minutes").or_else(|| minute("used_minutes")),
        pool_num("included_minutes").or_else(|| minute("included_minutes")),
    ) {
        (Some(used_minutes), included) => meters.push(meter(
            "machine_hours",
            "hours",
            used_minutes / minutes_per_hour,
            included.map(|m| m / minutes_per_hour),
        )),
        (None, _) => {
            if let Some(hours) = number(used.get("vm_hours_used")) {
                meters.push(meter(
                    "machine_hours",
                    "hours",
                    hours,
                    number(limits.get("vm_hours_included")),
                ));
            }
        }
    }
    if let Some(active) = number(used.get("active")) {
        meters.push(meter(
            "machines_running",
            "machines",
            active,
            number(limits.get("max_active")),
        ));
    }
    // Memory in use: what the awake machines hold, against the plan's concurrent memory cap when reported.
    if let Some(awake) = awake {
        meters.push(meter(
            "memory",
            "gib",
            awake.memory_gib,
            number(limits.get("max_concurrent_memory_gib")),
        ));
    }
    if let Some(saved) = number(used.get("saved")) {
        meters.push(meter("saved_machines", "machines", saved, number(limits.get("max_saved"))));
    }
    // Spend past the plan: legacy spend_cap when present; else NEXT pool overage vs spend_limit_usd
    // (shown on NEXT Max, or whenever overage / a non-zero limit is active; Plus & Pro stop at their
    // included pool rather than billing overage); else cloud.usage.current's own overage_usd.
    let cap_field = |key: &str| number(cap.and_then(|cap| cap.get(key)));
    if let (Some(spent), Some(included)) = (cap_field("spent_usd"), cap_field("included_usd")) {
        let past = (spent - included).max(0.0);
        let limit = match cap.and_then(|cap| cap.get("overage_usd")) {
            Some(Value::Null) => Some(0.0),
            Some(overage) => number(Some(overage)),
            None => match (cap_field("cap_usd"), cap_field("included_usd")) {
                (Some(total), Some(included)) => Some((total - included).max(0.0)),
                _ => None,
            },
        };
        meters.push(meter("spend_past_plan", "usd", past, limit));
    } else if let Some(overage_usd) = pool_num("overage_usd") {
        let spend_limit = pool_num("spend_limit_usd");
        let show =
            plan_id == "next_max" || overage_usd > 0.0 || spend_limit.is_some_and(|l| l > 0.0);
        if show {
            meters.push(meter("spend_past_plan", "usd", overage_usd, spend_limit));
        }
    } else if let Some(overage_usd) = minute("overage_usd")
        && (plan_id == "next_max" || overage_usd > 0.0)
    {
        meters.push(meter("spend_past_plan", "usd", overage_usd, None));
    }

    let payment = usage.and_then(|usage| usage.get("payment_method")).map(|card| Payment {
        attached: card.get("attached").and_then(Value::as_bool).unwrap_or(false),
        brand: text(card.get("brand")),
        last4: text(card.get("last4")),
    });
    let mut missing = Vec::new();
    if usage.is_none() {
        missing.push("usage");
    }
    if awake.is_none() {
        missing.push("machines");
    }
    Summary {
        has_plan: !matches!(plan_id.as_str(), "free" | "none" | ""),
        plan_name: super::super::billing::plan_name(&plan_id),
        plan_id,
        upgrade_plan: text(plan.get("upgrade_plan")),
        period_end_ms: millis(used.get("period_end"))
            .or_else(|| millis(pool.and_then(|pool| pool.get("period_end"))))
            .or_else(|| millis(cap.and_then(|cap| cap.get("period_end")))),
        meters,
        payment,
        test_mode: usage.and_then(|usage| usage.get("stripe_mode")).and_then(Value::as_str)
            == Some("test"),
        missing,
        rates: breakdown::rates(usage, standard_vcpus),
        period: breakdown::period(usage, standard_vcpus),
        by_day: None,
    }
}

/// The path of the model router's answer for the plan's included AI models (cmux-platform
/// src/server/inference/PlanInclusion.ts).
pub(super) const INCLUDED_PATH: &str = "/v1/inference/included";
/// The included read is one meter of the page: it never holds the summary up for long.
const INCLUDED_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10); // timeout: the usage meter must yield when its network read stalls

/// The `ai_models` meter of the router's `/v1/inference/included` answer: this month's use of the
/// models the plan includes against the plan's monthly amount, in plan credits (`*_credits`) when
/// the router answers them, else in USD (a router from before credits). None when the answer includes nothing (`state`
/// `off` or `none`) or is not that answer's shape.
pub(super) fn included_meter(included: &Value) -> Option<Meter> {
    if included.get("state").and_then(Value::as_str) != Some("included") {
        return None;
    }
    if let Some(limit) = number(included.get("monthly_credits")).filter(|limit| *limit > 0.0) {
        let used = number(included.get("used_credits")).unwrap_or(0.0);
        return Some(meter("ai_models", "credits", used, Some(limit)));
    }
    let limit = number(included.get("monthly_usd")).filter(|limit| *limit >= 0.0)?;
    let used = number(included.get("used_usd")).unwrap_or(0.0);
    Some(meter("ai_models", "usd", used, Some(limit)))
}

/// Adds the included models' meter to `summary`; `included` None means the read failed.
pub(super) fn with_included(mut summary: Summary, included: Option<&Value>) -> Summary {
    match included {
        Some(included) => summary.meters.extend(included_meter(included)),
        None => summary.missing.push("models"),
    }
    summary
}

/// The router's answer for the person's plan: signed with their own cmux token
/// (`CMUX_CLOUD_ACCESS_TOKEN` when it holds one, else the signed-in app's `cmux auth token`), at
/// the platform of the API that issued it (`CMUX_PLATFORM_URL` names another). None when no
/// token, no answer, or a refusal: the meter is then reported missing, never zero.
fn read_included() -> Option<Value> {
    let env = |key: &str| std::env::var(key).ok();
    let source = match crate::cli::api_tokens::signer(&env) {
        crate::cli::api_tokens::Signer::Env => crate::cli::inference_gateway::TokenSource::Env,
        crate::cli::api_tokens::Signer::App => crate::cli::inference_gateway::TokenSource::App,
    };
    read_included_with(&source, &env)
}

/// [`read_included`] with its token source and environment given (the seeded-secret test).
fn read_included_with(
    source: &crate::cli::inference_gateway::TokenSource,
    env: &dyn Fn(&str) -> Option<String>,
) -> Option<Value> {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().ok()?;
    let (token, issued_by) = runtime
        .block_on_erased(crate::cli::inference_gateway::backend_credential(source, None))
        .ok()?;
    let token = zeroize::Zeroizing::new(token);
    let named = env("CMUX_PLATFORM_URL")
        .or_else(|| env("CMUX_PLATFORM_ORIGIN"))
        .map(|p| p.trim().to_owned())
        .filter(|p| !p.is_empty())
        .map(|p| crate::cli::cloud_client_session::secure_origin(&p))
        .transpose()
        .ok()?;
    let platform = crate::cli::hub::platform_for(named.as_deref(), issued_by.as_deref()).ok()?;
    let space = cmux_build_space::headers().ok()?;
    let http = cmux_egress::client_builder("cmux_tui::cli::billing_usage")
        .default_headers(space)
        .redirect(reqwest::redirect::Policy::none())
        .user_agent(concat!("cmux/", env!("CARGO_PKG_VERSION"), " billing-usage"))
        .build()
        .ok()?;
    runtime.block_on_erased(async {
        let response = http
            .get(format!("{platform}{INCLUDED_PATH}"))
            .bearer_auth(token.as_str())
            .header(reqwest::header::ACCEPT, "application/json")
            .timeout(INCLUDED_TIMEOUT)
            .send()
            .await
            .ok()?;
        if !response.status().is_success() {
            return None;
        }
        response.json::<Value>().await.ok().filter(Value::is_object)
    })
}

fn shown(value: f64) -> String {
    if value.fract() == 0.0 { format!("{value:.0}") } else { format!("{value:.1}") }
}

fn quantity(unit: &str, value: f64) -> String {
    match unit {
        "usd" => format!("${value:.2}"),
        "hours" => format!("{} h", shown(value)),
        "gib" => format!("{} GiB", shown(value)),
        "credits" => format!("{} credits", shown(value)),
        _ => shown(value),
    }
}

fn label(id: &str) -> &'static str {
    match id {
        "machine_hours" => "Machine hours",
        "machines_running" => "Machines running",
        "memory" => "Memory in use",
        "saved_machines" => "Saved machines",
        "ai_models" => "AI models",
        _ => "Spend past plan",
    }
}

/// The summary as the terminal shows it.
pub(super) fn render(summary: &Summary) -> String {
    let mut out = if summary.has_plan {
        format!("Plan: {}\n", summary.plan_name)
    } else {
        "No plan. Choose one with `cmux billing checkout`.\n".to_owned()
    };
    for meter in &summary.meters {
        let used = quantity(meter.unit, meter.used);
        let line = match meter.limit {
            Some(limit) => format!(
                "{used} of {} ({} left)",
                quantity(meter.unit, limit),
                quantity(meter.unit, meter.left.unwrap_or(0.0))
            ),
            None => format!("{used} (no limit)"),
        };
        out.push_str(&format!("  {:<17} {line}\n", label(meter.id)));
    }
    out.push_str(&breakdown::render(
        summary.rates.as_ref(),
        summary.period.as_ref(),
        summary.by_day.as_ref(),
    ));
    for read in &summary.missing {
        out.push_str(&format!("({read}: not read, so its meters are left out)\n"));
    }
    out
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = crate::cli::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command.as_slice() else { return None };
    if scope != "billing" || verb != "usage" {
        return None;
    }
    for word in rest {
        match word.as_str() {
            "--json" => global.output = OutputMode::Json,
            "--help" | "-h" | "help" => {
                print!("{USAGE}");
                return Some(0);
            }
            other => {
                let message = format!("unknown word \"{other}\"\n\n{USAGE}");
                return Some(crate::cli::app::failure("usage.invalid", &message, global.output, 2));
            }
        }
    }
    let reader = match Reader::choose(&global) {
        Ok(reader) => reader,
        Err(message) => {
            return Some(crate::cli::app::failure("usage.invalid", &message, global.output, 2));
        }
    };
    let plan = match reader.read("cloud.plan.get", json!({}), false) {
        Ok(plan) => plan,
        Err(code) => return Some(code),
    };
    let usage = reader.read("cloud.usage.current", json!({}), true).ok();
    let awake = read_awake(&reader);
    let mut summary =
        with_included(summarize(&plan, usage.as_ref(), awake.as_ref()), read_included().as_ref());
    summary.by_day = reader
        .read("cloud.machine.board", json!({}), true)
        .ok()
        .and_then(|board| breakdown::by_day(&board));
    if summary.by_day.is_none() {
        summary.missing.push("board");
    }
    Some(match global.output {
        OutputMode::Json | OutputMode::JsonLines => {
            let value = serde_json::to_value(&summary).unwrap_or(Value::Null);
            crate::cli::wire::print_local_success(&value, global.output)
        }
        OutputMode::Quiet => 0,
        OutputMode::Human => {
            print!("{}", render(&summary));
            0
        }
    })
}

#[path = "billing_breakdown.rs"]
mod breakdown;

#[cfg(test)]
#[path = "billing_usage_tests.rs"]
mod tests;
