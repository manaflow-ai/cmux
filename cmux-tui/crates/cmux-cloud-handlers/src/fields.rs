//! The `action.run` result fields of the Cloud machine actions, from the facts
//! the app reads off its machine models and the Cloud API's answers.

use std::fmt::Write as _;

use serde::Deserialize;
#[cfg(test)]
use serde_json::json;
use serde_json::{Number, Value};

#[cfg(test)]
fn object(value: Value) -> Fields {
    match value {
        Value::Object(map) => map,
        _ => Fields::new(),
    }
}

use cmux_cloud_disk::{self as disk, DiskReport, DiskState, DiskView, Segment, SegmentKind};

use crate::Fields;
use crate::args::{BootstrapKind, NewMachine, create_size, size_note};
use crate::time;

#[inline]
fn target_string(machine_id: &str) -> String {
    let mut out = String::with_capacity("machine:".len() + machine_id.len());
    out.push_str("machine:");
    out.push_str(machine_id);
    out
}

#[inline]
fn f64_value(value: f64) -> Value {
    Number::from_f64(value).map_or(Value::Null, Value::Number)
}

fn disk_view_to_value(view: DiskView) -> Value {
    let DiskView { state, total_gb, used_gb, free_gb, segments, label, text } = view;
    let state_str = match state {
        DiskState::Allocated => "allocated",
        DiskState::Ok => "ok",
        DiskState::AlmostFull => "almost_full",
    };
    let mut map = Fields::new();
    map.insert("state".to_owned(), Value::String(state_str.to_owned()));
    map.insert("total_gb".to_owned(), f64_value(total_gb));
    if let Some(used) = used_gb {
        map.insert("used_gb".to_owned(), f64_value(used));
    }
    if let Some(free) = free_gb {
        map.insert("free_gb".to_owned(), f64_value(free));
    }
    let mut seg_values = Vec::with_capacity(segments.len());
    for seg in segments {
        let Segment { kind, bytes, gb, width } = seg;
        let kind_str = match kind {
            SegmentKind::System => "system",
            SegmentKind::Project => "project",
            SegmentKind::Caches => "caches",
            SegmentKind::Used => "used",
            SegmentKind::Free => "free",
        };
        let mut s = Fields::new();
        s.insert("kind".to_owned(), Value::String(kind_str.to_owned()));
        s.insert("bytes".to_owned(), Value::from(bytes));
        s.insert("gb".to_owned(), f64_value(gb));
        s.insert("width".to_owned(), Value::from(width));
        seg_values.push(Value::Object(s));
    }
    map.insert("segments".to_owned(), Value::Array(seg_values));
    map.insert("label".to_owned(), Value::String(label));
    map.insert("text".to_owned(), Value::String(text));
    Value::Object(map)
}

fn chat_disks_to_value(chats: &[disk::ChatDisk]) -> Value {
    let mut out = Vec::with_capacity(chats.len());
    for chat in chats {
        let disk::ChatDisk { id, bytes } = chat;
        let mut m = Fields::new();
        m.insert("id".to_owned(), Value::String(id.clone()));
        m.insert("bytes".to_owned(), Value::from(*bytes));
        out.push(Value::Object(m));
    }
    Value::Array(out)
}

fn disk_eviction_to_value(eviction: &disk::DiskEviction) -> Value {
    let disk::DiskEviction { at, freed_bytes, paths } = eviction;
    let mut m = Fields::new();
    m.insert("at".to_owned(), Value::from(*at));
    m.insert("freed_bytes".to_owned(), Value::from(*freed_bytes));
    let mut p = Vec::with_capacity(paths.len());
    for path in paths {
        p.push(Value::String(path.clone()));
    }
    m.insert("paths".to_owned(), Value::Array(p));
    Value::Object(m)
}

fn failure_value(f: &Failure) -> Value {
    let mut map = Fields::new();
    map.insert("code".to_owned(), Value::String(f.code.clone()));
    map.insert("message".to_owned(), Value::String(f.message.clone()));
    Value::Object(map)
}

/// A machine action's result: `extra`, then the machine's id and the `--target` that names it
/// in the next command (those two win over `extra`'s).
pub fn machine_fields(machine_id: &str, mut extra: Fields) -> Fields {
    extra.insert("machine_id".to_owned(), Value::String(machine_id.to_owned()));
    extra.insert("target".to_owned(), Value::String(target_string(machine_id)));
    extra
}

/// The `pending` answer of a kill that outlasted its wait.
pub fn deletion_pending(machine_id: &str) -> Fields {
    let mut fields = Fields::new();
    fields.insert("pending".to_owned(), Value::Bool(true));
    fields.insert("status".to_owned(), Value::String("deleting".to_owned()));
    machine_fields(machine_id, fields)
}

/// The `pending` answer of a terminal run that outlasted its wait: a paused machine says it resumes.
pub fn terminal_pending(machine_id: &str, paused: bool) -> Fields {
    let mut fields = Fields::new();
    fields.insert("machine_id".to_owned(), Value::String(machine_id.to_owned()));
    if paused {
        fields.insert("resuming".to_owned(), Value::Bool(true));
    }
    fields
}

/// A terminal tab's ids on the machine's daemon: `surface_id` and, from daemons that report
/// one, the durable `terminal_id`.
pub fn terminal_fields(surface: &str, terminal: Option<&str>) -> Fields {
    let mut fields = Fields::new();
    fields.insert("surface_id".to_owned(), Value::String(surface.to_owned()));
    if let Some(terminal) = terminal {
        fields.insert("terminal_id".to_owned(), Value::String(terminal.to_owned()));
    }
    fields
}

/// The facts of a machine the server returned.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Machine {
    pub id: String,
    pub title: String,
    /// The record's status as the app shows it (`effectiveStatus`).
    pub status: String,
    pub display_name: Option<String>,
    pub size_name: Option<String>,
    pub cpu: Option<i64>,
    pub memory_mb: Option<i64>,
    pub idle_pause_minutes: Option<i64>,
    pub ipv4: Option<String>,
    pub ipv6: Option<String>,
    /// When the server made it, unix seconds (its record's `created_at`).
    pub created_at: Option<f64>,
}

/// How long before the request a returned machine may have been made and still be the
/// request's own: the server's and this Mac's clocks and the create's own trip differ by
/// seconds. A machine made minutes before was not booted for this request.
pub const REUSE_SLACK_SECONDS: f64 = 60.0;

/// A created machine's answer: its id, title, status, target and, once open, its workspace.
pub fn created_machine(machine: &Machine, workspace_id: Option<&str>) -> Fields {
    let mut fields = Fields::new();
    fields.insert("machine_id".to_owned(), Value::String(machine.id.clone()));
    fields.insert("title".to_owned(), Value::String(machine.title.clone()));
    fields.insert("status".to_owned(), Value::String(machine.status.clone()));
    fields.insert("target".to_owned(), Value::String(target_string(&machine.id)));
    if let Some(workspace) = workspace_id {
        fields.insert("workspace_id".to_owned(), Value::String(workspace.to_owned()));
    }
    fields
}

/// The machine's `created_at` and, when the request's time is known, `reused`: whether the
/// server answered a machine it made before this request (a warm spare it handed out, a same-key
/// replay) instead of one it booted for it. A `cmux vm new` that got an older machine says so
/// (2026-11-25: a `vm new --json` answered a VM made 7 minutes earlier as if it were new).
pub fn note_reuse(fields: &mut Fields, machine: &Machine, asked_at: Option<f64>) {
    let Some(created) = machine.created_at.filter(|seconds| seconds.is_finite()) else { return };
    fields.insert("created_at".to_owned(), Value::String(time::iso8601(created)));
    if let Some(asked) = asked_at.filter(|seconds| seconds.is_finite()) {
        fields.insert("reused".to_owned(), Value::Bool(created < asked - REUSE_SLACK_SECONDS));
    }
}

/// The request's facts next to the machine's. `persistent` is what the server stored, not what
/// was asked (`persistent_requested`); a `pending` answer, with no machine yet, has no `persistent`.
pub fn new_machine(request: &NewMachine, machine: Option<&Machine>) -> Fields {
    let mut fields = Fields::new();
    fields.insert("persistent_requested".to_owned(), Value::Bool(request.persistent));
    if let Some(name) = machine.and_then(|m| m.display_name.as_deref()).or(request.name.as_deref())
    {
        fields.insert("name".to_owned(), Value::String(name.to_owned()));
    }
    let asked = request
        .size
        .as_deref()
        .and_then(|size| create_size(size).map(|(cpu, memory)| (size, cpu, memory)));
    if let Some(size) =
        asked.map(|(size, ..)| size).or_else(|| machine.and_then(|m| m.size_name.as_deref()))
    {
        fields.insert("size".to_owned(), Value::String(size.to_owned()));
    }
    if let Some(cpu) = machine.and_then(|m| m.cpu).or(asked.map(|(_, cpu, _)| cpu)) {
        fields.insert("cpu".to_owned(), Value::from(cpu));
    }
    if let Some(memory) = machine.and_then(|m| m.memory_mb).or(asked.map(|(.., memory)| memory)) {
        fields.insert("memory_mb".to_owned(), Value::from(memory));
    }
    // From the size itself, so a request the app read back (no `size_note`) still says it.
    let note = request.size_note.clone().or_else(|| request.size.as_deref().and_then(size_note));
    if let Some(note) = note {
        fields.insert("size_note".to_owned(), Value::String(note));
    }
    if let Some(machine) = machine {
        fields.insert("persistent".to_owned(), Value::Bool(machine.idle_pause_minutes == Some(0)));
        if let Some(minutes) = machine.idle_pause_minutes {
            fields.insert("idle_pause_minutes".to_owned(), Value::from(minutes));
        }
        if let Some(address) = machine.ipv4.as_deref().or(machine.ipv6.as_deref()) {
            fields.insert("address".to_owned(), Value::String(address.to_owned()));
        }
    }
    fields
}

/// What is left to make a lane machine a fleet host: the registry entries leo-workspace keeps
/// (`tools/lane-vm-enroll`). A persistent machine the server still pauses says how to finish.
pub fn enrollment(request: &NewMachine, machine: &Machine) -> Fields {
    let needs_idle = request.persistent && machine.idle_pause_minutes != Some(0);
    let mut pending = Vec::with_capacity(if needs_idle { 2 } else { 1 });
    if needs_idle {
        // The create and the PUT after it both left the default: say how to finish.
        pending.push(Value::String(format!(
            "idle-pause: cmux cloud set-idle-pause --target machine:{} --minutes off",
            machine.id
        )));
    }
    pending.push(Value::String("fleet-registry".to_owned()));
    let mut answer = Fields::new();
    answer.insert("done".to_owned(), Value::Array(Vec::new()));
    answer.insert("pending".to_owned(), Value::Array(pending));
    if let (BootstrapKind::Lane, Some(_), Some(name)) =
        (request.bootstrap_kind, &request.bootstrap_path, &request.name)
    {
        let mut cmd = String::with_capacity(64 + name.len() + machine.id.len());
        let _ = write!(cmd, "tools/lane-vm-enroll {name} {}", machine.id);
        if let Some(ip) = &machine.ipv4 {
            let _ = write!(cmd, " --address {ip}");
        }
        cmd.push_str(" --apply");
        answer.insert("registry_command".to_owned(), Value::String(cmd));
    }
    answer
}

/// How a bootstrap or machine-config start went, and where it writes.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Outcome {
    pub status: String,
    pub reason: Option<String>,
    pub status_file: String,
    pub log: String,
}

fn check_command(machine_id: &str, status_file: &str) -> String {
    let mut out = String::with_capacity(42 + machine_id.len() + status_file.len());
    out.push_str("cmux cloud file-read --target machine:");
    out.push_str(machine_id);
    out.push_str(" --path ");
    out.push_str(status_file);
    out
}

/// The `machine_config` answer of a start: its status and how to read it.
pub fn machine_config(outcome: &Outcome, machine_id: &str) -> Value {
    let mut answer = Fields::new();
    answer.insert("status".to_owned(), Value::String(outcome.status.clone()));
    answer.insert("status_file".to_owned(), Value::String(outcome.status_file.clone()));
    answer.insert("log".to_owned(), Value::String(outcome.log.clone()));
    answer
        .insert("check".to_owned(), Value::String(check_command(machine_id, &outcome.status_file)));
    if let Some(reason) = &outcome.reason {
        answer.insert("reason".to_owned(), Value::String(reason.clone()));
    }
    Value::Object(answer)
}

/// What a `cloud new-machine` with options made.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Created {
    pub machine: Machine,
    pub workspace_id: Option<String>,
    /// The bootstrap's kind (`plain`, `lane`) when a script went with the machine, and how it went.
    pub script_kind: Option<String>,
    pub bootstrap: Option<Outcome>,
    /// The machine config's start (answered only when the request asked for one).
    pub machine_config: Option<Outcome>,
    /// When the request was made, unix seconds: whether the machine is `reused` ([`note_reuse`]).
    pub asked_at: Option<f64>,
}

/// The answer of a `cloud new-machine` with options: the machine's facts, the request's,
/// `bootstrap`, `repo` (the request's), `machine_config` (when the request asked for one) and
/// `enrollment`.
pub fn created(request: &NewMachine, made: &Created) -> Fields {
    let mut fields = created_machine(&made.machine, made.workspace_id.as_deref());
    note_reuse(&mut fields, &made.machine, made.asked_at);
    fields.extend(new_machine(request, Some(&made.machine)));
    let mut bootstrap = Fields::new();
    if let (Some(kind), Some(outcome)) = (&made.script_kind, &made.bootstrap) {
        bootstrap.insert("status".to_owned(), Value::String(outcome.status.clone()));
        bootstrap.insert("kind".to_owned(), Value::String(kind.clone()));
        bootstrap.insert("log".to_owned(), Value::String(outcome.log.clone()));
        bootstrap.insert("status_file".to_owned(), Value::String(outcome.status_file.clone()));
        bootstrap.insert(
            "check".to_owned(),
            Value::String(check_command(&made.machine.id, &outcome.status_file)),
        );
        if let Some(reason) = &outcome.reason {
            bootstrap.insert("reason".to_owned(), Value::String(reason.clone()));
        }
    } else {
        bootstrap.insert("status".to_owned(), Value::String("none".to_owned()));
    }
    if let Some(repo) = &request.repo {
        // The clone runs in the bootstrap; its result lands later in the status file's `repo`,
        // which `check` reads.
        let check =
            bootstrap.get("check").cloned().unwrap_or_else(|| Value::String("none".to_owned()));
        let mut dir = String::with_capacity(2 + repo.directory.len());
        dir.push_str("~/");
        dir.push_str(&repo.directory);
        let mut repo_map = Fields::new();
        repo_map.insert("spec".to_owned(), Value::String(repo.spec.clone()));
        repo_map.insert("url".to_owned(), Value::String(repo.url.clone()));
        repo_map.insert("dir".to_owned(), Value::String(dir));
        repo_map.insert("check".to_owned(), check);
        fields.insert("repo".to_owned(), Value::Object(repo_map));
    }
    fields.insert("bootstrap".to_owned(), Value::Object(bootstrap));
    if let (Some(_), Some(outcome)) = (&request.machine_config_path, &made.machine_config) {
        fields.insert("machine_config".to_owned(), machine_config(outcome, &made.machine.id));
    }
    fields.insert("enrollment".to_owned(), Value::Object(enrollment(request, &made.machine)));
    fields
}

/// `template-<first 12 of the id>-<unix seconds>`, the old CLI's name.
pub fn template_name(machine_id: &str, unix: i64) -> String {
    let end = machine_id.char_indices().nth(12).map_or(machine_id.len(), |(i, _)| i);
    let prefix = machine_id.get(..end).unwrap_or(machine_id);
    let mut out = String::with_capacity("template-".len() + prefix.len() + 21);
    let _ = write!(out, "template-{prefix}-{unix}");
    out
}

/// The handoff text, with the CLI verbs that open a terminal on the machine and report on it.
pub fn handoff(title: &str, id: &str, provider: &str, status: &str) -> String {
    let provider = if provider.is_empty() { "?" } else { provider };
    let mut out =
        String::with_capacity(112 + title.len() + id.len() * 3 + provider.len() + status.len());
    let _ = write!(
        out,
        "{title} ({id})\nprovider: {provider}\nstatus: {status}\nattach: cmux cloud new-terminal-on-machine --target machine:{id}\ninspect: cmux cloud machine-status --target machine:{id}"
    );
    out
}

/// The facts `cloud machine-status` reports.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Status {
    pub machine_id: String,
    pub title: String,
    pub status: String,
    pub state: String,
    pub cpus: Option<i64>,
    pub cpu_percent: Option<f64>,
    pub memory_used_mb: Option<f64>,
    pub memory_total_mb: Option<f64>,
    pub disk_used_mb: Option<f64>,
    pub disk_total_mb: Option<f64>,
    /// The guest's free and its split of the used (RFD 0068 disk bar), MiB;
    /// an older guest reports none.
    pub disk_free_mb: Option<f64>,
    pub disk_system_mb: Option<f64>,
    pub disk_project_mb: Option<f64>,
    pub disk_caches_mb: Option<f64>,
    /// The machine record's disk report (its `disk_health`, cmux-cloud-machine `Machine.disk`);
    /// read before the MiB facts above.
    pub disk: Option<DiskReport>,
    /// Each chat's bytes on the disk, largest first (`Machine.disk_chats`).
    pub disk_chats: Vec<disk::ChatDisk>,
    /// What the guest cleared the last time its disk ran low (`Machine.disk_evicted`).
    pub disk_evicted: Option<disk::DiskEviction>,
    pub ipv4: Option<String>,
    pub desktop: bool,
    pub cost: Option<Cost>,
    pub idle_pause: Option<IdlePause>,
    pub failure: Option<Failure>,
}

/// The machine's cost, from server facts: the rate, since when it runs (unix seconds) and what
/// that cost so far; `usage` is the app's own line for it.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Cost {
    pub hourly_rate_usd: Option<f64>,
    pub running_since: Option<f64>,
    pub estimated_cost_usd: Option<f64>,
    pub usage: Option<String>,
}

/// The server's idle cron diagnostics.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct IdlePause {
    pub minutes: i64,
    pub last_checked_at: Option<i64>,
    pub idle_since: Option<i64>,
    pub last_api_activity_at: Option<i64>,
    pub private_address_known: bool,
    pub last_decision: Option<Decision>,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Decision {
    pub at: i64,
    pub outcome: String,
    pub reason: String,
    /// The cron run that decided, nested as the server's record has it.
    pub run: Run,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Run {
    pub checked: i64,
    pub elapsed_ms: i64,
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
pub struct Failure {
    pub code: String,
    pub message: String,
}

/// The cost as fields: `hourly_rate_usd`, `running_since` (ISO 8601) and `estimated_cost_usd`
/// (to four places). A paused machine has no `running_since` or estimate.
pub fn cost_fields(cost: &Cost) -> Fields {
    let mut fields = Fields::new();
    insert_cost_fields(&mut fields, cost);
    fields
}

fn insert_cost_fields(fields: &mut Fields, cost: &Cost) {
    if let Some(rate) = cost.hourly_rate_usd {
        fields.insert("hourly_rate_usd".to_owned(), f64_value(rate));
    }
    if let Some(since) = cost.running_since {
        fields.insert("running_since".to_owned(), Value::String(time::iso8601(since)));
    }
    if let Some(spent) = cost.estimated_cost_usd {
        fields.insert(
            "estimated_cost_usd".to_owned(),
            f64_value((spent * 10_000.0).round() / 10_000.0),
        );
    }
}

/// The idle cron diagnostics, nested as the server's record has them, in snake case.
pub fn idle_pause_fields(idle: &IdlePause) -> Fields {
    let decision = idle.last_decision.as_ref().map_or(Value::Null, |d| {
        let mut run = Fields::new();
        run.insert("checked".to_owned(), Value::from(d.run.checked));
        run.insert("elapsed_ms".to_owned(), Value::from(d.run.elapsed_ms));
        let mut dm = Fields::new();
        dm.insert("at".to_owned(), Value::from(d.at));
        dm.insert("outcome".to_owned(), Value::String(d.outcome.clone()));
        dm.insert("reason".to_owned(), Value::String(d.reason.clone()));
        dm.insert("run".to_owned(), Value::Object(run));
        Value::Object(dm)
    });
    let mut fields = Fields::new();
    fields.insert("minutes".to_owned(), Value::from(idle.minutes));
    fields.insert(
        "last_checked_at".to_owned(),
        idle.last_checked_at.map_or(Value::Null, Value::from),
    );
    fields.insert("idle_since".to_owned(), idle.idle_since.map_or(Value::Null, Value::from));
    fields.insert(
        "last_api_activity_at".to_owned(),
        idle.last_api_activity_at.map_or(Value::Null, Value::from),
    );
    fields.insert("private_address_known".to_owned(), Value::Bool(idle.private_address_known));
    fields.insert("last_decision".to_owned(), decision);
    fields
}

/// `cloud machine-status`'s fields.
pub fn status_fields(status: &Status) -> Fields {
    let mut fields = Fields::new();
    fields.insert("machine_id".to_owned(), Value::String(status.machine_id.clone()));
    fields.insert("title".to_owned(), Value::String(status.title.clone()));
    fields.insert("state".to_owned(), Value::String(status.state.clone()));
    fields.insert("status".to_owned(), Value::String(status.status.clone()));
    if let Some(v) = status.cpus {
        fields.insert("cpus".to_owned(), Value::from(v));
    }
    if let Some(v) = status.cpu_percent {
        fields.insert("cpu_percent".to_owned(), f64_value(v));
    }
    if let Some(v) = status.memory_used_mb {
        fields.insert("memory_used_mb".to_owned(), f64_value(v));
    }
    if let Some(v) = status.memory_total_mb {
        fields.insert("memory_total_mb".to_owned(), f64_value(v));
    }
    if let Some(v) = status.disk_used_mb {
        fields.insert("disk_used_mb".to_owned(), f64_value(v));
    }
    if let Some(v) = status.disk_total_mb {
        fields.insert("disk_total_mb".to_owned(), f64_value(v));
    }
    if let Some(view) = status.disk() {
        fields.insert("disk".to_owned(), disk_view_to_value(view));
    }
    if !status.disk_chats.is_empty() {
        fields.insert("disk_chats".to_owned(), chat_disks_to_value(&status.disk_chats));
    }
    if let Some(e) = &status.disk_evicted {
        fields.insert("disk_evicted".to_owned(), disk_eviction_to_value(e));
    }
    if let Some(ip) = &status.ipv4 {
        fields.insert("address".to_owned(), Value::String(ip.clone()));
    }
    fields.insert("desktop".to_owned(), Value::Bool(status.desktop));
    if let Some(cost) = &status.cost {
        insert_cost_fields(&mut fields, cost);
    }
    if let Some(idle) = &status.idle_pause {
        fields.insert("idle_pause".to_owned(), Value::Object(idle_pause_fields(idle)));
    }
    if let Some(failure) = &status.failure {
        fields.insert("error".to_owned(), failure_value(failure));
    }
    fields
}

fn write_opt_i64(out: &mut String, value: Option<i64>) {
    match value {
        Some(v) => {
            let _ = write!(out, "{v}");
        }
        None => out.push_str("null"),
    }
}

fn write_disk_lines_into(out: &mut String, disk: &DiskView) {
    let _ = write!(out, "\ndisk: {}", disk.label);
    if disk.state == DiskState::AlmostFull {
        out.push_str(", almost full");
    }
    let split_count = disk.segments.iter().filter(|s| s.kind != SegmentKind::Used).count();
    if split_count > 1 {
        out.push_str("\ndisk split: ");
        let mut first = true;
        for s in &disk.segments {
            if s.kind == SegmentKind::Used {
                continue;
            }
            if !first {
                out.push_str(", ");
            }
            first = false;
            let name = match s.kind {
                SegmentKind::System => "system",
                SegmentKind::Project => "project",
                SegmentKind::Caches => "caches",
                SegmentKind::Used => "used",
                SegmentKind::Free => "free",
            };
            let _ = write!(out, "{name} {}", disk::number(s.gb));
        }
        out.push_str(" GB");
    }
}

fn write_disk_chat_lines_into(
    out: &mut String,
    chats: &[disk::ChatDisk],
    evicted: Option<&disk::DiskEviction>,
) {
    if !chats.is_empty() {
        out.push_str("\ndisk chats: ");
        for (i, c) in chats.iter().take(DISK_CHATS_SHOWN).enumerate() {
            if i > 0 {
                out.push_str(", ");
            }
            let _ = write!(out, "{} {}", c.id, disk::number(disk::gb(c.bytes)));
        }
        out.push_str(" GB");
        let more = chats.len().saturating_sub(DISK_CHATS_SHOWN);
        if more > 0 {
            let _ = write!(out, ", {more} more");
        }
    }
    if let Some(e) = evicted {
        let _ = write!(
            out,
            "\ndisk cleared: {} GB of caches and idle build output at {}",
            disk::number(disk::gb(e.freed_bytes)),
            e.at
        );
    }
}

/// `cloud machine-status`'s text.
pub fn describe(status: &Status) -> String {
    let mut out = String::with_capacity(256);
    let _ = write!(
        out,
        "{} ({})\nstate: {}, status: {}",
        status.title, status.machine_id, status.state, status.status
    );
    if let Some(failure) = &status.failure {
        let _ = write!(out, "\nerror: {}: {}", failure.code, failure.message);
    }
    if let Some(cpus) = status.cpus {
        let _ = write!(out, "\ncpus: {cpus}");
        if let Some(p) = status.cpu_percent {
            let _ = write!(out, ", {p:.0}%");
        }
    }
    if let (Some(used), Some(total)) = (status.memory_used_mb, status.memory_total_mb) {
        let _ = write!(out, "\nmemory: {used:.0} / {total:.0} MB");
    }
    if let Some(disk) = status.disk() {
        write_disk_lines_into(&mut out, &disk);
    }
    write_disk_chat_lines_into(&mut out, &status.disk_chats, status.disk_evicted.as_ref());
    if let Some(address) = &status.ipv4 {
        let _ = write!(out, "\naddress: {address}");
    }
    if let Some(usage) = status.cost.as_ref().and_then(|cost| cost.usage.as_deref()) {
        out.push('\n');
        out.push_str(usage);
    }
    if let Some(idle) = &status.idle_pause {
        let _ = write!(out, "\nidle pause: {} minutes", idle.minutes);
        out.push_str("\nidle pause last checked: ");
        write_opt_i64(&mut out, idle.last_checked_at);
        out.push_str("\nidle pause idle since: ");
        write_opt_i64(&mut out, idle.idle_since);
        out.push_str("\nidle pause last API activity: ");
        write_opt_i64(&mut out, idle.last_api_activity_at);
        let _ = write!(out, "\nidle pause private address known: {}", idle.private_address_known);
        match &idle.last_decision {
            Some(d) => {
                let _ = write!(
                    out,
                    "\nidle pause decision: {} ({}) at {}; run checked={}, elapsed_ms={}",
                    d.outcome, d.reason, d.at, d.run.checked, d.run.elapsed_ms
                );
            }
            None => out.push_str("\nidle pause decision: null"),
        }
    }
    out
}

impl Status {
    /// The disk bar: used over the disk's size, split when the guest splits it.
    pub fn disk(&self) -> Option<DiskView> {
        let report = record_or_stats(self.disk, || {
            DiskReport::from_mib(self.disk_total_mb, self.disk_used_mb, self.disk_free_mb)
                .with_split_mib(self.disk_system_mb, self.disk_project_mb, self.disk_caches_mb)
        });
        disk::view(None, &report)
    }
}

/// The record's disk report when it carries sizes (a total or a used), else the
/// per-call stats: one sample's numbers, never a mix of two, and a partial record
/// (a split alone) never hides the stats.
fn record_or_stats(record: Option<DiskReport>, stats: impl FnOnce() -> DiskReport) -> DiskReport {
    record.filter(|r| r.total_bytes.is_some() || r.used_bytes.is_some()).unwrap_or_else(stats)
}

/// The disk bar as `machine-status` prints it: "disk: 13.2 / 20 GB", then the
/// split when the guest reports one, and "almost full" under 4 GiB or 15% free.
pub fn disk_lines(disk: &DiskView) -> Vec<String> {
    let mut first = String::with_capacity(20 + disk.label.len());
    first.push_str("disk: ");
    first.push_str(&disk.label);
    if disk.state == DiskState::AlmostFull {
        first.push_str(", almost full");
    }
    let split_count = disk.segments.iter().filter(|s| s.kind != SegmentKind::Used).count();
    let mut lines = Vec::with_capacity(if split_count > 1 { 2 } else { 1 });
    lines.push(first);
    if split_count > 1 {
        let mut line = String::with_capacity(24 + split_count * 14);
        line.push_str("disk split: ");
        let mut first_seg = true;
        for s in &disk.segments {
            if s.kind == SegmentKind::Used {
                continue;
            }
            if !first_seg {
                line.push_str(", ");
            }
            first_seg = false;
            let name = match s.kind {
                SegmentKind::System => "system",
                SegmentKind::Project => "project",
                SegmentKind::Caches => "caches",
                SegmentKind::Used => "used",
                SegmentKind::Free => "free",
            };
            let _ = write!(line, "{name} {}", disk::number(s.gb));
        }
        line.push_str(" GB");
        lines.push(line);
    }
    lines
}

/// How many chats `machine-status` names on its disk line, largest first.
pub const DISK_CHATS_SHOWN: usize = 3;

/// The chats filling the disk ("disk chats: c-1 4.2, c-2 1.1 GB, 12 more") and the guest's last
/// eviction ("disk cleared: 3.1 GB of caches and idle build output at 1700000000000").
pub fn disk_chat_lines(
    chats: &[disk::ChatDisk],
    evicted: Option<&disk::DiskEviction>,
) -> Vec<String> {
    let cap = usize::from(!chats.is_empty()) + usize::from(evicted.is_some());
    let mut lines = Vec::with_capacity(cap);
    if !chats.is_empty() {
        let mut line = String::with_capacity(64);
        line.push_str("disk chats: ");
        for (i, c) in chats.iter().take(DISK_CHATS_SHOWN).enumerate() {
            if i > 0 {
                line.push_str(", ");
            }
            let _ = write!(line, "{} {}", c.id, disk::number(disk::gb(c.bytes)));
        }
        line.push_str(" GB");
        let more = chats.len().saturating_sub(DISK_CHATS_SHOWN);
        if more > 0 {
            let _ = write!(line, ", {more} more");
        }
        lines.push(line);
    }
    if let Some(e) = evicted {
        lines.push(format!(
            "disk cleared: {} GB of caches and idle build output at {}",
            disk::number(disk::gb(e.freed_bytes)),
            e.at
        ));
    }
    lines
}

/// One machine of `cloud list-machines`.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Listed {
    pub machine_id: String,
    pub title: String,
    pub status: String,
    /// Whether the app's link to the machine's daemon holds now (CloudMachineSession `linkHeld`): a running machine
    /// that is linked is coming up, one that is not may be the 11-17 hang (running, never on the relay).
    pub linked: Option<bool>,
    pub created_by: Option<String>,
    /// Unix seconds.
    pub created_at: Option<f64>,
    /// The machine's last API activity (its idle-pause record's `lastApiActivityAt`), epoch ms.
    pub last_api_activity_at: Option<f64>,
    /// When it last started running, unix seconds; none while paused.
    pub running_since: Option<f64>,
    /// When the provider reported it running (its record's `running_since`), unix seconds: the row's
    /// `running_since_ms`, and nothing else's input.
    pub provider_running_since: Option<f64>,
    pub failure: Option<Failure>,
    /// A create the server is still retrying: its last provider error (`message` is the shown
    /// text, naming the failed tries); none once it binds or fails.
    pub pending_error: Option<Failure>,
    /// The machine's disk size (its record's `size.disk_mb`) and the guest's
    /// last report of it, MiB: the row's `disk` bar. All optional: a row
    /// without them has no `disk`, one with the size alone the size alone.
    pub disk_allocated_mb: Option<f64>,
    pub disk_total_mb: Option<f64>,
    pub disk_used_mb: Option<f64>,
    pub disk_free_mb: Option<f64>,
    pub disk_system_mb: Option<f64>,
    pub disk_project_mb: Option<f64>,
    pub disk_caches_mb: Option<f64>,
    /// The machine record's disk report (`Machine.disk`); read before the MiB facts above.
    pub disk: Option<DiskReport>,
}

impl Listed {
    /// When the machine was last used, unix seconds: its last API activity, else when it last
    /// started running (the order cmux-cloud-machine's `cap` gives a person's busy machines).
    fn last_active_at(&self) -> Option<f64> {
        self.last_api_activity_at.map(|ms| ms / 1000.0).or(self.running_since)
    }

    /// The row's disk bar ([`disk::view`]), none when nothing says how big the disk is.
    pub fn disk(&self) -> Option<DiskView> {
        let report = record_or_stats(self.disk, || {
            DiskReport::from_mib(self.disk_total_mb, self.disk_used_mb, self.disk_free_mb)
                .with_split_mib(self.disk_system_mb, self.disk_project_mb, self.disk_caches_mb)
        });
        disk::view(disk::mib(self.disk_allocated_mb), &report)
    }
}

/// One create still on its way: its id, the name it asked for, and its failure if it failed.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Creating {
    pub creation_id: String,
    pub name: Option<String>,
    pub failed: Option<String>,
}

/// What the app's machine list holds.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MachineList {
    /// The store holds a list the server answered for the signed-in user and team.
    pub loaded: bool,
    pub team: bool,
    pub signed_in: bool,
    /// The signed-in person's platform user id (`user_…`), the id a machine's `created_by` names.
    pub user: Option<String>,
    pub machines: Vec<Listed>,
    pub creating: Vec<Creating>,
}

/// `cloud list-machines`' result: `loaded`, `machines`, `count`, `creating` and `account`.
/// Before the store is loaded the answer has no machines: a caller never reads "not loaded
/// yet" as "none" and creates a second one.
#[allow(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "provider_running_since is filtered to finite non-negative epoch seconds"
)]
pub fn machine_list(list: &MachineList) -> Fields {
    let owner = if list.team { "team" } else { "personal" };
    let mut machines = Vec::with_capacity(if list.loaded { list.machines.len() } else { 0 });
    if list.loaded {
        for m in &list.machines {
            let mut obj = Fields::new();
            obj.insert("machine_id".to_owned(), Value::String(m.machine_id.clone()));
            obj.insert("target".to_owned(), Value::String(target_string(&m.machine_id)));
            obj.insert("title".to_owned(), Value::String(m.title.clone()));
            obj.insert("status".to_owned(), Value::String(m.status.clone()));
            obj.insert("owner".to_owned(), Value::String(owner.to_owned()));
            obj.insert(
                "created_by".to_owned(),
                m.created_by.as_ref().map_or(Value::Null, |u| Value::String(u.clone())),
            );
            obj.insert(
                "created_at".to_owned(),
                m.created_at.map_or(Value::Null, |t| Value::String(time::iso8601(t))),
            );
            obj.insert(
                "last_active_at".to_owned(),
                m.last_active_at().map_or(Value::Null, |t| Value::String(time::iso8601(t))),
            );
            obj.insert("error".to_owned(), m.failure.as_ref().map_or(Value::Null, failure_value));
            if let Some(linked) = m.linked {
                obj.insert("linked".to_owned(), Value::Bool(linked));
            }
            // When the provider said it runs, epoch ms: a record that exists is not yet a machine that
            // runs, and a start's stages tell the two apart (`cmux chat --timings`, start_stages.rs).
            if let Some(since) =
                m.provider_running_since.filter(|seconds| seconds.is_finite() && *seconds >= 0.0)
            {
                obj.insert(
                    "running_since_ms".to_owned(),
                    Value::from((since * 1000.0).round() as u64),
                );
            }
            if let Some(f) = &m.pending_error {
                obj.insert("pending_error".to_owned(), failure_value(f));
            }
            if let Some(view) = m.disk() {
                obj.insert("disk".to_owned(), disk_view_to_value(view));
            }
            machines.push(Value::Object(obj));
        }
    }
    let mut creating = Vec::with_capacity(list.creating.len());
    for c in &list.creating {
        let mut row = Fields::new();
        row.insert("creation_id".to_owned(), Value::String(c.creation_id.clone()));
        row.insert(
            "name".to_owned(),
            c.name.as_ref().map_or(Value::Null, |n| Value::String(n.clone())),
        );
        if let Some(reason) = &c.failed {
            row.insert("status".to_owned(), Value::String("failed".to_owned()));
            row.insert("reason".to_owned(), Value::String(reason.clone()));
        } else {
            row.insert("status".to_owned(), Value::String("creating".to_owned()));
        }
        creating.push(Value::Object(row));
    }
    let mut account = Fields::new();
    account.insert("signed_in".to_owned(), Value::Bool(list.signed_in));
    account.insert(
        "user".to_owned(),
        list.user.as_ref().map_or(Value::Null, |u| Value::String(u.clone())),
    );
    let count = machines.len();
    let mut out = Fields::new();
    out.insert("loaded".to_owned(), Value::Bool(list.loaded));
    out.insert("count".to_owned(), Value::from(count));
    out.insert("machines".to_owned(), Value::Array(machines));
    out.insert("creating".to_owned(), Value::Array(creating));
    out.insert("account".to_owned(), Value::Object(account));
    out
}

#[cfg(test)]
#[path = "fields/tests.rs"]
mod tests;
