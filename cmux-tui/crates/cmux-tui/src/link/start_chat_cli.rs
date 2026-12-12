//! `cmux link start-chat plan|pin|copy`: the bookkeeping of a new chat's
//! first send that runs in Cloud (`cloud.startChat`, the App's
//! `CloudStartChat`), moved out of Swift so it builds and tests on Linux
//! (Leo, 2026-10-30: "AS MUCH RUST AS POSSIBLE INSTEAD OF SWIFT"). The App
//! lists its Cloud machines, makes the one a plan asks for, opens the chat
//! and closes its own tab; what decides is here:
//!
//! - `plan --request JSON`: the machine the send takes ([`pick::destination`]):
//!   (for a send from a project folder, on the
//!   personal account, with the cmux credential on stdin
//!   (`credential_on_stdin`): the platform's workspace machine, as `ensure`
//!   makes it, pinned like any other and answered with `ensured`; the App
//!   makes it only when the platform made none)
//!   the one its first try took while that machine exists; else a new one
//!   named for chats, even for a send from a Mac workspace that already has
//!   one; and the send's keys ([`Keys`]). One machine per Cloud start: the
//!   plan's ensure names no project and, as its workspace, the send's own
//!   create key, so the platform makes each start its own machine, new ones
//!   until the plan's machine cap (leo-workspace `design/cloud.md`; Leo,
//!   2026-11-06: "one workspace per machine ... just arbitrarily many until
//!   you hit the cap"). A machine
//!   that exists is pinned to the send before anything runs there, so a
//!   retry of the send names it.
//! - `pin --key K --account A --machine ID [--workspace W]`: pins the send
//!   to the machine the App just made for it, and makes it the workspace's
//!   when the workspace has none yet and no other workspace has it.
//! - `copy --key K --account A --machine ID --socket PATH --local ROOT
//!   [--subpath SUB] --work-root R...`: puts ROOT in a folder of the send's
//!   own on the machine (`cmux link seed push`: seeded from its GitHub
//!   remote, else copied), trying each work root in turn, unless this send's
//!   copy already finished there: a second push would overwrite what the chat
//!   changed since. Answers the chat's folder there, and how it got there:
//!   `mode` (`seed` or `copy`), `fallback_code`, `fallback_why` and
//!   `install_url` when a seed copied instead, `skipped_files`, and `filling`
//!   when a seed answered at the chat's head while the machine fills the rest
//!   ([`push`]). The push's
//!   progress lines go to stderr; `--acpmux-home H` adds `source_trusted` ([`trust`]).
//! - `trust --folder F --acpmux-home H`: the same trust answer for `F`, read
//!   before any machine is taken, so a start from a folder this Mac does not
//!   trust is refused here, never after a lease ([`trust::cli`]).
//! - `ensure --workspace W --key K [--repo OWNER/NAME] [--project-key KEY] [--ref REF] [--environment env_...]
//!   [--platform URL]`, the cmux credential on stdin: the workspace's own
//!   machine from the cmux platform (`POST /v1/workspaces/{W}/machine`), made
//!   under the plan's `create_key` so a retry gets the same one. With the
//!   folder's repository (the plan's `repo`) it boots from the repository's
//!   set-up snapshot once that is ready (zero-setup hot start), keyed by the
//!   chosen cloud environment (`cloud.startChat`'s `environment`; absent: the
//!   personal Default).
//! - `preflight --local FOLDER`: asked before any machine or lease is made for the send: every
//!   absolute folder goes on, whatever its size; attached local folders project first and fall
//!   back to the existing head-first seed or held-copy path ([`preflight`]).
//! - `import --entries JSON`: takes in the sends the App kept in its user
//!   defaults before this did ([`Ledger::import`]), once, on upgrade.
//!
//! Every send is kept under the account it began in (`account`: the user and
//! the team, as the App spells them): a team switch keeps the person signed
//! in, and a send of the previous team must never take, or copy to, this
//! team's machine. The pins live in this Mac's state folder ([`ledger`]). Output: one JSON
//! line on stdout, `{"ok":true,...}` with exit 0, or
//! `{"ok":false,"error":...,"error_code":...}` with exit 1; bad usage exits 64.

mod ledger;
mod pick;
mod place;
mod preflight;
mod project;
#[cfg(test)]
mod refusal_table_tests;
mod reservations;
mod spare_warm;
#[cfg(test)]
mod tests;
mod trust;

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use cmux_json::JsonSet as _;
use serde_json::{Value, json};

use ledger::{Ledger, Send};
use pick::{Candidate, Destination};

const USAGE: &str = "usage: cmux link start-chat plan --request JSON\n       \
cmux link start-chat pin --key KEY --account ACCOUNT --machine ID [--workspace ID]\n       \
cmux link start-chat create-begin --key KEY --account ACCOUNT --name NAME --create-key CREATE_KEY\n       \
cmux link start-chat create-sent --key KEY --account ACCOUNT --team TEAM --create-key CREATE_KEY [--route relay|direct]\n       \
cmux link start-chat create-refused --key KEY --account ACCOUNT --create-key CREATE_KEY\n       \
cmux link start-chat target-pane --key KEY --account ACCOUNT --machine ID --pane PANE\n       \
cmux link start-chat strand --key KEY --account ACCOUNT --machine ID\n       \
cmux link start-chat ensure --workspace ID --key KEY [--repo OWNER/NAME] [--project-key KEY] [--ref REF] [--environment env_ID] [--platform URL] (the cmux credential on stdin)\n       \
cmux link start-chat import --entries JSON\n       \
cmux link start-chat preflight --local FOLDER\n       \
cmux link start-chat reserve|release|warm-spare --request JSON (the session credential, then the install token, on stdin), wait-copy --machine ID --provider P\n       \
cmux link start-chat place --key KEY --account ACCOUNT --machine ID --local FOLDER [--subpath PATH] --work-root PATH...\n       \
cmux link start-chat copy --key KEY --account ACCOUNT --machine ID --socket PATH --local FOLDER [--subpath PATH] --work-root PATH... [--acpmux-home PATH] [--store PLATFORM|default] [--on-seed-refusal copy|ask] (with --store, the cmux credential on stdin)\n       \
cmux link start-chat trust --folder FOLDER --acpmux-home PATH";

/// Error code for an unwritable work root: try the next.
const PERMISSION_DENIED: &str = "fs.permission_denied";

pub(super) fn run(args: &[String]) -> i32 {
    if matches!(args.first().map(String::as_str), Some("-h" | "--help" | "help")) {
        println!("{USAGE}");
        return 0;
    }
    let Some((action, flags)) = args.split_first() else {
        eprintln!("{USAGE}");
        return 64;
    };
    let Some(flags) = Flags::parse(flags) else {
        eprintln!("{USAGE}");
        return 64;
    };
    let Some(ledger) = ledger::path() else {
        println!(
            "{}",
            refused("ledger_failed", "this Mac has no state folder to keep the send's machine in")
        );
        return 1;
    };
    let answer = match action.as_str() {
        "plan" => flags.one("--request").map(|request| {
            plan_with(&ledger, request, &mut std::io::stdin().lock(), &|ensure, credential| {
                ensure.post(credential)
            })
        }),
        "pin" => match (flags.key(), flags.account(), flags.one("--machine"), flags.workspace()) {
            (Some(key), Some(account), Some(machine), Some(workspace)) => Some(pin_with_provider(
                &ledger,
                &key,
                account,
                machine,
                workspace,
                flags.one("--provider"),
            )),
            _ => None,
        },
        "create-begin" => {
            match (flags.key(), flags.account(), flags.one("--name"), flags.one("--create-key")) {
                (Some(key), Some(account), Some(name), Some(create_key)) => {
                    Some(create_begin_with_provider(
                        &ledger,
                        &key,
                        account,
                        name,
                        create_key,
                        flags.one("--provider"),
                    ))
                }
                _ => None,
            }
        }
        "create-sent" => {
            // `--route relay|direct`: how the create goes out; not given, the relay.
            let route = match flags.all("--route").as_slice() {
                [] => Some(None),
                [route] if ["relay", "direct"].contains(route) => Some(Some(*route)),
                _ => None,
            };
            match (
                flags.key(),
                flags.account(),
                flags.one("--team"),
                flags.one("--create-key"),
                route,
            ) {
                (Some(key), Some(account), Some(team), Some(create_key), Some(route)) => {
                    Some(create_sent(&ledger, &key, account, team, create_key, route))
                }
                _ => None,
            }
        }
        "create-refused" => match (flags.key(), flags.account(), flags.one("--create-key")) {
            (Some(key), Some(account), Some(create_key)) => {
                Some(create_refused(&ledger, &key, account, create_key))
            }
            _ => None,
        },
        "target-pane" => {
            match (flags.key(), flags.account(), flags.one("--machine"), flags.one("--pane")) {
                (Some(key), Some(account), Some(machine), Some(pane)) => {
                    Some(target_pane(&ledger, &key, account, machine, pane))
                }
                _ => None,
            }
        }
        "strand" => match (flags.key(), flags.account(), flags.one("--machine")) {
            (Some(key), Some(account), Some(machine)) => {
                Some(strand(&ledger, &key, account, machine))
            }
            _ => None,
        },
        "copy" => StartCopy::of(&flags).map(|copy| {
            // `--store PLATFORM|default`: content store, credential on stdin.
            if let Some(platform) = flags.one("--store")
                && let Err(error) =
                    super::sync_cli::store_from_stdin(platform, &mut std::io::stdin().lock())
            {
                eprintln!("{}", json!({"store": {"used": false, "error": error}}));
            }
            copy.run(&ledger, &|socket: &Path, local: &Path, remote: &str| {
                if copy.seed_only {
                    push_seed_only(socket, local, remote, &copy.subpath, &copy.key)
                } else {
                    push(socket, local, remote, &copy.subpath, &copy.key)
                }
            })
        }),
        "place" => place::run(&flags, &ledger),
        "import" => flags.one("--entries").map(|entries| import(&ledger, entries)),
        "preflight" => flags.one("--local").map(preflight::run),
        "trust" => trust::cli(&flags),
        "ensure" => Ensure::of(&flags).map(|ensure| ensure.run(&mut std::io::stdin().lock())),
        "reserve" => {
            reservations::run(&flags, reservations::Action::Reserve, &mut std::io::stdin().lock())
        }
        "release" => {
            reservations::run(&flags, reservations::Action::Release, &mut std::io::stdin().lock())
        }
        "warm-spare" | "wait-copy" => spare_warm::cli(action, &flags, &ledger),
        _ => None,
    };
    let Some(answer) = answer else {
        eprintln!("{USAGE}");
        return 64;
    };
    println!("{answer}");
    if answer["ok"] == json!(true) { 0 } else { 1 }
}

/// Keys of send `key` (lowercased).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Keys {
    /// Create idempotency key: a lost answer's retry never pays for a second VM.
    pub(super) create: String,
    /// Chat tab creation key: a retry never opens a second chat.
    pub(super) tab: String,
    /// Send's own work-root folder so same-folder chats don't clash; a subfolder per
    /// copy ([`StartCopy::run`]).
    pub(super) place: String,
}

impl Keys {
    pub(super) fn of(key: &str) -> Self {
        let key = key.to_lowercase();
        Self {
            create: format!("cloud-start-chat-{key}"),
            tab: format!("cloud-start-chat-{key}"),
            place: format!("chats/{key}"),
        }
    }

    /// `create_routes`: this ledger keeps routes, so the App may create direct.
    fn json(&self) -> Value {
        json!({"create_key": self.create, "tab_key": self.tab, "remote_place": self.place, "create_routes": true})
    }
}

/// A send's key: the page's UUID, as `AgentPaneCloudStart` checked it.
pub(super) fn valid_key(key: &str) -> bool {
    key.len() == 36
        && key.char_indices().all(|(index, char)| match index {
            8 | 13 | 18 | 23 => char == '-',
            _ => char.is_ascii_hexdigit(),
        })
}

fn refused(code: &str, error: impl std::fmt::Display) -> Value {
    json!({"ok": false, "error": error.to_string(), "error_code": code})
}

#[allow(clippy::arithmetic_side_effects, reason = "epoch milliseconds conversion")]
fn now_millis() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|value| value.as_secs_f64() * 1_000.0)
        .unwrap_or_default()
}

/// Times the clone row only.
fn copy_progress(
    mut answer: Value,
    state: &str,
    phase: &str,
    started_at: f64,
    finished_at: f64,
) -> Value {
    if let Some(object) = answer.as_object_mut() {
        object.insert("seed_state".into(), json!(state));
        object.insert("seed_phase".into(), json!(phase));
        object.insert("seed_started_at".into(), json!(started_at));
        object.insert("seed_finished_at".into(), json!(finished_at));
    }
    answer
}

/// The App's spelling of an account.
pub(super) fn valid_account(account: &str) -> bool {
    account.len() <= 512 && !account.chars().any(char::is_control)
}

/// A Mac workspace's id, as the App spells it: 1 to 128 printable characters.
pub(super) fn valid_workspace(workspace: &str) -> bool {
    (1..=128).contains(&workspace.chars().count()) && !workspace.chars().any(char::is_control)
}

/// `plan` input: send, account, workspace, listed machines, signed-in `user`.
#[derive(serde::Deserialize)]
struct PlanRequest {
    key: String,
    account: String,
    /// Who is signed in (the server's user id): only a machine they made is reused.
    #[serde(default)]
    user: Option<String>,
    /// The Mac workspace of the tab that sent; None for a send from no workspace.
    #[serde(default)]
    workspace: Option<String>,
    /// Until the list loads, pinned machines stay (maybe new, unlisted).
    #[serde(default)]
    loaded: bool,
    /// Listed: pinned retries keep, new sends reuse; titles keep names unique.
    #[serde(default)]
    machines: Vec<Candidate>,
    /// Readiness selected a machine login for Claude ahead of automatic placement.
    #[serde(default)]
    claude_machine_login: bool,
    /// Stored, unlisted machines: pins keep them, never picked.
    #[serde(default)]
    stored: Vec<String>,
    /// The chat's folder on this Mac: its GitHub `origin` is the plan's `repo`.
    #[serde(default)]
    local: Option<String>,
    /// Chosen environment, echoed for `ensure`.
    #[serde(default)]
    environment: Option<String>,
    /// Credential on stdin: personal local sends get the workspace machine.
    #[serde(default)]
    credential_on_stdin: bool,
    /// Explicit: reservations never imply it.
    #[serde(default)]
    ensure_project: Option<bool>,
    #[serde(default)]
    reservation_key: Option<String>,
    /// The listed machine where Settings sign-in completed for this send.
    #[serde(default)]
    machine: Option<String>,
    #[serde(default)]
    platform: Option<String>,
    /// An explicit infrastructure provider. Omitted preserves the backend default.
    #[serde(default)]
    provider: Option<String>,
    /// `preflight`'s `needed_size`; none or `sm` is chat size. Larger never gets a warm spare.
    #[serde(default)]
    size: Option<String>,
    /// `preflight`'s `estimate_bytes`, for refusals and `disk_gib`.
    #[serde(default)]
    bytes: Option<u64>,
    /// Plan's largest size (`cloudMachine.list` `plan.max_size`) caps `disk_gib` growth;
    /// none or off-ladder: nothing grows.
    #[serde(default)]
    plan_max: Option<String>,
    /// Auto-picked machines that "didn't connect": never retaken; a pin not made for it
    /// drops; else a new machine ([`pick::Candidate::unreachable`]). Never a chosen `machine`.
    #[serde(default)]
    unreachable: Vec<String>,
    /// The composer's Cloud options: environment variables for the chat (`folder`: the chat's folder and agent;
    /// `dependency`: installs and builds). Accepted and checked here; applying them on the machine is the
    /// environment-variable work's hook ([`PlanRequest::cloud_options`]).
    #[serde(default)]
    env_vars: Vec<PlanEnvVar>,
    /// Composer Cloud options: hosted MCP server ids (`/v1/mcp-servers`), validated here and applied
    /// per chat at `agent-session-start` (so they never skip a warm spare). Absent: every server; `[]`: none.
    #[serde(default)]
    mcp_servers: Option<Vec<String>>,
}

/// One `env_vars` entry of a plan request: a `value` or a `secret_ref` (a vault item name), never both.
#[derive(serde::Deserialize, Debug, Clone, PartialEq, Eq)]
// skew: strict a secret-bearing entry with a key this build doesn't know fails the plan, never starts a chat without it
#[serde(deny_unknown_fields)]
pub(super) struct PlanEnvVar {
    pub(super) name: String,
    #[serde(default)]
    pub(super) value: Option<String>,
    #[serde(default)]
    pub(super) secret_ref: Option<String>,
    pub(super) scope: PlanEnvScope,
}

#[derive(serde::Deserialize, Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[serde(rename_all = "lowercase")]
pub(super) enum PlanEnvScope {
    Folder,
    Dependency,
}

/// A plan request's Cloud options, checked ([`PlanRequest::cloud_options`]).
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(super) struct CloudOptions {
    pub(super) env_vars: Vec<PlanEnvVar>,
    #[cfg_attr(not(test), allow(dead_code))]
    pub(super) mcp_servers: Option<Vec<String>>,
}

/// A POSIX environment variable name, at most 128 bytes.
fn valid_env_name(name: &str) -> bool {
    let mut chars = name.chars();
    name.len() <= 128
        && chars.next().is_some_and(|first| first == '_' || first.is_ascii_alphabetic())
        && chars.all(|ch| ch == '_' || ch.is_ascii_alphanumeric())
}

/// A platform id (an MCP server's): 1 to 128 ASCII letters, digits, `_`, `-` and `.`.
fn valid_option_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id.chars().all(|ch| ch.is_ascii_alphanumeric() || "_-.".contains(ch))
}

impl PlanRequest {
    /// The Cloud options, checked as the App checks them (`AgentPaneCloudStartOptions`); Err names the first bad one.
    /// `env_vars` skips warm spares; `mcp_servers` applies per chat at `agent-session-start`.
    fn cloud_options(&self) -> Result<CloudOptions, String> {
        if self.env_vars.len() > 200 {
            return Err("at most 200 environment variables".to_owned());
        }
        let mut seen = std::collections::HashSet::new();
        for var in &self.env_vars {
            if !valid_env_name(&var.name) {
                return Err(format!("environment variable name {:?} is not valid", var.name));
            }
            if var.value.is_some() == var.secret_ref.is_some() {
                return Err(format!("{} needs a value or a secret, not both", var.name));
            }
            if var
                .value
                .as_ref()
                .is_some_and(|value| value.len() > 32 * 1024 || value.contains('\0'))
            {
                return Err(format!("{}'s value is too long", var.name));
            }
            if !seen.insert((var.scope, var.name.as_str())) {
                return Err(format!("{} is set twice", var.name));
            }
        }
        let servers = self.mcp_servers.as_deref().unwrap_or_default();
        if servers.len() > 64 || !servers.iter().all(|id| valid_option_id(id)) {
            return Err("MCP server ids are not valid".to_owned());
        }
        Ok(CloudOptions { env_vars: self.env_vars.clone(), mcp_servers: self.mcp_servers.clone() })
    }
}

/// `ensure` with a credential.
pub(super) type EnsureCall<'a> =
    &'a dyn Fn(&Ensure, &str) -> Result<Value, crate::cli::PlatformCallError>;

/// `plan` without a platform (CLI: [`plan_with`]).
#[cfg(test)]
pub(super) fn plan(ledger: &Path, request: &str) -> Value {
    plan_with(ledger, request, &mut std::io::empty(), &|_, _| {
        Err(crate::cli::PlatformCallError::Unreachable("no platform here".into()))
    })
}

/// [`plan`], ensuring per [`ensures`].
pub(super) fn plan_with(
    ledger: &Path,
    request: &str,
    stdin: &mut dyn std::io::BufRead,
    ensure: EnsureCall<'_>,
) -> Value {
    plan_with_calls(ledger, request, stdin, ensure, &|call, credential| call.post(credential))
}

fn plan_with_calls(
    ledger: &Path,
    request: &str,
    stdin: &mut dyn std::io::BufRead,
    ensure: EnsureCall<'_>,
    reservation: reservations::Transport<'_>,
) -> Value {
    let mut request: PlanRequest = match serde_json::from_str(request) {
        Ok(request) => request,
        Err(error) => return refused("bad_request", error),
    };
    if !valid_key(&request.key) {
        return refused("bad_request", "the send's key is not a UUID");
    }
    if !valid_account(&request.account) {
        return refused("bad_request", "the account is too long or has control characters");
    }
    if request
        .provider
        .as_deref()
        .is_some_and(|provider| !matches!(provider, "gcp" | "own-host" | "freestyle"))
    {
        return refused("bad_request", "the provider must be gcp, own-host or freestyle");
    }
    if request
        .size
        .as_deref()
        .is_some_and(|size| !matches!(size, "sm" | "md" | "lg" | "xl" | "2xl"))
    {
        return refused(
            "bad_request",
            "the size is not a Cloud machine size (sm, md, lg, xl, 2xl)",
        );
    }
    let workspace = request.workspace.as_deref();
    if workspace.is_some_and(|workspace| !valid_workspace(workspace)) {
        return refused(
            "bad_request",
            "the workspace id is empty, too long or has control characters",
        );
    }
    if request.environment.as_deref().is_some_and(|id| !valid_environment(id)) {
        return refused("bad_request", "the environment is not a cloud environment id (env_...)");
    }
    if request.reservation_key.as_deref().is_some_and(|key| !valid_key(key)) {
        return refused("bad_request", "the reservation key is not a UUID");
    }
    // The composer's Cloud options (variables, MCP servers): refused whole when malformed, else carried to their
    // hook (`PlanRequest::cloud_options`). A start that sets variables never takes a warm spare: the spare was made
    // without them. MCP servers are the chat's own (`agent-session-start`), so any machine takes them.
    let cloud_options = match request.cloud_options() {
        Ok(options) => options,
        Err(why) => return refused("bad_request", why),
    };
    if !cloud_options.env_vars.is_empty() {
        request.reservation_key = None;
    }
    // Warm spares are all default-provider `sm`.
    let compose_key = request.reservation_key.clone();
    if request.environment.is_some()
        || larger_than_chat(request.size.as_deref())
        || request.provider.is_some()
    {
        request.reservation_key = None;
    }
    let selected = request.machine.as_ref();
    let environment = request.environment.as_deref();
    if let Some(id) = selected {
        let Some(vm) = request.machines.iter().find(|vm| &vm.id == id && request.loaded) else {
            return refused("not_found", "the selected machine is no longer listed");
        };
        if !vm.matches_environment(environment) {
            return environment_mismatch();
        }
        if let Some(refusal) =
            preflight::too_small(request.size.as_deref(), request.bytes, &vm.preflight_machine())
        {
            return refusal;
        }
    }
    let mut keys = Keys::of(&request.key);
    let send = Send::new(&request.key, &request.account);
    match Ledger::update(ledger, |pins| {
        selected.is_none().then(|| pins.pending_create(&send)).flatten()
    }) {
        Ok(Some(pending)) => {
            if pending.provider.as_deref() != request.provider.as_deref() {
                return refused(
                    "provider_conflict",
                    "this send is already pinned to another provider",
                );
            }
            if let Some(key) = &pending.create_key {
                keys.create = key.clone();
            }
            if !pending.refused {
                return json!({"ok": true, "machine": null, "new_name": pending.name,
            "create_team": pending.team, "create_sent": pending.sent, "create_key": keys.create,
            "create_route": pending.route, "create_routes": true,
            "tab_key": keys.tab, "remote_place": keys.place});
            }
        }
        Ok(None) => {}
        Err(error) => return refused("ledger_failed", format!("{error:#}")),
    }
    for vm in &mut request.machines {
        vm.claude_ready = request.claude_machine_login
            && vm.claude_ready
            && preflight::too_small(
                request.size.as_deref(),
                request.bytes,
                &vm.preflight_machine(),
            )
            .is_none();
        vm.unreachable = selected.is_none() && request.unreachable.contains(&vm.id);
    }
    let planned = Ledger::update(ledger, |pins| {
        // Unreachable pin: drop it for a new pick, unless made for this send.
        if selected.is_none()
            && let Some(pinned) = pins.machine(&send)
            && request.unreachable.contains(&pinned)
            && !pins.made(&send, &pinned)
        {
            pins.forget(&send);
        }
        let pinned = pins.machine(&send);
        let destination = if let Some(id) = selected {
            Destination::Machine(id.clone())
        } else {
            pick::destination(
                &send,
                pins,
                &request.machines,
                &request.stored,
                request.loaded,
                environment,
            )
        };
        if request.provider.is_some()
            && pins.provider(&send).as_deref() != request.provider.as_deref()
            && matches!(destination, Destination::Machine(_))
        {
            return Err(anyhow::anyhow!("this send is already pinned to another provider"));
        }
        // `destination` answers `New` unless this send's first try took a machine.
        if let Destination::Machine(id) = &destination {
            pins.record_made_with_provider(id, &send, false, request.provider.as_deref());
            // Retries keep their machine; another workspace's never becomes ours.
            if let Some(workspace) = workspace {
                pick::claim(pins, workspace, &request.account, id);
            }
        }
        let reused_ready = matches!(&destination, Destination::Machine(id)
            if selected.is_none() && pinned.as_ref() != Some(id));
        Ok((destination, reused_ready))
    })
    .and_then(|planned| planned);
    if matches!(&planned, Ok((Destination::EnvironmentMismatch, _))) {
        return environment_mismatch();
    }
    let repo = request.local.as_deref().and_then(folder_repo);
    let project_key = if matches!(&planned, Ok((Destination::New, _))) {
        match request.local.as_deref().map(|local| project::folder_key(ledger, local)).transpose() {
            Ok(key) => key.flatten(),
            Err(error) => return refused("ledger_failed", format!("{error:#}")),
        }
    } else {
        None
    };
    // One read: ensure and bind share a session.
    let (mut credential, mut install) = (String::new(), String::new());
    if request.credential_on_stdin
        && (request.reservation_key.is_some()
            || (compose_key.is_some() && matches!(&planned, Ok((_, true))))
            || ensures(&request, project_key.as_deref()))
    {
        let _ = stdin.read_line(&mut credential).and_then(|_| stdin.read_line(&mut install));
    }
    let credential = (credential.trim(), install.as_str()); // the bind's team: the install token's
    let mut line = keys.json();
    let fields = match planned {
        Ok((Destination::EnvironmentMismatch, _)) => return environment_mismatch(),
        Ok((Destination::Machine(id), reused_ready)) => {
            let (pane, made) = match Ledger::update(ledger, |pins| pins.retry_facts(&send, &id)) {
                Ok(facts) => facts,
                Err(error) => return refused("ledger_failed", format!("{error:#}")),
            };
            // Pinned disk too small: nothing goes there.
            let listed = request.machines.iter().find(|machine| machine.id == id);
            let machine = preflight::Machine {
                id: &id,
                title: listed.map_or(id.as_str(), |machine| machine.title.as_str()),
                disk_bytes: listed
                    .and_then(|machine| u64::try_from(machine.disk_mb?).ok())
                    .map(|mb| mb.saturating_mul(1024 * 1024)),
            };
            if let Some(refusal) =
                preflight::too_small(request.size.as_deref(), request.bytes, &machine)
            {
                return refusal;
            }
            // Ready reuse: release the spare; pinned retries may own it, so skip.
            if let Some(key) = compose_key.filter(|_| reused_ready && !credential.0.is_empty()) {
                let _ = reservation(
                    &reservations::Call {
                        action: reservations::Action::Release,
                        compose_key: key.to_lowercase(),
                        send_key: None,
                        environment: request.environment.clone(),
                        platform: request.platform.clone(),
                        team: spare_warm::install_team(credential.1),
                    },
                    credential.0,
                );
            }
            // `falls_back`: auto-picked; if it can't connect the App replans it `unreachable` on a
            // new machine, never "didn't connect" (cmux#64395).
            let falls_back = selected.is_none() && made.is_null();
            json!({"ok": true, "machine": id, "target_pane": pane, "ensured": made, "falls_back": falls_back})
        }
        Ok((Destination::New, _)) if ensures(&request, project_key.as_deref()) => {
            let ask = Ensure {
                // The send's create key, not the workspace id: the platform binds one machine per name, so
                // a second chat would get the first's machine. Retries reuse the key and machine.
                workspace: keys.create.clone(),
                create_key: keys.create,
                // Admit the machine first. The local folder is hydrated after admission by projection,
                // git carry, or the existing held-copy fallback, so the platform does not clone it here.
                repo: None,
                // No project key: one workspace per machine.
                project_key: None,
                git_ref: None,
                environment: request.environment.clone(),
                platform: request.platform.clone(),
                reservation_key: request.reservation_key.clone(),
                reservation_send_key: request
                    .reservation_key
                    .as_ref()
                    .map(|_| request.key.to_lowercase()),
                size: request.size.clone().filter(|_| larger_than_chat(request.size.as_deref())),
                // Sent only with a size above the chat size (`body`).
                disk_gib: preflight::grown_disk_gib(
                    request.size.as_deref(),
                    request.bytes,
                    request.plan_max.as_deref(),
                ),
            };
            // Machine route needs the install token (team claim); sessions got 401.
            let ensure_with = ensure_credential(credential);
            let answer = if ensure_with.is_empty() {
                Err(crate::cli::PlatformCallError::Status { status: 401, code: "", facts: None })
            } else {
                ensure(&ask, ensure_with)
            };
            match answer {
                Ok(body) => {
                    let disk = preflight::ensured_disk_bytes(&body);
                    let body_title = ["/machine/name", "/machine/title", "/machine/slug"]
                        .iter()
                        .find_map(|pointer| body.pointer(pointer).and_then(Value::as_str))
                        .map(str::to_owned);
                    let line = ensure_answer(Ok(body));
                    let Some(id) = line.get("machine").and_then(Value::as_str) else { return line };
                    let made = line.get("created") == Some(&json!(true)); // pinned before the App opens anything there
                    if let Some(selected) = environment
                        && !ensured_in_environment(&line, selected)
                        && !(can_use_environment_cache(&line, selected)
                            && request
                                .machines
                                .iter()
                                .any(|vm| vm.id == id && vm.matches_environment(environment)))
                    {
                        return environment_mismatch();
                    }
                    if let Err(error) = Ledger::update(ledger, |pins| {
                        pins.record_made(id, &send, made);
                        if let Some(workspace) = workspace {
                            pick::claim(pins, workspace, &request.account, id);
                        }
                    }) {
                        return refused("ledger_failed", format!("{error:#}"));
                    }
                    // Ensure returns the machine at its size; too small: no clone or copy (pinned, so retries
                    // match). Name from the App's list, else the id.
                    let listed = request.machines.iter().find(|machine| machine.id == id);
                    let machine = preflight::Machine {
                        id,
                        title: body_title
                            .as_deref()
                            .or(listed.map(|machine| machine.title.as_str()))
                            .unwrap_or(id),
                        disk_bytes: disk,
                    };
                    // Folder outgrows the plan's sizes and the disk came below floor (`disk_gib` ignored):
                    // the plan's size refusal with upgrade.
                    if let Some(refusal) = preflight::outgrown_plan(
                        ask.size.as_deref(),
                        request.bytes,
                        request.plan_max.as_deref(),
                        &machine,
                    ) {
                        return refusal;
                    }
                    if let Some(refusal) =
                        preflight::too_small(ask.size.as_deref(), request.bytes, &machine)
                    {
                        return refusal;
                    }
                    json!({"ok": true, "machine": id, "ensured": {
                        "created": line.get("created"), "snapshot": line.get("snapshot"),
                        "environment": line.get("environment"),
                        "environment_id": line.get("environment_id"), "setup": line.get("setup"),
                        "selected_environment": environment,
                    }})
                }
                // The platform made no machine: the App makes it, as before.
                Err(error) if made_no_machine(&error) => reservation_destination(
                    ledger,
                    &request,
                    &send,
                    workspace,
                    credential,
                    reservation,
                ),
                // A retry's key finds any machine it made.
                Err(error) => return ensure_answer(Err(error)),
            }
        }
        Ok((Destination::New, _)) => {
            reservation_destination(ledger, &request, &send, workspace, credential, reservation)
        }
        Err(error) => return refused("ledger_failed", format!("{error:#}")),
    };
    if let (Value::Object(line), Value::Object(fields)) = (&mut line, fields) {
        line.extend(fields);
        line.insert("repo".into(), json!(repo));
        line.insert("project_key".into(), json!(project_key));
        line.insert("environment".into(), json!(request.environment));
    }
    line
}

/// Binds only for a new machine; a timed-out bind fails the send for a same-key retry.
fn reservation_destination(
    ledger: &Path,
    request: &PlanRequest,
    send: &Send,
    workspace: Option<&str>,
    (credential, install): (&str, &str),
    transport: reservations::Transport<'_>,
) -> Value {
    let cold = || {
        json!({"ok": true, "machine": null,
        "new_name": pick::new_machine_name(request.machines.iter().map(|m| m.title.as_str()), request.local.as_deref())})
    };
    let Some(compose_key) = &request.reservation_key else { return cold() };
    if credential.is_empty() {
        return refused("unauthorized", "no session credential for the reserved machine");
    }
    let answer = transport(
        &reservations::Call {
            action: reservations::Action::Bind,
            compose_key: compose_key.to_lowercase(),
            send_key: Some(request.key.to_lowercase()),
            environment: request.environment.clone(),
            platform: request.platform.clone(),
            team: spare_warm::install_team(install),
        },
        credential,
    );
    let body = match answer {
        Ok(body) => body,
        Err(error) if reservations::unbound(&error) => return cold(),
        Err(error) => return reservations::answer(Err(error)),
    };
    let Some(machine) = reservations::machine(&body) else {
        return refused("bad_answer", "the cmux platform bound no readable machine");
    };
    if let Err(error) = Ledger::update(ledger, |pins| {
        pins.record(machine, send);
        if let Some(workspace) = workspace {
            pick::claim(pins, workspace, &request.account, machine);
        }
    }) {
        return refused("ledger_failed", format!("{error:#}"));
    }
    json!({"ok": true, "machine": machine})
}

/// Above `sm`, the chat size (and default).
fn larger_than_chat(size: Option<&str>) -> bool {
    size.is_some_and(|size| size != "sm")
}

/// Install token (team claim, as the machine route checks), else the session's.
fn ensure_credential<'a>((session, install): (&'a str, &'a str)) -> &'a str {
    match install.trim() {
        "" => session,
        token => token,
    }
}

/// Workspace machine: project key (local folder), personal account (`user/`, no team),
/// and a credential.
fn ensures(request: &PlanRequest, project_key: Option<&str>) -> bool {
    if request.provider.is_some() {
        return false;
    }
    let personal = request
        .account
        .split_once('/')
        .is_some_and(|(user, team)| !user.is_empty() && team.is_empty());
    project_key.is_some()
        && personal
        && request.credential_on_stdin
        && request.ensure_project.unwrap_or(true)
}

/// A failed ensure made no machine, so the App may: a non-environment 404, refused sign-in,
/// none configured or admitted. Caps, plan, rate limits, machine state are final
/// (cmux-platform#1192); an App create hits them again (a 403 at the VM limit did).
pub(super) fn made_no_machine(error: &crate::cli::PlatformCallError) -> bool {
    use crate::cli::PlatformCallError as E;
    match error {
        E::Status { code: "cloud_environment.not_found", .. } => false,
        E::Status { code, .. }
            if *code != "auth.forbidden"
                && cmux_cloud_machine::refusals::platform(code).is_some() =>
        {
            false
        }
        E::Status { status: 401 | 403 | 404, .. } => true,
        E::Status {
            code: "workspace_machine.unconfigured" | "workspace_machine.not_admitted",
            ..
        } => true,
        _ => false,
    }
}

fn ensured_in_environment(line: &Value, selected: &str) -> bool {
    let Some(actual) = line["environment_id"].as_str() else { return false };
    actual == selected
        || (selected.starts_with("env_") && actual.starts_with("denv_") && line["created"] == true)
}

fn can_use_environment_cache(line: &Value, selected: &str) -> bool {
    line["environment_id"]
        .as_str()
        .is_none_or(|actual| selected.starts_with("env_") && actual.starts_with("denv_"))
}

fn environment_mismatch() -> Value {
    refused(
        "environment_mismatch",
        "The chosen machine cannot serve the selected Cloud environment.",
    )
}

/// `env_` and 24 hex digits.
pub(super) fn valid_environment(id: &str) -> bool {
    let (prefix, hex) = if let Some(hex) = id.strip_prefix("env_") {
        ("env_", hex)
    } else if let Some(hex) = id.strip_prefix("denv_") {
        ("denv_", hex)
    } else {
        return false;
    };
    id.len() == prefix.len() + 24
        && hex.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

/// `owner/name`, GitHub chars, ≤140 bytes.
pub(super) fn valid_repo(repo: &str) -> bool {
    let part = |part: &str| {
        !part.is_empty()
            && part != "."
            && part != ".."
            && part
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
    };
    repo.len() <= 140
        && matches!(repo.split_once('/'), Some((owner, name)) if part(owner) && part(name))
}

/// `local`'s GitHub `origin`, read from config, never by running git (no hooks, `GIT_*`,
/// CLT prompt or credential wait).
fn folder_repo(local: &str) -> Option<String> {
    let local = Path::new(local);
    if !local.is_absolute() {
        return None;
    }
    let config = std::fs::read_to_string(git_common_dir(local)?.join("config")).ok()?;
    github_repo(&origin_url(&config)?)
}

/// Memory project id (`cmux link memory plan`): normalised remote, else the ledger's
/// folder id; `None` if neither.
pub(in crate::link) fn memory_project_id(
    ledger: Option<&Path>,
    folder: &Path,
) -> anyhow::Result<Option<String>> {
    let Some(local) = folder.to_str() else { return Ok(None) };
    match ledger {
        Some(ledger) => project::folder_key(ledger, local),
        None => Ok(git_common_dir(folder)
            .and_then(|dir| std::fs::read_to_string(dir.join("config")).ok())
            .and_then(|config| origin_url(&config))
            .and_then(|remote| project::remote_key(&remote))),
    }
}

/// The start-chat ledger this Mac keeps, if it has a state folder.
pub(in crate::link) fn default_ledger() -> Option<PathBuf> {
    ledger::path()
}

/// Config dir of `folder`'s repo: nearest `.git`, via `gitdir:` and `commondir`.
fn git_common_dir(folder: &Path) -> Option<PathBuf> {
    let dot_git =
        folder.ancestors().map(|dir| dir.join(".git")).find(|dot_git| dot_git.exists())?;
    if dot_git.is_dir() {
        return Some(dot_git);
    }
    let link = std::fs::read_to_string(&dot_git).ok()?;
    let gitdir = link.lines().find_map(|line| line.strip_prefix("gitdir:"))?.trim();
    let gitdir = dot_git.parent()?.join(gitdir);
    match std::fs::read_to_string(gitdir.join("commondir")) {
        Ok(common) => Some(gitdir.join(common.trim())),
        Err(_) => Some(gitdir),
    }
}

/// Origin's `url` (last wins, as git).
pub(super) fn origin_url(config: &str) -> Option<String> {
    let mut in_origin = false;
    let mut url = None;
    for line in config.lines().map(str::trim) {
        if let Some(section) = line.strip_prefix('[') {
            let section = section.split(']').next().unwrap_or("");
            let (name, sub) = section.split_once(char::is_whitespace).unwrap_or((section, ""));
            in_origin = name.eq_ignore_ascii_case("remote") && sub.trim() == "\"origin\"";
        } else if in_origin
            && let Some((key, value)) = line.split_once('=')
            && key.trim().eq_ignore_ascii_case("url")
        {
            url = Some(value.trim().trim_matches('"').to_string());
        }
    }
    url
}

/// GitHub URL's `owner/name` (any form); else None.
pub(super) fn github_repo(url: &str) -> Option<String> {
    let rest = ["https://", "http://", "ssh://", "git+ssh://"].iter().find_map(|scheme| {
        url.split_at_checked(scheme.len())
            .filter(|(head, _)| head.eq_ignore_ascii_case(scheme))
            .map(|(_, rest)| rest)
    });
    let path = match rest {
        Some(rest) => {
            let (host, path) = rest.split_once('/')?;
            let host = host.rsplit('@').next()?;
            host.eq_ignore_ascii_case("github.com").then_some(path)?
        }
        None => {
            // scp-like: [user@]github.com:owner/name
            let (host, path) = url.split_once(':')?;
            let host = host.rsplit('@').next()?;
            host.eq_ignore_ascii_case("github.com").then_some(path)?
        }
    };
    let path = path.trim_end_matches('/');
    let path = path.strip_suffix(".git").unwrap_or(path);
    valid_repo(path).then(|| path.to_string())
}

/// `ensure`: the Mac workspace's own machine from the cmux platform.
pub(super) struct Ensure {
    workspace: String,
    create_key: String,
    repo: Option<String>,
    /// Shares that project's machine.
    project_key: Option<String>,
    git_ref: Option<String>,
    environment: Option<String>,
    platform: Option<String>,
    reservation_key: Option<String>,
    reservation_send_key: Option<String>,
    /// Sent above chat size ([`ENSURE_SIZE_FIELD`]).
    size: Option<String>,
    /// Extra disk ([`preflight::grown_disk_gib`]).
    disk_gib: Option<u64>,
}

/// Ladder size; omitted for `sm` (old platforms).
pub(super) const ENSURE_SIZE_FIELD: &str = "size";
/// Grown disk, GiB. Additive: old platforms make the size's disk, fine if it fits, else
/// [`preflight::outgrown_plan`].
pub(super) const ENSURE_DISK_FIELD: &str = "disk_gib";

impl Ensure {
    fn of(flags: &Flags) -> Option<Self> {
        let optional = |name: &str| match flags.all(name).as_slice() {
            [] => Some(None),
            [value] => Some(Some(value.to_string())),
            _ => None,
        };
        let environment = optional("--environment")?;
        let git_ref = optional("--ref")?;
        if environment.as_deref().is_some_and(|id| !valid_environment(id))
            || git_ref
                .as_deref()
                .is_some_and(|r| r.is_empty() || r.len() > 200 || r.chars().any(char::is_control))
        {
            return None;
        }
        let repo = optional("--repo")?;
        if repo.as_deref().is_some_and(|repo| !valid_repo(repo)) {
            return None;
        }
        let project_key = match optional("--project-key")? {
            Some(key) => Some(project::normalize_key(&key)?),
            // No project key: needs a repo or environment (`cloud new-machine --environment`).
            None => {
                if repo.is_none() {
                    environment.as_ref()?;
                }
                None
            }
        };
        Some(Self {
            workspace: flags.workspace()??.to_string(),
            create_key: Keys::of(&flags.key()?).create,
            repo,
            project_key,
            git_ref,
            environment,
            platform: optional("--platform")?,
            reservation_key: None,
            reservation_send_key: None,
            size: None,
            disk_gib: None,
        })
    }

    /// `create_key` as client key: retries match.
    pub(super) fn body(&self) -> Value {
        let mut body = json!({"clientKey": self.create_key});
        if let Some(project_key) = &self.project_key {
            body.set("projectKey", json!(project_key));
        }
        if let Some(key) = &self.reservation_key {
            body.set("reservationKey", json!(key));
            body.set("reservationSendKey", json!(self.reservation_send_key));
        }
        if let Some(repo) = &self.repo {
            body.set("repo", json!(repo));
        }
        if let Some(git_ref) = &self.git_ref {
            body.set("ref", json!(git_ref));
        }
        if let Some(environment) = &self.environment {
            body.set("environment", json!(environment));
        }
        if let Some(size) = &self.size {
            body.set(ENSURE_SIZE_FIELD, json!(size));
            if let Some(disk_gib) = self.disk_gib {
                body.set(ENSURE_DISK_FIELD, json!(disk_gib));
            }
        }
        body
    }

    fn run(&self, stdin: &mut dyn std::io::BufRead) -> Value {
        let mut credential = String::new();
        if stdin.read_line(&mut credential).is_err() || credential.trim().is_empty() {
            return refused("unauthorized", "no cmux credential on stdin");
        }
        let mut line = ensure_answer(self.post(credential.trim()));
        if let Some(environment) = &self.environment
            && line["ok"] == true
        {
            if !ensured_in_environment(&line, environment) {
                return environment_mismatch();
            }
            line["selected_environment"] = json!(environment);
        }
        line
    }

    /// Unreachable when the platform is (bad `--platform`).
    fn post(&self, credential: &str) -> Result<Value, crate::cli::PlatformCallError> {
        let unreachable = crate::cli::PlatformCallError::Unreachable;
        let env = |name: &str| std::env::var(name).ok();
        let origin =
            crate::cli::platform_origin(self.platform.as_deref(), &env).map_err(unreachable)?;
        // Placement is slow; answers on admission.
        let platform = crate::cli::Platform::new(
            origin,
            credential.to_string(),
            std::time::Duration::from_secs(120),
        )
        .map_err(|failure| unreachable(failure.message))?;
        let path = format!("/v1/workspaces/{}/machine", percent_segment(&self.workspace));
        let mut body = platform.post(&path, self.body())?;
        // Step timings tell first setup from snapshot boot on the card. Telemetry: a failed read
        // must not strand an admitted machine.
        if let Some(environment_id) = body.pointer("/environment/id").and_then(Value::as_str) {
            let path = format!("/v1/environments/{}", percent_segment(environment_id));
            if let Ok(environment) =
                platform.get_with_timeout(&path, std::time::Duration::from_secs(10))
                && let Some(setup) = setup_state(&environment, has_snapshot(body.get("snapshot")))
                && let Some(object) = body.as_object_mut()
            {
                object.insert("setup".into(), setup);
            }
        }
        Ok(body)
    }
}

fn has_snapshot(value: Option<&Value>) -> bool {
    value.is_some_and(|value| !value.is_null() && value != &Value::Bool(false))
}

/// Checklist wire from the step record: install `done` = ran, snapshot = cached, no
/// install step = no script unless still building.
pub(super) fn setup_state(environment: &Value, snapshot: bool) -> Option<Value> {
    let status = environment.get("status").and_then(Value::as_str);
    let install = environment.get("steps").and_then(Value::as_array).and_then(|steps| {
        steps.iter().find(|step| step.get("id").and_then(Value::as_str) == Some("install"))
    });
    let install_state = install.and_then(|step| step.get("state").and_then(Value::as_str));
    if snapshot {
        return Some(json!({"state": "done", "status": "ready"}));
    }
    let Some(install) = install else {
        return (status == Some("building") || status == Some("pending"))
            .then(|| json!({"state": "running", "status": "building"}));
    };
    let mut setup = serde_json::Map::new();
    match install_state {
        Some("done") => {
            setup.insert("state".into(), json!("done"));
        }
        Some("running") | Some("pending") => {
            setup.insert("state".into(), json!("running"));
            setup.insert("status".into(), json!("building"));
        }
        Some("failed") => {
            setup.insert("state".into(), json!("failed"));
            setup.insert("status".into(), json!("failed"));
            if let Some(detail) = install.get("detail").and_then(Value::as_str) {
                setup.insert("error".into(), json!(detail));
            }
        }
        Some("skipped") | None => return None,
        Some(_) => return None,
    }
    for (source, target) in [("started_at", "started_at"), ("finished_at", "finished_at")] {
        if let Some(value) = install.get(source).filter(|value| value.is_number()) {
            setup.insert(target.into(), value.clone());
        }
    }
    Some(Value::Object(setup))
}

/// Unreserved bytes kept, rest encoded.
pub(super) fn percent_segment(segment: &str) -> String {
    segment
        .bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                (byte as char).to_string()
            }
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

/// `ensure` line: machine id, boot source.
pub(super) fn ensure_answer(answer: Result<Value, crate::cli::PlatformCallError>) -> Value {
    use crate::cli::PlatformCallError as E;
    match answer {
        Ok(body) => {
            match body.pointer("/machine/id").and_then(Value::as_str) {
                Some(id) => {
                    let mut line = json!({
                        "ok": true,
                        "machine": id,
                        "team": body.get("team"),
                        "created": body.get("created").and_then(Value::as_bool).unwrap_or(false),
                        "snapshot": body.get("snapshot"),
                        "environment": body.get("environment"),
                    });
                    if let Some(environment) = body.get("environment")
                        && let Some(environment_id) = environment.get("id").and_then(Value::as_str)
                    {
                        if let Some(object) = line.as_object_mut() {
                            object.insert("environment_id".into(), json!(environment_id));
                        }
                        if let Some(setup) = body.get("setup").cloned().or_else(|| {
                            setup_state(environment, has_snapshot(body.get("snapshot")))
                        }) && let Some(object) = line.as_object_mut()
                        {
                            object.insert("setup".into(), setup);
                        }
                    }
                    line
                }
                None => refused("bad_answer", "the cmux platform answered without the machine"),
            }
        }
        Err(E::Status { status: 404, code: "" | "not_found", .. }) => {
            refused("unavailable", "this cmux platform has no workspace machines (it answered 404)")
        }
        Err(E::Status { status, code, facts }) => {
            let mut line = refused(
                if code.is_empty() { "refused" } else { code },
                format!(
                    "the cmux platform refused the workspace's machine: {}{}",
                    format!("{status} {code}").trim_end(),
                    crate::cli::platform_refusal_reason(code, facts.as_ref())
                ),
            );
            with_handling(&mut line, status, code, facts);
            line
        }
        Err(E::Unreachable(reason)) => {
            refused("unreachable", format!("the cmux platform did not answer: {reason}"))
        }
        Err(E::Unreadable(status)) => refused(
            "bad_answer",
            format!("the cmux platform answered {status} with no readable body"),
        ),
    }
}

/// Adds handling to a refused `line`: final, rate-limit wait (`retry_after_s`:
/// `retryAfterSeconds`, Retry-After or `details.retry_after_ms`), or same-key retry.
/// Body `retryable` wins (even 503 `machine.placement_unavailable`), else Cloud table row.
pub(super) fn with_handling(
    line: &mut Value,
    status: u16,
    code: &str,
    facts: Option<cmux_cloud_machine::refusals::Facts>,
) {
    use cmux_cloud_machine::refusals::{self, Handling};
    let facts = facts.unwrap_or_default();
    let Value::Object(object) = line else { return };
    // For `cloud_size_locked`: asked size, plan max, plan that lifts it.
    if code == "cloud.size.locked" {
        // Only what the platform said: an absent `upgrade_plan` is not `nothing`.
        let sizes = [
            ("needed", facts.needed.map(|size| json!(size))),
            ("allowed", facts.allowed.map(|size| json!(size))),
            ("upgrade_plan", facts.upgrade_plan.map(|plan| json!(plan))),
        ];
        let sizes: serde_json::Map<String, Value> = sizes
            .into_iter()
            .filter_map(|(key, value)| value.map(|value| (key.to_owned(), value)))
            .collect();
        object.insert("size_locked".into(), Value::Object(sizes));
    }
    if refusals::platform(code).is_none() && facts.retryable.is_none() {
        return;
    }
    let handling = refusals::handling(status, Some(code), facts.retryable);
    object.insert("handling".into(), json!(handling));
    object.insert("retryable".into(), json!(handling != Handling::Final));
    if handling == Handling::RetryAfter {
        object.insert("retry_after_s".into(), json!(facts.wait_s()));
    }
}

/// `pin`: the send `key` of `account` runs on `machine` (one the App just made
/// for it, or one the person picked for it), which is the Mac workspace
/// `workspace`'s own from now on when the workspace has none yet and no other
/// workspace has it ([`pick::claim`]). A repick, a send already pinned to the
/// workspace's own machine pinned elsewhere, moves the workspace with it
/// (Leo, 2026-10-31: "picked zesty-indigo-lemur in the machine picker, but the
/// chat stayed on sr2-tunnel-probe"), unless another workspace has the pick.
pub(super) fn pin(
    ledger: &Path,
    key: &str,
    account: &str,
    machine: &str,
    workspace: Option<&str>,
) -> Value {
    pin_with_provider(ledger, key, account, machine, workspace, None)
}

fn pin_with_provider(
    ledger: &Path,
    key: &str,
    account: &str,
    machine: &str,
    workspace: Option<&str>,
    provider: Option<&str>,
) -> Value {
    match Ledger::update(ledger, |pins| {
        let send = Send::new(key, account);
        let before = pins.machine(&send);
        pins.record_pin_with_provider(machine, &send, provider);
        if let Some(workspace) = workspace {
            let repick = before.as_deref().is_some_and(|before| {
                before != machine
                    && pins.workspace_machine(workspace, account).as_deref() == Some(before)
            });
            if repick && !pins.held_by_another(machine, workspace, account) {
                pins.bind(workspace, account, machine);
            } else {
                pick::claim(pins, workspace, account, machine);
            }
        }
    }) {
        Ok(()) => json!({"ok": true}),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

fn create_begin(ledger: &Path, key: &str, account: &str, name: &str, create_key: &str) -> Value {
    create_begin_with_provider(ledger, key, account, name, create_key, None)
}

fn create_begin_with_provider(
    ledger: &Path,
    key: &str,
    account: &str,
    name: &str,
    create_key: &str,
    provider: Option<&str>,
) -> Value {
    match Ledger::update(ledger, |pins| {
        pins.begin_create(&Send::new(key, account), name, create_key, provider)
    }) {
        Ok(true) => json!({"ok": true}),
        Ok(false) => refused("not_found", "no matching create key"),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

fn create_sent(
    ledger: &Path,
    key: &str,
    account: &str,
    team: &str,
    create_key: &str,
    route: Option<&str>,
) -> Value {
    match Ledger::update(ledger, |pins| {
        pins.mark_create_sent(&Send::new(key, account), team, create_key, route)
    }) {
        Ok(true) => json!({"ok": true}),
        Ok(false) => refused("not_found", "no pending create"),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

fn create_refused(ledger: &Path, key: &str, account: &str, create_key: &str) -> Value {
    match Ledger::update(ledger, |pins| pins.refuse_create(&Send::new(key, account), create_key)) {
        Ok(true) => json!({"ok": true}),
        Ok(false) => refused("not_found", "no matching pending create"),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

fn target_pane(ledger: &Path, key: &str, account: &str, machine: &str, pane: &str) -> Value {
    match Ledger::update(ledger, |pins| {
        pins.record_target_pane(&Send::new(key, account), machine, pane)
    }) {
        Ok(true) => json!({"ok": true}),
        Ok(false) => refused("not_found", "no pinned send"),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

/// `strand`: send `key` gave up its `machine` ([`Ledger::strand`]); `delete` if no other
/// send uses it. Unreadable ledger: not ok, nothing deleted.
pub(super) fn strand(ledger: &Path, key: &str, account: &str, machine: &str) -> Value {
    match Ledger::update(ledger, |pins| pins.strand(&Send::new(key, account), machine)) {
        Ok(delete) => json!({"ok": true, "delete": delete}),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

/// `import`: App's old sends, [`ledger::AppEntry`] JSON.
pub(super) fn import(ledger: &Path, entries: &str) -> Value {
    let entries: Vec<ledger::AppEntry> = match serde_json::from_str(entries) {
        Ok(entries) => entries,
        Err(error) => return refused("bad_request", error),
    };
    match Ledger::update(ledger, |pins| pins.import(&entries)) {
        Ok(count) => json!({"ok": true, "imported": count}),
        Err(error) => refused("ledger_failed", format!("{error:#}")),
    }
}

/// Push `(socket, local, remote)` to [`pushed_fields`] or error code and message.
pub(super) type Push<'a> = dyn Fn(&Path, &Path, &str) -> Result<Value, Value> + 'a;

/// `cmux link seed push` (design/cloud.md, "Getting the project onto the machine"): seeds
/// a GitHub-remote git folder, else copies (`cmux link sync push`; `machine_outdated` without
/// `fs-v1`). Seeds answer at the head (root, harness dirs, `subpath`), `filling` the rest
/// under a sync barrier; the copy is then done ([`StartCopy::run`]), never re-pushed. Deltas
/// wait for the fill. New non-git: `seed_cli::held`. [`project_first`] first.
fn push(
    socket: &Path,
    local: &Path,
    remote: &str,
    subpath: &str,
    chat: &str,
) -> Result<Value, Value> {
    projected_or(
        || project_first(socket, local, remote, chat),
        || super::seed_cli::push(socket, local, remote, Some(subpath)),
    )
    .inspect(|pushed| live_after_copy(pushed, socket, local, remote, chat))
}

/// Copied chats sync live (`cmux link live`, sync_cli/live.rs; Leo: "we need to be able to
/// toggle a chat on and off of autocloud"); projected don't: a scan would read all via the mount.
fn live_after_copy(pushed: &Value, socket: &Path, local: &Path, remote: &str, chat: &str) {
    if pushed.get("mode").and_then(Value::as_str) == Some("projected") {
        eprintln!(
            "cmux link start-chat: {} is projected; live sync stays off for it (lazy reads)",
            local.display()
        );
        return;
    }
    super::sync_cli::live::start_detached(socket, local, remote, chat);
}

/// `project`'s projection, else `seed_or_copy`'s head-first seed or held copy (with subpath),
/// as on machines without `projection-v1`.
fn projected_or(
    project: impl FnOnce() -> Result<Value, Option<super::sync_cli::project::Fallback>>,
    seed_or_copy: impl FnOnce() -> anyhow::Result<super::seed_cli::Pushed>,
) -> Result<Value, Value> {
    let fell = match project() {
        Ok(projected) => return Ok(projected),
        Err(fell) => fell,
    };
    seed_or_copy()
        .map(|pushed| {
            let mut fields = pushed_fields(&pushed.json());
            if let (Some(fell), Some(fields)) = (&fell, fields.as_object_mut()) {
                fields.insert("projection_fallback".into(), fell.json());
            }
            fields
        })
        .map_err(|error| {
            let mut line = super::seed_cli::failure(&error);
            if let (Some(fell), Some(line)) = (&fell, line.as_object_mut()) {
                line.insert("projection_fallback".into(), fell.json());
            }
            line
        })
}

/// When on, attached folders are projected (sync_cli/project.rs), any size, git or not; a
/// picked GitHub repo is cloned. Off/unasked: error, no fallback; failure: error with
/// [`super::sync_cli::project::Fallback`] (stderr, answer line), so the caller seeds or copies.
/// Both pushes try it first: a projection needs no disk room, so a too-big folder isn't refused.
fn project_first(
    socket: &Path,
    local: &Path,
    remote: &str,
    chat: &str,
) -> Result<Value, Option<super::sync_cli::project::Fallback>> {
    let outcome = super::sync_cli::project::outcome(super::sync_cli::project::start(
        socket, local, remote, chat,
    ));
    match outcome {
        Ok(answer) => Ok(json!({"mode": "projected", "projected": answer.get("data").cloned()})),
        Err(fell) => {
            if let Some(fell) = &fell {
                fell.announce("cmux link start-chat", local);
            }
            Err(fell)
        }
    }
}

/// [`push`] that never copies (refusal: `seed_refused`); projects first too.
fn push_seed_only(
    socket: &Path,
    local: &Path,
    remote: &str,
    subpath: &str,
    chat: &str,
) -> Result<Value, Value> {
    projected_or(
        || project_first(socket, local, remote, chat),
        || super::seed_cli::push_seed_only(socket, local, remote, Some(subpath)),
    )
    .inspect(|pushed| live_after_copy(pushed, socket, local, remote, chat))
}

/// The push line's fields the answer carries: `mode`, `fallback_code`/`fallback_why`/
/// `install_url`, files left on this Mac, and `filling`.
fn pushed_fields(line: &Value) -> Value {
    let mut fields = serde_json::Map::new();
    // Caller owns paths (with subpath) and new/cached; transport can't override.
    for key in [
        "mode",
        "fallback_code",
        "fallback_why",
        "install_url",
        "skipped_files",
        "filling",
        "projected",
    ] {
        if let Some(value) = line.get(key).filter(|value| !value.is_null()) {
            fields.insert(key.to_string(), value.clone());
        }
    }
    Value::Object(fields)
}

/// Too broad to copy: root and system top folders, exactly (home: [`too_broad`]).
const TOO_BROAD: &[&str] = &[
    "/",
    "/System",
    "/Library",
    "/Applications",
    "/Users",
    "/usr",
    "/bin",
    "/sbin",
    "/private",
    "/etc",
    "/var",
    "/tmp",
    "/opt",
    "/Volumes",
    "/home",
    "/root",
];

/// Root, a system top folder or `home`, spelled or resolved (`/etc` is `/private/etc`).
pub(super) fn too_broad(local: &str, home: Option<&Path>) -> bool {
    let spelled = PathBuf::from(if local.len() > 1 { local.trim_end_matches('/') } else { local });
    let resolved = std::fs::canonicalize(&spelled).ok();
    let home_resolved = home.and_then(|home| std::fs::canonicalize(home).ok());
    [Some(spelled), resolved].into_iter().flatten().any(|path| {
        TOO_BROAD.iter().any(|broad| path == Path::new(broad))
            || home.is_some_and(|home| path == home)
            || home_resolved.as_deref().is_some_and(|home| path == home)
    })
}

/// `copy`'s arguments.
#[derive(Clone, Debug)]
pub(super) struct StartCopy {
    pub(super) key: String,
    pub(super) account: String,
    pub(super) machine: String,
    pub(super) socket: PathBuf,
    /// Absolute copied folder (Git top, else chat's), as the App spells it: hashes its remote name.
    pub(super) local: String,
    /// The chat's folder inside `local`; empty for `local` itself.
    pub(super) subpath: String,
    /// The machine's folders for copies, in the order they are tried.
    pub(super) work_roots: Vec<String>,
    /// For `source_trusted`; None: untrusted.
    pub(super) acpmux_home: Option<PathBuf>,
    /// `--on-seed-refusal ask`: `seed_refused`, no copy; `copy` (default).
    pub(super) seed_only: bool,
}

impl StartCopy {
    fn of(flags: &Flags) -> Option<Self> {
        let local = flags.one("--local")?;
        let subpath = flags.one("--subpath").unwrap_or("").trim_matches('/').to_string();
        let work_roots: Vec<String> =
            flags.all("--work-root").into_iter().map(str::to_string).collect();
        if !local.starts_with('/')
            || local == "/"
            || subpath.split('/').any(|part| part == "..")
            || work_roots.is_empty()
            || work_roots.iter().any(|root| !root.starts_with('/'))
        {
            return None;
        }
        Some(Self {
            key: flags.key()?,
            account: flags.account()?.to_string(),
            machine: flags.one("--machine")?.to_string(),
            socket: PathBuf::from(flags.one("--socket")?),
            local: local.to_string(),
            subpath,
            work_roots,
            acpmux_home: trust::acpmux_home(flags),
            seed_only: match flags.all("--on-seed-refusal").as_slice() {
                [] | ["copy"] => false,
                ["ask"] => true,
                _ => return None,
            },
        })
    }

    /// The copy, or the finished one's chat folder. A retry resumes the unfinished copy's ledger
    /// folder, so landed files aren't resent (`cmux link sync push` records as it goes). A
    /// [`Lease`] (freed when the process dies) holds the folder during the push; a
    /// concurrent copy of the send takes a new folder. Chats open only after the copy finishes,
    /// so resumes never overwrite chats. Abandoned folders are never cleaned.
    pub(super) fn run(&self, ledger: &Path, push: &Push<'_>) -> Value {
        let started_at = now_millis();
        let mut answer = self.run_copy(ledger, push);
        if let Some(done) = answer.as_object_mut().filter(|a| a.get("ok") == Some(&json!(true))) {
            done.insert("source_trusted".into(), json!(self.source_trusted()));
        }
        let (state, phase) = if answer.get("ok").and_then(Value::as_bool) == Some(true) {
            (
                "done",
                if answer.get("copied").and_then(Value::as_bool) == Some(false) {
                    "cached"
                } else {
                    "complete"
                },
            )
        } else {
            (
                "failed",
                if answer.get("error_code").and_then(Value::as_str) == Some("ledger_failed") {
                    "ledger"
                } else {
                    "copy"
                },
            )
        };
        copy_progress(answer, state, phase, started_at, now_millis())
    }

    fn run_copy(&self, ledger: &Path, push: &Push<'_>) -> Value {
        if too_broad(&self.local, std::env::var_os("HOME").map(PathBuf::from).as_deref()) {
            return refused(
                "folder_too_broad",
                format!(
                    "{} is too broad to copy to a Cloud machine; pick a project folder",
                    self.local
                ),
            );
        }
        let send = Send::new(&self.key, &self.account);
        let in_flight = match Ledger::update(ledger, |pins| {
            pins.copied_chat(&send, &self.machine)
                .map(|chat| self.cached_copy(pins, &send, &chat))
                .map_or_else(|| Err(pins.copy_place(&send, &self.machine)), Ok)
        }) {
            Ok(Ok(answer)) => return answer,
            Ok(Err(place)) => place,
            Err(error) => return refused("ledger_failed", format!("{error:#}")),
        };
        // The unfinished copy's folder when no live copy holds it, else a new one.
        let resumed = in_flight
            .and_then(|place| Some((Lease::take(ledger, &send, &self.machine, &place)?, place)));
        let (lease, place) = match resumed {
            Some(held) => held,
            None => {
                let place = self.fresh_place();
                match Lease::take(ledger, &send, &self.machine, &place) {
                    Some(lease) => (lease, place),
                    None => return refused("ledger_failed", "cannot hold the copy's folder"),
                }
            }
        };
        // Recheck under the lease: a copy finished meanwhile may hold a chat; never push over it.
        match Ledger::update(ledger, |pins| {
            let finished = pins
                .copied_chat(&send, &self.machine)
                .map(|chat| self.cached_copy(pins, &send, &chat));
            if finished.is_none() {
                pins.start_copy(&send, &self.machine, &place);
            }
            finished
        }) {
            Ok(Some(answer)) => return answer,
            Ok(None) => {}
            Err(error) => return refused("ledger_failed", format!("{error:#}")),
        }
        let mut last = refused("sync_failed", "no work root to copy to");
        for root in &self.work_roots {
            let (folder, chat) = self.remote(root, &place);
            match push(&self.socket, Path::new(&self.local), &folder) {
                Ok(fields) => {
                    let recorded = Ledger::update(ledger, |pins| {
                        pins.record_copy(&chat, &folder, &send, &self.machine, &place);
                    });
                    lease.release();
                    return match recorded {
                        Ok(()) => {
                            let mut answer =
                                json!({"ok": true, "chat": chat, "folder": folder, "copied": true});
                            if let (Some(answer), Value::Object(fields)) =
                                (answer.as_object_mut(), fields)
                            {
                                answer.extend(fields);
                            }
                            answer
                        }
                        Err(error) => refused("ledger_failed", format!("{error:#}")),
                    };
                }
                Err(failure) => {
                    let next =
                        failure.get("error_code").is_some_and(|code| *code == PERMISSION_DENIED);
                    last = failure;
                    // Not this machine's home (an image without the work user): the next root.
                    if !next {
                        break;
                    }
                }
            }
        }
        last
    }
}

/// Exclusive lock on `copies/<hash>.lock` beside the ledger; the OS frees it on exit.
pub(super) struct Lease {
    file: std::fs::File,
    path: PathBuf,
}

impl Lease {
    /// None when a live copy holds it or no lock.
    pub(super) fn take(ledger: &Path, send: &Send, machine: &str, place: &str) -> Option<Self> {
        use sha2::Digest as _;
        use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
        let dir = ledger.parent()?.join("copies");
        std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&dir).ok()?;
        let mut hasher = sha2::Sha256::new();
        for part in [send.key(), send.account(), machine, place] {
            hasher.update(part.as_bytes());
            hasher.update([0]);
        }
        let name: String =
            hasher.finalize().iter().take(16).map(|byte| format!("{byte:02x}")).collect();
        let path = dir.join(format!("{name}.lock"));
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)
            .ok()?;
        file.try_lock().ok()?;
        Some(Self { file, path })
    }

    /// The copy finished: its lock file goes.
    fn release(self) {
        let _ = std::fs::remove_file(&self.path);
        drop(self.file);
    }
}

/// `base` and `name` joined by one slash.
fn join(base: &str, name: &str) -> String {
    if base.ends_with('/') { format!("{base}{name}") } else { format!("{base}/{name}") }
}

/// Local basename; `fresh_place` keeps equal names apart.
pub(super) fn remote_name(root: &str) -> String {
    root.trim_end_matches('/')
        .rsplit('/')
        .next()
        .filter(|name| !name.is_empty() && *name != "." && *name != "..")
        .unwrap_or("folder")
        .to_owned()
}

/// `--flag value` pairs; a flag may repeat (`--work-root`).
struct Flags(Vec<(String, String)>);

impl Flags {
    fn parse(args: &[String]) -> Option<Self> {
        let mut pairs = Vec::new();
        let mut args = args.iter();
        while let Some(flag) = args.next() {
            if !flag.starts_with("--") {
                return None;
            }
            pairs.push((flag.clone(), args.next()?.clone()));
        }
        Some(Self(pairs))
    }

    fn all(&self, name: &str) -> Vec<&str> {
        self.0.iter().filter(|(flag, _)| flag == name).map(|(_, value)| value.as_str()).collect()
    }

    fn one(&self, name: &str) -> Option<&str> {
        match self.all(name).as_slice() {
            [value] => Some(*value),
            _ => None,
        }
    }

    fn key(&self) -> Option<String> {
        self.one("--key").filter(|key| valid_key(key)).map(str::to_string)
    }

    fn account(&self) -> Option<&str> {
        self.one("--account").filter(|account| valid_account(account))
    }

    /// Some(None): absent; None: invalid id.
    fn workspace(&self) -> Option<Option<&str>> {
        match self.all("--workspace").as_slice() {
            [] => Some(None),
            [workspace] if valid_workspace(workspace) => Some(Some(*workspace)),
            _ => None,
        }
    }
}
