//! A person's break-glass verbs for Cloud machines, and the one core an agent's tool shares:
//!
//! - `cmux vm pin [NAME] [--size CPUxGiB | --vcpu N --mem GiB] [--disk GiB] [--off]`: keep the
//!   machine (nothing deletes it automatically) and, with a size, grow it first
//!   (`cloud.machine.resize`, then `cloud.machine.keep`).
//! - `cmux vm keep-warm [NAME] [--for DUR|forever]`: let it sit idle that long before it pauses
//!   (`cloud.machine.idle_policy.set`; the server's 24 h idle backstop still holds).
//! - `cmux vm stop --all` (`cmux vm stop-all`): pause every machine now (`cloud.machine.pause_all`).
//!
//! `cmux move --all --to here` (agent_move_cloud.rs) brings every Cloud chat back to this computer.
//!
//! Each verb reads the machines (`cloud.machine.list`), builds a [`Plan`] with [`plan`] (pure: the
//! ops it runs, what it costs by the hour now and at worst, and how to undo it), prints it, asks
//! once at a terminal (`--yes` skips; without a terminal it needs `--yes`), and runs the ops
//! through the Cloud app, which checks who may and records the audit row. `--dry-run` prints the
//! plan and runs nothing. The rates are the server's (`hourly_rate_usd`): no rate table here.

use serde_json::{Value, json};

use super::apps_run::{self, AppOp, Outcome};
use super::{GlobalArgs, OutputMode};

pub(super) const PIN_USAGE: &str = "\
Usage: cmux vm pin [NAME] [--size CPUxGiB | --vcpu N --mem GiB] [--disk GiB] [--off]
                   [--dry-run] [--yes] [--json]

Keep a Cloud machine: nothing deletes it automatically. With a size, grow it first (a machine
only grows; its hourly rate goes up). --off lets the plan's retention apply again.
Prints what it costs and asks once; --yes skips the question, --dry-run runs nothing.
";

pub(super) const KEEP_WARM_USAGE: &str = "\
Usage: cmux vm keep-warm [NAME] [--for DUR|forever] [--dry-run] [--yes] [--json]

Let a Cloud machine sit idle for DUR (30m, 4h, 1d) before it pauses; forever (the default) means
no early pause, up to the 24 h idle backstop. An idle hour costs the machine's running rate.
Prints the worst-case cost and how to undo it, and asks once; --yes skips the question.
";

pub(super) const STOP_ALL_USAGE: &str = "\
Usage: cmux vm stop --all [--dry-run] [--yes] [--json]

Pause every Cloud machine of this account now; nothing wakes them until you resume one
(`cmux vm resume NAME`). A paused machine still costs its paused rate (its disk and memory).
Prints what it saves and asks once; --yes skips the question, --dry-run runs nothing.
";

/// The longest idle time the server takes (`idle_policy.set`); past 24 h the backstop holds.
const IDLE_MAX_SECONDS: u64 = 604_800;
const IDLE_BACKSTOP_SECONDS: u64 = 86_400;
/// Pages of `cloud.machine.list` read before giving up (100 machines a page).
const LIST_PAGES: usize = 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Verb {
    Pin,
    KeepWarm,
    StopAll,
}

impl Verb {
    fn word(self) -> &'static str {
        match self {
            Verb::Pin => "pin",
            Verb::KeepWarm => "keep-warm",
            Verb::StopAll => "stop --all",
        }
    }

    fn usage(self) -> &'static str {
        match self {
            Verb::Pin => PIN_USAGE,
            Verb::KeepWarm => KEEP_WARM_USAGE,
            Verb::StopAll => STOP_ALL_USAGE,
        }
    }
}

/// A size to grow to; a dimension left out stays as it is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct Size {
    pub cpu: Option<u64>,
    pub memory_mb: Option<u64>,
    pub disk_mb: Option<u64>,
}

impl Size {
    fn is_empty(&self) -> bool {
        self.cpu.is_none() && self.memory_mb.is_none() && self.disk_mb.is_none()
    }
}

/// What the person asked.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Ask {
    pub verb: Verb,
    pub machine: Option<String>,
    pub size: Size,
    pub off: bool,
    /// keep-warm's idle seconds: 0 is forever (no early pause).
    pub idle_seconds: u64,
    pub dry_run: bool,
    pub yes: bool,
}

/// One Cloud machine as `cloud.machine.list` returns it.
#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct Machine {
    pub id: String,
    pub name: String,
    pub status: String,
    pub size: Size,
    pub idle_seconds: Option<u64>,
    pub keep: bool,
    pub rate: Option<f64>,
    pub paused_rate: Option<f64>,
}

impl Machine {
    fn label(&self) -> String {
        if self.name.is_empty() || self.name == self.id {
            format!("vm:{}", self.id)
        } else {
            format!("{} (vm:{})", self.name, self.id)
        }
    }

    fn running(&self) -> bool {
        matches!(self.status.as_str(), "running" | "starting" | "provisioning")
    }
}

/// One op the plan runs, in order.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Step {
    pub op: &'static str,
    pub args: Value,
}

/// What a verb does, costs, and how to undo it.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Plan {
    pub verb: Verb,
    pub steps: Vec<Step>,
    /// The machines it touches.
    pub machines: Vec<String>,
    /// One line on what it does.
    pub summary: String,
    /// One line on what it costs.
    pub cost: String,
    /// Dollars an hour it runs at now (the touched machines' running rates), when known.
    pub now_usd_per_hour: Option<f64>,
    /// Dollars at worst for the time it asks for (keep-warm), when known.
    pub worst_usd: Option<f64>,
    /// The command that undoes it, when there is one.
    pub undo: Option<String>,
    /// Whether this asks before it runs (a plan with no steps runs nothing).
    pub asks: bool,
}

/// A verb this core will not run, with its next step.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Refusal {
    pub code: &'static str,
    pub message: String,
}

fn refuse(code: &'static str, message: impl Into<String>) -> Refusal {
    Refusal { code, message: message.into() }
}

fn money(rate: f64) -> String {
    format!("${rate:.2}")
}

fn gib(mb: u64) -> String {
    if mb % 1024 == 0 { format!("{} GiB", mb / 1024) } else { format!("{mb} MB") }
}

/// `30m`, `4h`, `1d`, `90s`, `forever` (0) as idle seconds.
pub(super) fn duration(text: &str) -> Option<u64> {
    let text = text.trim().to_ascii_lowercase();
    if matches!(text.as_str(), "forever" | "always" | "max" | "0") {
        return Some(0);
    }
    let split = text.find(|c: char| !c.is_ascii_digit()).unwrap_or(text.len());
    let (number, unit) = text.split_at(split);
    let number: u64 = number.parse().ok().filter(|n| *n > 0)?;
    let scale = match unit {
        "" | "s" | "sec" | "secs" => 1,
        "m" | "min" | "mins" => 60,
        "h" | "hr" | "hrs" | "hour" | "hours" => 3600,
        "d" | "day" | "days" => 86_400,
        _ => return None,
    };
    number.checked_mul(scale).filter(|seconds| *seconds <= IDLE_MAX_SECONDS)
}

fn spoken(seconds: u64) -> String {
    match seconds {
        0 => "forever".to_owned(),
        s if s % 86_400 == 0 => format!("{}d", s / 86_400),
        s if s % 3600 == 0 => format!("{}h", s / 3600),
        s if s % 60 == 0 => format!("{}m", s / 60),
        s => format!("{s}s"),
    }
}

/// `8x16` (CPUs x GiB of memory) as a size.
fn size_word(text: &str) -> Option<Size> {
    let (cpu, memory) = text.to_ascii_lowercase().split_once('x').map(|(a, b)| {
        (a.trim().to_owned(), b.trim().trim_end_matches("gib").trim_end_matches("gb").to_owned())
    })?;
    Some(Size {
        cpu: Some(cpu.parse().ok().filter(|n| *n > 0)?),
        memory_mb: Some(memory.parse::<u64>().ok().filter(|n| *n > 0)?.checked_mul(1024)?),
        disk_mb: None,
    })
}

fn gib_word(text: &str) -> Option<u64> {
    let text = text.to_ascii_lowercase();
    let number = text.trim().trim_end_matches("gib").trim_end_matches("gb").trim();
    number.parse::<u64>().ok().filter(|n| *n > 0)?.checked_mul(1024)
}

/// The verb of `command` (globals already read), or `None` when it is not one of these.
pub(super) fn verb_of(command: &[String]) -> Option<(Verb, &[String])> {
    let [scope, verb, rest @ ..] = command else { return None };
    if scope != "vm" && scope != "cloud" {
        return None;
    }
    match verb.as_str() {
        "pin" => Some((Verb::Pin, rest)),
        "keep-warm" => Some((Verb::KeepWarm, rest)),
        "stop-all" => Some((Verb::StopAll, rest)),
        "stop" if rest.iter().any(|word| word == "--all") => Some((Verb::StopAll, rest)),
        _ => None,
    }
}

/// Reads the words after the verb. `Ok(None)` is `--help`.
pub(super) fn parse(
    verb: Verb,
    words: &[String],
    output: &mut OutputMode,
) -> Result<Option<Ask>, String> {
    let mut ask = Ask {
        verb,
        machine: None,
        size: Size::default(),
        off: false,
        idle_seconds: 0,
        dry_run: false,
        yes: false,
    };
    let mut words = words.iter();
    while let Some(word) = words.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        let mut value = |what: &str| {
            inline
                .clone()
                .or_else(|| words.next().cloned())
                .ok_or_else(|| format!("vm {}: {flag} needs {what}", verb.word()))
        };
        let bad =
            |what: &str, got: &str| format!("vm {}: {flag} takes {what}, not {got}", verb.word());
        match flag {
            "--help" | "-h" => return Ok(None),
            "--json" => *output = OutputMode::Json,
            "--dry-run" | "-n" => ask.dry_run = true,
            "--yes" | "-y" | "--confirm" => ask.yes = true,
            "--all" if verb == Verb::StopAll => {}
            "--off" if verb == Verb::Pin => ask.off = true,
            "--size" if verb == Verb::Pin => {
                let got = value("CPUxGiB (8x32)")?;
                let size = size_word(&got).ok_or_else(|| bad("CPUxGiB (8x32)", &got))?;
                ask.size.cpu = size.cpu;
                ask.size.memory_mb = size.memory_mb;
            }
            "--vcpu" | "--cpu" if verb == Verb::Pin => {
                let got = value("a CPU count")?;
                ask.size.cpu = Some(
                    got.parse().ok().filter(|n| *n > 0).ok_or_else(|| bad("a CPU count", &got))?,
                );
            }
            "--mem" | "--memory" if verb == Verb::Pin => {
                let got = value("GiB")?;
                ask.size.memory_mb = Some(gib_word(&got).ok_or_else(|| bad("GiB", &got))?);
            }
            "--disk" if verb == Verb::Pin => {
                let got = value("GiB")?;
                ask.size.disk_mb = Some(gib_word(&got).ok_or_else(|| bad("GiB", &got))?);
            }
            "--for" | "--idle" if verb == Verb::KeepWarm => {
                let got = value("a duration (30m, 4h, 1d, forever)")?;
                ask.idle_seconds = duration(&got)
                    .ok_or_else(|| bad("a duration up to 7d (30m, 4h, 1d, forever)", &got))?;
            }
            _ if flag.starts_with('-') => {
                return Err(format!("vm {}: unknown option {flag}", verb.word()));
            }
            _ if verb != Verb::StopAll && ask.machine.is_none() => {
                ask.machine = Some(word.clone());
            }
            _ => {
                return Err(match verb {
                    Verb::StopAll => format!(
                        "vm stop --all pauses every machine; drop {word} (`cmux vm pause {word}` \
                         pauses one)"
                    ),
                    _ => format!("vm {}: one machine at a time, not {word}", verb.word()),
                });
            }
        }
    }
    if ask.off && !ask.size.is_empty() {
        return Err("vm pin: --off unpins; drop --size, --vcpu, --mem and --disk".to_owned());
    }
    Ok(Some(ask))
}

/// One machine of a `cloud.machine.list` page.
pub(super) fn machine_of(row: &Value) -> Option<Machine> {
    let id = row.get("id").and_then(Value::as_str)?.to_owned();
    let number = |pointer: &str| row.pointer(pointer).and_then(Value::as_u64);
    Some(Machine {
        name: row.get("name").and_then(Value::as_str).unwrap_or(&id).to_owned(),
        status: row.get("status").and_then(Value::as_str).unwrap_or("unknown").to_owned(),
        size: Size {
            cpu: number("/size/cpu"),
            memory_mb: number("/size/memory_mb"),
            disk_mb: number("/size/disk_mb"),
        },
        idle_seconds: number("/idle_policy/idle_seconds"),
        keep: row.get("keep").and_then(Value::as_bool).unwrap_or(false),
        rate: row.get("hourly_rate_usd").and_then(Value::as_f64),
        paused_rate: row.get("paused_hourly_rate_usd").and_then(Value::as_f64),
        id,
    })
}

/// The machine `named` names: its id (`vm:ID` too), its name exactly, else a unique
/// case-insensitive name; with no name, the account's only machine.
pub(super) fn resolve<'a>(
    named: Option<&str>,
    machines: &'a [Machine],
) -> Result<&'a Machine, Refusal> {
    let list = || machines.iter().map(Machine::label).collect::<Vec<_>>().join(", ");
    let Some(named) = named else {
        return match machines {
            [] => Err(refuse(
                "cloud.no_machine",
                "this account has no Cloud machine: `cmux vm new` makes one",
            )),
            [only] => Ok(only),
            _ => Err(refuse(
                "cloud.machine_ambiguous",
                format!("this account has {} Cloud machines, {}: name one", machines.len(), list()),
            )),
        };
    };
    let bare = ["vm:", "machine:", "cloud:"]
        .iter()
        .find_map(|prefix| named.strip_prefix(prefix))
        .unwrap_or(named);
    if let Some(found) = machines.iter().find(|m| m.id == bare || m.name == bare) {
        return Ok(found);
    }
    let mut close = machines.iter().filter(|m| m.name.eq_ignore_ascii_case(bare));
    match (close.next(), close.next()) {
        (Some(found), None) => Ok(found),
        _ => Err(refuse(
            "cloud.machine_unknown",
            if machines.is_empty() {
                format!("no Cloud machine is {named}: this account has none (`cmux vm new`)")
            } else {
                format!("no Cloud machine is {named}: name one of {}", list())
            },
        )),
    }
}

/// What `ask` does to `machines`, with its cost; runs nothing.
pub(super) fn plan(ask: &Ask, machines: &[Machine]) -> Result<Plan, Refusal> {
    match ask.verb {
        Verb::Pin => plan_pin(ask, resolve(ask.machine.as_deref(), machines)?),
        Verb::KeepWarm => plan_keep_warm(ask, resolve(ask.machine.as_deref(), machines)?),
        Verb::StopAll => Ok(plan_stop_all(machines)),
    }
}

fn plan_pin(ask: &Ask, machine: &Machine) -> Result<Plan, Refusal> {
    let label = machine.label();
    let id = json!(machine.id);
    let rate = machine.rate.map(money);
    if ask.off {
        return Ok(Plan {
            verb: Verb::Pin,
            // `pin: false` lets AutoSize size it again (RFD 0214 section 9); keep false hands it back to retention.
            steps: vec![
                Step {
                    op: "cloud.machine.resize",
                    args: json!({"machine": id, "size": {}, "pin": false}),
                },
                Step { op: "cloud.machine.keep", args: json!({"machine": id, "keep": false}) },
            ],
            machines: vec![machine.id.clone()],
            summary: format!("unpin {label}: the plan's retention applies to it again"),
            cost: "costs nothing; a machine retention deletes stops costing anything".to_owned(),
            now_usd_per_hour: machine.rate,
            worst_usd: None,
            undo: Some(format!("cmux vm pin {} --yes", machine.id)),
            asks: false,
        });
    }
    let mut steps = Vec::new();
    let mut grows = Vec::new();
    if !ask.size.is_empty() {
        let dims = [
            ("CPUs", ask.size.cpu, machine.size.cpu, "cpu"),
            ("memory", ask.size.memory_mb, machine.size.memory_mb, "memory_mb"),
            ("disk", ask.size.disk_mb, machine.size.disk_mb, "disk_mb"),
        ];
        let mut size = serde_json::Map::new();
        for (what, want, have, key) in dims {
            let Some(want) = want else { continue };
            if let Some(have) = have
                && want < have
            {
                let shown = |n: u64| if key == "cpu" { n.to_string() } else { gib(n) };
                return Err(refuse(
                    "cloud.size.shrink",
                    format!(
                        "{label} has {} {what}; a machine only grows: ask for {} or more",
                        shown(have),
                        shown(have)
                    ),
                ));
            }
            if have != Some(want) {
                let shown = if key == "cpu" {
                    format!("{want} CPUs")
                } else {
                    format!("{} {what}", gib(want))
                };
                grows.push(shown);
                size.insert(key.to_owned(), json!(want));
            }
        }
        if !size.is_empty() {
            steps.push(Step {
                op: "cloud.machine.resize",
                args: json!({"machine": id, "size": Value::Object(size), "pin": true}),
            });
        }
    }
    // RFD 0214 section 9, "A chosen size is pinned: AutoCloud never moves it and AutoSize never shrinks it". With
    // nothing to grow, a resize to the size it has writes only the pin (and its audit line).
    if steps.is_empty() {
        steps.push(Step {
            op: "cloud.machine.resize",
            args: json!({"machine": id, "size": {}, "pin": true}),
        });
    }
    if !machine.keep {
        steps.push(Step { op: "cloud.machine.keep", args: json!({"machine": id, "keep": true}) });
    }
    let summary = if grows.is_empty() {
        format!("pin {label}: nothing deletes it automatically and AutoSize never shrinks it")
    } else {
        format!(
            "grow {label} to {} and pin it: nothing deletes it automatically and AutoSize never shrinks it",
            grows.join(", ")
        )
    };
    let cost = match (&rate, grows.is_empty()) {
        (Some(rate), true) => format!("it keeps costing {rate}/h while it runs, and its paused rate while paused, until you unpin or delete it"),
        (Some(rate), false) => format!("it costs {rate}/h now; the bigger size costs more an hour (the new rate prints after it grows), and a size never shrinks back"),
        (None, _) => "it costs its hourly rate while it runs until you unpin or delete it (no rate shown for this machine)".to_owned(),
    };
    Ok(Plan {
        verb: Verb::Pin,
        steps,
        machines: vec![machine.id.clone()],
        summary,
        cost,
        now_usd_per_hour: machine.rate,
        worst_usd: None,
        undo: Some(format!("cmux vm pin {} --off", machine.id)),
        asks: true,
    })
}

fn plan_keep_warm(ask: &Ask, machine: &Machine) -> Result<Plan, Refusal> {
    let label = machine.label();
    let held = if ask.idle_seconds == 0 {
        IDLE_BACKSTOP_SECONDS
    } else {
        ask.idle_seconds.min(IDLE_BACKSTOP_SECONDS)
    };
    let hours = held as f64 / 3600.0;
    let worst = machine.rate.map(|rate| rate * hours);
    let how_long = match ask.idle_seconds {
        0 => "no early pause (the 24 h idle backstop still pauses it)".to_owned(),
        s if s > IDLE_BACKSTOP_SECONDS => {
            format!("{} idle before it pauses (the 24 h idle backstop pauses it first)", spoken(s))
        }
        s => format!("{} idle before it pauses", spoken(s)),
    };
    let cost = match (machine.rate, worst) {
        (Some(rate), Some(worst)) => format!(
            "an idle hour costs {}/h: at worst {} each time it sits idle {}",
            money(rate),
            money(worst),
            spoken(held)
        ),
        _ => "an idle hour costs its running rate (no rate shown for this machine)".to_owned(),
    };
    let undo = machine
        .idle_seconds
        .filter(|before| *before != ask.idle_seconds)
        .map(|before| format!("cmux vm keep-warm {} --for {} --yes", machine.id, spoken(before)));
    Ok(Plan {
        verb: Verb::KeepWarm,
        steps: vec![Step {
            op: "cloud.machine.idle_policy.set",
            args: json!({"machine": machine.id, "idle_seconds": ask.idle_seconds}),
        }],
        machines: vec![machine.id.clone()],
        summary: format!("keep {label} warm: {how_long}"),
        cost,
        now_usd_per_hour: machine.rate,
        worst_usd: worst,
        undo,
        asks: true,
    })
}

fn plan_stop_all(machines: &[Machine]) -> Plan {
    let running: Vec<&Machine> = machines.iter().filter(|m| m.running()).collect();
    let sum = |rates: Vec<Option<f64>>| {
        rates.into_iter().try_fold(0.0, |total, rate| rate.map(|r| total + r))
    };
    let saves = sum(running.iter().map(|m| m.rate).collect());
    let paused = sum(running.iter().map(|m| m.paused_rate).collect());
    let names = running.iter().map(|m| m.label()).collect::<Vec<_>>().join(", ");
    if running.is_empty() {
        return Plan {
            verb: Verb::StopAll,
            steps: Vec::new(),
            machines: Vec::new(),
            summary: "no Cloud machine is running: nothing to pause".to_owned(),
            cost: "costs nothing".to_owned(),
            now_usd_per_hour: Some(0.0),
            worst_usd: None,
            undo: None,
            asks: false,
        };
    }
    let cost = match (saves, paused) {
        (Some(saves), Some(paused)) => format!(
            "saves {}/h; paused they still cost {}/h (disk and memory) until deleted",
            money(saves),
            money(paused)
        ),
        (Some(saves), None) => {
            format!("saves {}/h; paused they still cost their paused rate", money(saves))
        }
        _ => "saves their running rate; paused they still cost their paused rate".to_owned(),
    };
    Plan {
        verb: Verb::StopAll,
        steps: vec![Step { op: "cloud.machine.pause_all", args: json!({}) }],
        machines: running.iter().map(|m| m.id.clone()).collect(),
        summary: format!(
            "pause {} running Cloud machine{}: {names}",
            running.len(),
            if running.len() == 1 { "" } else { "s" }
        ),
        cost,
        now_usd_per_hour: saves,
        worst_usd: None,
        undo: Some("cmux vm resume NAME (one at a time)".to_owned()),
        asks: true,
    }
}

/// The plan as `--json` and an agent's tool answer it.
pub(super) fn describe(plan: &Plan, dry_run: bool) -> Value {
    json!({
        "verb": plan.verb.word(),
        "dry_run": dry_run,
        "summary": plan.summary,
        "cost": {
            "line": plan.cost,
            "now_usd_per_hour": plan.now_usd_per_hour,
            "worst_usd": plan.worst_usd,
        },
        "machines": plan.machines,
        "steps": plan.steps.iter().map(|s| json!({"op": s.op, "args": s.args})).collect::<Vec<_>>(),
        "undo": plan.undo,
    })
}

/// The command that runs `plan` without a question.
fn yes_command(ask: &Ask) -> String {
    let mut words = vec!["cmux".to_owned(), "vm".to_owned(), ask.verb.word().to_owned()];
    if let Some(machine) = &ask.machine {
        words.push(super::cloud_start_chat::shell_quote(machine));
    }
    if ask.verb == Verb::KeepWarm {
        words.push(format!("--for {}", spoken(ask.idle_seconds)));
    }
    if ask.off {
        words.push("--off".to_owned());
    }
    if let Some(cpu) = ask.size.cpu {
        words.push(format!("--vcpu {cpu}"));
    }
    if let Some(mb) = ask.size.memory_mb {
        words.push(format!("--mem {}", mb / 1024));
    }
    if let Some(mb) = ask.size.disk_mb {
        words.push(format!("--disk {}", mb / 1024));
    }
    words.push("--yes".to_owned());
    words.join(" ")
}

/// Asks once at a terminal. `Err(code)` when it may not run: no terminal (or `--json`) and no
/// `--yes`, or the person said no.
pub(super) fn ask_once(
    output: OutputMode,
    question: &str,
    yes: bool,
    yes_command: &str,
) -> Result<(), i32> {
    use std::io::IsTerminal as _;
    if yes {
        return Ok(());
    }
    if !std::io::stdin().is_terminal() || output != OutputMode::Human {
        let error = json!({
            "code": "usage.confirm_needed",
            "message": format!("{question} needs --yes when no one at a terminal can say yes; run `{yes_command}`"),
            "details": {"next": yes_command},
            "retryable": false,
        });
        return Err(super::wire::print_local_error(&error, output, 2));
    }
    if super::machine_join::confirm(question) {
        return Ok(());
    }
    eprintln!("cmux: changed nothing");
    Err(1)
}

fn key(global: &GlobalArgs, index: usize) -> String {
    match &global.idempotency_key {
        Some(key) if index == 0 => key.clone(),
        Some(key) => format!("{key}-{index}"),
        None => format!("cli-{}", uuid::Uuid::new_v4().simple()),
    }
}

/// Runs one op; `Err(code)` after printing why it failed.
fn run_op(global: &GlobalArgs, op: &str, args: Value, key: Option<String>) -> Result<Value, i32> {
    let request =
        AppOp { app: "cmux/cloud".to_owned(), op: op.to_owned(), args, idempotency_key: key };
    let outcome = apps_run::execute(global, &request)?;
    if let Outcome::Answer(answer) = &outcome
        && answer["ok"] == true
    {
        return Ok(answer.get("data").cloned().unwrap_or(Value::Null));
    }
    let (out, err, code) = apps_run::report(&outcome, global.output);
    if let Some(out) = out {
        println!("{out}");
    }
    if let Some(err) = err {
        eprintln!("{err}");
    }
    Err(if code == 0 { 1 } else { code })
}

/// Every machine of the account.
pub(super) fn list(global: &GlobalArgs) -> Result<Vec<Machine>, i32> {
    let mut machines = Vec::new();
    let mut cursor: Option<String> = None;
    for _ in 0..LIST_PAGES {
        let mut args = json!({"limit": 100});
        if let Some(cursor) = &cursor {
            args["cursor"] = json!(cursor);
        }
        let page = run_op(global, "cloud.machine.list", args, None)?;
        let rows = page.get("machines").and_then(Value::as_array).into_iter().flatten();
        machines.extend(rows.filter_map(machine_of));
        cursor = page.get("next_cursor").and_then(Value::as_str).map(str::to_owned);
        if cursor.is_none() {
            break;
        }
    }
    Ok(machines)
}

/// Runs `plan`'s steps in order; the answers, one a step.
pub(super) fn apply(global: &GlobalArgs, plan: &Plan) -> Result<Vec<Value>, i32> {
    let mut answers = Vec::new();
    for (index, step) in plan.steps.iter().enumerate() {
        answers.push(run_op(global, step.op, step.args.clone(), Some(key(global, index)))?);
    }
    Ok(answers)
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (mut global, command) = super::parse_globals(args).ok()?;
    let (verb, words) = verb_of(&command)?;
    let ask = match parse(verb, words, &mut global.output) {
        Ok(Some(ask)) => ask,
        Ok(None) => {
            print!("{}", verb.usage());
            return Some(0);
        }
        Err(message) => {
            return Some(super::app::failure(
                "usage.invalid",
                &format!("{message}\n\n{}", verb.usage()),
                global.output,
                2,
            ));
        }
    };
    let machines = match list(&global) {
        Ok(machines) => machines,
        Err(code) => return Some(code),
    };
    let plan = match plan(&ask, &machines) {
        Ok(plan) => plan,
        Err(refusal) => {
            return Some(super::app::failure(refusal.code, &refusal.message, global.output, 1));
        }
    };
    let human = global.output == OutputMode::Human;
    if human {
        eprintln!("{}\nCost: {}", plan.summary, plan.cost);
        if let Some(undo) = &plan.undo {
            eprintln!("Undo: {undo}");
        }
    }
    if ask.dry_run || plan.steps.is_empty() {
        if human {
            for step in &plan.steps {
                eprintln!("would run {} {}", step.op, step.args);
            }
        } else {
            println!("{}", describe(&plan, true));
        }
        return Some(0);
    }
    if plan.asks
        && let Err(code) = ask_once(
            global.output,
            &format!("{}?", capitalized(&plan.summary)),
            ask.yes,
            &yes_command(&ask),
        )
    {
        return Some(code);
    }
    let answers = match apply(&global, &plan) {
        Ok(answers) => answers,
        Err(code) => return Some(code),
    };
    let after = after_line(&global, &plan);
    if human {
        println!("{}", done_line(&plan, &answers));
        if let Some(after) = &after {
            println!("{after}");
        }
    } else {
        let mut out = describe(&plan, false);
        out["results"] = json!(answers);
        out["after"] = json!(after);
        println!("{out}");
    }
    Some(if plan.verb == Verb::StopAll && answers.first().is_some_and(stop_all_partial) {
        1
    } else {
        0
    })
}

fn capitalized(text: &str) -> String {
    let mut chars = text.chars();
    chars.next().map_or_else(String::new, |first| first.to_uppercase().chain(chars).collect())
}

fn done_line(plan: &Plan, answers: &[Value]) -> String {
    match plan.verb {
        Verb::StopAll => {
            let rows = answers.first().and_then(|a| a.get("machines")).and_then(Value::as_array);
            rows.into_iter()
                .flatten()
                .map(|row| {
                    let machine = row["machine"].as_str().unwrap_or("unknown");
                    let status = row["status"].as_str().unwrap_or("unknown");
                    match row.pointer("/error/message").and_then(Value::as_str) {
                        Some(message) => format!("{machine}: {status} — {message}"),
                        None => format!("{machine}: {status}"),
                    }
                })
                .collect::<Vec<_>>()
                .join("\n")
        }
        _ => format!("Done: {}", plan.summary),
    }
}

fn stop_all_partial(answer: &Value) -> bool {
    answer.get("machines").and_then(Value::as_array).is_none_or(|rows| {
        rows.iter().any(|row| {
            !matches!(row["status"].as_str(), Some("paused" | "pausing" | "skipped"))
                || row.get("error").is_some_and(|e| !e.is_null())
        })
    })
}

/// After a pin that grew the machine: its new hourly rate, read back from the server.
fn after_line(global: &GlobalArgs, plan: &Plan) -> Option<String> {
    if !plan.steps.iter().any(|s| s.op == "cloud.machine.resize") {
        return None;
    }
    let id = plan.machines.first()?;
    let machine = list(global).ok()?.into_iter().find(|m| &m.id == id)?;
    machine
        .rate
        .map(|rate| format!("{} now costs {}/h while it runs", machine.label(), money(rate)))
}

#[cfg(test)]
#[path = "breakglass_tests.rs"]
mod tests;
