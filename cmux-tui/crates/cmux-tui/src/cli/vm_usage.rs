//! `cmux vm usage`: your own Cloud usage this period, as the meter billing reads counts it.
//!
//! One meter (RFD 0081/0126): the numbers are the server's `cloud.usage.current` (vCPU-seconds,
//! GiB-seconds of memory and of storage, and the server's own dollars), unchanged. This module
//! computes no usage and no price; it converts seconds to hours for reading and adds what the
//! meter does not say: the machines awake now (`cloud.machine.list`), with their vCPUs and memory.
//! [`summarize`] is the one place that shape is built; the CLI prints it, and the app reads the
//! same JSON (`cmux vm usage --json`).
//!
//! Two routes, as `cloud start-chat` takes them (cloud_start_chat/direct.rs): the signed-in app's
//! Cloud ops (`cmux apps run cmux/cloud`), or, with `CMUX_CLOUD_ACCESS_TOKEN` set and no
//! `--app-socket`, the cmux API on `CMUX_CLOUD_API_URL` (a lane VM, a CI job). Same ops, same view.
//!
//! Leo, 2026-11-29: "and users should be able to see their usage as well. and have ergonomic cli
//! commands."

use crate::block_on::BlockOnErased as _;
use std::marker::PhantomData;
use std::time::Duration;

use cmux_cloud_wire::{
    CloudMachineListOp, CloudMachineSize, CloudMachineStatus, CloudPlanGetOp, CloudUsageCurrent,
    CloudUsageCurrentOp, Op, WireNumber,
};
use serde_json::{Value, json};

use super::OutputMode;
use super::apps_run::{self, AppOp, Outcome};

pub(super) const USAGE: &str = "\
usage: cmux vm usage [--since PERIOD] [--json]

Your Cloud usage this period, the same numbers billing reads: vCPU time, memory
time, stored disk, the period's total, and the machines awake now.

Options:
  --since PERIOD  the period to show (YYYY-MM); the meter serves the current one
  --json          the summary as JSON (the app reads the same shape)
";

const SECONDS_PER_HOUR: f64 = 3600.0;
/// Hours in an average month (365 days / 12), as the Settings card quotes stored GiB-months.
const MONTH_HOURS: f64 = 730.0;
/// Pages of `cloud.machine.list` read before the count says it is partial.
const MAX_PAGES: usize = 20;

/// The machines awake now: running, or on their way (starting, provisioning) and so metered.
#[derive(Debug, Default, Clone, PartialEq, serde::Serialize)]
pub(super) struct Awake {
    pub machines: u64,
    pub vcpus: i64,
    pub memory_gib: f64,
    /// Every machine page was read; false when the list stopped early.
    pub complete: bool,
}

/// What `cmux vm usage` shows.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub(super) struct UsageView {
    pub period: String,
    pub as_of: i64,
    pub metered_since: Option<i64>,
    pub vcpu_seconds: f64,
    pub memory_gib_seconds: f64,
    pub stored_gib_seconds: f64,
    pub vcpu_hours: f64,
    pub memory_gib_hours: f64,
    pub stored_gib_months: f64,
    pub usd: Value,
    /// The server's plan block (included minutes, used, left), passed through as sent.
    pub plan: Option<Value>,
    /// Spans the meter has not counted yet; the totals may grow when they close.
    pub gaps: Vec<String>,
    pub awake: Option<Awake>,
}

fn finite(number: &WireNumber) -> f64 {
    if number.0.is_finite() { number.0.max(0.0) } else { 0.0 }
}

/// The two fields of a `cloud.machine.list` row the count reads. Reading only these keeps a row
/// whose other fields this build does not know in the count instead of dropping it.
#[derive(serde::Deserialize)]
struct MachineRow {
    status: CloudMachineStatus,
    #[serde(default)]
    size: Option<CloudMachineSize>,
}

fn is_awake(status: &CloudMachineStatus) -> bool {
    matches!(
        status,
        CloudMachineStatus::Running
            | CloudMachineStatus::Starting
            | CloudMachineStatus::Provisioning
    )
}

/// The awake machines among `rows` (`cloud.machine.list` rows, raw), with their sizes. A row
/// that cannot be read marks the count incomplete rather than vanishing from it.
pub(super) fn count_awake(rows: &[Value], complete: bool) -> Awake {
    let mut awake = Awake { complete, ..Awake::default() };
    for row in rows {
        let Ok(machine) = serde_json::from_value::<MachineRow>(row.clone()) else {
            awake.complete = false;
            continue;
        };
        if !is_awake(&machine.status) {
            continue;
        }
        awake.machines += 1;
        let size = machine.size.as_ref();
        awake.vcpus += size.and_then(|size| size.cpu).unwrap_or(0).max(0);
        awake.memory_gib +=
            size.and_then(|size| size.memory_mb).unwrap_or(0).max(0) as f64 / 1024.0;
    }
    awake
}

/// The view of `usage` (the server's answer, raw so a field this build does not know, like the
/// plan block, passes through) and `awake`.
pub(super) fn summarize(raw: &Value, awake: Option<Awake>) -> Result<UsageView, String> {
    let usage: CloudUsageCurrent = serde_json::from_value(raw.clone()).map_err(|error| {
        format!("cloud.usage.current answered a shape this build does not read: {error}")
    })?;
    let vcpu = finite(&usage.vcpu_seconds);
    let memory = finite(&usage.memory_gib_seconds);
    let stored = finite(&usage.stored_gib_seconds);
    Ok(UsageView {
        period: usage.period,
        as_of: usage.as_of,
        metered_since: usage.metered_since,
        vcpu_seconds: vcpu,
        memory_gib_seconds: memory,
        stored_gib_seconds: stored,
        vcpu_hours: vcpu / SECONDS_PER_HOUR,
        memory_gib_hours: memory / SECONDS_PER_HOUR,
        stored_gib_months: stored / (MONTH_HOURS * SECONDS_PER_HOUR),
        usd: serde_json::to_value(&usage.usd).unwrap_or(Value::Null),
        plan: raw.get("plan").filter(|plan| !plan.is_null()).cloned(),
        gaps: usage.gaps,
        awake,
    })
}

fn amount(value: f64) -> String {
    if value > 0.0 && value < 10.0 { format!("{value:.2}") } else { format!("{value:.1}") }
}

fn dollars(value: Option<&Value>) -> String {
    format!("${:.2}", value.and_then(Value::as_f64).filter(|v| v.is_finite()).unwrap_or(0.0))
}

/// The view as the terminal shows it.
pub(super) fn render(view: &UsageView) -> String {
    let mut out = format!("Cloud usage, {}\n", view.period);
    let rows = [
        (
            "vCPU",
            format!("{} vCPU-h", amount(view.vcpu_hours)),
            view.vcpu_seconds,
            "vCPU-s",
            "vcpu",
        ),
        (
            "Memory",
            format!("{} GiB-h", amount(view.memory_gib_hours)),
            view.memory_gib_seconds,
            "GiB-s",
            "memory",
        ),
        (
            "Storage",
            format!("{} GiB-mo", amount(view.stored_gib_months)),
            view.stored_gib_seconds,
            "GiB-s",
            "stored",
        ),
    ];
    for (label, quoted, seconds, unit, key) in rows {
        out.push_str(&format!(
            "  {label:<8} {quoted:>14}  ({seconds:.0} {unit})  {}\n",
            dollars(view.usd.get(key))
        ));
    }
    out.push_str(&format!("  {:<8} {:>14}  {}\n", "Total", "", dollars(view.usd.get("total"))));
    if let Some(plan) = &view.plan {
        let minutes = |key: &str| plan.get(key).and_then(Value::as_f64);
        if let (Some(used), Some(included)) = (minutes("used_minutes"), minutes("included_minutes"))
        {
            out.push_str(&format!("  Plan     {used:.0} of {included:.0} machine min"));
            // The server names it `remaining_minutes` (CloudUsagePlan); `left_minutes` never came.
            if let Some(left) = minutes("remaining_minutes") {
                out.push_str(&format!(", {left:.0} left"));
            }
            out.push('\n');
        }
    }
    match &view.awake {
        Some(awake) => {
            let more = if awake.complete { "" } else { "+" };
            out.push_str(&format!(
                "Awake now: {}{more} machine{} ({} vCPU, {} GiB)\n",
                awake.machines,
                if awake.machines == 1 { "" } else { "s" },
                awake.vcpus,
                amount(awake.memory_gib)
            ));
        }
        None => out.push_str("Awake now: unknown (the machine list could not be read)\n"),
    }
    if !view.gaps.is_empty() {
        out.push_str("Some time is not counted yet; the totals may still grow.\n");
    }
    out
}

/// `--since PERIOD`: the period asked for (YYYY-MM), checked against the one the meter serves.
fn check_since(since: Option<&str>, served: &str) -> Result<(), String> {
    let Some(since) = since else { return Ok(()) };
    let well_formed = since.len() == 7
        && since.as_bytes().get(4) == Some(&b'-')
        && since.chars().enumerate().all(|(i, c)| i == 4 || c.is_ascii_digit());
    if !well_formed {
        return Err(format!("--since takes a period as YYYY-MM, not \"{since}\""));
    }
    if !served.starts_with(since) {
        return Err(format!(
            "the meter serves the current period ({served}); {since} is not available here"
        ));
    }
    Ok(())
}

struct Request {
    since: Option<String>,
}

fn parse(rest: &[String]) -> Result<Option<Request>, String> {
    let mut since = None;
    let mut words = rest.iter();
    while let Some(word) = words.next() {
        match word.as_str() {
            "--help" | "-h" | "help" => return Ok(None),
            "--since" => {
                since = Some(words.next().ok_or("--since needs a period (YYYY-MM)")?.clone());
            }
            other if other.starts_with("--since=") => {
                since = other.strip_prefix("--since=").map(str::to_owned);
            }
            other => return Err(format!("unknown word \"{other}\"; run `cmux vm usage --help`")),
        }
    }
    Ok(Some(Request { since }))
}

/// An op `O` whose answer is read as raw JSON, so a field this build's types do not know yet (the
/// plan block) reaches [`summarize`] as the server sent it.
struct Raw<O>(PhantomData<O>);

impl<O: Op> Op for Raw<O> {
    const NAME: &'static str = O::NAME;
    const CLASS: cmux_cloud_wire::WireClass = O::CLASS;
    const IDEMPOTENCY: cmux_cloud_wire::WireIdempotency = O::IDEMPOTENCY;
    const OWNER: &'static str = O::OWNER;
    const RISK: &'static str = O::RISK;
    const PRINCIPALS: &'static [cmux_cloud_wire::WirePrincipal] = O::PRINCIPALS;
    type Params = O::Params;
    type Result = Value;
    type Error = O::Error;
}

/// Where the reads go: the app's Cloud ops, or the cmux API with the caller's own credential.
/// `cmux billing usage` (billing_usage.rs) reads through the same one.
pub(super) enum Reader {
    App(super::GlobalArgs),
    Direct {
        runtime: tokio::runtime::Runtime,
        http: reqwest::Client,
        base: String,
        output: OutputMode,
    },
}

impl Reader {
    pub(super) fn choose(global: &super::GlobalArgs) -> Result<Self, String> {
        let env = |key: &str| std::env::var(key).ok();
        let set = |key: &str| env(key).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty());
        if global.app_socket.is_some() || super::api_tokens::env_credential(env).is_none() {
            return Ok(Self::App(global.clone()));
        }
        let credential = super::api_tokens::env_credential(env).unwrap_or_default();
        let api = set("CMUX_CLOUD_API_URL")
            .ok_or("CMUX_CLOUD_ACCESS_TOKEN is set: name its cmux API with CMUX_CLOUD_API_URL")?;
        let api = cmux_cloud_api::session::secure_origin(&api)?;
        let _ = rustls::crypto::ring::default_provider().install_default();
        let ua = concat!("cmux/", env!("CARGO_PKG_VERSION"), " vm-usage");
        let team = set("CMUX_CLOUD_TEAM");
        let (base, http) = cmux_cloud_client::http(
            &api,
            Some(&credential),
            team.as_deref(),
            ua,
            Duration::from_secs(60),
        )
        .map_err(|error| error.to_string())?;
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|error| error.to_string())?;
        Ok(Self::Direct { runtime, http, base, output: global.output })
    }

    /// One read's `data`; a failure is reported (unless `quiet`) and its exit code returned.
    pub(super) fn read(&self, op: &str, args: Value, quiet: bool) -> Result<Value, i32> {
        match self {
            Self::App(global) => {
                let global = if quiet {
                    super::GlobalArgs { output: OutputMode::Quiet, ..global.clone() }
                } else {
                    global.clone()
                };
                read_op(&global, op, args)
            }
            Self::Direct { runtime, http, base, output } => {
                let answer = match op {
                    "cloud.usage.current" => {
                        direct::<CloudUsageCurrentOp>(runtime, http, base, args)
                    }
                    "cloud.plan.get" => direct::<CloudPlanGetOp>(runtime, http, base, args),
                    _ => direct::<CloudMachineListOp>(runtime, http, base, args),
                };
                answer.map_err(|(code, message)| {
                    if quiet { 1 } else { super::app::failure(&code, &message, *output, 1) }
                })
            }
        }
    }
}

fn direct<O: Op>(
    runtime: &tokio::runtime::Runtime,
    http: &reqwest::Client,
    base: &str,
    args: Value,
) -> Result<Value, (String, String)> {
    let params: O::Params = serde_json::from_value(args)
        .map_err(|error| ("usage.invalid".to_owned(), error.to_string()))?;
    runtime
        .block_on_erased(cmux_cloud_client::ops::call::<Raw<O>>(http, base, params, None, None))
        .and_then(cmux_cloud_client::ops::Answer::into_result)
        .map_err(|error| {
            (error.code.unwrap_or_else(|| "cloud.unreachable".to_owned()), error.message)
        })
}

/// The op's own answer out of the app's `data`. The signed-in app answers a Cloud read as
/// `{"value": ANSWER}` (seen on the production NIGHTLY, 2026-12-01), so reading `data` itself made
/// `cmux vm usage` fail with "missing field period" and the machine count read nothing
/// (cmuxterm-hq docs/findings/2026-12-01-autocloud-live-test.md, defect 8). The platform's own
/// envelope keys (`op`, `revision`, `stream`, `ok`) may sit beside `value`; a bare answer, or one
/// with fields of its own beside a `value`, passes unchanged.
pub(super) fn unwrap_read(data: Value) -> Value {
    const ENVELOPE: [&str; 5] = ["value", "op", "revision", "stream", "ok"];
    let wrapped = data.as_object().is_some_and(|map| {
        map.get("value").is_some_and(Value::is_object)
            && map.keys().all(|key| ENVELOPE.contains(&key.as_str()))
    });
    if wrapped { data.get("value").cloned().unwrap_or(Value::Null) } else { data }
}

fn read_op(global: &super::GlobalArgs, op: &str, args: Value) -> Result<Value, i32> {
    let request =
        AppOp { app: "cmux/cloud".to_owned(), op: op.to_owned(), args, idempotency_key: None };
    match apps_run::execute(global, &request)? {
        Outcome::Answer(answer) if answer.get("ok") == Some(&Value::Bool(true)) => {
            Ok(unwrap_read(answer.get("data").cloned().unwrap_or(Value::Null)))
        }
        outcome => {
            let (_, err, code) = apps_run::report(&outcome, global.output);
            if let Some(err) = err {
                eprintln!("{err}");
            }
            Err(code.max(1))
        }
    }
}

/// Every page of `cloud.machine.list` (at most [`MAX_PAGES`]); `None` when the first read fails.
pub(super) fn read_awake(reader: &Reader) -> Option<Awake> {
    let mut machines: Vec<Value> = Vec::new();
    let mut cursor: Option<String> = None;
    for _ in 0..MAX_PAGES {
        let args = cursor.as_ref().map_or_else(|| json!({}), |cursor| json!({"cursor": cursor}));
        let Ok(page) = reader.read("cloud.machine.list", args, true) else {
            return (!machines.is_empty()).then(|| count_awake(&machines, false));
        };
        if let Some(rows) = page.get("machines").and_then(Value::as_array) {
            machines.extend(rows.iter().cloned());
        }
        cursor = page.get("next_cursor").and_then(Value::as_str).map(str::to_owned);
        if cursor.is_none() {
            return Some(count_awake(&machines, true));
        }
    }
    Some(count_awake(&machines, false))
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    if let Some(code) = billing_usage::run_if_requested(args) {
        return Some(code);
    }
    let (mut global, command) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command.as_slice() else { return None };
    if scope != "cloud" || verb != "usage" {
        return None;
    }
    let mut words = Vec::new();
    for word in rest {
        if word == "--json" {
            global.output = OutputMode::Json;
        } else {
            words.push(word.clone());
        }
    }
    let request = match parse(&words) {
        Ok(Some(request)) => request,
        Ok(None) => {
            print!("{USAGE}");
            return Some(0);
        }
        Err(message) => {
            let message = format!("{message}\n\n{USAGE}");
            return Some(super::app::failure("usage.invalid", &message, global.output, 2));
        }
    };
    let reader = match Reader::choose(&global) {
        Ok(reader) => reader,
        Err(message) => {
            return Some(super::app::failure("usage.invalid", &message, global.output, 2));
        }
    };
    let raw = match reader.read("cloud.usage.current", json!({}), false) {
        Ok(raw) => raw,
        Err(code) => return Some(code),
    };
    let served = raw.get("period").and_then(Value::as_str).unwrap_or_default().to_owned();
    if let Err(message) = check_since(request.since.as_deref(), &served) {
        return Some(super::app::failure("usage.invalid", &message, global.output, 2));
    }
    let view = match summarize(&raw, read_awake(&reader)) {
        Ok(view) => view,
        Err(message) => {
            return Some(super::app::failure("usage.unreadable", &message, global.output, 1));
        }
    };
    Some(match global.output {
        OutputMode::Json | OutputMode::JsonLines => {
            let value = serde_json::to_value(&view).unwrap_or(Value::Null);
            super::wire::print_local_success(&value, global.output)
        }
        OutputMode::Quiet => 0,
        OutputMode::Human => {
            print!("{}", render(&view));
            0
        }
    })
}

#[cfg(test)]
#[path = "vm_usage_tests.rs"]
mod tests;

/// `cmux billing usage` reads through this module's [`Reader`]; it is dispatched from
/// [`run_if_requested`] so cli.rs (past its line budget) does not grow.
#[path = "billing_usage.rs"]
mod billing_usage;
