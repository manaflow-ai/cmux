//! One Cloud machine as the app shows it ([`Machine`]), read from either server shape, and the
//! facts the app reads off it ([`Facts`]).
//!
//! The JSON is the app's own (`CloudMachine.swift` decodes it with no rules): camelCase fields,
//! timestamps in epoch milliseconds, statuses and reasons as their raw words. The app writes the
//! same JSON back when it asks a rule about a record it holds.

use std::fmt::{self, Write as _};

use serde::de::{self, Visitor};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::json::{self, Strict, int, present};

/// Shared lifecycle vocabulary. UI records may display `Unknown`; operation
/// boundaries parse strictly before constructing a lifecycle capability.
pub use cmux_lifeline::vm::Status;

/// Why a paused machine is paused: cmux's idle auto-pause (`idle`) or a person or caller's Pause
/// Machine (`user`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PauseReason {
    Idle,
    User,
}

/// A provider operation a machine may advertise.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Operation {
    Snapshot,
    Restore,
    Fork,
    Exec,
    Stats,
    Restart,
    Ports,
    Desktop,
    Sizing,
    PersistentHome,
}

impl Operation {
    /// Every operation, in the contract's order.
    pub const ALL: [Operation; 10] = [
        Operation::Snapshot,
        Operation::Restore,
        Operation::Fork,
        Operation::Exec,
        Operation::Stats,
        Operation::Restart,
        Operation::Ports,
        Operation::Desktop,
        Operation::Sizing,
        Operation::PersistentHome,
    ];

    fn word(self) -> &'static str {
        match self {
            Operation::Snapshot => "snapshot",
            Operation::Restore => "restore",
            Operation::Fork => "fork",
            Operation::Exec => "exec",
            Operation::Stats => "stats",
            Operation::Restart => "restart",
            Operation::Ports => "ports",
            Operation::Desktop => "desktop",
            Operation::Sizing => "sizing",
            Operation::PersistentHome => "persistentHome",
        }
    }
}

/// Provider operations and session transports advertised for one machine.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Capabilities {
    pub snapshot: bool,
    pub restore: bool,
    pub fork: bool,
    pub exec: bool,
    pub stats: bool,
    pub restart: bool,
    pub ports: bool,
    pub desktop: bool,
    pub sizing: bool,
    pub persistent_home: bool,
    pub attach_transports: Vec<String>,
}

impl Capabilities {
    /// The operations a list of capability names advertises. Accepts the contract spelling
    /// (`persistentHome`) and snake case (`persistent_home`); names that are not provider
    /// operations (such as `agent_session`) are ignored.
    pub fn from_names<'a>(names: impl IntoIterator<Item = &'a str>) -> Capabilities {
        let mut capabilities = Capabilities::default();
        for name in names {
            if let Some(operation) = operation_from_name(name) {
                capabilities.set(operation, true);
            }
        }
        capabilities
    }

    /// The web route's boolean object (`/api/vm`) or a list of names (the Cloud app server's).
    /// A list with another element type, or an object with a field of another type, fails.
    pub fn read(value: &Value) -> Strict<Capabilities> {
        if let Some(items) = value.as_array()
            && let Some(names) = items.iter().map(Value::as_str).collect::<Option<Vec<_>>>()
        {
            return Ok(Capabilities::from_names(names));
        }
        let object = json::object(value, "capabilities")?;
        let mut capabilities = Capabilities::default();
        for operation in Operation::ALL {
            capabilities.set(operation, json::boolean(object, operation.word())?.unwrap_or(false));
        }
        capabilities.attach_transports =
            json::strings(object, "attachTransports")?.unwrap_or_default();
        Ok(capabilities)
    }

    pub fn supports(&self, operation: Operation) -> bool {
        match operation {
            Operation::Snapshot => self.snapshot,
            Operation::Restore => self.restore,
            Operation::Fork => self.fork,
            Operation::Exec => self.exec,
            Operation::Stats => self.stats,
            Operation::Restart => self.restart,
            Operation::Ports => self.ports,
            Operation::Desktop => self.desktop,
            Operation::Sizing => self.sizing,
            Operation::PersistentHome => self.persistent_home,
        }
    }

    fn set(&mut self, operation: Operation, on: bool) {
        let field = match operation {
            Operation::Snapshot => &mut self.snapshot,
            Operation::Restore => &mut self.restore,
            Operation::Fork => &mut self.fork,
            Operation::Exec => &mut self.exec,
            Operation::Stats => &mut self.stats,
            Operation::Restart => &mut self.restart,
            Operation::Ports => &mut self.ports,
            Operation::Desktop => &mut self.desktop,
            Operation::Sizing => &mut self.sizing,
            Operation::PersistentHome => &mut self.persistent_home,
        };
        *field = on;
    }

    /// The advertised operations, in contract order.
    pub fn supported_operations(&self) -> Vec<Operation> {
        Operation::ALL.into_iter().filter(|operation| self.supports(*operation)).collect()
    }
}

/// Why the machine's last pause, resume or resize failed (the cmux-next backend's `error`): the
/// server answers those calls at once and runs the provider call after, so a failure only shows
/// on the record.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangeFailure {
    pub code: String,
    #[serde(default)]
    pub message: String,
    /// When it failed (epoch ms); nil when the server did not say.
    #[serde(default)]
    pub at: Option<f64>,
    /// What to show: the message, else the code.
    #[serde(default)]
    pub text: String,
}

impl ChangeFailure {
    pub fn new(code: String, message: String, at: Option<f64>) -> ChangeFailure {
        let text = if message.is_empty() { code.clone() } else { message.clone() };
        ChangeFailure { code, message, at, text }
    }

    /// The same failure as another (the app compares failures without their shown text).
    fn same(&self, other: &ChangeFailure) -> bool {
        self.code == other.code && self.message == other.message && self.at == other.at
    }

    pub(crate) fn same_option(left: Option<&ChangeFailure>, right: Option<&ChangeFailure>) -> bool {
        match (left, right) {
            (None, None) => true,
            (Some(left), Some(right)) => left.same(right),
            _ => false,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Address {
    pub ipv4: Option<String>,
    pub ipv6: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Size {
    pub name: Option<String>,
    pub cpu: Option<i64>,
    pub memory_mb: Option<i64>,
    pub storage_mb: Option<i64>,
}

/// Diagnostics from the idle auto-pause cron. Timestamps are epoch milliseconds.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IdlePauseDiagnostics {
    pub minutes: i64,
    #[serde(default)]
    pub last_checked_at: Option<i64>,
    #[serde(default)]
    pub idle_since: Option<i64>,
    #[serde(default)]
    pub last_api_activity_at: Option<i64>,
    pub private_address_known: bool,
    #[serde(default)]
    pub last_decision: Option<LastDecision>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LastDecision {
    pub at: i64,
    pub outcome: String,
    pub reason: String,
    pub run: DecisionRun,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecisionRun {
    pub checked: i64,
    pub elapsed_ms: i64,
}

impl IdlePauseDiagnostics {
    /// The diagnostics object, or nil when it is not one this client reads (best effort: an older
    /// or partly deployed server may omit it or send another shape). A malformed `lastDecision`
    /// drops only the decision.
    fn read(value: &Value) -> Option<IdlePauseDiagnostics> {
        let fields = value.as_object()?;
        let integer = |object: &Map<String, Value>, key: &str| object.get(key).and_then(int);
        let minutes = integer(fields, "minutes")?;
        let private_address_known = fields.get("privateAddressKnown")?.as_bool()?;
        let last_decision = fields.get("lastDecision").and_then(|value| {
            let decision = value.as_object()?;
            let run = decision.get("run")?.as_object()?;
            Some(LastDecision {
                at: integer(decision, "at")?,
                outcome: decision.get("outcome")?.as_str()?.to_owned(),
                reason: decision.get("reason")?.as_str()?.to_owned(),
                run: DecisionRun {
                    checked: integer(run, "checked")?,
                    elapsed_ms: integer(run, "elapsedMs")?,
                },
            })
        });
        Some(IdlePauseDiagnostics {
            minutes,
            last_checked_at: integer(fields, "lastCheckedAt"),
            idle_since: integer(fields, "idleSince"),
            last_api_activity_at: integer(fields, "lastApiActivityAt"),
            private_address_known,
            last_decision,
        })
    }
}

/// One Cloud machine. The id is the provider VM id (`vm-…`) or the cmux-next machine id (`vm_…`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Machine {
    pub id: String,
    #[serde(default)]
    pub provider: String,
    #[serde(deserialize_with = "status_compat")]
    pub status: Status,
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default)]
    pub slug: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub image: Option<String>,
    #[serde(default)]
    pub image_version: Option<String>,
    #[serde(default)]
    pub created_at: Option<f64>,
    /// Person who created the machine, when the API supplies it.
    #[serde(default, alias = "createdByUserId")]
    pub created_by: Option<String>,
    /// The team that owns the machine (the cmux-next record's `team`); nil on a classic record.
    #[serde(default)]
    pub team: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub environment_id: Option<String>,
    #[serde(default)]
    pub address: Option<Address>,
    #[serde(default)]
    pub size: Option<Size>,
    /// Server-declared provider operations; nil when the record carried none (an older server,
    /// or a cmux-next record whose `capabilities` names are not provider operations).
    #[serde(default, rename = "capabilities", alias = "declaredCapabilities")]
    pub declared_capabilities: Option<Capabilities>,
    #[serde(default)]
    pub pause_reason: Option<PauseReason>,
    /// Minutes of idle before the server pauses this machine; 0 is Off.
    #[serde(default)]
    pub idle_pause_minutes: Option<i64>,
    #[serde(default)]
    pub idle_pause: Option<IdlePauseDiagnostics>,
    /// What one hour of this machine's size costs, in US dollars, from the server's rate table.
    #[serde(default)]
    pub hourly_rate_usd: Option<f64>,
    /// The classic server's row revision (epoch ms).
    #[serde(default)]
    pub updated_at: Option<f64>,
    /// The app server's row revision, decimal text (never truncated to a fixed width).
    #[serde(default)]
    pub server_revision: Option<String>,
    /// When the machine last started running (epoch ms); nil while it is paused.
    #[serde(default)]
    pub running_since: Option<f64>,
    /// When the server deletes the machine if it stays paused (the next record's `evict_at`,
    /// epoch ms); nil when the record does not say (an older server, or one not deleting yet).
    #[serde(default)]
    pub evict_at: Option<f64>,
    /// The guest's root disk (cmux-platform's last `acpmux machine load` sample, the record's
    /// `disk_health`): used, free and the system / project / caches split; nil when not reported.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk: Option<cmux_cloud_disk::DiskReport>,
    /// Each chat's bytes on that disk (`~/chats/<id>` and its worktrees), largest first; empty
    /// when the guest does not report them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub disk_chats: Vec<cmux_cloud_disk::ChatDisk>,
    /// What the guest cleared the last time its disk ran low (caches, idle build output).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub disk_evicted: Option<cmux_cloud_disk::DiskEviction>,
    /// The auto-size pick a create with `autosize` answered (`{vcpus, memoryGb, pick, reason}`).
    #[serde(default)]
    pub size_pick: Option<Value>,
    /// Why the last pause, resume or resize failed; the next change clears it on the server.
    #[serde(default, rename = "error", alias = "lastChangeFailure")]
    pub last_change_failure: Option<ChangeFailure>,
    /// A create the server is still retrying (the next record's `pending_error`): its last
    /// provider error, `text` naming the failed tries and the wait, so a client waiting on the
    /// machine says why; nil once it binds or fails.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_error: Option<ChangeFailure>,
    /// The newest unresolved Pause, Resume or Kill sent from this app (never read from a server).
    #[serde(default)]
    #[serde(deserialize_with = "optional_status_compat")]
    pub pending_change: Option<Status>,
    #[serde(default, rename = "pendingMutationID")]
    pub pending_mutation_id: Option<String>,
    #[serde(default, rename = "failedMutationID")]
    pub failed_mutation_id: Option<String>,
    /// The cmux-next record's `desktop`: the machine serves its agent display over the link.
    #[serde(default)]
    pub serves_desktop: bool,
}

fn eq_ignore_ascii_case_no_underscores(input: &str, target: &str) -> bool {
    let mut iter = input.bytes().filter(|&b| b != b'_');
    for t in target.bytes() {
        let Some(b) = iter.next() else {
            return false;
        };
        if !b.eq_ignore_ascii_case(&t) {
            return false;
        }
    }
    iter.next().is_none()
}

fn operation_from_name(name: &str) -> Option<Operation> {
    if name.is_ascii() {
        return Operation::ALL
            .into_iter()
            .find(|op| eq_ignore_ascii_case_no_underscores(name, op.word()));
    }
    let lowered = name.replace('_', "").to_lowercase();
    Operation::ALL.into_iter().find(|op| lowered.eq_ignore_ascii_case(op.word()))
}

/// Presentation records are forward-compatible: an unknown provider word is
/// retained as `Unknown`. Operation boundaries use `Status`'s strict parser and
/// never deserialize through this compatibility adapter.
fn status_compat<'de, D>(deserializer: D) -> Result<Status, D::Error>
where
    D: serde::Deserializer<'de>,
{
    struct StatusVisitor;
    impl Visitor<'_> for StatusVisitor {
        type Value = Status;
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a status string")
        }
        fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Status::from_word(v))
        }
    }
    deserializer.deserialize_str(StatusVisitor)
}

fn optional_status_compat<'de, D>(deserializer: D) -> Result<Option<Status>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    struct OptStatusVisitor;
    impl<'de> Visitor<'de> for OptStatusVisitor {
        type Value = Option<Status>;
        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional status string")
        }
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }
        fn visit_some<D2: serde::Deserializer<'de>>(
            self,
            deserializer: D2,
        ) -> Result<Self::Value, D2::Error> {
            status_compat(deserializer).map(Some)
        }
        fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
            Ok(Some(Status::from_word(v)))
        }
    }
    deserializer.deserialize_option(OptStatusVisitor)
}

impl Machine {
    /// A record with only an id and a status (tests and the app's stand-ins).
    pub fn new(id: &str, status: Status) -> Machine {
        Machine {
            id: id.to_owned(),
            provider: String::new(),
            status,
            display_name: None,
            slug: None,
            kind: None,
            image: None,
            image_version: None,
            created_at: None,
            created_by: None,
            team: None,
            environment_id: None,
            address: None,
            size: None,
            declared_capabilities: None,
            pause_reason: None,
            idle_pause_minutes: None,
            idle_pause: None,
            hourly_rate_usd: None,
            updated_at: None,
            server_revision: None,
            running_since: None,
            evict_at: None,
            disk: None,
            disk_chats: Vec::new(),
            disk_evicted: None,
            size_pick: None,
            last_change_failure: None,
            pending_error: None,
            pending_change: None,
            pending_mutation_id: None,
            failed_mutation_id: None,
            serves_desktop: false,
        }
    }

    /// The status the app shows: a change sent from here, else the record's.
    pub fn shown_status(&self) -> Status {
        self.pending_change.unwrap_or(self.status)
    }

    /// The machine's name wherever cmux shows one: the person's name, else the generated slug.
    pub fn shown_name(&self) -> Option<&str> {
        [&self.display_name, &self.slug]
            .into_iter()
            .flatten()
            .map(String::as_str)
            .find(|name| !name.is_empty())
    }

    /// Sidebar and menu title: the shown name, else the id.
    pub fn title(&self) -> &str {
        self.shown_name().unwrap_or(&self.id)
    }

    /// The declared capabilities (or none), with `desktop` when the machine serves it.
    pub fn capabilities(&self) -> Capabilities {
        let mut capabilities = self.declared_capabilities.clone().unwrap_or_default();
        if self.serves_desktop {
            capabilities.desktop = true;
        }
        capabilities
    }

    /// Whether an action needing `operation` may be attempted: a declared set must advertise
    /// it, and a record without one keeps the behavior from before capabilities existed (the
    /// server refuses what its provider cannot do).
    pub fn allows(&self, operation: Operation) -> bool {
        if operation == Operation::Desktop && self.serves_desktop {
            return true;
        }
        self.declared_capabilities.as_ref().is_none_or(|declared| declared.supports(operation))
    }
}

/// A classic `/api/vm` record (list, detail, create, restore and fork). A malformed machine
/// field fails the record; display facts (the pause reason, idle facts, the cost, the running
/// start, the size pick, the change failure) drop themselves instead.
pub fn from_classic(value: &Value) -> Strict<Machine> {
    let c = json::object(value, "machine")?;
    let id = match c.get("id") {
        Some(Value::String(id)) => id.clone(),
        _ => return Err("id: missing".into()),
    };
    let mut machine = Machine::new(&id, Status::Provisioning);
    machine.provider = json::string(c, "provider")?.unwrap_or_default();
    // A create response carries no status; the machine is coming up.
    machine.status = match present(c, "status") {
        None => Status::Provisioning,
        Some(Value::String(word)) => Status::from_word(word),
        Some(_) => return Err("status: not a string".into()),
    };
    machine.display_name = json::string(c, "displayName")?;
    machine.slug = json::string(c, "slug")?;
    machine.kind = json::string(c, "kind")?;
    machine.image = json::string(c, "image")?;
    machine.image_version = json::string(c, "imageVersion")?;
    machine.created_at = json::number(c, "createdAt")?;
    // `createdByUserId`, else `createdBy` as `{userId, displayName}` or the earlier string.
    machine.created_by = match json::string(c, "createdByUserId")? {
        Some(user) => Some(user),
        None => match present(c, "createdBy") {
            None => None,
            Some(Value::String(user)) => Some(user.clone()),
            Some(Value::Object(creator)) => match creator.get("userId") {
                Some(Value::String(user)) => Some(user.clone()),
                _ => return Err("createdBy.userId: missing".into()),
            },
            Some(_) => return Err("createdBy: not a creator".into()),
        },
    };
    machine.address = present(c, "address")
        .map(|value| {
            let address = json::object(value, "address")?;
            Ok::<_, String>(Address {
                ipv4: json::string(address, "ipv4")?,
                ipv6: json::string(address, "ipv6")?,
            })
        })
        .transpose()?;
    machine.size = present(c, "size")
        .map(|value| {
            let size = json::object(value, "size")?;
            Ok::<_, String>(Size {
                name: json::string(size, "name")?,
                cpu: json::integer(size, "cpu")?,
                memory_mb: json::integer(size, "memoryMb")?,
                storage_mb: json::integer(size, "storageMb")?,
            })
        })
        .transpose()?;
    machine.declared_capabilities =
        present(c, "capabilities").map(Capabilities::read).transpose()?;
    machine.pause_reason = match c.get("pauseReason").and_then(Value::as_str) {
        Some("idle") => Some(PauseReason::Idle),
        Some("user") => Some(PauseReason::User),
        _ => None,
    };
    machine.idle_pause_minutes = c.get("idlePauseMinutes").and_then(int);
    machine.idle_pause = c.get("idlePause").and_then(IdlePauseDiagnostics::read);
    machine.updated_at = c.get("updatedAt").and_then(Value::as_f64);
    machine.hourly_rate_usd = c.get("hourlyRateUsd").and_then(Value::as_f64);
    machine.running_since = c.get("runningSince").and_then(Value::as_f64);
    machine.size_pick = c.get("sizePick").filter(|pick| size_pick(pick)).cloned();
    machine.last_change_failure = c.get("error").and_then(classic_failure);
    Ok(machine)
}

/// The next record's `pending_error` (`{code, message, attempts, retry_after_ms, at}`): a create
/// the server retries. Its `text` says so: "the provider's create is retrying (2 failed tries,
/// next in 4 s): <message>". None without a code.
fn pending_error(value: &Value) -> Option<ChangeFailure> {
    let error = value.as_object()?;
    let code = error.get("code")?.as_str().filter(|code| !code.is_empty())?;
    let message = json::text(error.get("message")).unwrap_or_default();
    let mut failure =
        ChangeFailure::new(code.to_owned(), message, error.get("at").and_then(Value::as_f64));
    let tries = error.get("attempts").and_then(Value::as_u64);
    let wait = error.get("retry_after_ms").and_then(Value::as_u64);
    let mut text = String::with_capacity(64 + failure.text.len());
    text.push_str("the provider's create is retrying");
    if tries.is_some() || wait.is_some() {
        text.push_str(" (");
        if let Some(n) = tries {
            let _ = write!(text, "{n} failed {}", if n == 1 { "try" } else { "tries" });
            if wait.is_some() {
                text.push_str(", ");
            }
        }
        if let Some(ms) = wait {
            let _ = write!(text, "next in {} s", ms.div_ceil(1000));
        }
        text.push(')');
    }
    text.push_str(": ");
    text.push_str(&failure.text);
    failure.text = text;
    Some(failure)
}

/// Whether `value` is an auto-size pick the app reads (`{vcpus, memoryGb, pick, reason}`).
fn size_pick(value: &Value) -> bool {
    let Some(pick) = value.as_object() else { return false };
    pick.get("vcpus").and_then(int).is_some()
        && pick.get("memoryGb").and_then(Value::as_f64).is_some()
        && pick.get("pick").and_then(Value::as_str).is_some()
        && pick.get("reason").and_then(Value::as_str).is_some()
}

/// The classic record's `error`: a code, with the message and the time when given.
fn classic_failure(value: &Value) -> Option<ChangeFailure> {
    let fields = value.as_object()?;
    let code = fields.get("code")?.as_str()?.to_owned();
    let message = match present(fields, "message") {
        None => String::new(),
        Some(Value::String(message)) => message.clone(),
        Some(_) => return None,
    };
    Some(ChangeFailure::new(code, message, fields.get("at").and_then(Value::as_f64)))
}

/// The first of `keys` the record carries, even as null (an older app server's spelling only
/// when the newer one is absent).
fn first<'a>(value: &'a Map<String, Value>, keys: &[&str]) -> Option<&'a Value> {
    keys.iter().find_map(|key| value.get(*key))
}

/// A record of the cmux-next backend (contract 1.2, cmux-cloud-wire's generated
/// `CloudMachine`), as the Cloud app server answers it; nil without an id.
pub fn from_next(value: &Value) -> Option<Machine> {
    let fields = value.as_object()?;
    let id = fields.get("id")?.as_str().filter(|id| !id.is_empty())?;
    let status = match fields.get("status").and_then(Value::as_str) {
        Some(
            word @ ("provisioning" | "starting" | "running" | "pausing" | "paused" | "deleting"
            | "failed"),
        ) => Status::from_word(word),
        _ => Status::Unknown,
    };
    let mut machine = Machine::new(id, status);
    machine.provider = "cmux-next".into();
    machine.display_name = json::text(fields.get("name"));
    // `capabilities` is the older guest/session name list (`agent_session`, `terminal`, ...), not
    // a provider feature gate: only the dedicated provider-operation field gates actions.
    machine.declared_capabilities =
        first(fields, &["provider_operations", "providerOperations", "provider_capabilities"])
            .and_then(|raw| match raw.as_array() {
                Some(names) => {
                    Some(Capabilities::from_names(names.iter().filter_map(Value::as_str)))
                }
                None => Capabilities::read(raw).ok(),
            });
    // The idle auto-pause fields, when the backend sends them (`/api/vm` names).
    machine.idle_pause_minutes = fields.get("idlePauseMinutes").and_then(int).or_else(|| {
        let policy = first(fields, &["idle_policy", "idlePolicy"])?.as_object()?;
        json::whole(policy.get("idle_seconds")?.as_f64()? / 60.0)
    });
    machine.idle_pause = fields.get("idlePause").and_then(IdlePauseDiagnostics::read);
    // Why cmux paused the machine by itself: `idle` and the cost backstop `no_report` are both its
    // own idle pause, which an attach resumes; a VM stopped from inside (`provider_stopped`,
    // `provider_paused`) and a person's pause (null) carry no reason the app shows.
    machine.pause_reason =
        match first(fields, &["pause_reason", "pauseReason"]).and_then(Value::as_str) {
            Some("idle" | "no_report") => Some(PauseReason::Idle),
            Some("user") => Some(PauseReason::User),
            _ => None,
        };
    machine.last_change_failure = fields.get("error").and_then(|error| {
        let error = error.as_object()?;
        let code = error.get("code")?.as_str().filter(|code| !code.is_empty())?;
        let message = json::text(error.get("message")).unwrap_or_default();
        Some(ChangeFailure::new(code.to_owned(), message, error.get("at").and_then(Value::as_f64)))
    });
    machine.pending_error = fields.get("pending_error").and_then(pending_error);
    // The machine's size (protocol `CloudMachineSize`: `cpu`, `memory_mb`, `disk_mb`), which the
    // classic record names `cpu`, `memoryMb`, `storageMb`. A field that is not a whole number drops
    // only itself; a size with none of the three is no size.
    machine.size = fields.get("size").and_then(Value::as_object).and_then(|size| {
        let read = Size {
            name: None,
            cpu: size.get("cpu").and_then(int),
            memory_mb: size.get("memory_mb").and_then(int),
            storage_mb: size.get("disk_mb").and_then(int),
        };
        (read.cpu.is_some() || read.memory_mb.is_some() || read.storage_mb.is_some())
            .then_some(read)
    });
    machine.server_revision = json::text(fields.get("revision"));
    // The machine serves `desktop` (cloud-machine-ops.ts CloudMachine.desktop); absent from an older server.
    machine.serves_desktop = fields.get("desktop").and_then(Value::as_bool).unwrap_or(false);
    machine.created_by = json::text(fields.get("creator"));
    machine.team = json::text(fields.get("team"));
    machine.environment_id = json::text(first(fields, &["environment_id", "environmentId"]))
        .or_else(|| json::text(value.pointer("/environment/id")));
    // The contract's `created_at` (epoch ms); the classic `createdAt` is never in this record.
    machine.created_at = fields.get("created_at").and_then(Value::as_f64);
    // When a machine left paused is deleted (cmux-platform `evict_at`, epoch ms); null or absent
    // while the server is not deleting paused machines, and a malformed value drops only itself.
    machine.evict_at = first(fields, &["evict_at", "evictAt"])
        .and_then(Value::as_f64)
        .filter(|at| at.is_finite() && *at > 0.0);
    // The guest's disk use (cmux-platform `disk_health`); absent before the first sample.
    let health = first(fields, &["disk_health", "diskHealth"]);
    machine.disk = health.and_then(cmux_cloud_disk::DiskReport::from_health);
    machine.disk_chats = health.map(cmux_cloud_disk::chats_from_health).unwrap_or_default();
    machine.disk_evicted = health.and_then(cmux_cloud_disk::eviction_from_health);
    Some(machine)
}

/// The name prefixes that tag a Cloud machine as agent or fleet infrastructure: VMs our agent
/// tooling makes under a person's account (lane hosts and peers `fs-…`, probes `sr2-…`, lane VMs
/// `lane-vm-…`, and `fleet-…` for any new kind). leo-workspace `tools/cloud-vm-up`
/// (`FLEET_NAME_PREFIXES`) names every VM it makes with one; the two lists stay the same.
pub const AGENT_INFRASTRUCTURE_PREFIXES: [&str; 4] = ["fleet-", "fs-", "sr2-", "lane-vm-"];

fn starts_with_ignore_ascii_case(text: &str, prefix: &str) -> bool {
    text.as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

/// Whether a machine named `name` is agent infrastructure (trimmed, case-insensitive).
pub fn is_agent_infrastructure(name: Option<&str>) -> bool {
    let Some(name) = name.map(str::trim).filter(|name| !name.is_empty()) else {
        return false;
    };
    AGENT_INFRASTRUCTURE_PREFIXES.iter().any(|prefix| starts_with_ignore_ascii_case(name, prefix))
}

/// The prefix of the name `cmux cloud start-chat` gives the machine it makes (cmux-tui
/// `cloud_start_chat`'s `fresh_name`): `chat-` and 16 hex characters of a fresh UUID.
pub const CHAT_MACHINE_NAME_PREFIX: &str = "chat-";

/// The name `cmux cloud start-chat` gives a machine it makes, from a fresh UUID's simple form.
pub fn chat_machine_name(uuid_simple: &str) -> String {
    let mut out = String::with_capacity(CHAT_MACHINE_NAME_PREFIX.len() + 16);
    out.push_str(CHAT_MACHINE_NAME_PREFIX);
    for ch in uuid_simple.chars().take(16) {
        out.push(ch);
    }
    out
}

/// Whether `name` is one cmux generated rather than words a person reads: a start-chat
/// machine's `chat-` and 16 hex characters (trimmed, case-insensitive).
pub fn is_generated_name(name: &str) -> bool {
    let name = name.trim();
    name.len() == CHAT_MACHINE_NAME_PREFIX.len() + 16
        && starts_with_ignore_ascii_case(name, CHAT_MACHINE_NAME_PREFIX)
        && name
            .as_bytes()
            .get(CHAT_MACHINE_NAME_PREFIX.len()..)
            .is_some_and(|hex| hex.iter().all(u8::is_ascii_hexdigit))
}

/// What the app reads off one record, in one answer.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Facts {
    /// The declared capabilities (or the empty set), with `desktop` when the machine serves it.
    pub capabilities: Capabilities,
    /// The operations an action may attempt (see [`Machine::allows`]).
    pub allowed: Vec<Operation>,
    /// The machine has run at least once: a running start, or running, pausing, paused or
    /// starting (a paused machine ran before it paused).
    pub has_run: bool,
    /// The machine is gone or going: not listed to phones.
    pub gone_for_phones: bool,
    /// Agent infrastructure by its shown name, not one of its owner's own machines: the right
    /// sidebar's Machines section leaves it out.
    pub agent_infrastructure: bool,
    /// Open Desktop's viewer when none is named (`rd` or `web`) for the signed-in user.
    pub desktop_viewer: &'static str,
    /// The name for a title a person reads: the shown name, or none when the machine has no
    /// name or only a generated one ([`is_generated_name`]), so the app names it "Cloud machine"
    /// instead of showing an id.
    pub human_name: Option<String>,
}

/// The facts of `machine` for the signed-in `user`.
pub fn facts(machine: &Machine, user: Option<&str>) -> Facts {
    let capabilities = machine.capabilities();
    let shown = machine.shown_status();
    Facts {
        allowed: Operation::ALL
            .into_iter()
            .filter(|operation| machine.allows(*operation))
            .collect(),
        has_run: machine.running_since.is_some()
            || matches!(
                machine.status,
                Status::Running | Status::Pausing | Status::Paused | Status::Starting
            ),
        gone_for_phones: [machine.status, shown]
            .iter()
            .any(|status| matches!(status, Status::Destroyed | Status::Deleting)),
        agent_infrastructure: is_agent_infrastructure(machine.shown_name()),
        desktop_viewer: desktop_viewer(machine, &capabilities, user),
        human_name: machine
            .shown_name()
            .map(str::trim)
            .filter(|name| !name.is_empty() && !is_generated_name(name))
            .map(str::to_owned),
        capabilities,
    }
}

/// `rd` for a machine whose capabilities declare `desktop` (its image carries the `cmux-rd` host
/// on the agent display), `web` (noVNC) for one that declares none. A cmux-next machine that
/// serves its desktop gives the `rd` stream to its creator alone (the link token's mint refuses a
/// teammate), so anyone else keeps the noVNC page.
fn desktop_viewer(
    machine: &Machine,
    capabilities: &Capabilities,
    user: Option<&str>,
) -> &'static str {
    let declared = machine.declared_capabilities.as_ref().is_some_and(|declared| declared.desktop);
    if !machine.serves_desktop || declared {
        return if capabilities.desktop { "rd" } else { "web" };
    }
    match user {
        Some(user) if !user.is_empty() && machine.created_by.as_deref() == Some(user) => "rd",
        _ => "web",
    }
}

#[cfg(test)]
mod tests;
