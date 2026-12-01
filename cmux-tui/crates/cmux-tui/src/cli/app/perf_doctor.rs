//! `cmux app perf doctor [--seconds <1-120> | --record <1-120>s] [--top <1-50>] [--log | --log-file <path>] [--json]`:
//! where the running app's frames, CPU and memory go over one window, in one report.
//!
//! Leo 2026-11-30: "we should be able to keep having opt in logs and whatever and have good tools (hell
//! even have cmux doctor or some shit) output useful logs and timing measurements and be able to see
//! where our frames and cpu/ram go", and "this will likewise help with detecting layout shifts or
//! rerenders and what the most frequent callers of things are plus hot paths and whatnot".
//!
//! It drives the app's own `perf.*` probes (PerfProbes.swift, off by default in every build) for the
//! window and turns them off again after, unless they were already on (then it leaves them on):
//!
//! - frames: `perf.frames` (DebugFrameProbe): frame intervals and main-thread work per frame.
//! - input: `perf.input_latency`: every real key typed meanwhile, key to frame (none typed: zero keys).
//! - stalls: `perf.hangs` before and after: main-thread stalls, long frames, frames over 8.3 ms.
//! - rerenders and layout: `perf.layout_counters {"sources": true}` before and after: how many layout
//!   passes, pane snapshots, workspace applies, terminal grid reports ran, per frame, and the call
//!   sites that ran them most (`top_callers`, the hot paths of layout work). A pane count that
//!   goes back and forth (1, 2, 1) is a layout shift a person sees as a flicker (`pane_count_flips`).
//! - CPU and memory: the app, its daemons and each chat page's WebContent process (pids from
//!   `agent.chat.memory`), read here before and after (`cmux_tui_platform::process_resources`): CPU
//!   is the process's CPU time over the window, as a percent of one core; memory is the footprint
//!   at the end. Chats that share one WebContent process share its row (`shared_with`).
//! - chat rerenders and layout shifts (`chats`): each awake chat tab's own capture (`agent.chat.perf`,
//!   chat_perf.rs; webviews renderCounts.ts and chatPerfCapture.ts) over the same window (at most 60 s of
//!   it), each on its own connection so they run at once: React commits, renders and mounts, the most
//!   re-rendered components, and layout shifts (WebKit: sampled rows that moved; Chromium: its score).
//!   Totals sum the tabs. A tab asleep while hidden is listed, not woken; no chat open says so
//!   (`none_open`, `renders: null`). At most [`MAX_CHAT_CAPTURES`] tabs, chats before New Tab pages.
//!   The pages' observers exist only for the capture, so nothing runs outside the doctor window.
//! - where the CPU goes, per process: besides the handover's pids, every process under the app and under
//!   each daemon (terminal hosts, the acpmux daemon's harnesses and helpers), found by walking their trees,
//!   never by scanning every process. Each row has `wakeups_per_s` (timers, polling, run-loop
//!   sources and watchers waking that process) and `disk_write_bytes_per_s` (store writes and log volume),
//!   from `proc_pid_rusage` on macOS (`cmux_tui_platform::process_resources::process_activity`).
//!
//! - passes (`--record 60s` only): `perf.record` (PerfRecord.swift) sums every signposted pass (sidebar rows,
//!   main-thread tasks per owner, …) over the window, each with its share of the window, and lists the
//!   main-thread stalls of 100 ms or more with their stacks symbolicated in the app, so no dSYM step.
//!
//! Every number is measured now; nothing is cached or estimated. A probe the app does not have
//! (an older build) is reported `unavailable` with its error; the rest still run.
//!
//! `--log` appends the report as one JSON line to the opt-in log (macOS
//! `~/Library/Logs/cmux-next/perf-doctor.jsonl`, else `$XDG_STATE_HOME/cmux-next/perf-doctor.jsonl`);
//! `--log-file <path>` to another file. Without either nothing is written.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::io::Write as _;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use super::super::OutputMode;
use super::{AppCommand, GlobalArgs, Options, UsageError};

pub(super) const DEFAULT_SECONDS: u64 = 10;
pub(super) const MAX_SECONDS: u64 = 120;
pub(super) const DEFAULT_TOP: usize = 10;
pub(super) const MAX_TOP: usize = 50;
const CALL_TIMEOUT: Duration = Duration::from_secs(10);
/// The probes stay on at most this long past the window if the CLI dies before it turns them off.
const TTL_MARGIN_S: u64 = 60;
/// The most chat tabs one window captures at once (each is one page script and one connection).
pub(super) const MAX_CHAT_CAPTURES: usize = 8;
/// A chat capture past its window: the app answers within the capture plus 15 s.
const CHAT_MARGIN: Duration = Duration::from_secs(20);

#[derive(Debug, PartialEq, Eq)]
pub(in crate::cli) struct Command {
    pub seconds: u64,
    pub top: usize,
    /// Where the report is appended as one JSON line; `None`: nowhere (the default).
    pub log: Option<PathBuf>,
    /// `--record`: also sum the app's signposted passes and symbolicate its stalls over the window.
    pub record: bool,
}

/// `rest` starts with `perf`.
pub(super) fn parse(rest: &[String]) -> Result<AppCommand, UsageError> {
    let messages = &crate::localization::catalog().app_control.perf_doctor;
    let usage = || UsageError::new(messages.usage);
    if rest.get(1).map(String::as_str) != Some("doctor") {
        return Err(usage());
    }
    let options = Options::parse(
        rest.get(2..).unwrap_or_default(),
        &["seconds", "top", "log-file", "record"],
        &["log"],
    )?;
    let window = |text: &str| {
        text.parse::<u64>()
            .ok()
            .filter(|seconds| (1..=MAX_SECONDS).contains(seconds))
            .ok_or_else(usage)
    };
    // `--record 60s` (or `60`) is the window too, so it cannot also take `--seconds`.
    let (seconds, record) = match (options.value("seconds"), options.value("record")) {
        (Some(_), Some(_)) => return Err(usage()),
        (None, Some(text)) => (window(text.strip_suffix('s').unwrap_or(text))?, true),
        (Some(text), None) => (window(text)?, false),
        (None, None) => (DEFAULT_SECONDS, false),
    };
    let top = match options.value("top") {
        None => DEFAULT_TOP,
        Some(text) => text
            .parse::<usize>()
            .ok()
            .filter(|top| (1..=MAX_TOP).contains(top))
            .ok_or_else(usage)?,
    };
    let log = match (options.value("log-file"), options.flag("log")) {
        (Some(path), _) if path.is_empty() => return Err(usage()),
        (Some(path), _) => Some(PathBuf::from(path)),
        (None, true) => Some(default_log_path().ok_or_else(usage)?),
        (None, false) => None,
    };
    Ok(AppCommand::PerfDoctor(Command { seconds, top, log, record }))
}

/// The opt-in log's default place.
pub(super) fn default_log_path() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").map(PathBuf::from);
    if cfg!(target_os = "macos") {
        return home.map(|home| home.join("Library/Logs/cmux-next/perf-doctor.jsonl"));
    }
    let state = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| home.map(|home| home.join(".local/state")))?;
    Some(state.join("cmux-next/perf-doctor.jsonl"))
}

/// One process read at one instant.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Sample {
    pub cpu_ns: u64,
    pub memory_bytes: u64,
    /// Cumulative wakeups and disk bytes written (`None`: not counted on this platform).
    pub wakeups: Option<u64>,
    pub disk_written_bytes: Option<u64>,
}

fn sample(pid: u32) -> Option<(String, Sample)> {
    use cmux_tui_platform::process_resources::{process_activity, sample_process};
    let activity = process_activity(pid);
    sample_process(pid).map(|sample| {
        (
            sample.name,
            Sample {
                cpu_ns: sample.cpu_ns,
                memory_bytes: sample.memory_bytes,
                wakeups: activity.map(|a| a.wakeups),
                disk_written_bytes: activity.map(|a| a.disk_written_bytes),
            },
        )
    })
}

/// The pids beyond the handover's: every process under the app and under each of its daemons (the acpmux daemon's
/// harnesses and helpers, the app's terminal hosts), each once, as `child`. These are the walks the daemon already
/// does for its own children (`Sampler::tree`); cmux-next never scans every process for a name, so a system
/// process (fseventsd) is not a row.
fn related_pids(handover: &Value, known: &[u32]) -> Vec<(u32, &'static str)> {
    use cmux_tui_platform::process_resources::Sampler;
    let mut seen: BTreeSet<u32> = known.iter().copied().collect();
    let mut out = Vec::new();
    let sampler = Sampler::new();
    let roots = pid_of(&handover["app_pid"])
        .into_iter()
        .chain(handover["daemon_pids"].as_array().into_iter().flatten().filter_map(pid_of));
    for root in roots {
        for node in sampler.tree(root).nodes {
            if seen.insert(node.pid) {
                out.push((node.pid, "child"));
            }
        }
    }
    out
}

/// What one window measured, before the arithmetic in [`report`].
#[derive(Debug)]
pub(super) struct Measured {
    pub seconds: u64,
    pub wall_ns: u64,
    pub top: usize,
    /// `agent.chat.memory`'s handover, or its error.
    pub handover: Result<Value, Value>,
    pub names: BTreeMap<u32, String>,
    /// The pids read beyond the handover's, with their role (`child`).
    pub related: Vec<(u32, &'static str)>,
    pub before: BTreeMap<u32, Sample>,
    pub after: BTreeMap<u32, Sample>,
    /// Whether the probes were on before the window (then they are left on).
    pub probes_were_on: Option<bool>,
    pub probes_error: Option<Value>,
    pub frames: Option<Result<Value, Value>>,
    pub input: Option<Result<Value, Value>>,
    pub hangs: Option<(Result<Value, Value>, Result<Value, Value>)>,
    pub layout: Option<(Result<Value, Value>, Result<Value, Value>)>,
    /// `perf.record`'s report at the window's end (`--record` only).
    pub record: Option<Result<Value, Value>>,
    /// Each chat tab's `agent.chat.perf` capture over the window; `None`: no handover to name tabs.
    pub chats: Option<ChatCaptures>,
}

/// The chat captures [`run`] made, before [`chats`] sums them.
#[derive(Debug, Default)]
pub(super) struct ChatCaptures {
    /// The capture's length: the window, at most `chat_perf::MAX_SECONDS`.
    pub seconds: u64,
    /// Each captured tab (`{tab, machine}`) and the app's answer.
    pub captured: Vec<(Value, Result<Value, Value>)>,
    /// Tabs not captured: `{tab, machine, skipped}` (`asleep`, or `over_limit`).
    pub skipped: Vec<Value>,
}

/// Which chat tabs to capture (`{tab, machine}`), and which not with why. A page asleep while hidden
/// runs no script and a capture would only be refused, so it is listed instead; chats come before
/// New Tab pages; past [`MAX_CHAT_CAPTURES`] the rest are listed `over_limit`.
pub(super) fn chat_targets(handover: &Value) -> (Vec<Value>, Vec<Value>) {
    let mut awake = Vec::new();
    let mut skipped = Vec::new();
    for chat in handover["chats"].as_array().into_iter().flatten() {
        let Some(tab) = chat["tab"].as_str().filter(|tab| !tab.is_empty()) else { continue };
        let row = json!({ "tab": tab, "machine": chat["machine"] });
        if chat["frozen"] == true {
            let mut row = row;
            row["skipped"] = json!("asleep");
            skipped.push(row);
        } else {
            awake.push((chat["new_tab"] == true, row));
        }
    }
    awake.sort_by_key(|(new_tab, _)| *new_tab); // stable: the handover's order within each
    let mut targets = Vec::new();
    for (_, row) in awake {
        if targets.len() < MAX_CHAT_CAPTURES {
            targets.push(row);
        } else {
            let mut row = row;
            row["skipped"] = json!("over_limit");
            skipped.push(row);
        }
    }
    (targets, skipped)
}

impl Default for Measured {
    fn default() -> Self {
        Self {
            seconds: 0,
            wall_ns: 0,
            top: DEFAULT_TOP,
            handover: Err(Value::Null),
            names: BTreeMap::new(),
            related: Vec::new(),
            before: BTreeMap::new(),
            after: BTreeMap::new(),
            probes_were_on: None,
            probes_error: None,
            frames: None,
            input: None,
            hangs: None,
            layout: None,
            record: None,
            chats: None,
        }
    }
}

/// The pids to read, each once, in a stable order: the app, its daemons, then each chat's page.
pub(super) fn pids(handover: &Value) -> Vec<u32> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    let mut push = |pid: Option<u32>| {
        if let Some(pid) = pid
            && seen.insert(pid)
        {
            out.push(pid);
        }
    };
    push(pid_of(&handover["app_pid"]));
    for pid in handover["daemon_pids"].as_array().into_iter().flatten() {
        push(pid_of(pid));
    }
    for chat in handover["chats"].as_array().into_iter().flatten() {
        push(pid_of(&chat["pid"]));
    }
    out
}

fn pid_of(value: &Value) -> Option<u32> {
    value.as_u64().filter(|pid| *pid > 0).and_then(|pid| u32::try_from(pid).ok())
}

fn round2(value: f64) -> f64 {
    (value * 100.0).round() / 100.0
}

/// Runs the window: probes on, read, wait, read, probes back as they were.
pub(super) fn run(global: &GlobalArgs, stream: &mut UnixStream, command: &Command) -> i32 {
    let mut call = |method: &str, params: Value| -> Result<Result<Value, Value>, Value> {
        super::wait::request(global, stream, method, &params, Some(CALL_TIMEOUT))
    };
    let mut measured =
        Measured { seconds: command.seconds, top: command.top, ..Measured::default() };

    measured.handover = match call("agent.chat.memory", json!({})) {
        Ok(answer) => answer,
        Err(transport) => {
            return super::super::wire::print_local_error(&transport, global.output, 3);
        }
    };
    let mut pids = measured.handover.as_ref().map(pids).unwrap_or_default();
    if let Ok(handover) = &measured.handover {
        measured.related = related_pids(handover, &pids);
        pids.extend(measured.related.iter().map(|(pid, _)| *pid));
    }

    // The probes: read their state; turn them on for the window if they were off.
    let probes_on = match call("perf.probes.enable", json!({})) {
        Ok(Ok(state)) => {
            let was_on = state.get("enabled").and_then(Value::as_bool) == Some(true);
            measured.probes_were_on = Some(was_on);
            if was_on {
                true
            } else {
                let on = json!({"on": true, "ttl_s": command.seconds + TTL_MARGIN_S});
                match call("perf.probes.enable", on) {
                    Ok(Ok(_)) => true,
                    Ok(Err(error)) | Err(error) => {
                        measured.probes_error = Some(error);
                        false
                    }
                }
            }
        }
        Ok(Err(error)) | Err(error) => {
            measured.probes_error = Some(error);
            false
        }
    };
    let answer = |result: Result<Result<Value, Value>, Value>| result.unwrap_or_else(Err);

    let mut hangs_before = None;
    let mut layout_before = None;
    if probes_on {
        hangs_before = Some(answer(call("perf.hangs", json!({}))));
        layout_before = Some(answer(call("perf.layout_counters", json!({"sources": true}))));
        let _ = call("perf.frames", json!({"action": "start"}));
        let _ = call("perf.input_latency", json!({"action": "start"}));
        if command.record {
            // An app without the recorder answers its error here; the stop below reports it.
            let _ = call("perf.record", json!({"action": "start"}));
        }
    }
    // Each awake chat tab measures itself over the window, on its own connection, all at once.
    let (targets, skipped) =
        measured.handover.as_ref().map(chat_targets).unwrap_or_default();
    let chat_seconds = command.seconds.min(super::chat_perf::MAX_SECONDS);
    std::thread::scope(|scope| {
        let captures: Vec<_> = targets
            .into_iter()
            .map(|target| {
                scope.spawn(move || {
                    let result = capture_chat(global, &target, chat_seconds);
                    (target, result)
                })
            })
            .collect();
        for &pid in &pids {
            if let Some((name, sample)) = sample(pid) {
                measured.names.insert(pid, name);
                measured.before.insert(pid, sample);
            }
        }
        let started = Instant::now();
        std::thread::sleep(Duration::from_secs(command.seconds));
        for &pid in &pids {
            if let Some((_, sample)) = sample(pid) {
                measured.after.insert(pid, sample);
            }
        }
        measured.wall_ns = u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX);
        if measured.handover.is_ok() {
            let captured = captures
                .into_iter()
                .filter_map(|handle| handle.join().ok())
                .collect();
            measured.chats = Some(ChatCaptures { seconds: chat_seconds, captured, skipped });
        }
    });
    if probes_on {
        measured.frames = Some(answer(call("perf.frames", json!({"action": "stop"}))));
        measured.input = Some(answer(call("perf.input_latency", json!({"action": "stop"}))));
        if command.record {
            measured.record = Some(answer(call("perf.record", json!({"action": "stop"}))));
        }
        let layout_after = answer(call("perf.layout_counters", json!({"sources": true})));
        let hangs_after = answer(call("perf.hangs", json!({})));
        measured.layout = layout_before.map(|before| (before, layout_after));
        measured.hangs = hangs_before.map(|before| (before, hangs_after));
        if measured.probes_were_on == Some(false) {
            // Turning the probes off stops the recorder too (PerfProbes.disable).
            let _ = call("perf.probes.enable", json!({"on": false}));
        }
    }

    if command.record && !probes_on {
        measured.record = Some(Err(measured.probes_error.clone().unwrap_or(Value::Null)));
    }
    let mut report = report(&measured);
    if let Some(path) = &command.log {
        let log = match append_line(path, &report) {
            Ok(()) => json!({ "path": path.display().to_string() }),
            Err(error) => json!({ "path": path.display().to_string(), "error": error.to_string() }),
        };
        if let Some(fields) = report.as_object_mut() {
            fields.insert("log".into(), log);
        }
    }
    match global.output {
        OutputMode::Human => {
            print!("{}", human(&report));
            0
        }
        _ => super::super::wire::print_local_success(&report, global.output),
    }
}

/// One tab's `agent.chat.perf` over `seconds`, on a connection of its own (the doctor's is busy).
fn capture_chat(global: &GlobalArgs, target: &Value, seconds: u64) -> Result<Value, Value> {
    let mut stream = super::connect_command(global)?;
    let params = json!({ "tab": target["tab"], "seconds": seconds });
    let timeout = Duration::from_secs(seconds) + CHAT_MARGIN;
    super::wait::request(global, &mut stream, super::chat_perf::METHOD, &params, Some(timeout))
        .unwrap_or_else(Err)
}

fn append_line(path: &Path, report: &Value) -> std::io::Result<()> {
    if let Some(dir) = path.parent().filter(|dir| !dir.as_os_str().is_empty()) {
        std::fs::create_dir_all(dir)?;
    }
    let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path)?;
    let mut line = serde_json::to_vec(report).map_err(std::io::Error::other)?;
    line.push(b'\n');
    file.write_all(&line)
}

/// A probe's answer, or `{"unavailable": true, "error": …}`.
fn probe_value(result: Option<&Result<Value, Value>>, probes_error: Option<&Value>) -> Value {
    match result {
        Some(Ok(value)) => value.clone(),
        Some(Err(error)) => json!({ "unavailable": true, "error": error }),
        None => {
            json!({ "unavailable": true, "error": probes_error.cloned().unwrap_or(Value::Null) })
        }
    }
}

/// The report: pure arithmetic over what [`run`] read.
pub(super) fn report(measured: &Measured) -> Value {
    let at_ms = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    let frames = probe_value(measured.frames.as_ref(), measured.probes_error.as_ref());
    let frame_count = frames.get("frames").and_then(Value::as_u64).unwrap_or(0);
    let layout = match &measured.layout {
        Some((Ok(before), Ok(after))) => layout(before, after, frame_count, measured.top),
        Some((Err(error), _) | (_, Err(error))) => json!({ "unavailable": true, "error": error }),
        None => probe_value(None, measured.probes_error.as_ref()),
    };
    let hangs = match &measured.hangs {
        Some((Ok(before), Ok(after))) => deltas(before, after, &["installed", "threshold_ms"]),
        Some((Err(error), _) | (_, Err(error))) => json!({ "unavailable": true, "error": error }),
        None => probe_value(None, measured.probes_error.as_ref()),
    };
    let mut report = json!({
        "schema": "cmux.perf-doctor.v1",
        "at_ms": at_ms,
        "seconds": measured.seconds,
        "probes": {
            "were_on": measured.probes_were_on,
            "left_on": measured.probes_were_on == Some(true),
            "error": measured.probes_error,
        },
        "frames": frames,
        "input": probe_value(measured.input.as_ref(), measured.probes_error.as_ref()),
        "stalls": hangs,
        "layout": layout,
        "processes": processes(measured),
        "chats": chats(measured),
    });
    if let Some(record) = &measured.record {
        report["passes"] = probe_value(Some(record), None);
    }
    report
}

/// The chat tabs' rerenders and layout shifts: each tab's, their totals, and the components re-rendered
/// most across them. `renders` and `layout_shift` are null when no tab was captured (`none_open` when
/// no chat is open at all), never missing.
pub(super) fn chats(measured: &Measured) -> Value {
    let Some(captures) = &measured.chats else {
        return json!({
            "unavailable": true,
            "error": measured.handover.as_ref().err(),
            "renders": null,
            "layout_shift": null,
        });
    };
    let top = measured.top;
    let (mut commits, mut renders, mut mounts) = (0u64, 0u64, 0u64);
    let (mut shifts, mut shift_max, mut shift_sum) = (0u64, None::<f64>, None::<f64>);
    let mut components: BTreeMap<String, (u64, u64)> = BTreeMap::new();
    let mut with_renders = 0usize;
    let mut with_shifts = 0usize;
    let mut tabs = Vec::new();
    for (target, result) in &captures.captured {
        let mut row = target.clone();
        match result {
            Ok(report) => {
                row["measured"] = report["measured"].clone();
                row["unmeasured_reason"] = report["unmeasured_reason"].clone();
                row["frames"] = report.pointer("/frames/count").cloned().unwrap_or(Value::Null);
                let tab_renders = &report["renders"];
                if tab_renders.is_object() {
                    with_renders += 1;
                    commits += tab_renders["commits"].as_u64().unwrap_or(0);
                    renders += tab_renders["renders"].as_u64().unwrap_or(0);
                    mounts += tab_renders["mounts"].as_u64().unwrap_or(0);
                    for component in tab_renders["top"].as_array().into_iter().flatten() {
                        let Some(name) = component["component"].as_str() else { continue };
                        let entry = components.entry(name.to_owned()).or_default();
                        entry.0 += component["renders"].as_u64().unwrap_or(0);
                        entry.1 += component["mounts"].as_u64().unwrap_or(0);
                    }
                }
                row["renders"] = truncated(tab_renders, top);
                let shift = &report["layout_shift"];
                if let Some(count) = shift["count"].as_u64() {
                    with_shifts += 1;
                    shifts += count;
                    if let Some(max) = shift["max_px"].as_f64() {
                        shift_max = Some(shift_max.map_or(max, |m: f64| m.max(max)));
                    }
                    if let Some(sum) = shift["sum"].as_f64() {
                        shift_sum = Some(shift_sum.unwrap_or(0.0) + sum);
                    }
                }
                row["layout_shift"] = truncated(shift, top);
            }
            Err(error) => {
                row["error"] = error.clone();
            }
        }
        tabs.push(row);
    }
    let mut ranked: Vec<(String, u64, u64)> =
        components.into_iter().map(|(name, (all, mounts))| (name, all, mounts)).collect();
    ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let top_components: Vec<Value> = ranked
        .into_iter()
        .take(top)
        .map(|(component, all, mounts)| {
            json!({ "component": component, "renders": all, "mounts": mounts,
                    "rerenders": all.saturating_sub(mounts) })
        })
        .collect();
    let none_open = captures.captured.is_empty() && captures.skipped.is_empty();
    json!({
        "seconds": captures.seconds,
        "none_open": none_open,
        "captured": captures.captured.len(),
        "renders": if with_renders > 0 {
            json!({ "commits": commits, "renders": renders, "mounts": mounts, "top": top_components })
        } else {
            Value::Null
        },
        "layout_shift": if with_shifts > 0 {
            json!({ "count": shifts, "max_px": shift_max, "sum": shift_sum.map(round2) })
        } else {
            Value::Null
        },
        "tabs": tabs,
        "skipped": captures.skipped,
    })
}

/// `value` with its `top` list cut to `top` rows (the page sends its top 20).
fn truncated(value: &Value, top: usize) -> Value {
    let mut value = value.clone();
    if let Some(rows) = value.get_mut("top").and_then(Value::as_array_mut) {
        rows.truncate(top);
    }
    value
}

/// Each numeric counter's change over the window; `keep` fields are copied from `after` as they are.
fn deltas(before: &Value, after: &Value, keep: &[&str]) -> Value {
    let mut out = Map::new();
    for (key, value) in after.as_object().into_iter().flatten() {
        if keep.contains(&key.as_str()) {
            out.insert(key.clone(), value.clone());
        } else if key.starts_with("max") || key.ends_with("max_ms") {
            out.insert(key.clone(), value.clone()); // a maximum since launch: the delta means nothing
        } else if let (Some(a), Some(b)) = (before[key].as_f64(), value.as_f64()) {
            out.insert(key.clone(), json!(round2(b - a)));
        }
    }
    Value::Object(out)
}

const COUNTERS: [&str; 9] = [
    "layout_root_layouts",
    "pane_snapshots",
    "workspace_applies",
    "topology_sends",
    "workspace_window_entries",
    "pane_chrome_updates",
    "terminal_window_updates",
    "terminal_grid_reports",
    "indicator_resyncs",
];

/// Layout work over the window: each counter, its count per drawn frame, the call sites that ran the
/// most (`top_callers`), and pane counts that went back (a flicker).
pub(super) fn layout(before: &Value, after: &Value, frames: u64, top: usize) -> Value {
    let mut counters = Map::new();
    for key in COUNTERS {
        let (Some(a), Some(b)) = (before[key].as_u64(), after[key].as_u64()) else { continue };
        // A counter that went down was reset meanwhile (`debug.layout_counters {"reset": true}`).
        let count = b.checked_sub(a).unwrap_or(b);
        let per_frame =
            if frames > 0 { json!(round2(count as f64 / frames as f64)) } else { Value::Null };
        counters.insert(key.into(), json!({ "count": count, "per_frame": per_frame }));
    }
    let mut callers: Vec<(String, u64)> = after["sources"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(site, count)| {
            let now = count.as_u64()?;
            let was = before
                .pointer("/sources")
                .and_then(|s| s.get(site))
                .and_then(Value::as_u64)
                .unwrap_or(0);
            let delta = now.checked_sub(was).unwrap_or(now);
            (delta > 0).then(|| (site.clone(), delta))
        })
        .collect();
    callers.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let total: u64 = callers.iter().map(|(_, count)| count).sum();
    let top_callers: Vec<Value> = callers
        .iter()
        .take(top)
        .map(|(site, count)| {
            let (kind, at) = site.split_once(' ').unwrap_or(("", site));
            json!({ "kind": kind, "site": at, "count": count,
                    "share": if total > 0 { round2(*count as f64 / total as f64) } else { 0.0 } })
        })
        .collect();
    let sources_reported = after.get("sources").is_some_and(Value::is_object);
    let changes = new_pane_counts(&before["pane_count_changes"], &after["pane_count_changes"]);
    json!({
        "counters": counters,
        "top_callers": if sources_reported { json!(top_callers) } else { Value::Null },
        "callers_total": if sources_reported { json!(total) } else { Value::Null },
        "pane_count_changes": changes,
        "pane_count_flips": flips(&changes),
    })
}

/// The pane counts appended over the window: the after list past the longest suffix of `before` it
/// starts with (the app keeps the last 64, so the oldest may have rolled off).
fn new_pane_counts(before: &Value, after: &Value) -> Vec<i64> {
    let before: Vec<i64> =
        before.as_array().into_iter().flatten().filter_map(Value::as_i64).collect();
    let after: Vec<i64> =
        after.as_array().into_iter().flatten().filter_map(Value::as_i64).collect();
    for start in 0..=before.len() {
        let tail = before.get(start..).unwrap_or_default();
        if let Some(new) = after.strip_prefix(tail) {
            return new.to_vec();
        }
    }
    after
}

/// How many times a count came straight back (1, 2, 1): a pane shown then taken back, a flicker.
fn flips(changes: &[i64]) -> usize {
    changes.windows(3).filter(|w| matches!(w, [a, b, c] if a == c && a != b)).count()
}

/// The app, its daemons and each chat page's process: CPU over the window and memory at its end.
pub(super) fn processes(measured: &Measured) -> Value {
    let Ok(handover) = &measured.handover else {
        return json!({ "unavailable": true, "error": measured.handover.as_ref().err() });
    };
    let mut chats_by_pid: BTreeMap<u32, Vec<String>> = BTreeMap::new();
    let mut no_process = Vec::new();
    for chat in handover["chats"].as_array().into_iter().flatten() {
        let tab = chat["tab"].as_str().unwrap_or("").to_string();
        match pid_of(&chat["pid"]) {
            Some(pid) => chats_by_pid.entry(pid).or_default().push(tab),
            None => no_process.push(tab),
        }
    }
    let app = pid_of(&handover["app_pid"]);
    let daemons: BTreeSet<u32> =
        handover["daemon_pids"].as_array().into_iter().flatten().filter_map(pid_of).collect();
    let mut rows = Vec::new();
    let (mut cpu_total, mut memory_total) = (0.0, 0u64);
    let related: BTreeMap<u32, &'static str> = measured.related.iter().copied().collect();
    let all = pids(handover).into_iter().chain(measured.related.iter().map(|(pid, _)| *pid));
    for pid in all {
        let role = if Some(pid) == app {
            "app"
        } else if daemons.contains(&pid) {
            "daemon"
        } else if let Some(role) = related.get(&pid) {
            *role
        } else {
            "chat_page"
        };
        let (Some(before), Some(after)) = (measured.before.get(&pid), measured.after.get(&pid))
        else {
            rows.push(json!({ "pid": pid, "role": role, "gone": true }));
            continue;
        };
        let cpu_pct = if measured.wall_ns > 0 {
            round2(
                after.cpu_ns.saturating_sub(before.cpu_ns) as f64 * 100.0 / measured.wall_ns as f64,
            )
        } else {
            0.0
        };
        cpu_total += cpu_pct;
        memory_total += after.memory_bytes;
        let mut row = json!({
            "pid": pid,
            "role": role,
            "name": measured.names.get(&pid),
            "cpu_pct": cpu_pct,
            "memory_bytes": after.memory_bytes,
            "memory_change_bytes": after.memory_bytes as i64 - before.memory_bytes as i64,
        });
        let per_s = |a: Option<u64>, b: Option<u64>| match (a, b) {
            (Some(a), Some(b)) if measured.wall_ns > 0 => {
                json!(round2(b.saturating_sub(a) as f64 * 1e9 / measured.wall_ns as f64))
            }
            _ => Value::Null,
        };
        if let Some(fields) = row.as_object_mut() {
            fields.insert("wakeups_per_s".into(), per_s(before.wakeups, after.wakeups));
            fields.insert(
                "disk_write_bytes_per_s".into(),
                per_s(before.disk_written_bytes, after.disk_written_bytes),
            );
            if let Some(tabs) = chats_by_pid.get(&pid) {
                fields.insert("chats".into(), json!(tabs));
            }
        }
        rows.push(row);
    }
    rows.sort_by(|a, b| {
        let cpu = |row: &Value| row["cpu_pct"].as_f64().unwrap_or(-1.0);
        cpu(b).total_cmp(&cpu(a))
    });
    json!({
        "metric": if cfg!(target_os = "macos") { "phys_footprint" } else { "rss" },
        "cpu_pct_total": round2(cpu_total),
        "memory_bytes_total": memory_total,
        "rows": rows,
        "chats_without_process": no_process,
    })
}

fn num(value: &Value) -> String {
    match value.as_f64() {
        Some(n) if n.fract() == 0.0 => format!("{n:.0}"),
        Some(n) => format!("{n:.2}"),
        None => "-".into(),
    }
}

fn megabytes(value: &Value) -> String {
    value.as_f64().map_or("-".into(), |bytes| format!("{:.1} MB", bytes / 1_048_576.0))
}

/// The summary without `--json`. Key names stay English: they are the JSON keys.
pub(super) fn human(report: &Value) -> String {
    let messages = &crate::localization::catalog().app_control.perf_doctor;
    let mut out = String::new();
    let _ = writeln!(out, "{} ({}s)", messages.title, num(&report["seconds"]));
    let frames = &report["frames"];
    if frames["unavailable"] == true {
        let _ =
            writeln!(out, "  {}: {} {}", messages.frames, messages.unavailable, frames["error"]);
    } else {
        let _ = writeln!(
            out,
            "  {}: {} p50 {} ms p95 {} ms p99 {} ms max {} ms missed {}; main p95 {} ms over 8.3 ms {}",
            messages.frames,
            num(&frames["frames"]),
            num(&frames["p50_ms"]),
            num(&frames["p95_ms"]),
            num(&frames["p99_ms"]),
            num(&frames["max_ms"]),
            num(&frames["missed"]),
            num(&frames["main_p95_ms"]),
            num(&frames["main_over_8_3_ms"]),
        );
    }
    let input = &report["input"];
    if input["unavailable"] != true {
        let _ = writeln!(
            out,
            "  {}: {} keys, key to frame p50 {} ms p99 {} ms max {} ms",
            messages.input,
            num(&input["keys"]),
            num(&input["frame_p50_ms"]),
            num(&input["frame_p99_ms"]),
            num(&input["frame_max_ms"]),
        );
    }
    let stalls = &report["stalls"];
    if stalls["unavailable"] != true {
        let _ = writeln!(
            out,
            "  {}: {} stalls, {} long frames, {} frames over 8.3 ms, {} main wakes",
            messages.stalls,
            num(&stalls["count"]),
            num(&stalls["long_frames"]),
            num(&stalls["frames_over_8_3ms"]),
            num(&stalls["main_wakes"]),
        );
    }
    let layout = &report["layout"];
    if layout["unavailable"] != true {
        let _ = writeln!(out, "  {}:", messages.layout);
        for (key, counter) in layout["counters"].as_object().into_iter().flatten() {
            if counter["count"].as_u64().unwrap_or(0) > 0 {
                let _ = writeln!(
                    out,
                    "    {key} {} ({}/frame)",
                    num(&counter["count"]),
                    num(&counter["per_frame"])
                );
            }
        }
        if layout["pane_count_flips"].as_u64().unwrap_or(0) > 0 {
            let _ = writeln!(out, "    pane_count_flips {}", num(&layout["pane_count_flips"]));
        }
        if let Some(callers) = layout["top_callers"].as_array().filter(|c| !c.is_empty()) {
            let _ = writeln!(out, "  {}:", messages.top_callers);
            for caller in callers {
                let _ = writeln!(
                    out,
                    "    {:>6}  {:>4.0}%  {} {}",
                    num(&caller["count"]),
                    caller["share"].as_f64().unwrap_or(0.0) * 100.0,
                    caller["kind"].as_str().unwrap_or(""),
                    caller["site"].as_str().unwrap_or(""),
                );
            }
        }
    } else {
        let _ =
            writeln!(out, "  {}: {} {}", messages.layout, messages.unavailable, layout["error"]);
    }
    chats_human(&mut out, &report["chats"], messages);
    passes(&mut out, &report["passes"], messages);
    let processes = &report["processes"];
    if processes["unavailable"] != true {
        let _ = writeln!(
            out,
            "  {}: {}% CPU, {} ({})",
            messages.processes,
            num(&processes["cpu_pct_total"]),
            megabytes(&processes["memory_bytes_total"]),
            processes["metric"].as_str().unwrap_or(""),
        );
        for row in processes["rows"].as_array().into_iter().flatten() {
            if row["gone"] == true {
                let _ = writeln!(
                    out,
                    "    {:>7} {:<9} {}",
                    num(&row["pid"]),
                    row["role"].as_str().unwrap_or(""),
                    messages.gone
                );
                continue;
            }
            let chats = row["chats"]
                .as_array()
                .map(|tabs| tabs.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", "));
            let _ = writeln!(
                out,
                "    {:>7} {:<9} {:>6}% {:>10} {:>8} wakeups/s {:>10} written/s  {}{}",
                num(&row["pid"]),
                row["role"].as_str().unwrap_or(""),
                num(&row["cpu_pct"]),
                megabytes(&row["memory_bytes"]),
                num(&row["wakeups_per_s"]),
                megabytes(&row["disk_write_bytes_per_s"]),
                row["name"].as_str().unwrap_or(""),
                chats.map(|tabs| format!("  [{tabs}]")).unwrap_or_default(),
            );
        }
    }
    if report.pointer("/probes/left_on") == Some(&Value::Bool(true)) {
        let _ = writeln!(out, "  {}", messages.left_on);
    }
    if let Some(path) = report.pointer("/log/path").and_then(Value::as_str) {
        match report.pointer("/log/error").and_then(Value::as_str) {
            Some(error) => {
                let _ = writeln!(
                    out,
                    "  {}",
                    messages.log_failed.replace("{path}", path).replace("{error}", error)
                );
            }
            None => {
                let _ = writeln!(out, "  {}", messages.logged.replace("{path}", path));
            }
        }
    }
    out
}

fn fill(template: &str, pairs: &[(&str, String)]) -> String {
    pairs.iter().fold(template.to_owned(), |text, (name, value)| {
        text.replace(&format!("{{{name}}}"), value)
    })
}

/// The most re-rendered components the summary prints; `--json` has `--top` of them.
const COMPONENT_LINES: usize = 5;

/// The chat tabs' lines: one per tab (renders, layout shifts), then the components re-rendered most.
fn chats_human(out: &mut String, chats: &Value, messages: &crate::localization::PerfDoctorMessages) {
    if chats["unavailable"] == true {
        let _ = writeln!(out, "  {}: {} {}", messages.chats, messages.unavailable, chats["error"]);
        return;
    }
    if chats["none_open"] == true {
        let _ = writeln!(out, "  {}: {}", messages.chats, messages.no_chats);
        return;
    }
    let _ = writeln!(out, "  {} ({}s):", messages.chats, num(&chats["seconds"]));
    for tab in chats["tabs"].as_array().into_iter().flatten() {
        let name = tab["tab"].as_str().unwrap_or("");
        if !tab["error"].is_null() {
            let error = tab.pointer("/error/message").and_then(Value::as_str).map_or_else(
                || tab["error"].to_string(),
                str::to_owned,
            );
            let _ = writeln!(out, "    {name}: {} {error}", messages.unavailable);
            continue;
        }
        let renders = &tab["renders"];
        let shift = &tab["layout_shift"];
        let mut line = fill(
            messages.chat_row,
            &[
                ("tab", name.to_owned()),
                ("commits", num(&renders["commits"])),
                ("renders", num(&renders["renders"])),
                ("mounts", num(&renders["mounts"])),
                ("shifts", num(&shift["count"])),
                ("max", num(&shift["max_px"])),
            ],
        );
        if let Some(reason) = tab["unmeasured_reason"].as_str() {
            line.push_str(&fill(messages.chat_no_frames, &[("reason", reason.to_owned())]));
        }
        let _ = writeln!(out, "    {line}");
    }
    for tab in chats["skipped"].as_array().into_iter().flatten() {
        let why = match tab["skipped"].as_str() {
            Some("asleep") => messages.chat_asleep,
            _ => messages.chat_over_limit,
        };
        let _ = writeln!(out, "    {}: {why}", tab["tab"].as_str().unwrap_or(""));
    }
    let top = chats.pointer("/renders/top").and_then(Value::as_array);
    if let Some(top) = top.filter(|rows| !rows.is_empty()) {
        let _ = writeln!(out, "  {}:", messages.top_components);
        for row in top.iter().take(COMPONENT_LINES) {
            let _ = writeln!(
                out,
                "    {:>6} rerenders {:>4} mounts  {}",
                num(&row["rerenders"]),
                num(&row["mounts"]),
                row["component"].as_str().unwrap_or(""),
            );
        }
    }
}

/// `--record`'s lines: each pass's share of the window, then each stall over 100 ms with its first frames.
fn passes(out: &mut String, passes: &Value, messages: &crate::localization::PerfDoctorMessages) {
    const FRAMES_SHOWN: usize = 6;
    if passes.is_null() {
        return;
    }
    if passes["unavailable"] == true {
        let _ =
            writeln!(out, "  {}: {} {}", messages.passes, messages.unavailable, passes["error"]);
        return;
    }
    let _ = writeln!(out, "  {} ({} ms):", messages.passes, num(&passes["window_ms"]));
    for span in passes["spans"].as_array().into_iter().flatten() {
        let name = span["name"].as_str().unwrap_or("");
        let name = match span["detail"].as_str() {
            Some(detail) => format!("{name} {detail}"),
            None => name.to_owned(),
        };
        let _ = writeln!(
            out,
            "    {:>6}%  {:>9} ms  {:>6}x  max {:>7} ms  {name}",
            num(&span["share_pct"]),
            num(&span["total_ms"]),
            num(&span["count"]),
            num(&span["max_ms"]),
        );
    }
    let _ = writeln!(out, "  {}: {}", messages.recorded_stalls, num(&passes["stalls_over_100ms"]));
    for stall in passes["stalls"].as_array().into_iter().flatten() {
        let _ = writeln!(
            out,
            "    {} ms (cpu {} ms) {}",
            num(&stall["duration_ms"]),
            num(&stall["cpu_ms"]),
            stall["task"].as_str().or(stall["cause"].as_str()).unwrap_or(""),
        );
        for frame in stall["frames"].as_array().into_iter().flatten().take(FRAMES_SHOWN) {
            let _ = writeln!(out, "      {}", frame.as_str().unwrap_or(""));
        }
    }
}

#[cfg(test)]
#[path = "perf_doctor_tests.rs"]
mod tests;
