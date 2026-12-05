//! The `action.run` result fields of the Cloud machine actions, from the facts
//! the app reads off its machine models and the Cloud API's answers.

use serde::Deserialize;
use serde_json::{Value, json};

use cmux_cloud_disk::{self as disk, DiskReport, DiskState, DiskView, SegmentKind};

use crate::Fields;
use crate::args::{BootstrapKind, NewMachine, create_size, size_note};
use crate::time;

fn object(value: Value) -> Fields {
    match value {
        Value::Object(map) => map,
        _ => Fields::new(),
    }
}

/// A machine action's result: `extra`, then the machine's id and the `--target` that names it
/// in the next command (those two win over `extra`'s).
pub fn machine_fields(machine_id: &str, mut extra: Fields) -> Fields {
    extra.insert("machine_id".into(), json!(machine_id));
    extra.insert("target".into(), json!(format!("machine:{machine_id}")));
    extra
}

/// The `pending` answer of a kill that outlasted its wait.
pub fn deletion_pending(machine_id: &str) -> Fields {
    machine_fields(machine_id, object(json!({"pending": true, "status": "deleting"})))
}

/// The answer of a kill that returned inside its wait: `cloud.machine.delete` answers
/// `{deleted: true}` (and its tombstone does for 30 days), so the machine is gone, not pending.
pub fn deleted(machine_id: &str) -> Fields {
    machine_fields(machine_id, object(json!({"deleted": true, "status": "deleted"})))
}

/// The `pending` answer of a terminal run that outlasted its wait: a paused machine says it resumes.
pub fn terminal_pending(machine_id: &str, paused: bool) -> Fields {
    let mut fields = object(json!({"machine_id": machine_id}));
    if paused {
        fields.insert("resuming".into(), json!(true));
    }
    fields
}

/// A terminal tab's ids on the machine's daemon: `surface_id` and, from daemons that report
/// one, the durable `terminal_id`.
pub fn terminal_fields(surface: &str, terminal: Option<&str>) -> Fields {
    let mut fields = object(json!({"surface_id": surface}));
    if let Some(terminal) = terminal {
        fields.insert("terminal_id".into(), json!(terminal));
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
    let mut fields = object(json!({
        "machine_id": machine.id, "title": machine.title, "status": machine.status,
        "target": format!("machine:{}", machine.id),
    }));
    if let Some(workspace) = workspace_id {
        fields.insert("workspace_id".into(), json!(workspace));
    }
    fields
}

/// The machine's `created_at` and, when the request's time is known, `reused`: whether the
/// server answered a machine it made before this request (a warm spare it handed out, a same-key
/// replay) instead of one it booted for it. A `cmux vm new` that got an older machine says so
/// (2026-11-25: a `vm new --json` answered a VM made 7 minutes earlier as if it were new).
pub fn note_reuse(fields: &mut Fields, machine: &Machine, asked_at: Option<f64>) {
    let Some(created) = machine.created_at.filter(|seconds| seconds.is_finite()) else { return };
    fields.insert("created_at".into(), json!(time::iso8601(created)));
    if let Some(asked) = asked_at.filter(|seconds| seconds.is_finite()) {
        fields.insert("reused".into(), json!(created < asked - REUSE_SLACK_SECONDS));
    }
}

/// The request's facts next to the machine's. `persistent` is what the server stored, not what
/// was asked (`persistent_requested`); a `pending` answer, with no machine yet, has no `persistent`.
pub fn new_machine(request: &NewMachine, machine: Option<&Machine>) -> Fields {
    let mut fields = object(json!({"persistent_requested": request.persistent}));
    if let Some(name) =
        machine.and_then(|m| m.display_name.clone()).or_else(|| request.name.clone())
    {
        fields.insert("name".into(), json!(name));
    }
    let asked = request
        .size
        .as_deref()
        .and_then(|size| create_size(size).map(|(cpu, memory)| (size, cpu, memory)));
    if let Some(size) = asked
        .map(|(size, ..)| size.to_owned())
        .or_else(|| machine.and_then(|m| m.size_name.clone()))
    {
        fields.insert("size".into(), json!(size));
    }
    if let Some(cpu) = machine.and_then(|m| m.cpu).or(asked.map(|(_, cpu, _)| cpu)) {
        fields.insert("cpu".into(), json!(cpu));
    }
    if let Some(memory) = machine.and_then(|m| m.memory_mb).or(asked.map(|(.., memory)| memory)) {
        fields.insert("memory_mb".into(), json!(memory));
    }
    // From the size itself, so a request the app read back (no `size_note`) still says it.
    let note = request.size_note.clone().or_else(|| request.size.as_deref().and_then(size_note));
    if let Some(note) = note {
        fields.insert("size_note".into(), json!(note));
    }
    if let Some(machine) = machine {
        fields.insert("persistent".into(), json!(machine.idle_pause_minutes == Some(0)));
        if let Some(minutes) = machine.idle_pause_minutes {
            fields.insert("idle_pause_minutes".into(), json!(minutes));
        }
        if let Some(address) = machine.ipv4.as_ref().or(machine.ipv6.as_ref()) {
            fields.insert("address".into(), json!(address));
        }
    }
    fields
}

/// What is left to make a lane machine a fleet host: the registry entries leo-workspace keeps
/// (`tools/lane-vm-enroll`). A persistent machine the server still pauses says how to finish.
pub fn enrollment(request: &NewMachine, machine: &Machine) -> Fields {
    let mut pending = vec![json!("fleet-registry")];
    if request.persistent && machine.idle_pause_minutes != Some(0) {
        // The create and the PUT after it both left the default: say how to finish.
        pending.insert(
            0,
            json!(format!(
                "idle-pause: cmux cloud set-idle-pause --target machine:{} --minutes off",
                machine.id
            )),
        );
    }
    let mut answer = object(json!({"done": [], "pending": pending}));
    if let (BootstrapKind::Lane, Some(_), Some(name)) =
        (request.bootstrap_kind, &request.bootstrap_path, &request.name)
    {
        let address =
            machine.ipv4.as_ref().map(|ip| format!(" --address {ip}")).unwrap_or_default();
        answer.insert(
            "registry_command".into(),
            json!(format!("tools/lane-vm-enroll {name} {}{address} --apply", machine.id)),
        );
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
    format!("cmux cloud file-read --target machine:{machine_id} --path {status_file}")
}

/// The `machine_config` answer of a start: its status and how to read it.
pub fn machine_config(outcome: &Outcome, machine_id: &str) -> Value {
    let mut answer = object(json!({
        "status": outcome.status, "status_file": outcome.status_file, "log": outcome.log,
        "check": check_command(machine_id, &outcome.status_file),
    }));
    if let Some(reason) = &outcome.reason {
        answer.insert("reason".into(), json!(reason));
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
    let mut bootstrap = object(json!({"status": "none"}));
    if let (Some(kind), Some(outcome)) = (&made.script_kind, &made.bootstrap) {
        bootstrap = object(json!({
            "status": outcome.status, "kind": kind, "log": outcome.log, "status_file": outcome.status_file,
            "check": check_command(&made.machine.id, &outcome.status_file),
        }));
        if let Some(reason) = &outcome.reason {
            bootstrap.insert("reason".into(), json!(reason));
        }
    }
    if let Some(repo) = &request.repo {
        // The clone runs in the bootstrap; its result lands later in the status file's `repo`,
        // which `check` reads.
        let check = bootstrap.get("check").cloned().unwrap_or_else(|| json!("none"));
        fields.insert(
            "repo".into(),
            json!({"spec": repo.spec, "url": repo.url, "dir": format!("~/{}", repo.directory), "check": check}),
        );
    }
    fields.insert("bootstrap".into(), Value::Object(bootstrap));
    if let (Some(_), Some(outcome)) = (&request.machine_config_path, &made.machine_config) {
        fields.insert("machine_config".into(), machine_config(outcome, &made.machine.id));
    }
    fields.insert("enrollment".into(), Value::Object(enrollment(request, &made.machine)));
    fields
}

/// `template-<first 12 of the id>-<unix seconds>`, the old CLI's name.
pub fn template_name(machine_id: &str, unix: i64) -> String {
    let prefix: String = machine_id.chars().take(12).collect();
    format!("template-{prefix}-{unix}")
}

/// The handoff text, with the CLI verbs that open a terminal on the machine and report on it.
pub fn handoff(title: &str, id: &str, provider: &str, status: &str) -> String {
    let target = format!("--target machine:{id}");
    let provider = if provider.is_empty() { "?" } else { provider };
    [
        format!("{title} ({id})"),
        format!("provider: {provider}"),
        format!("status: {status}"),
        format!("attach: cmux cloud new-terminal-on-machine {target}"),
        format!("inspect: cmux cloud machine-status {target}"),
    ]
    .join("\n")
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
    if let Some(rate) = cost.hourly_rate_usd {
        fields.insert("hourly_rate_usd".into(), json!(rate));
    }
    if let Some(since) = cost.running_since {
        fields.insert("running_since".into(), json!(time::iso8601(since)));
    }
    if let Some(spent) = cost.estimated_cost_usd {
        fields.insert("estimated_cost_usd".into(), json!((spent * 10_000.0).round() / 10_000.0));
    }
    fields
}

/// The idle cron diagnostics, nested as the server's record has them, in snake case.
pub fn idle_pause_fields(idle: &IdlePause) -> Fields {
    let decision = idle.last_decision.as_ref().map_or(Value::Null, |d| {
        json!({"at": d.at, "outcome": d.outcome, "reason": d.reason,
               "run": {"checked": d.run.checked, "elapsed_ms": d.run.elapsed_ms}})
    });
    object(json!({
        "minutes": idle.minutes, "last_checked_at": idle.last_checked_at, "idle_since": idle.idle_since,
        "last_api_activity_at": idle.last_api_activity_at, "private_address_known": idle.private_address_known,
        "last_decision": decision,
    }))
}

/// `cloud machine-status`'s fields.
pub fn status_fields(status: &Status) -> Fields {
    let mut fields = object(json!({
        "machine_id": status.machine_id, "title": status.title, "state": status.state, "status": status.status,
    }));
    let mut put = |name: &str, value: Option<Value>| {
        if let Some(value) = value {
            fields.insert(name.into(), value);
        }
    };
    put("cpus", status.cpus.map(Value::from));
    put("cpu_percent", status.cpu_percent.map(Value::from));
    put("memory_used_mb", status.memory_used_mb.map(Value::from));
    put("memory_total_mb", status.memory_total_mb.map(Value::from));
    put("disk_used_mb", status.disk_used_mb.map(Value::from));
    put("disk_total_mb", status.disk_total_mb.map(Value::from));
    put("disk", status.disk().and_then(|view| serde_json::to_value(view).ok()));
    if !status.disk_chats.is_empty() {
        put("disk_chats", serde_json::to_value(&status.disk_chats).ok());
    }
    put("disk_evicted", status.disk_evicted.as_ref().and_then(|e| serde_json::to_value(e).ok()));
    put("address", status.ipv4.clone().map(Value::from));
    fields.insert("desktop".into(), json!(status.desktop));
    if let Some(cost) = &status.cost {
        fields.extend(cost_fields(cost));
    }
    if let Some(idle) = &status.idle_pause {
        fields.insert("idle_pause".into(), Value::Object(idle_pause_fields(idle)));
    }
    if let Some(failure) = &status.failure {
        fields.insert("error".into(), json!({"code": failure.code, "message": failure.message}));
    }
    fields
}

fn or_null(value: Option<i64>) -> String {
    value.map_or_else(|| "null".to_owned(), |v| v.to_string())
}

/// `cloud machine-status`'s text.
pub fn describe(status: &Status) -> String {
    let mut lines = vec![
        format!("{} ({})", status.title, status.machine_id),
        format!("state: {}, status: {}", status.state, status.status),
    ];
    if let Some(failure) = &status.failure {
        lines.push(format!("error: {}: {}", failure.code, failure.message));
    }
    if let Some(cpus) = status.cpus {
        let percent = status.cpu_percent.map(|p| format!(", {p:.0}%")).unwrap_or_default();
        lines.push(format!("cpus: {cpus}{percent}"));
    }
    if let (Some(used), Some(total)) = (status.memory_used_mb, status.memory_total_mb) {
        lines.push(format!("memory: {used:.0} / {total:.0} MB"));
    }
    if let Some(disk) = status.disk() {
        lines.extend(disk_lines(&disk));
    }
    lines.extend(disk_chat_lines(&status.disk_chats, status.disk_evicted.as_ref()));
    if let Some(address) = &status.ipv4 {
        lines.push(format!("address: {address}"));
    }
    if let Some(usage) = status.cost.as_ref().and_then(|cost| cost.usage.clone()) {
        lines.push(usage);
    }
    if let Some(idle) = &status.idle_pause {
        lines.push(format!("idle pause: {} minutes", idle.minutes));
        lines.push(format!("idle pause last checked: {}", or_null(idle.last_checked_at)));
        lines.push(format!("idle pause idle since: {}", or_null(idle.idle_since)));
        lines.push(format!("idle pause last API activity: {}", or_null(idle.last_api_activity_at)));
        lines.push(format!("idle pause private address known: {}", idle.private_address_known));
        lines.push(match &idle.last_decision {
            Some(d) => format!(
                "idle pause decision: {} ({}) at {}; run checked={}, elapsed_ms={}",
                d.outcome, d.reason, d.at, d.run.checked, d.run.elapsed_ms
            ),
            None => "idle pause decision: null".to_owned(),
        });
    }
    lines.join("\n")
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
    let mut first = format!("disk: {}", disk.label);
    if disk.state == DiskState::AlmostFull {
        first.push_str(", almost full");
    }
    let mut lines = vec![first];
    let split: Vec<String> = disk
        .segments
        .iter()
        .filter(|s| s.kind != SegmentKind::Used)
        .map(|s| {
            let name = match s.kind {
                SegmentKind::System => "system",
                SegmentKind::Project => "project",
                SegmentKind::Caches => "caches",
                SegmentKind::Used => "used",
                SegmentKind::Free => "free",
            };
            format!("{name} {}", disk::number(s.gb))
        })
        .collect();
    if split.len() > 1 {
        lines.push(format!("disk split: {} GB", split.join(", ")));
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
    let mut lines = Vec::new();
    if !chats.is_empty() {
        let named: Vec<String> = chats
            .iter()
            .take(DISK_CHATS_SHOWN)
            .map(|c| format!("{} {}", c.id, disk::number(disk::gb(c.bytes))))
            .collect();
        let more = chats.len().saturating_sub(DISK_CHATS_SHOWN);
        let more = if more > 0 { format!(", {more} more") } else { String::new() };
        lines.push(format!("disk chats: {} GB{more}", named.join(", ")));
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
pub fn machine_list(list: &MachineList) -> Fields {
    let owner = if list.team { "team" } else { "personal" };
    let machines: Vec<Value> = if list.loaded {
        list.machines
            .iter()
            .map(|m| {
                let mut row = json!({
                    "machine_id": m.machine_id, "target": format!("machine:{}", m.machine_id), "title": m.title,
                    "status": m.status, "owner": owner, "created_by": m.created_by,
                    "created_at": m.created_at.map(time::iso8601),
                    "last_active_at": m.last_active_at().map(time::iso8601),
                    "error": m.failure.as_ref().map(|f| json!({"code": f.code, "message": f.message})),
                });
                if let Some(obj) = row.as_object_mut() {
                    if let Some(linked) = m.linked {
                        obj.insert("linked".into(), json!(linked));
                    }
                    // When the provider said it runs, epoch ms: a record that exists is not yet a machine that
                    // runs, and a start's stages tell the two apart (`cmux chat --timings`, start_stages.rs).
                    if let Some(since) =
                        m.provider_running_since.filter(|seconds| seconds.is_finite() && *seconds >= 0.0)
                    {
                        obj.insert("running_since_ms".into(), json!((since * 1000.0).round() as u64));
                    }
                    if let Some(f) = &m.pending_error {
                        obj.insert("pending_error".into(), json!({"code": f.code, "message": f.message}));
                    }
                    if let Some(disk) = m.disk().and_then(|view| serde_json::to_value(view).ok()) {
                        obj.insert("disk".into(), disk);
                    }
                }
                row
            })
            .collect()
    } else {
        Vec::new()
    };
    let creating: Vec<Value> = list
        .creating
        .iter()
        .map(|c| {
            let mut row =
                object(json!({"creation_id": c.creation_id, "name": c.name, "status": "creating"}));
            if let Some(reason) = &c.failed {
                row.insert("status".into(), json!("failed"));
                row.insert("reason".into(), json!(reason));
            }
            Value::Object(row)
        })
        .collect();
    object(json!({
        "loaded": list.loaded, "count": machines.len(), "machines": machines, "creating": creating,
        "account": {"signed_in": list.signed_in, "user": list.user},
    }))
}

#[cfg(test)]
#[path = "fields/tests.rs"]
mod tests;
