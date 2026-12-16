//! `cmux agents chat new|state|interrupt|continue` and their MCP tools
//! (#23026, #23016): an agent starts a GUI agent chat in a given workspace or
//! pane without moving the person's focus, reads a chat's state, stops its
//! turn, and nudges it on.
//!
//! `new` creates the chat in the app's own acpmux (else the one `cmux acp` reaches, as
//! `chat send|read` read), with the harness, model, effort, mode and
//! permission policy given, and `CMUX_WORKSPACE_ID` naming the workspace it
//! belongs to (`_meta.acpmux.env`), so `chat send|read` reach it afterwards.
//! The app then shows it as a chat tab (`agent.openSessionTab`, or
//! `agent.openSessionWorkspace` for a new workspace): in the
//! given pane, the given workspace's focused pane (else its first), or a new workspace. Either
//! way nothing takes focus or switches the shown workspace. A first prompt goes in as the
//! chat's own, as a person types it into New Agent Chat and presses Return.
//!
//! The chat runs in the app's own acpmux (`agent.acpmux`) when the caller's is another one: a
//! Chief turn's chats run in its home's acpmux, so without this its "new chat" was a subagent
//! the app could not attach. Then `send|read|state|interrupt` find it there too (`chat::Chat`).
//!
//! `state` reads `_acpmux/info` (status, pending permissions, queued turns,
//! harness, model, mode). `interrupt` cancels the running turn
//! (`session/cancel`). The setting commands update a live chat over ACP. `continue` is `send` with a default text. All
//! these commands
//! reach only chats of this cmux session, as `send` and `read` do.

use acpmux::cli::command_new::InferenceMode;
use serde_json::{Map, Value, json};

use super::super::app::{self, ActionName};
use super::super::mcp::{self, CallFailure, FailureKind};
use super::super::{GlobalArgs, UsageError};
use super::chat;
use cmux_json::JsonSet as _;

/// The permission policies an agent may start a chat with.
pub(in crate::cli) const AGENT_POLICIES: [&str; 3] = ["ask", "approve-reads", "deny-all"];

/// What `continue` sends when no text is given.
pub(in crate::cli) const CONTINUE_TEXT: &str = "Continue.";

/// Codex agent chats must keep working until they can report a result or a blocker.
pub(in crate::cli) const CODEX_AGENT_CHAT_STOP_CONDITION: &str = "Keep working until the requested task is complete. Report the verified result to Chief, or state what blocks it; a progress update alone is not completion.";

/// A new chat's settings (`chat new` flags).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(in crate::cli) struct NewChat {
    /// An existing workspace (its `ws_` id, a unique prefix, its name or its key) whose focused
    /// pane (else its first) gets the tab.
    pub workspace: Option<String>,
    /// An existing pane (`pane_` id) that gets the tab.
    pub pane: Option<String>,
    /// The chat's name, and a new workspace's.
    pub name: Option<String>,
    /// The acpmux harness (`claude`, `codex`, a profile).
    pub harness: Option<String>,
    pub model: Option<String>,
    pub inference_mode: Option<InferenceMode>,
    /// Thinking effort: default, low, medium, high, xhigh, max.
    pub effort: Option<String>,
    /// The harness mode to start in; acpmux decides whether a caller may.
    pub mode: Option<String>,
    /// Permission policy: ask, approve-reads or deny-all (``AGENT_POLICIES``).
    pub policy: Option<String>,
    /// The chat's folder, absolute; the caller's folder when absent.
    pub cwd: Option<String>,
    /// A first prompt, the chat's own (as a person types it into New Agent Chat).
    pub prompt: Option<String>,
    /// Files the first prompt carries (`--attach`, repeatable), as `acpmux send --attach`
    /// sends them: any type and size, inline when they fit one message, else uploaded to the
    /// chat first (`acpmux::attach::blocks_for`).
    pub attach: Vec<String>,
    /// The new workspace goes first in the sidebar (below Home), whatever
    /// `workspaces.newPlacement` says (`--top`, #29875).
    pub top: bool,
    /// A peer of the acpmux the chat starts in (`--peer`): the chat runs on that machine
    /// (`_meta.acpmux.peer`, as `acpmux new --on` and New Agent Chat's Environment picker start
    /// one), its tab here. With no `--cwd` the peer picks its folder.
    pub peer: Option<String>,
    /// Who placed it on the peer (`--placed-by autoCloud`, `_meta.acpmux.placedBy`): set by Auto
    /// placement (`chat_start.rs`) so the machine it lands on yields it to its owner (acpmux
    /// `hub/owner_return.rs`). Not for people to type.
    pub placed_by: Option<String>,
    /// Role addresses it claims as it starts (`--role topic:T`, repeatable;
    /// `_meta.acpmux.roles`, acpmux `hub/start_roles.rs`): one address every sender can reach it
    /// by, set by `cmux chat --topic` (`chat_start/topic.rs`).
    pub roles: Vec<String>,
}

const NEW_USAGE: &str = "agents chat new [--workspace <ws>|--pane <pane>|--top] [--peer <machine>] \
     [--harness <h>] [--model <m>] [--inference-mode free|free_zdr|zdr] [--effort <e>] [--mode <m>] \
     [--policy <p>] [--cwd <dir>] [--name <n>] \
     [--attach <file>]... [--role <topic:T>]... [--] [<prompt>]; or agents chat new --on <target> [cmux chat flags] \
     [--] <prompt> (cmux chat --help)";

/// `agents chat new`'s own flags that place a chat in this app's workspaces or pick its
/// approvals: a chat `--on TARGET` is placed and run by its target (`cmux chat --on`).
const PLACED_HERE: &[&str] =
    &["--workspace", "--pane", "--top", "--policy", "--peer", "--placed-by"];

/// `cmux … agents chat new --on TARGET …` as `cmux … chat new --on TARGET …`, the start `cmux
/// chat --on` makes (chat_start.rs): a Cloud chat with its folder or `--no-folder`, harness,
/// model, effort and mode, as the composer's Cloud start. None when `args` is not `agents chat
/// new` or names no `--on` (before `--`); an error for a flag only a chat in this app's
/// workspaces takes.
pub(in crate::cli) fn on_target_words(args: &[String]) -> Option<Result<Vec<String>, UsageError>> {
    let verb = args
        .windows(3)
        .position(|w| matches!(w, [a, c, n] if a == "agents" && c == "chat" && n == "new"))?;
    let rest = args.get(verb.saturating_add(3)..)?;
    let flags = rest.iter().take_while(|word| *word != "--");
    let named = |word: &String, flag: &str| {
        word == flag || word.strip_prefix(flag).is_some_and(|tail| tail.starts_with('='))
    };
    if !flags.clone().any(|word| named(word, "--on")) {
        return None;
    }
    if let Some(flag) = flags.clone().find(|word| PLACED_HERE.iter().any(|flag| named(word, flag)))
    {
        return Some(Err(UsageError::new(format!(
            "agents chat new: {flag} places a chat in this app's workspaces; a chat --on a target \
             opens in its own (a Cloud chat in its machine's workspace): drop {flag}, or drop --on"
        ))));
    }
    let mut words = args.get(..verb)?.to_vec();
    words.extend(["chat".to_owned(), "new".to_owned()]);
    words.extend(rest.iter().cloned());
    Some(Ok(words))
}

/// Never let a second flag silently replace a privacy or billing choice.
pub(in crate::cli) fn set_inference_mode(
    slot: &mut Option<InferenceMode>,
    value: &str,
) -> Result<(), UsageError> {
    let mode = InferenceMode::parse(value)
        .filter(|_| slot.is_none())
        .ok_or_else(|| UsageError::new(crate::localization::catalog().chat_inference.invalid))?;
    *slot = Some(mode);
    Ok(())
}

pub(in crate::cli) fn check_inference_mode(
    mode: Option<InferenceMode>,
    harness: Option<&str>,
) -> Result<(), UsageError> {
    if mode.is_some() && !InferenceMode::supports(harness) {
        return Err(UsageError::new(crate::localization::catalog().chat_inference.wrong_harness));
    }
    Ok(())
}

/// `chat new ...` (the words after `new`).
pub(in crate::cli) fn parse_new(words: &[&str]) -> Result<NewChat, UsageError> {
    let mut chat = NewChat::default();
    let mut index = 0;
    while let Some(&word) = words.get(index) {
        if word == "--" {
            let rest = words.get(index + 1..).unwrap_or_default();
            match rest {
                [] => {}
                [text] => chat.prompt = Some((*text).to_owned()),
                _ => {
                    return Err(UsageError::new(
                        "agents chat new: give the prompt as one quoted argument after --",
                    ));
                }
            }
            break;
        }
        if !word.starts_with("--") {
            if index + 1 != words.len() {
                return Err(UsageError::new(format!(
                    "agents chat new: unexpected argument {word:?}; usage: {NEW_USAGE}"
                )));
            }
            chat.prompt = Some(word.to_owned());
            break;
        }
        if word == "--top" {
            chat.top = true;
            index += 1;
            continue;
        }
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) => (flag, Some(value)),
            None => (word, None),
        };
        let value = match inline {
            Some(value) => value,
            None => {
                index += 1;
                *words.get(index).ok_or_else(|| {
                    UsageError::new(format!("agents chat new: {flag} needs a value"))
                })?
            }
        };
        if value.is_empty() {
            return Err(UsageError::new(format!("agents chat new: {flag} needs a value")));
        }
        if flag == "--attach" {
            chat.attach.push(value.to_owned());
            index += 1;
            continue;
        }
        if flag == "--role" {
            chat.roles.push(value.to_owned());
            index += 1;
            continue;
        }
        if flag == "--inference-mode" {
            set_inference_mode(&mut chat.inference_mode, value)?;
            index += 1;
            continue;
        }
        let slot = match flag {
            "--workspace" => &mut chat.workspace,
            "--pane" => &mut chat.pane,
            "--name" => &mut chat.name,
            "--harness" => &mut chat.harness,
            "--model" => &mut chat.model,
            "--effort" => &mut chat.effort,
            "--mode" => &mut chat.mode,
            "--policy" => &mut chat.policy,
            "--cwd" => &mut chat.cwd,
            "--peer" => &mut chat.peer,
            "--placed-by" => &mut chat.placed_by,
            other => {
                return Err(UsageError::new(format!(
                    "agents chat new: unknown flag {other:?}; usage: {NEW_USAGE}"
                )));
            }
        };
        *slot = Some(value.to_owned());
        index += 1;
    }
    check_inference_mode(chat.inference_mode, chat.harness.as_deref())?;
    if chat.workspace.is_some() && chat.pane.is_some() {
        return Err(UsageError::new("agents chat new: name --workspace or --pane, not both"));
    }
    if chat.top && (chat.workspace.is_some() || chat.pane.is_some()) {
        return Err(UsageError::new(
            "agents chat new: --top places a new workspace; it does not go with --workspace or --pane",
        ));
    }
    // A policy that approves edits or everything without asking is a person's choice in
    // cmux; an agent may only start chats that ask, approve reads, or deny.
    if let Some(policy) = &chat.policy
        && !AGENT_POLICIES.contains(&policy.as_str())
    {
        return Err(UsageError::new(format!(
            "agents chat new: --policy {policy:?} is chosen by a person in cmux; an agent may \
             pick {}",
            AGENT_POLICIES.join(", ")
        )));
    }
    if let Some(cwd) = &chat.cwd
        && !cwd.starts_with('/')
    {
        return Err(UsageError::new("agents chat new: --cwd must be an absolute folder"));
    }
    if !chat.attach.is_empty() && chat.prompt.is_none() {
        return Err(UsageError::new(
            "agents chat new: --attach sends files with the first prompt; give one after --",
        ));
    }
    if let Some(prompt) = &chat.prompt {
        super::super::agent_message::read_body(super::super::agent_message::Body::Text(
            prompt.clone(),
        ))
        .map_err(|error| UsageError::new(format!("agents chat new: {}", error.0)))?;
    }
    Ok(chat)
}

/// The `--attach FILE` (or `--attach=FILE`) flags at the front of `words`, and the words after
/// them: `chat send` and `continue` take them before the text.
pub(in crate::cli) fn take_attach<'a, 'w>(
    mut words: &'a [&'w str],
    verb: &str,
) -> Result<(Vec<String>, &'a [&'w str]), UsageError> {
    let mut attach = Vec::new();
    while let [flag, rest @ ..] = words {
        let value = if *flag == "--attach" {
            let [value, rest @ ..] = rest else {
                return Err(UsageError::new(format!("{verb}: --attach needs a file")));
            };
            words = rest;
            (*value).to_owned()
        } else if let Some(value) = flag.strip_prefix("--attach=") {
            words = rest;
            value.to_owned()
        } else {
            break;
        };
        if value.is_empty() || value == "--" {
            return Err(UsageError::new(format!("{verb}: --attach needs a file")));
        }
        attach.push(value);
    }
    Ok((attach, words))
}

/// Why `chat send --attach` does not run: an agent message (`agent_message.rs`) is text the
/// cmux daemon stores and hands over under its policy, and carries no files yet.
pub(in crate::cli) fn attach_send_unsupported() -> CallFailure {
    CallFailure {
        kind: FailureKind::NotRun,
        error: json!({
            "code": "chat.attach_send_unsupported",
            "message": "a message to a running chat carries text only, so nothing was sent; \
                start a chat with the files instead (`cmux agents chat new --attach FILE -- TEXT`, \
                MCP agents_chat_new with attachments), or send the text and name the files' paths",
            "details": {},
            "retryable": false,
        }),
        idempotency_key: None,
    }
}

/// The files `--attach` named, each checked before anything is created or sent: it exists, is a
/// file and can be read. Relative paths are taken from the current folder. Any type and any size
/// goes (`acpmux::attach`: Leo, 2026-10-26, files of any size and type), so neither is checked.
pub(in crate::cli) fn checked_attachments(
    paths: &[String],
) -> Result<Vec<std::path::PathBuf>, CallFailure> {
    paths
        .iter()
        .map(|given| {
            let refused = |code: &str, why: String| CallFailure {
                kind: FailureKind::NotRun,
                error: json!({
                    "code": code,
                    "message": format!("cannot attach {given}: {why}; nothing was sent"),
                    "details": {"path": given},
                    "retryable": false,
                }),
                idempotency_key: None,
            };
            let path = std::path::absolute(given)
                .map_err(|error| refused("attach.not_found", error.to_string()))?;
            let meta = std::fs::metadata(&path).map_err(|error| match error.kind() {
                std::io::ErrorKind::NotFound => refused(
                    "attach.not_found",
                    "no such file (check the path; relative paths start at the current folder)"
                        .into(),
                ),
                _ => refused("attach.unreadable", error.to_string()),
            })?;
            if !meta.is_file() {
                return Err(refused(
                    "attach.not_a_file",
                    "not a file (--attach takes a file; attach a folder's files one by one)".into(),
                ));
            }
            std::fs::File::open(&path)
                .map_err(|error| refused("attach.unreadable", error.to_string()))?;
            Ok(path)
        })
        .collect()
}

/// Whether `error` says this machine has no cmux app to open a tab in, as against an app that
/// refused or failed the open.
fn no_app(error: &Value) -> bool {
    matches!(error["code"].as_str(), Some("app.not_found" | "app.unreachable" | "socket.no_app"))
}

fn not_run(code: &str, message: impl Into<String>) -> CallFailure {
    CallFailure {
        kind: FailureKind::NotRun,
        error: json!({"code": code, "message": message.into(), "details": {},
                      "retryable": false}),
        idempotency_key: None,
    }
}

/// Where a new chat goes: its workspace's key (for the chat's
/// `CMUX_WORKSPACE_ID`), the pane, and the `agent.openSessionWorkspace` arguments that
/// name the place.
struct Place {
    /// The workspace's key, for the chat's `CMUX_WORKSPACE_ID`.
    key: String,
    /// The pane (`pane_` id) the tab opens in (`agent.openSessionTab`); None: the app makes a
    /// new workspace for it (`agent.openSessionWorkspace`), and a chat it never shows reaches
    /// nothing.
    pane: Option<String>,
    arguments: Map<String, Value>,
}

impl Place {
    fn new_workspace(&self) -> bool {
        self.pane.is_none()
    }
}

fn place(global: &GlobalArgs, chat: &NewChat) -> Result<Place, CallFailure> {
    let mut arguments = Map::new();
    if chat.workspace.is_none() && chat.pane.is_none() {
        // A new workspace whose key the chat knows before the app makes it.
        let key = uuid::Uuid::new_v4().to_string();
        arguments.insert("key".into(), json!(key));
        if let Some(name) = &chat.name {
            arguments.insert("name".into(), json!(name));
        }
        if let Some(cwd) = &chat.cwd {
            arguments.insert("cwd".into(), json!(cwd));
        }
        if chat.top {
            arguments.insert("placement".into(), json!("top"));
        }
        return Ok(Place { key, pane: None, arguments });
    }
    // The selector as every other `--workspace` and `--pane` reads it: the daemon's resolver
    // (an id, a unique id prefix, a name, `name:NAME`, `current`), a name several share
    // refused with their ids.
    let (scope, selector) = match (&chat.workspace, &chat.pane) {
        (Some(selector), _) => ("workspace", selector.as_str()),
        (None, Some(selector)) => ("pane", selector.as_str()),
        (None, None) => return Err(not_run("usage.invalid", "name --workspace or --pane")),
    };
    // `workspace list` also prints the app's Cloud workspaces: read only when a selector may
    // name one (a name, or nothing local matched).
    let cloud = std::cell::OnceCell::new();
    let cloud_rows = || cloud.get_or_init(|| super::super::cloud_workspaces::listed_rows(global));
    let (resolved, missing) = match daemon_lookup(global, scope, selector) {
        Lookup::Found(id) => (Some(id), None),
        Lookup::Missing(error) => (None, Some(error)),
        Lookup::Ambiguous(error) if scope == "workspace" => {
            let local = candidate_ids(&error);
            return Err(ambiguous(selector, &local, &cloud_matches(cloud_rows(), selector)));
        }
        Lookup::Ambiguous(error) | Lookup::Failed(error) => {
            return Err(CallFailure { kind: FailureKind::NotRun, error, idempotency_key: None });
        }
    };
    // A name one local workspace and a Cloud one share is as ambiguous as two local ones.
    if scope == "workspace"
        && let Some(id) = &resolved
        && is_name(selector)
    {
        let cloud = cloud_matches(cloud_rows(), selector);
        if !cloud.is_empty() {
            return Err(ambiguous(selector, std::slice::from_ref(id), &cloud));
        }
    }
    let snapshot = mcp::agent_resource(global, super::snapshot_plan())
        .map_err(|error| CallFailure { kind: FailureKind::NotRun, error, idempotency_key: None })?;
    let list =
        |name: &str| snapshot.get(name).and_then(Value::as_array).cloned().unwrap_or_default();
    let (workspaces, screens, panes) = (list("workspaces"), list("screens"), list("panes"));
    let by_id = |items: &[Value], id: &Value| items.iter().find(|item| &item["id"] == id).cloned();
    // The app gets the ids the snapshot names, never the caller's spelling.
    let id = resolved.as_deref().unwrap_or(selector);
    let (scope, found) = match scope {
        "workspace" => {
            let workspace = workspaces.iter().find(|workspace| {
                workspace["id"] == id
                    || workspace["extra"]["key"]
                        .as_str()
                        .is_some_and(|key| chat::workspace_key(key) == chat::workspace_key(id))
            });
            // Its focused pane, else its first.
            let found = workspace.and_then(|workspace| {
                let own: Vec<&Value> = panes
                    .iter()
                    .filter(|pane| {
                        by_id(&screens, &pane["screen_id"])
                            .is_some_and(|screen| screen["workspace_id"] == workspace["id"])
                    })
                    .collect();
                let pane = own.iter().find(|pane| pane["focused"] == true).or(own.first())?;
                Some((workspace.clone(), pane["id"].clone()))
            });
            if let Some(workspace) = workspace
                && found.is_none()
            {
                return Err(not_run(
                    "workspace.no_pane",
                    format!(
                        "workspace {selector:?} ({}) has no pane to open the chat in; \
                         name one with --pane",
                        workspace["id"].as_str().unwrap_or_default()
                    ),
                ));
            }
            ("workspace", found)
        }
        _ => {
            // A pane names its screen, and the screen its workspace.
            let pane = panes.iter().find(|pane| pane["id"] == id);
            let found = pane.and_then(|pane| {
                let screen = by_id(&screens, &pane["screen_id"])?;
                let workspace = by_id(&workspaces, &screen["workspace_id"])?;
                Some((workspace, pane["id"].clone()))
            });
            ("pane", found)
        }
    };
    let named = found.and_then(|(workspace, id)| {
        Some((workspace["extra"]["key"].as_str()?.to_owned(), id.as_str()?.to_owned()))
    });
    let Some((key, id)) = named else {
        if scope == "workspace" {
            match cloud_matches(cloud_rows(), selector).as_slice() {
                [] => {}
                [row] => return Err(on_cloud_machine(selector, row)),
                several => return Err(ambiguous(selector, &[], several)),
            }
        }
        // The daemon's own word on a selector it cannot read (`workspace_1`: pass `name:`).
        if let Some(error) = missing.filter(|error| error["code"] == "validation.invalid") {
            return Err(CallFailure { kind: FailureKind::NotRun, error, idempotency_key: None });
        }
        let next = if scope == "workspace" { "cmux workspace list" } else { "cmux pane list" };
        return Err(CallFailure {
            kind: FailureKind::NotRun,
            error: json!({"code": "selector.not_found",
                          "message": format!("no {scope} {selector:?} in this cmux session \
                                              ({next} names them)"),
                          "details": {"scope": scope, "selector": selector},
                          "retryable": false}),
            idempotency_key: None,
        });
    };
    Ok(Place { key, pane: Some(id), arguments })
}

/// What the daemon's resolver answers for a `--workspace` or `--pane` selector.
enum Lookup {
    /// The object's public id.
    Found(String),
    /// No such object, or a selector the resolver cannot read (`selector.not_found`,
    /// `validation.invalid`): a workspace key, or a Cloud workspace, may still match.
    Missing(Value),
    /// A name several objects share (`selector.ambiguous`, with their ids).
    Ambiguous(Value),
    /// The daemon did not answer.
    Failed(Value),
}

/// `workspace.get` / `pane.get` for `selector`, the request every other `--workspace` and
/// `--pane` makes: an id, a unique id prefix, a name (`name:` forces one) or `current`. A pane
/// that is not an id is read in the current screen, as `cmux pane NAME` reads it.
fn daemon_lookup(global: &GlobalArgs, scope: &str, selector: &str) -> Lookup {
    use super::super::command::{RequestPlan, ResponseView, WireOperation};
    use cmux_tui_core::resource::ResourceOperation;
    let mut params = json!({"machine": "current", "session": "current"});
    let operation = if scope == "workspace" {
        params["workspace"] = json!(selector);
        ResourceOperation::WorkspaceGet
    } else {
        if !selector.starts_with("pane_") {
            params["workspace"] = json!("current");
            params["screen"] = json!("current");
        }
        params["pane"] = json!(selector);
        ResourceOperation::PaneGet
    };
    let plan = RequestPlan {
        operation: WireOperation::Typed(operation),
        params,
        idempotency_key: None,
        stream: false,
        resolve: Vec::new(),
        view: ResponseView::Full,
        filter: Default::default(),
    };
    match mcp::agent_resource(global, plan) {
        Ok(found) => match found.get("id").and_then(Value::as_str) {
            Some(id) => Lookup::Found(id.to_owned()),
            None => Lookup::Missing(found),
        },
        Err(error) => match error["code"].as_str() {
            Some("selector.not_found" | "validation.invalid") => Lookup::Missing(error),
            Some("selector.ambiguous") => Lookup::Ambiguous(error),
            _ => Lookup::Failed(error),
        },
    }
}

/// Whether `selector` names an object rather than giving its id (`Selector::parse`).
fn is_name(selector: &str) -> bool {
    matches!(
        cmux_tui_core::resource::Selector::parse(selector),
        Ok(cmux_tui_core::resource::Selector::Name(_))
    )
}

/// The ids a daemon `selector.ambiguous` names.
fn candidate_ids(error: &Value) -> Vec<String> {
    error["details"]["candidates"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|id| id.as_str().map(str::to_owned))
        .collect()
}

/// The Cloud rows of `workspace list` that `selector` names: by their `ws_` id, their durable
/// `workspace_id`, or their name (`name:NAME` only by name).
fn cloud_matches<'a>(rows: &'a [Value], selector: &str) -> Vec<&'a Value> {
    let forced = selector.strip_prefix("name:");
    let name = forced.unwrap_or(selector);
    rows.iter()
        .filter(|row| {
            let text = |key: &str| row.get(key).and_then(Value::as_str);
            text("name") == Some(name)
                || (forced.is_none()
                    && (text("id") == Some(selector) || text("workspace_id") == Some(selector)))
        })
        .collect()
}

/// How a Cloud row reads in a refusal: its id and its machine.
fn cloud_label(row: &Value) -> String {
    let text = |key: &str| row.get(key).and_then(Value::as_str).unwrap_or_default();
    format!("{} (Cloud machine {} vm:{})", text("id"), text("machine_name"), text("machine_id"))
}

/// A name several rows of `workspace list` share: refused, with every one's id.
fn ambiguous(selector: &str, local: &[String], cloud: &[&Value]) -> CallFailure {
    let mut listed: Vec<String> = local.to_vec();
    listed.extend(cloud.iter().map(|row| cloud_label(row)));
    let mut candidates: Vec<Value> = local.iter().map(|id| json!(id)).collect();
    candidates.extend(
        cloud.iter().map(
            |row| json!({"id": row["id"], "machine_id": row["machine_id"], "origin": "cloud"}),
        ),
    );
    CallFailure {
        kind: FailureKind::NotRun,
        error: json!({
            "code": "selector.ambiguous",
            "message": format!(
                "{} workspaces are named {selector:?}: {}; name one by its id",
                listed.len(),
                listed.join(", ")
            ),
            "details": {"scope": "workspace", "selector": selector, "candidates": candidates},
            "retryable": false,
        }),
        idempotency_key: None,
    }
}

/// A Cloud workspace `workspace list` prints: its panes live in the Cloud machine's daemon,
/// which only the app reaches, so a chat for it starts on that machine.
fn on_cloud_machine(selector: &str, row: &Value) -> CallFailure {
    let machine = row["machine_id"].as_str().unwrap_or_default();
    CallFailure {
        kind: FailureKind::NotRun,
        error: json!({
            "code": "workspace.on_cloud_machine",
            "message": format!(
                "workspace {selector:?} is {}, not in this Mac's session; start a chat there \
                 with `cmux chat --on vm:{machine}`",
                cloud_label(row)
            ),
            "details": {"scope": "workspace", "selector": selector, "workspace": row["id"],
                        "machine_id": machine,
                        "next": format!("cmux chat --on vm:{machine}")},
            "retryable": false,
        }),
        idempotency_key: None,
    }
}

/// A workspace key in the dashed UUID form acpmux takes for
/// `CMUX_WORKSPACE_ID`.
fn uuid_form(key: &str) -> String {
    let hex: String = key.chars().filter(char::is_ascii_hexdigit).collect();
    if hex.len() != 32 {
        return key.to_owned();
    }
    let dashed = || {
        let (time_low, rest) = hex.split_at_checked(8)?;
        let (time_mid, rest) = rest.split_at_checked(4)?;
        let (time_high, rest) = rest.split_at_checked(4)?;
        let (clock, node) = rest.split_at_checked(4)?;
        Some([time_low, time_mid, time_high, clock, node].join("-"))
    };
    dashed().unwrap_or_else(|| key.to_owned())
}

/// The new chat's `_meta.acpmux`: its settings, and where it runs. A chat here carries its
/// workspace as `CMUX_WORKSPACE_ID` (`_meta.acpmux.env`), so `chat send|read` reach it. A chat on
/// a peer names the peer instead and carries no env: a peer takes a session env only from its own
/// unix socket (acpmux `remote_guard.rs`, `env.origin_refused`), so it would refuse the start.
fn session_meta(chat: &NewChat, workspace_key: &str) -> Map<String, Value> {
    let mut meta = Map::new();
    for (name, value) in [
        ("harness", &chat.harness),
        ("model", &chat.model),
        ("effort", &chat.effort),
        ("mode", &chat.mode),
        ("policy", &chat.policy),
        ("name", &chat.name),
        ("peer", &chat.peer),
        ("placedBy", &chat.placed_by),
    ] {
        if let Some(value) = value {
            meta.insert(name.into(), json!(value));
        }
    }
    if let Some(mode) = chat.inference_mode {
        meta.insert("inferenceMode".into(), json!(mode.as_str()));
    }
    if !chat.roles.is_empty() {
        meta.insert("roles".into(), json!(chat.roles));
    }
    if chat.peer.is_none() {
        meta.insert("env".into(), json!({"CMUX_WORKSPACE_ID": uuid_form(workspace_key)}));
        // It opens as one of the person's chats, the one New Agent Chat makes, so it starts as
        // theirs does: a warm spare, prompt suggestions, the person's class at the gateway
        // (acpmux `hub/host_level.rs`, cmux#74099). Its creator stays the caller.
        meta.insert("openedForPerson".into(), json!(true));
    } else if chat.name.is_some() {
        // On another machine it keeps its name: a taken one gets a `-N` suffix there, never the
        // agent's name (acpmux `NewRequest::suffix_taken_name`).
        meta.insert("ifNameTaken".into(), json!("suffix"));
    }
    if chat.harness.as_deref().is_some_and(is_codex_harness) && chat.prompt.is_some() {
        meta.insert("stopCondition".into(), json!(CODEX_AGENT_CHAT_STOP_CONDITION));
    }
    meta
}

fn is_codex_harness(harness: &str) -> bool {
    let lower = harness.trim().to_ascii_lowercase();
    lower == "codex" || lower.starts_with("codex/") || lower.starts_with("codex-")
}

/// `chat new`: the chat, its tab, and its first prompt.
pub(in crate::cli) fn new(
    global: &GlobalArgs,
    chat: &NewChat,
    origin: &str,
) -> Result<Value, CallFailure> {
    // Checked first: a file that is missing or unreadable creates no chat and sends nothing.
    let attachments = checked_attachments(&chat.attach)?;
    // The app's own acpmux when the caller's is another one (a Chief turn): the chat is one
    // of the app's ordinary chats, as New Agent Chat makes, not a subagent of the caller's.
    let route = chat::ChatRoute::resolve(
        global,
        chat::ChatTarget::NewChat {
            in_existing_workspace: chat.workspace.is_some() || chat.pane.is_some(),
        },
    )?;
    let global = &route.global;
    let app_socket = &route.acpmux;
    let socket = app_socket.as_deref();
    let place = place(global, chat)?;
    // A chat here runs in the caller's folder when none is named; on a peer, the peer picks
    // one, since this machine's folder may not be there.
    let cwd = match (&chat.cwd, &chat.peer) {
        (Some(cwd), _) => Some(cwd.clone()),
        (None, Some(_)) => None,
        (None, None) => Some(
            std::env::current_dir()
                .map_err(|error| not_run("usage.invalid", format!("no current folder: {error}")))?
                .to_string_lossy()
                .into_owned(),
        ),
    };
    let meta = session_meta(chat, &place.key);
    let created =
        chat::acp::new_session(cwd.as_deref(), Value::Object(meta), socket).map_err(|error| {
            not_run("chat.create_failed", format!("cannot start the chat: {error}"))
        })?;
    let session = created["sessionId"].as_str().unwrap_or_default().to_owned();
    if session.is_empty() {
        return Err(not_run(
            "chat.create_failed",
            format!("acpmux answered no session: {created}"),
        ));
    }
    // Started here, in this cmux session's workspace (a peer's chat runs in none of them):
    // `cmux chat --prompt … --wait` reaches it next with no second lookup (turn.rs).
    if chat.peer.is_none() {
        chat::note_started(chat::Chat { id: session.clone(), app: app_socket.clone() });
    }
    // The chat `cmux chat send TEXT` and `chat wait|read last` mean next (last_chat.rs); an
    // agent's own MCP calls are not the person's last chat.
    if origin != "mcp" {
        super::super::last_chat::remember(&session, None);
    }
    let mut result = json!({
        "chat": session,
        "name": created.pointer("/_meta/acpmux/name").cloned().unwrap_or(Value::Null),
        "harness": created.pointer("/_meta/acpmux/harness").cloned().unwrap_or(Value::Null),
    });
    if let Some(peer) = &chat.peer {
        result.set("peer", json!(peer));
    }

    // The tab, in the background: neither action takes focus for a script's run.
    let new_workspace = place.new_workspace();
    let pane = place.pane;
    // The app takes cli, mcp, script or remote; `agents` is this surface's receipt label.
    let app_origin = if origin == "mcp" { "mcp" } else { "cli" };
    // A pane: `agent.openSessionTab` adds the tab there (shown or not) and keeps the person's
    // selected tab; none: `agent.openSessionWorkspace` makes the workspace.
    let action = if pane.is_some() { "agent.openSessionTab" } else { "agent.openSessionWorkspace" };
    let mut params = app::action_run_params(action, ActionName::Any, app_origin);
    if let Some(pane) = &pane {
        params.insert("target".into(), json!(format!("pane:{pane}")));
    }
    let mut arguments = place.arguments;
    arguments.insert("session".into(), json!(session));
    params.insert("args".into(), Value::Object(arguments));
    params.insert("background".into(), json!(true));
    // The first prompt goes in as the chat's own, as a person types it into New Agent Chat
    // and presses Return (a chat this caller just started, as `cmux acp new PROMPT` does).
    // It goes while the app opens the tab, not after: acpmux starts the agent when the prompt
    // reaches it, so a cold start no longer waits behind the tab (goal local-instant-start).
    // The tab shows the chat's history when it attaches, the prompt included.
    let send_prompt = || {
        chat.prompt.as_ref().map(|prompt| {
            let id = uuid::Uuid::new_v4().to_string();
            let sent = if attachments.is_empty() {
                chat::acp::prompt(&session, prompt, &id, None, socket)
            } else {
                chat::acp::prompt_attached(&session, prompt, &id, &attachments, socket)
            };
            let mut answer = match sent {
                Ok(_) => json!({"state": "accepted", "prompt_id": id}),
                Err(error) => json!({"state": "failed", "prompt_id": id, "error": error}),
            };
            if !attachments.is_empty() {
                answer.set("attachments", json!(attachments.len()));
            }
            answer
        })
    };
    // No key: a retry starts another chat, so it must not get the first one's tab.
    let (opened, prompt) = std::thread::scope(|scope| {
        let sending = scope.spawn(send_prompt);
        let opened = mcp::agent_app(
            global,
            "action.run",
            Value::Object(params),
            app::WAITING_RUN_TIMEOUT,
            None,
        );
        (opened, sending.join().unwrap_or_else(|panic| std::panic::resume_unwind(panic)))
    });
    match opened {
        Ok(run) => {
            result.set("opened", json!(true));
            for field in ["tab", "pane", "workspace"] {
                if let Some(value) = run["result"].get(field).filter(|value| !value.is_null())
                    && let Some(result) = result.as_object_mut()
                {
                    result.insert(field.to_owned(), value.clone());
                }
            }
        }
        // The app took the run but did not answer in time: the tab may still come (a slow
        // agent tab create), so the chat stays and the receipt says so.
        Err(error) if matches!(error["code"].as_str(), Some("timeout" | "app.transport")) => {
            result.set("opened", json!("pending"));
            result.set("open_error", error);
        }
        // No app on this machine (a fleet host, a lane VM): nothing could show a tab, and
        // the chat needs none, since `chat send|read|wait` reach it by its id through acpmux
        // (RFD 0183: a start needs no app). It stays, and the receipt says no tab shows it.
        Err(error) if new_workspace && !no_app(&error) => {
            // No workspace has the chat's key, so no chat verb could ever reach it: it ends.
            // Its prompt went beside the tab, so the agent may have started on it; the error
            // carries the prompt's receipt so the caller sees it was sent.
            let _ = chat::acp::kill(&session, socket);
            let mut error = error;
            if let Some(prompt) = prompt {
                error.set("prompt", prompt);
            }
            return Err(CallFailure { kind: FailureKind::NotRun, error, idempotency_key: None });
        }
        Err(error) => {
            // The chat runs in that workspace and `chat send|read` reach it; the receipt
            // says why no tab shows it, so the caller can `agent open` it later.
            result.set("opened", json!(false));
            result.set("open_error", error);
        }
    }

    if let Some(answer) = prompt {
        result.set("prompt", answer);
    }
    Ok(json!({
        "schema_version": 1,
        "action": "chat.new",
        "origin": origin,
        "result": result,
    }))
}

/// `chat state <chat>`: what the chat is doing, from `_acpmux/info`.
pub(in crate::cli) fn state(global: &GlobalArgs, target: &str) -> Result<Value, CallFailure> {
    let found = chat::scoped_chat(global, target)?;
    let chat = &found.id;
    let (_, info) = chat::acp::lookup(chat, found.socket()).map_err(|error| {
        not_run("chat.unavailable", format!("cannot read chat {chat}: {error}"))
    })?;
    let mut state = Map::new();
    state.insert("chat".into(), json!(chat));
    for (from, to) in [
        ("name", "name"),
        ("status", "status"),
        ("harness", "harness"),
        ("model", "model"),
        ("currentModeId", "mode"),
        ("effort", "effort"),
        ("policy", "policy"),
        ("cwd", "cwd"),
        ("pendingPermissions", "pending_permissions"),
        // Other sessions' messages its Claude Code holds (acpmux `hub/native_messaging.rs`).
        ("heldMessages", "held_messages"),
        ("queued", "queued"),
    ] {
        if let Some(value) = info.get(from).filter(|value| !value.is_null()) {
            state.insert(to.into(), value.clone());
        }
    }
    // acpmux clears the turn before it reports the turn's end, then sets the status.
    let running = info.get("turn").is_some_and(|turn| !turn.is_null());
    state.insert("running".into(), json!(running));
    Ok(json!({"schema_version": 1, "action": "chat.state", "result": state}))
}

/// `chat interrupt <chat>`: cancels its running turn.
pub(in crate::cli) fn interrupt(
    global: &GlobalArgs,
    target: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    let found = chat::scoped_chat(global, target)?;
    let chat = &found.id;
    chat::refuse_own_chat(chat, target)?;
    chat::acp::cancel(chat, found.socket()).map_err(|error| {
        not_run("chat.unavailable", format!("cannot interrupt {chat}: {error}"))
    })?;
    Ok(json!({
        "schema_version": 1,
        "action": "chat.interrupt",
        "origin": origin,
        "result": {"chat": chat, "state": "cancel_requested"},
    }))
}

fn set_chat_setting(
    global: &GlobalArgs,
    target: &str,
    action: &str,
    setting: &str,
    value: &str,
    apply: impl FnOnce(&str, Option<&std::path::Path>) -> Result<Value, String>,
    origin: &str,
) -> Result<Value, CallFailure> {
    let found = chat::scoped_chat(global, target)?;
    let chat = &found.id;
    chat::refuse_own_chat(chat, target)?;
    let answer = apply(chat, found.socket()).map_err(|error| {
        not_run("chat.unavailable", format!("cannot set {setting} for chat {chat}: {error}"))
    })?;
    let mut result = json!({"chat": chat, "response": answer});
    result.set(setting, json!(value));
    Ok(json!({
        "schema_version": 1,
        "action": action,
        "origin": origin,
        "result": result,
    }))
}

/// `chat set-model <chat> <model>` changes a live chat's model.
pub(in crate::cli) fn set_model(
    global: &GlobalArgs,
    target: &str,
    model: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_model",
        "model",
        model,
        |chat, socket| chat::acp::set_model(chat, model, socket),
        origin,
    )
}

/// `chat set-mode <chat> <mode>` changes a live chat's mode.
pub(in crate::cli) fn set_mode(
    global: &GlobalArgs,
    target: &str,
    mode: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_mode",
        "mode",
        mode,
        |chat, socket| chat::acp::set_mode(chat, mode, socket),
        origin,
    )
}

/// `chat set-effort <chat> <effort>` changes a live chat's effort config option.
pub(in crate::cli) fn set_effort(
    global: &GlobalArgs,
    target: &str,
    effort: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_effort",
        "effort",
        effort,
        |chat, socket| chat::acp::set_config_option(chat, "effort", effort, socket),
        origin,
    )
}

/// `chat set-config <chat> <config> <value>` changes a live ACP config option.
pub(in crate::cli) fn set_config(
    global: &GlobalArgs,
    target: &str,
    config: &str,
    value: &str,
    origin: &str,
) -> Result<Value, CallFailure> {
    set_chat_setting(
        global,
        target,
        "chat.set_config",
        config,
        value,
        |chat, socket| chat::acp::set_config_option(chat, config, value, socket),
        origin,
    )
}

#[cfg(test)]
#[path = "chat_control_tests.rs"]
mod tests;
