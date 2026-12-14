//! Dev knobs: the DEV build's debug switches for running cmux NEXT under duress (Leo, 2026-12-10:
//! "i want to also have it be really easy to run through some debug/dev build specific settings
//! that would be useful, e.g. at high load or whatever as options").
//!
//! This module owns all of it: the knob catalog, the presets, validation, the file
//! (`dev-knobs.json` beside the build's `debug-tunables.json`) and the [`Plan`], which says what each
//! consumer does with the values. The consumers are thin:
//!
//! | Consumer | Reads | Does |
//! |---|---|---|
//! | the app (Swift, DEV compile only) | [`Plan::app`], [`Plan::network`] | FPS overlay, paint flash, clock offset, log levels, offline and link shaping of its own requests |
//! | child processes the app starts | [`Plan::processes`] | `cmux dev load` (CPU and RAM pressure, `cmux_fault::load`), `cmux app perf sim` (fake agents and busy terminals) |
//! | the terminal daemon | [`Plan::daemon`] | delayed, failed or stalled requests (`dev.faults`), so the app's client takes its retry paths |
//! | the agent daemon's store | [`Plan::disk`] | the `cmux_fault::disk` switch line: slow fsync, ENOSPC, EDQUOT |
//! | a relaunch | [`Plan::relaunch`] | a named data profile; "fresh install" is a new empty profile, so nothing is deleted |
//!
//! The app shows the knobs only in a DEV build; NIGHTLY and Release have no file and no plan.
//! Every knob's default is "no effect", so an empty or missing file is the plain app.
//!
//! The file holds only values that differ from their defaults:
//! `{"version": 1, "preset": "high-load", "values": {"load.cpuThreads": 8}}`. `preset` is a label
//! for the last preset applied; [`Values::preset`] recomputes which preset the values match.

use std::collections::BTreeMap;

use serde_json::{Map, Value, json};

/// `dev-knobs.json`'s schema version.
pub const VERSION: u64 = 1;
/// The file's name, beside the build's `debug-tunables.json`.
pub const FILE_NAME: &str = "dev-knobs.json";
/// The data profile a build uses when none is chosen: its own folders.
pub const DEFAULT_PROFILE: &str = "default";
/// Log levels a `log.*` knob takes; `default` leaves the subsystem as the build sets it.
pub const LOG_LEVELS: &[&str] = &["default", "info", "debug", "trace"];

/// A knob's control and its valid values.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Toggle,
    Int {
        min: i64,
        max: i64,
        step: i64,
        unit: &'static str,
        default: i64,
    },
    Choice(&'static [&'static str]),
    /// A short lowercase name: `[a-z0-9-]`, 1 to 32 characters.
    Name,
    /// Feature flag name to on or off.
    Flags,
}

/// How far a knob reaches today, shown beside it so nobody trusts a stub.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Wired {
    /// Its consumer applies it end to end.
    Live,
    /// Its consumer applies part of it; `note` says which part.
    Partial,
    /// Saved and planned; no consumer applies it yet.
    Stub,
}

impl Wired {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Live => "live",
            Self::Partial => "partial",
            Self::Stub => "stub",
        }
    }
}

/// One knob.
#[derive(Clone, Copy, Debug)]
pub struct Knob {
    pub key: &'static str,
    pub section: &'static str,
    pub title: &'static str,
    pub help: &'static str,
    pub kind: Kind,
    pub wired: Wired,
    /// What applies it (`app`, `process`, `daemon`, `disk`, `relaunch`).
    pub consumer: &'static str,
}

impl Knob {
    /// The value that has no effect.
    pub fn default_value(&self) -> Value {
        match self.kind {
            Kind::Toggle => Value::Bool(false),
            Kind::Int { default, .. } => json!(default),
            Kind::Choice(choices) => json!(choices[0]),
            Kind::Name => json!(DEFAULT_PROFILE),
            Kind::Flags => Value::Object(Map::new()),
        }
    }

    /// `value` if it fits this knob, normalized (an integral float becomes an integer); else why not.
    pub fn validate(&self, value: &Value) -> Result<Value, String> {
        match self.kind {
            Kind::Toggle => value
                .as_bool()
                .map(Value::Bool)
                .ok_or_else(|| format!("{} takes true or false", self.key)),
            Kind::Int { min, max, step, .. } => {
                let n = value
                    .as_i64()
                    .or_else(|| {
                        value
                            .as_f64()
                            .filter(|f| f.fract() == 0.0 && f.abs() < 1e15)
                            .map(|f| f as i64)
                    })
                    .ok_or_else(|| format!("{} takes a whole number", self.key))?;
                if n < min || n > max {
                    return Err(format!("{} takes {min} to {max}, not {n}", self.key));
                }
                if step > 1 && (n - min) % step != 0 {
                    return Err(format!("{} moves in steps of {step}", self.key));
                }
                Ok(json!(n))
            }
            Kind::Choice(choices) => match value.as_str() {
                Some(s) if choices.contains(&s) => Ok(json!(s)),
                _ => Err(format!("{} takes one of {}", self.key, choices.join(", "))),
            },
            Kind::Name => match value.as_str() {
                Some(s) if is_name(s) => Ok(json!(s)),
                _ => {
                    Err(format!("{} takes a name of a-z, 0-9 and -, up to 32 characters", self.key))
                }
            },
            Kind::Flags => {
                let map = value.as_object().ok_or_else(|| {
                    format!("{} takes an object of flag names to true or false", self.key)
                })?;
                let mut out = Map::new();
                for (flag, on) in map {
                    let ok = !flag.is_empty()
                        && flag.len() <= 96
                        && flag.chars().all(|c| c.is_ascii_alphanumeric() || ".-_".contains(c));
                    let on = on
                        .as_bool()
                        .filter(|_| ok)
                        .ok_or_else(|| format!("{}: `{flag}` takes true or false", self.key))?;
                    out.insert(flag.clone(), Value::Bool(on));
                }
                Ok(Value::Object(out))
            }
        }
    }

    pub fn to_json(&self) -> Value {
        let mut out = json!({
            "key": self.key, "section": self.section, "title": self.title, "help": self.help,
            "wired": self.wired.as_str(), "consumer": self.consumer, "default": self.default_value(),
        });
        let kind = match self.kind {
            Kind::Toggle => json!({"kind": "toggle"}),
            Kind::Int { min, max, step, unit, .. } => {
                json!({"kind": "int", "min": min, "max": max, "step": step, "unit": unit})
            }
            Kind::Choice(choices) => json!({"kind": "choice", "choices": choices}),
            Kind::Name => json!({"kind": "name"}),
            Kind::Flags => json!({"kind": "flags"}),
        };
        if let (Value::Object(out), Value::Object(kind)) = (&mut out, kind) {
            out.extend(kind);
        }
        out
    }
}

fn is_name(s: &str) -> bool {
    (1..=32).contains(&s.len())
        && s.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// The sections, in display order: `(id, title)`.
pub const SECTIONS: &[(&str, &str)] = &[
    ("load", "Load"),
    ("network", "Network"),
    ("daemon", "Daemon"),
    ("render", "Rendering"),
    ("logging", "Logging"),
    ("flags", "Feature Flags"),
    ("time", "Time"),
    ("data", "Data"),
];

/// A whole number from `min` to `max` in `step`s; its default is 0, or `min` when 0 is out of range.
const fn int(min: i64, max: i64, step: i64, unit: &'static str) -> Kind {
    Kind::Int { min, max, step, unit, default: if min > 0 { min } else { 0 } }
}

/// Every knob, by section.
pub const KNOBS: &[Knob] = &[
    Knob {
        key: "load.cpuThreads",
        section: "load",
        title: "CPU Load Threads",
        help: "Spinning threads in a helper process (0: off).",
        kind: int(0, 64, 1, "threads"),
        wired: Wired::Live,
        consumer: "process",
    },
    Knob {
        key: "load.cpuDuty",
        section: "load",
        title: "CPU Load Duty",
        help: "Share of each tick the load threads spin.",
        kind: Kind::Int { min: 0, max: 100, step: 5, unit: "%", default: 90 },
        wired: Wired::Live,
        consumer: "process",
    },
    Knob {
        key: "load.ramMb",
        section: "load",
        title: "Memory Pressure",
        help: "Resident memory a helper process holds (0: off).",
        kind: int(0, 32768, 256, "MB"),
        wired: Wired::Live,
        consumer: "process",
    },
    Knob {
        key: "load.agents",
        section: "load",
        title: "Fake Agents and Terminals",
        help: "cmux app perf sim: fake agent sessions, busy terminals and layout churn in workspaces it owns.",
        kind: Kind::Choice(&["off", "baseline", "unreasonable"]),
        wired: Wired::Live,
        consumer: "process",
    },
    Knob {
        key: "load.agentScale",
        section: "load",
        title: "Fake Agent Scale",
        help: "Multiplies the fake agents' workspaces, terminals and chats.",
        kind: int(1, 20, 1, "x"),
        wired: Wired::Live,
        consumer: "process",
    },
    Knob {
        key: "disk.writeLatencyMs",
        section: "load",
        title: "Slow Disk",
        help: "Added to every sync of the agent daemon's store.",
        kind: int(0, 5000, 50, "ms"),
        wired: Wired::Partial,
        consumer: "disk",
    },
    Knob {
        key: "disk.fail",
        section: "load",
        title: "Disk Full",
        help: "Every write of the agent daemon's store fails.",
        kind: Kind::Choice(&["off", "enospc", "edquot"]),
        wired: Wired::Partial,
        consumer: "disk",
    },
    Knob {
        key: "net.offline",
        section: "network",
        title: "Offline",
        help: "The app's own requests fail as with no network.",
        kind: Kind::Toggle,
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "net.latencyMs",
        section: "network",
        title: "Added Latency",
        help: "Added before each of the app's own requests.",
        kind: int(0, 10000, 50, "ms"),
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "net.jitterMs",
        section: "network",
        title: "Jitter",
        help: "Random extra latency, up to this much.",
        kind: int(0, 5000, 50, "ms"),
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "net.lossPct",
        section: "network",
        title: "Packet Loss",
        help: "Share of the app's own requests that fail as a dropped connection.",
        kind: int(0, 100, 1, "%"),
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "daemon.delayMs",
        section: "daemon",
        title: "Slow Daemon",
        help: "Added before the terminal daemon answers each request.",
        kind: int(0, 10000, 50, "ms"),
        wired: Wired::Live,
        consumer: "daemon",
    },
    Knob {
        key: "daemon.failPct",
        section: "daemon",
        title: "Failing Daemon",
        help: "Share of requests the daemon answers with an injected error.",
        kind: int(0, 100, 1, "%"),
        wired: Wired::Live,
        consumer: "daemon",
    },
    Knob {
        key: "daemon.stall",
        section: "daemon",
        title: "Stalled Daemon",
        help: "The daemon never answers, so every request runs to its timeout.",
        kind: Kind::Toggle,
        wired: Wired::Live,
        consumer: "daemon",
    },
    Knob {
        key: "render.fpsOverlay",
        section: "render",
        title: "Frame Time Overlay",
        help: "FPS and frame-time p50 and p95 over the window.",
        kind: Kind::Toggle,
        wired: Wired::Live,
        consumer: "app",
    },
    Knob {
        key: "render.paintFlash",
        section: "render",
        title: "Flash Redraws",
        help: "Briefly tints each view as it redraws.",
        kind: Kind::Toggle,
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "log.app",
        section: "logging",
        title: "App Log",
        help: "The app's own log level.",
        kind: Kind::Choice(LOG_LEVELS),
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "log.daemon",
        section: "logging",
        title: "Daemon Log",
        help: "The terminal daemon's fault-layer log lines (it has no runtime log level yet).",
        kind: Kind::Choice(LOG_LEVELS),
        wired: Wired::Partial,
        consumer: "daemon",
    },
    Knob {
        key: "log.network",
        section: "logging",
        title: "Network Log",
        help: "Each of the app's own requests, its time and its result.",
        kind: Kind::Choice(LOG_LEVELS),
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "log.agents",
        section: "logging",
        title: "Agent Log",
        help: "Agent sessions and their daemon.",
        kind: Kind::Choice(LOG_LEVELS),
        wired: Wired::Stub,
        consumer: "app",
    },
    Knob {
        key: "log.render",
        section: "logging",
        title: "Render Log",
        help: "Frame budget overruns and slow layouts.",
        kind: Kind::Choice(LOG_LEVELS),
        wired: Wired::Partial,
        consumer: "app",
    },
    Knob {
        key: "flags.overrides",
        section: "flags",
        title: "Flag Overrides",
        help: "Feature flags forced on or off in this build only.",
        kind: Kind::Flags,
        wired: Wired::Stub,
        consumer: "app",
    },
    Knob {
        key: "time.offsetMinutes",
        section: "time",
        title: "Clock Offset",
        help: "Moves the app's wall clock (relative times, schedules); monotonic time is untouched.",
        kind: int(-43200, 43200, 15, "min"),
        wired: Wired::Stub,
        consumer: "app",
    },
    Knob {
        key: "data.profile",
        section: "data",
        title: "Data Profile",
        help: "Relaunches on a named set of settings and state; default is the build's own.",
        kind: Kind::Name,
        wired: Wired::Partial,
        consumer: "relaunch",
    },
];

/// The knob named `key`.
pub fn knob(key: &str) -> Option<&'static Knob> {
    KNOBS.iter().find(|k| k.key == key)
}

/// A named set of values. Applying a preset replaces every value, so a run through the presets
/// never carries one preset's leftovers into the next.
#[derive(Clone, Debug)]
pub struct Preset {
    pub id: &'static str,
    pub title: &'static str,
    pub summary: &'static str,
    pub values: Vec<(&'static str, Value)>,
}

/// The presets, in display order; `off` first.
pub fn presets() -> Vec<Preset> {
    vec![
        Preset {
            id: "off",
            title: "Off",
            summary: "Every knob back to no effect.",
            values: vec![],
        },
        Preset {
            id: "high-load",
            title: "High Load",
            summary: "8 spinning threads, 4 GB held, unreasonable fake agents x2, slow disk, frame-time overlay.",
            values: vec![
                ("load.cpuThreads", json!(8)),
                ("load.ramMb", json!(4096)),
                ("load.agents", json!("unreasonable")),
                ("load.agentScale", json!(2)),
                ("disk.writeLatencyMs", json!(250)),
                ("render.fpsOverlay", json!(true)),
                ("log.render", json!("debug")),
            ],
        },
        Preset {
            id: "offline",
            title: "Offline",
            summary: "The app's own requests fail as with no network.",
            values: vec![("net.offline", json!(true)), ("log.network", json!("debug"))],
        },
        Preset {
            id: "flaky-network",
            title: "Flaky Network",
            summary: "800 ms latency, 400 ms jitter, 15% loss; the daemon answers late and fails 10%.",
            values: vec![
                ("net.latencyMs", json!(800)),
                ("net.jitterMs", json!(400)),
                ("net.lossPct", json!(15)),
                ("daemon.delayMs", json!(300)),
                ("daemon.failPct", json!(10)),
                ("log.network", json!("debug")),
            ],
        },
        Preset {
            id: "slow-daemon",
            title: "Slow Daemon",
            summary: "The terminal daemon answers after 2 s and fails a quarter of requests.",
            values: vec![
                ("daemon.delayMs", json!(2000)),
                ("daemon.failPct", json!(25)),
                ("log.daemon", json!("debug")),
            ],
        },
    ]
}

/// The preset named `id`.
pub fn preset(id: &str) -> Option<Preset> {
    presets().into_iter().find(|p| p.id == id)
}

/// A problem with the file, as a person reads it; the value it names is dropped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Problem {
    pub key: Option<String>,
    pub message: String,
}

impl Problem {
    pub fn to_json(&self) -> Value {
        json!({"key": self.key, "message": self.message})
    }
}

/// The values that differ from their defaults, valid by construction.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Values {
    changed: BTreeMap<String, Value>,
    /// The last preset applied, as the file labels it.
    label: Option<String>,
}

impl Values {
    /// Reads the file's text. An empty text is no values. Unknown keys and invalid values are
    /// dropped, each with a [`Problem`]; a text that is not JSON is no values and one problem.
    pub fn parse(text: &str) -> (Self, Vec<Problem>) {
        let mut problems = Vec::new();
        if text.trim().is_empty() {
            return (Self::default(), problems);
        }
        let root: Value = match serde_json::from_str(text) {
            Ok(v) => v,
            Err(e) => {
                problems
                    .push(Problem { key: None, message: format!("{FILE_NAME} is not JSON: {e}") });
                return (Self::default(), problems);
            }
        };
        let mut out = Self::default();
        if let Some(v) = root.get("version").and_then(Value::as_u64)
            && v > VERSION
        {
            problems.push(Problem {
                key: None,
                message: format!("{FILE_NAME} is version {v}; this build reads {VERSION}"),
            });
        }
        out.label = root
            .get("preset")
            .and_then(Value::as_str)
            .filter(|id| preset(id).is_some())
            .map(str::to_owned);
        let Some(values) = root.get("values").and_then(Value::as_object) else {
            return (out, problems);
        };
        for (key, value) in values {
            match knob(key) {
                None => problems.push(Problem {
                    key: Some(key.clone()),
                    message: format!("no knob named {key}"),
                }),
                Some(k) => match k.validate(value) {
                    Ok(v) => out.put(k, v),
                    Err(message) => problems.push(Problem { key: Some(key.clone()), message }),
                },
            }
        }
        (out, problems)
    }

    fn put(&mut self, knob: &Knob, value: Value) {
        if value == knob.default_value() {
            self.changed.remove(knob.key);
        } else {
            self.changed.insert(knob.key.to_owned(), value);
        }
    }

    /// Sets `key` (None resets it to its default). The preset label goes: the values are now a
    /// hand edit, which [`Self::preset`] still recognizes if they match one.
    pub fn set(&mut self, key: &str, value: Option<&Value>) -> Result<(), String> {
        let knob = knob(key).ok_or_else(|| format!("no knob named {key}"))?;
        match value {
            None | Some(Value::Null) => {
                self.changed.remove(key);
            }
            Some(v) => {
                let v = knob.validate(v)?;
                self.put(knob, v);
            }
        }
        self.label = None;
        Ok(())
    }

    /// Every value of `preset`, and nothing else.
    pub fn from_preset(preset: &Preset) -> Self {
        let mut out = Self::default();
        // Every preset entry is a valid catalog value (`every_preset_is_valid_and_distinct`); one
        // that is not is skipped rather than crashing the app.
        for (key, value) in &preset.values {
            if let Some(knob) = knob(key)
                && let Ok(value) = knob.validate(value)
            {
                out.put(knob, value);
            }
        }
        out.label = Some(preset.id.to_owned());
        out
    }

    /// The value of `key`, its default when unchanged.
    pub fn get(&self, key: &str) -> Value {
        self.changed
            .get(key)
            .cloned()
            .unwrap_or_else(|| knob(key).map(Knob::default_value).unwrap_or(Value::Null))
    }

    fn int(&self, key: &str) -> i64 {
        self.get(key).as_i64().unwrap_or(0)
    }

    fn flag(&self, key: &str) -> bool {
        self.get(key).as_bool().unwrap_or(false)
    }

    fn text(&self, key: &str) -> String {
        self.get(key).as_str().unwrap_or_default().to_owned()
    }

    /// The values that differ from their defaults.
    pub fn changed(&self) -> &BTreeMap<String, Value> {
        &self.changed
    }

    /// Whether any knob has an effect.
    pub fn is_active(&self) -> bool {
        !self.changed.is_empty()
    }

    /// The preset these values are exactly, if any (`off` when nothing is changed).
    pub fn preset(&self) -> Option<&'static str> {
        presets().into_iter().find(|p| Self::from_preset(p).changed == self.changed).map(|p| p.id)
    }

    /// The file's text: changed values only, keys sorted, one trailing newline.
    pub fn to_text(&self) -> String {
        let mut root = json!({"version": VERSION, "values": self.changed});
        if let Some(id) = self.preset() {
            root["preset"] = json!(id);
        }
        // A `Value` always serializes; `to_string` is the same text unindented.
        let mut text = serde_json::to_string_pretty(&root).unwrap_or_else(|_| root.to_string());
        text.push('\n');
        text
    }

    /// Every knob's value, defaults included, by key.
    pub fn all(&self) -> Map<String, Value> {
        KNOBS.iter().map(|k| (k.key.to_owned(), self.get(k.key))).collect()
    }

    /// What each consumer does, for these values and this app.
    pub fn plan(&self, ctx: &PlanContext) -> Plan {
        Plan::new(self, ctx)
    }
}

/// What a plan needs from the app.
#[derive(Clone, Debug, Default)]
pub struct PlanContext {
    /// The app's `cmux` CLI (its bundled `bin/cmux`): the helper processes run it.
    pub cmux_bin: Option<String>,
    /// The app's control socket, for `cmux app perf sim --app-socket`.
    pub app_socket: Option<String>,
    /// Where data profiles live (a folder of the build's own support folder).
    pub profiles_root: Option<String>,
}

/// One helper process the app keeps running while the knobs ask for it, and stops when they
/// change or the app quits. The app restarts it only when its `argv` changes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Process {
    pub id: &'static str,
    pub argv: Vec<String>,
}

/// What each consumer does. Every field's zero value is "nothing".
#[derive(Clone, Debug, PartialEq)]
pub struct Plan {
    pub active: bool,
    pub processes: Vec<Process>,
    /// For the terminal daemon's `dev.faults` verb.
    pub daemon: Value,
    /// The `cmux_fault::disk` switch line, or None for a healthy disk.
    pub disk: Option<String>,
    pub network: Value,
    pub app: Value,
    pub relaunch: Value,
    /// Why a part of the plan could not be made (a missing context), as a person reads it.
    pub notes: Vec<String>,
}

impl Plan {
    fn new(v: &Values, ctx: &PlanContext) -> Self {
        let mut notes = Vec::new();
        let mut processes = Vec::new();
        let cpu = v.int("load.cpuThreads");
        let ram = v.int("load.ramMb");
        let agents = v.text("load.agents");
        let wants_load = (cpu > 0 && v.int("load.cpuDuty") > 0) || ram > 0;
        let wants_sim = agents != "off";
        match (&ctx.cmux_bin, wants_load || wants_sim) {
            (None, true) => {
                notes.push("no cmux CLI in this app: load and fake agents are off".to_owned())
            }
            (Some(bin), _) => {
                if wants_load {
                    let mut argv = vec![bin.clone(), "dev".into(), "load".into()];
                    if cpu > 0 {
                        argv.extend([
                            "--cpu-threads".into(),
                            cpu.to_string(),
                            "--cpu-duty".into(),
                            v.int("load.cpuDuty").to_string(),
                        ]);
                    }
                    if ram > 0 {
                        argv.extend(["--ram-mb".into(), ram.to_string()]);
                    }
                    processes.push(Process { id: "load", argv });
                }
                if wants_sim {
                    match &ctx.app_socket {
                        None => notes.push("no app socket: fake agents are off".to_owned()),
                        Some(socket) => processes.push(Process {
                            id: "agents",
                            argv: vec![
                                bin.clone(),
                                "app".into(),
                                "perf".into(),
                                "sim".into(),
                                "--app-socket".into(),
                                socket.clone(),
                                "--profile".into(),
                                agents.clone(),
                                "--scale".into(),
                                v.int("load.agentScale").max(1).to_string(),
                                // A day: the knob, not a timer, ends it.
                                "--seconds".into(),
                                "86400".into(),
                            ],
                        }),
                    }
                }
            }
            (None, false) => {}
        }
        let disk = match v.text("disk.fail").as_str() {
            "enospc" => Some("enospc".to_owned()),
            "edquot" => Some("edquot".to_owned()),
            _ => match v.int("disk.writeLatencyMs") {
                0 => None,
                ms => Some(format!("slow-fsync {ms}")),
            },
        };
        let log_level = |key: &str| match v.text(key).as_str() {
            "default" => Value::Null,
            level => json!(level),
        };
        let daemon = json!({
            "delay_ms": v.int("daemon.delayMs"),
            "fail_pct": v.int("daemon.failPct"),
            "stall": v.flag("daemon.stall"),
            "log": log_level("log.daemon"),
        });
        let network = json!({
            "offline": v.flag("net.offline"),
            "latency_ms": v.int("net.latencyMs"),
            "jitter_ms": v.int("net.jitterMs"),
            "loss_pct": v.int("net.lossPct"),
        });
        let logs: Map<String, Value> = ["app", "network", "agents", "render"]
            .into_iter()
            .filter_map(|s| {
                let level = log_level(&format!("log.{s}"));
                (!level.is_null()).then(|| (s.to_owned(), level))
            })
            .collect();
        let app = json!({
            "fps_overlay": v.flag("render.fpsOverlay"),
            "paint_flash": v.flag("render.paintFlash"),
            "clock_offset_s": v.int("time.offsetMinutes") * 60,
            "logs": logs,
            "flags": v.get("flags.overrides"),
        });
        let profile = v.text("data.profile");
        let relaunch = if profile == DEFAULT_PROFILE {
            json!({"profile": DEFAULT_PROFILE, "root": Value::Null})
        } else {
            match &ctx.profiles_root {
                Some(root) => {
                    json!({"profile": profile, "root": format!("{}/{profile}", root.trim_end_matches('/'))})
                }
                None => {
                    notes.push("no profiles folder: the data profile stays default".to_owned());
                    json!({"profile": DEFAULT_PROFILE, "root": Value::Null})
                }
            }
        };
        Self { active: v.is_active(), processes, daemon, disk, network, app, relaunch, notes }
    }

    pub fn to_json(&self) -> Value {
        json!({
            "active": self.active,
            "processes": self.processes.iter().map(|p| json!({"id": p.id, "argv": p.argv})).collect::<Vec<_>>(),
            "daemon": self.daemon,
            "disk": self.disk,
            "network": self.network,
            "app": self.app,
            "relaunch": self.relaunch,
            "notes": self.notes,
        })
    }
}

/// A fresh profile's name for "Reset to Fresh Install": `fresh-<unix seconds>`, so the build's
/// own data stays where it is and switching back to `default` restores it.
pub fn fresh_profile_name(unix_seconds: u64) -> String {
    format!("fresh-{unix_seconds}")
}

/// The catalog as the UI draws it: sections with their knobs, and the presets.
pub fn catalog_json() -> Value {
    json!({
        "version": VERSION,
        "sections": SECTIONS.iter().map(|(id, title)| json!({
            "id": id, "title": title,
            "knobs": KNOBS.iter().filter(|k| k.section == *id).map(Knob::to_json).collect::<Vec<_>>(),
        })).collect::<Vec<_>>(),
        "presets": presets().iter().map(|p| json!({
            "id": p.id, "title": p.title, "summary": p.summary,
            "values": p.values.iter().map(|(k, v)| (k.to_string(), v.clone())).collect::<Map<_, _>>(),
        })).collect::<Vec<_>>(),
    })
}
