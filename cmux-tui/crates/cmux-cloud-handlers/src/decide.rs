//! The Cloud handlers' decisions: what a run means and what it does next. The
//! app reads the facts off its models (the target, the windows, the machine
//! list, the creation), asks here, and does the platform work.

use serde::{Deserialize, Serialize};
use serde_json::Value;
#[cfg(test)]
use serde_json::json;

use crate::args::PortNames;
use crate::fields::{self, Machine};
use crate::{Fields, Said};

/// Which machine an invocation acts on.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Pick {
    /// The machine its `--target machine:<id>` names.
    Named,
    /// The machine of the active window's workspace.
    Active,
    /// The only Cloud machine.
    Only,
}

/// The facts of a machine lookup.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Lookup {
    /// The `machine:` target's id, when the run has one.
    pub named: Option<String>,
    /// That id names a machine of the list (its Cloud id, or a connected one's `machine_…` id).
    pub named_found: bool,
    /// A person's own gesture in this app (the run's outermost origin is `user`).
    pub by_user: bool,
    /// The active window shows a Cloud machine's workspace.
    pub active_found: bool,
    pub cloud_count: usize,
}

/// Only a person's own gesture may mean "the machine I'm looking at" (the active window's,
/// else the only one). A CLI, MCP, script, page or remote run must name its machine: an
/// agent's `cloud kill-machine --confirm true` never kills whatever machine the window shows.
pub fn machine(lookup: &Lookup) -> Result<Pick, Said> {
    if let Some(id) = &lookup.named {
        return if lookup.named_found {
            Ok(Pick::Named)
        } else {
            Err(Said::with("unknownMachine", [id.clone()]).not_found())
        };
    }
    if !lookup.by_user {
        return Err(Said::key("noMachine"));
    }
    if lookup.active_found {
        return Ok(Pick::Active);
    }
    if lookup.cloud_count == 1 { Ok(Pick::Only) } else { Err(Said::key("noMachine")) }
}

/// What New Cloud Workspace does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NewWorkspace {
    /// The person's workspace setup (the wizard) for a new machine of its own.
    Setup,
    /// A new machine whose progress shows now; a CLI or agent hears it once the server has it.
    NewMachine,
    /// The named or focused machine is on its way (or paused): it connects, the answer is pending.
    Connecting,
    /// A workspace on the machine, now.
    Workspace,
}

/// New Cloud Workspace on `has_target` (the machine it opens on, if not a new one), which is
/// `connected` or not; a person's run with a window opens the setup.
pub fn new_workspace(
    has_target: bool,
    connected: bool,
    by_user: bool,
    has_window: bool,
) -> NewWorkspace {
    match (has_target, connected) {
        (true, true) => NewWorkspace::Workspace,
        (true, false) => NewWorkspace::Connecting,
        (false, _) if by_user && has_window => NewWorkspace::Setup,
        (false, _) => NewWorkspace::NewMachine,
    }
}

/// What New Cloud Machine starts once signed in.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NewMachineStart {
    /// The person's workspace setup.
    Setup,
    /// The create with the run's options (size, bootstrap, repo, machine config).
    Requested,
    /// The default create, answered once the server has the machine.
    Default,
}

pub fn new_machine_start(is_default: bool, by_user: bool, has_window: bool) -> NewMachineStart {
    match (is_default, by_user && has_window) {
        (true, true) => NewMachineStart::Setup,
        (false, _) => NewMachineStart::Requested,
        (true, false) => NewMachineStart::Default,
    }
}

/// How long after a typing prewarm's resume failed the next keystroke may not try again. A failed
/// resume (a 503 retried for up to 30 s inside the call) was asked again on every keystroke: the
/// page clears its dedupe on a declined hint, and the machine is `paused` again once the call fails.
pub const PREWARM_RETRY_AFTER_MS: u64 = 15_000;

/// How long after a typing prewarm's start the next keystroke may not ask again. The page asks at
/// most every 2 s while a person types; a start of an awake machine changes nothing, so one ask per
/// this long is enough to catch a machine the platform paused behind the app.
pub const PREWARM_REPEAT_AFTER_MS: u64 = 20_000;

/// Statuses a start can do nothing for: the machine is going or gone.
const PREWARM_GONE: [&str; 4] = ["deleting", "destroyed", "deleted", "failed"];

/// The facts of a typing prewarm (`cloudMachine.prewarm`): a hint, never a gesture.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PrewarmFacts {
    /// The App may call Cloud: signed in, Cloud on, not unavailable.
    pub allowed: bool,
    /// The machine list is the loaded one for the signed-in account.
    pub loaded: bool,
    /// The machine's status in that list (`paused`, `running`, ...); None when it is not listed.
    pub status: Option<String>,
    /// Milliseconds since this machine's last prewarm resume failed; None when none did.
    pub since_failure_ms: Option<u64>,
    /// Milliseconds since this machine's last prewarm start was asked; None when none was.
    pub since_attempt_ms: Option<u64>,
}

/// What a typing prewarm does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Prewarm {
    /// Resume the machine now (script-originated).
    Resume,
    /// Do nothing, for this reason.
    Skip(&'static str),
}

pub(crate) fn prewarm_borrowed(
    allowed: bool,
    loaded: bool,
    status: Option<&str>,
    since_failure_ms: Option<u64>,
    since_attempt_ms: Option<u64>,
) -> Prewarm {
    if !allowed {
        return Prewarm::Skip("notAllowed");
    }
    match status {
        Some(status) if PREWARM_GONE.contains(&status) => return Prewarm::Skip("gone"),
        // Not in a loaded list: not this account's machine. An unloaded list knows nothing yet.
        None if loaded => return Prewarm::Skip("notListed"),
        _ => {}
    }
    if since_failure_ms.is_some_and(|ms| ms < PREWARM_RETRY_AFTER_MS) {
        return Prewarm::Skip("coolingDown");
    }
    if since_attempt_ms.is_some_and(|ms| ms < PREWARM_REPEAT_AFTER_MS) {
        return Prewarm::Skip("recent");
    }
    Prewarm::Resume
}

/// Starts the machine on any sign of intent, whatever status the app last saw, while Cloud may be
/// called: the app's status lags the platform's (a machine the idle window paused still reads
/// `running` here until the next list), and a start of an awake machine changes nothing on the
/// platform. Only a machine going or gone, one the loaded list does not have, one within
/// [`PREWARM_RETRY_AFTER_MS`] of a failed start, or one asked within [`PREWARM_REPEAT_AFTER_MS`]
/// is skipped. Before, only a machine the app saw `paused` was started, and the production census
/// showed almost no prewarm reaching the platform (2026-12-04). Leo, 2026-12-03: "use the tech".
pub fn prewarm(facts: &PrewarmFacts) -> Prewarm {
    prewarm_borrowed(
        facts.allowed,
        facts.loaded,
        facts.status.as_deref(),
        facts.since_failure_ms,
        facts.since_attempt_ms,
    )
}

/// Whether the app last saw the machine paused: only a start of such a machine is a wake the
/// prewarm owns (and may re-pause unused); any other start is a no-op or a wake the platform's own
/// idle window bounds.
pub fn prewarm_wakes(status: Option<&str>) -> bool {
    status == Some("paused")
}

/// Where the workspace setup's creation is. Mirroring removes the progress row normally;
/// explicit teardown ends the wizard even when it already opened a workspace.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Readiness {
    Waiting,
    Ready,
    Ended,
}

pub fn setup_readiness(torn_down: bool, has_workspace: bool, listed: bool) -> Readiness {
    if torn_down {
        Readiness::Ended
    } else if has_workspace {
        Readiness::Ready
    } else if listed {
        Readiness::Waiting
    } else {
        Readiness::Ended
    }
}

/// Where a creation is, as a CLI's `new-machine` waits on it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Creation {
    Pending,
    Created,
    Failed,
    /// No longer listed: declined, dismissed or its machine removed.
    Gone,
}

/// The creation's state from its facts: still `listed`, its machine (`has_session`), `failed`.
/// A failure outranks the row's leaving: a creation no window shows (a CLI's, an agent's) ends
/// as it fails, so `cloud list-machines` never keeps a failed create, and its caller still hears
/// why it failed, not "declined".
pub fn creation(listed: bool, has_session: bool, failed: bool) -> Creation {
    match (listed, has_session, failed) {
        (_, true, _) => Creation::Created,
        (_, false, true) => Creation::Failed,
        (false, false, false) => Creation::Gone,
        (true, false, false) => Creation::Pending,
    }
}

/// The error code of a `cloud new-machine` refused for a paid plan, as the Cloud contract names it.
pub const PLAN_REQUIRED_CODE: &str = "cloud.plan.required";

/// How a `cloud new-machine` from a CLI or agent settled.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settled {
    /// None: the wait ended first.
    pub state: Option<Creation>,
    pub reason: Option<String>,
    pub creation_id: String,
    /// The machine, once the server returned it.
    pub machine: Option<Machine>,
    pub workspace_id: Option<String>,
    /// The paid plan a refusal names.
    pub plan: Option<String>,
    /// When the request was made, unix seconds: whether the machine is `reused`
    /// ([`fields::note_reuse`]).
    pub asked_at: Option<f64>,
}

/// A run's failure: its reason, the error code a caller can act on, and whether it is a
/// refusal (`unavailable`) rather than a failed run.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Failure {
    pub reason: Said,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<&'static str>,
    pub refusal: bool,
}

/// The answer of a settled (or still pending) create: the machine, `pending` with the
/// creation's id, or the failure. A refusal a paid plan lifts names the plan, so a CLI or agent
/// can start that plan's checkout (`cmux billing checkout --plan`).
pub fn settled(settled: &Settled) -> Result<Fields, Failure> {
    // A machine the server returned is made, whatever phase raced it (as `creation` decides).
    if let Some(machine) = &settled.machine {
        let mut made = fields::created_machine(machine, settled.workspace_id.as_deref());
        fields::note_reuse(&mut made, machine, settled.asked_at);
        return Ok(made);
    }
    match settled.state {
        Some(Creation::Failed) => {
            let reason = settled.reason.as_deref().unwrap_or("");
            Err(match &settled.plan {
                Some(plan) => Failure {
                    reason: Said::text(format!("new Cloud machine: {reason} (plan: {plan})")),
                    code: Some(PLAN_REQUIRED_CODE),
                    refusal: false,
                },
                None => Failure {
                    reason: Said::text(format!("new Cloud machine: {reason}")),
                    code: None,
                    refusal: false,
                },
            })
        }
        Some(Creation::Gone) => {
            Err(Failure { reason: Said::key("createDeclined"), code: None, refusal: true })
        }
        _ => {
            let mut map = Fields::new();
            map.insert("pending".to_owned(), Value::Bool(true));
            map.insert("status".to_owned(), Value::String("creating".to_owned()));
            map.insert("creation_id".to_owned(), Value::String(settled.creation_id.clone()));
            Ok(map)
        }
    }
}

/// A Cloud machine row supplied to the palette target picker.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PaletteMachine {
    pub id: String,
    pub title: String,
    pub status: String,
    /// Whether the machine advertises the desktop service.
    pub desktop: bool,
}

/// The machine state shown by the shared palette target picker.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PaletteTargetState {
    Ready,
    Resume,
    DesktopUnavailable,
    Starting,
    Unavailable,
    Empty,
}

/// The inline action offered by a target row. The app supplies localized labels and performs it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PaletteTargetIntent {
    Choose,
    StartDesktop,
    CreateDesktop,
}

/// One row returned to a palette target picker.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PaletteTargetRow {
    pub id: String,
    pub title: String,
    pub state: PaletteTargetState,
    pub intent: Option<PaletteTargetIntent>,
}

fn palette_status(
    status: &str,
    desktop: bool,
    wants_desktop: bool,
) -> (PaletteTargetState, Option<PaletteTargetIntent>) {
    let s = status.trim();
    let first = s.as_bytes().first().copied().unwrap_or(0) | 0x20;
    enum StatusClass {
        Pausing,
        Paused,
        Starting,
        Running,
        Deleting,
        Other,
    }
    let class = match (s.len(), first) {
        (5, b'r') if s.eq_ignore_ascii_case("ready") => StatusClass::Running,
        (6, b'p') if s.eq_ignore_ascii_case("paused") => StatusClass::Paused,
        (6, b'a') if s.eq_ignore_ascii_case("active") => StatusClass::Running,
        (7, b'p') if s.eq_ignore_ascii_case("pausing") => StatusClass::Pausing,
        (7, b'b') if s.eq_ignore_ascii_case("booting") => StatusClass::Starting,
        (7, b'r') if s.eq_ignore_ascii_case("running") => StatusClass::Running,
        (8, b's') if s.eq_ignore_ascii_case("starting") => StatusClass::Starting,
        (8, b'c') if s.eq_ignore_ascii_case("creating") => StatusClass::Starting,
        (8, b'r') if s.eq_ignore_ascii_case("resuming") => StatusClass::Starting,
        (8, b'd') if s.eq_ignore_ascii_case("deleting") => StatusClass::Deleting,
        (9, b's') if s.eq_ignore_ascii_case("suspended") => StatusClass::Paused,
        (9, b'c') if s.eq_ignore_ascii_case("connected") => StatusClass::Running,
        (12, b'p') if s.eq_ignore_ascii_case("provisioning") => StatusClass::Starting,
        _ => StatusClass::Other,
    };
    match class {
        StatusClass::Pausing => (
            PaletteTargetState::Resume,
            if wants_desktop { None } else { Some(PaletteTargetIntent::Choose) },
        ),
        StatusClass::Paused => {
            if wants_desktop && !desktop {
                (PaletteTargetState::Resume, Some(PaletteTargetIntent::StartDesktop))
            } else {
                (PaletteTargetState::Resume, Some(PaletteTargetIntent::Choose))
            }
        }
        StatusClass::Starting => {
            (PaletteTargetState::Starting, (!wants_desktop).then_some(PaletteTargetIntent::Choose))
        }
        StatusClass::Running => {
            if wants_desktop && !desktop {
                (PaletteTargetState::DesktopUnavailable, Some(PaletteTargetIntent::StartDesktop))
            } else {
                (PaletteTargetState::Ready, Some(PaletteTargetIntent::Choose))
            }
        }
        StatusClass::Deleting => (
            PaletteTargetState::Unavailable,
            if wants_desktop { None } else { Some(PaletteTargetIntent::Choose) },
        ),
        StatusClass::Other => (
            PaletteTargetState::Unavailable,
            if wants_desktop && !desktop {
                Some(PaletteTargetIntent::CreateDesktop)
            } else {
                (!wants_desktop).then_some(PaletteTargetIntent::Choose)
            },
        ),
    }
}

/// Build stable, GUI-ready rows for a machine target picker.
///
/// Machines advertising a desktop always precede machines without that capability. Within each
/// capability group rows are ordered by actionability (ready, resume, starting, unavailable)
/// while preserving the inventory order for ties. The empty desktop case offers the create path.
pub fn palette_targets(wants_desktop: bool, machines: &[PaletteMachine]) -> Vec<PaletteTargetRow> {
    if wants_desktop && machines.is_empty() {
        return vec![PaletteTargetRow {
            id: "create-desktop".into(),
            title: String::new(),
            state: PaletteTargetState::Empty,
            intent: Some(PaletteTargetIntent::CreateDesktop),
        }];
    }
    let mut order: Vec<(u8, usize, PaletteTargetState, Option<PaletteTargetIntent>)> =
        Vec::with_capacity(machines.len());
    for (index, machine) in machines.iter().enumerate() {
        let (state, intent) = palette_status(&machine.status, machine.desktop, wants_desktop);
        let actionability: u8 = match state {
            PaletteTargetState::Ready => 0,
            PaletteTargetState::Resume => 1,
            PaletteTargetState::Starting => 2,
            PaletteTargetState::DesktopUnavailable => 3,
            PaletteTargetState::Unavailable | PaletteTargetState::Empty => 4,
        };
        let rank = (u8::from(!machine.desktop) << 4) | actionability;
        order.push((rank, index, state, intent));
    }
    order.sort_unstable_by_key(|&(rank, index, _, _)| (rank, index));
    let mut out = Vec::with_capacity(order.len());
    for (_, index, state, intent) in order {
        if let Some(machine) = machines.get(index) {
            out.push(PaletteTargetRow {
                id: machine.id.clone(),
                title: machine.title.trim().to_owned(),
                state,
                intent,
            });
        }
    }
    out
}

/// How Open Desktop shows a machine's desktop.
/// A Cloud machine's state, as the diagnostics summary reads it.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Diagnosed {
    pub title: String,
    /// Why its link failed.
    pub failure: Option<String>,
    /// The app's words for its daemon's compatibility, when it is not current.
    pub compatibility: Option<String>,
}

/// The diagnostics' one line: the first thing that needs the person, else that all is well.
pub fn diagnostics_summary(
    unavailable: Option<&str>,
    signed_in: bool,
    machines: &[Diagnosed],
    account_label: &str,
) -> Said {
    if let Some(reason) = unavailable {
        return Said::text(reason);
    }
    if !signed_in {
        return Said::key("signInFirst");
    }
    for machine in machines {
        if let Some(why) = machine.failure.as_ref().or(machine.compatibility.as_ref()) {
            return Said::text(format!("{}: {why}", machine.title));
        }
    }
    Said::with("diagnosticsAllWell", [account_label])
}

/// A team the account belongs to.
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(default)]
pub struct Team {
    pub id: String,
    pub name: String,
}

/// Switch Active Team's `team` (an id or a name): the team to select, or none when it is the
/// active one already.
pub fn team(
    teams: &[Team],
    active: Option<&str>,
    asked: Option<&str>,
) -> Result<Option<String>, Said> {
    if teams.is_empty() {
        return Err(Said::key("noTeams"));
    }
    let team = asked
        .and_then(|asked| teams.iter().find(|team| team.id == asked || team.name == asked))
        .ok_or_else(|| Said::with("noSuchTeam", [asked.unwrap_or("")]).invalid_target())?;
    Ok((Some(team.id.as_str()) != active).then(|| team.id.clone()))
}

/// Why Set Up GitHub will not use the App, as the GitHub App check answered (`ready` is none).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GitHubApp {
    Ready,
    NotConnected,
    NotConfigured,
    Unknown,
}

/// What Set Up GitHub's question says: the App's helper, else the machine's own sign-in with the
/// fallback's reason first. The parts are the app's strings, said in order; the bodies name the
/// machine's git identity (`—` for a missing name or email).
pub fn github_confirm(name: Option<&str>, email: Option<&str>, app: GitHubApp) -> Vec<Said> {
    let named = name.is_some() || email.is_some();
    let identity = [name.unwrap_or("—"), email.unwrap_or("—")];
    let body = |key: &'static str, bare: &'static str| {
        if named { Said::with(key, identity) } else { Said::key(bare) }
    };
    let reason = match app {
        GitHubApp::Ready => {
            return vec![body("gitHubAppConfirmBody", "gitHubAppConfirmNoIdentity")];
        }
        GitHubApp::NotConnected => "gitHubFallbackNotConnected",
        GitHubApp::NotConfigured => "gitHubFallbackNotConfigured",
        GitHubApp::Unknown => "gitHubFallbackUnknown",
    };
    vec![Said::key(reason), body("gitHubConfirmBody", "gitHubConfirmNoIdentity")]
}

/// An error's own words, without a trailing period (it sits inside a sentence).
pub fn detail(text: &str) -> String {
    text.trim().trim_end_matches('.').to_owned()
}

/// The refusal of a failed port op, with the machine and port named: the plan's forward limit
/// (`portLimit`), else what failed (`portFailed`, its detail last).
pub fn port_failure(code: Option<&str>, text: &str, names: &PortNames) -> Said {
    match code {
        Some("cmux.cloud.port_limit") => names.said("portLimit", &[]),
        _ => names.said("portFailed", &[text.trim().trim_end_matches('.')]),
    }
}

/// The machine changes an agent or a script runs with no Allow: they only change the size of, or
/// add a snapshot of, one of the person's own machines, which counts on their plan and nothing
/// else (Leo, 2026-11-18, on the Allow card for an agent's resize: "this shouldnt wait"). A new
/// machine (create, restore, fork) and a delete still ask.
pub const UNASKED_CHANGES: [&str; 3] =
    ["cloudResizeMachine", "palette.cloud.snapshot", "palette.cloud.promoteTemplate"];

/// How an agent's or a script's machine change reaches the person.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangeGate {
    /// It waits for the person's Allow (the consent card) before it runs.
    pub asks: bool,
    /// A toast once it ran.
    pub toast: bool,
}

/// The gate of `action`'s change when an agent or a script runs it (a person's own run is never
/// gated). Only what needs the person interrupts them: a change that makes or deletes something
/// asks first, in its consent card. A change that ran never toasts: an agent's resize of a
/// lane's machine is routine, the person was not looking at it, and the run's answer (the
/// machine's id and new size) and the machine's row already record it (Leo, 2026-11-27, on
/// "Resize Machine by an agent or a script: lane-…, disk: 128": "also why are we showing this").
pub fn change_gate(action: &str) -> ChangeGate {
    ChangeGate { asks: !UNASKED_CHANGES.contains(&action), toast: false }
}

#[cfg(test)]
#[path = "decide/tests.rs"]
mod tests;
