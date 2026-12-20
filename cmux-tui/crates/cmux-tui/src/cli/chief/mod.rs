//! `cmux chief`: the Chief conversation in a terminal. The CLI is one more
//! client of the conversation Home shows and the Chief's brain answers, in
//! the session daemon (no second store): a message sent here is a
//! `user_local` `message.send`, so Home shows it at once and the brain
//! wakes as for Home; Home's messages and the Chief's replies (with the
//! live drafts) arrive on the subscribe stream.
//!
//! Pipe mode (`-p TEXT`, or text on stdin) sends one message, prints the
//! reply and exits when the Chief's turn ends. On a terminal it opens the
//! chat (`tui`).

mod acp;
mod adapter;
mod avatar;
mod backend;
pub(in crate::cli) mod caller;
mod chat;
pub(in crate::cli) mod chat_scope;
mod control;
mod editor;
mod home;
mod hyperlink;
mod launch;
/// `cmux import` merges another build's Chief memory through the brain's own tool.
pub(super) use launch::brain_binary;
mod link;
mod messages;
mod pipe;
mod primary;
pub(in crate::cli) mod registry;
mod relocate;
mod render;
mod scheduled;
mod script;
mod script_text;
mod shutdown;
#[cfg(test)]
mod tests;
mod tui;
mod turn;
mod usage;

use std::io::IsTerminal;
use std::sync::mpsc::{Receiver, Sender, channel};

use serde_json::{Value, json};

use super::{GlobalArgs, OutputMode};
use cmux_conversation::agent_sender::AgentSender;
use link::{Link, LinkError};
use messages::messages;

/// What the chat's single receive loop hears.
#[derive(Debug)]
pub(super) enum Input {
    /// A `conversation.events` item.
    Daemon(Value),
    /// The event stream ended (its end reason, or "closed").
    Closed(String),
    /// A terminal event (chat only).
    Term(crossterm::event::Event),
}

/// How long pipe mode waits for the Chief's turn by default: a Chief turn
/// can take long, but a script must never wait forever.
pub(super) const DEFAULT_TIMEOUT_SECS: u64 = 30 * 60;

/// The client kind of an open `cmux chief` chat (pipe or terminal), in `client.list`.
const CHAT_CLIENT_KIND: &str = "chief-chat";

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct Args {
    pub prompt: Option<String>,
    pub timeout_secs: Option<u64>,
    pub history: usize,
    /// `--chief-home DIR`: an isolated Chief (its own daemon and brain).
    pub chief_home: Option<std::path::PathBuf>,
    pub help: bool,
    /// `chief engine …` or `chief stop`.
    pub control: Option<control::Control>,
    /// `--chief ID` with `engine` or `stop`: that Chief (chief-brains-v1), not the default (cx-mbbee).
    pub chief: Option<String>,
    /// `cmux chief shutdown` (shutdown.rs).
    pub shutdown: bool,
    /// `--no-wait-agents`: pipe mode ends with the turn that answers the
    /// message, not after the subagents it started (E22).
    pub no_wait_agents: bool,
    /// `--no-wait`: pipe mode exits once the message is in the Chief's
    /// conversation, without waiting for the Chief to read or answer it.
    pub no_wait: bool,
    /// `--chat`, `--cloud` and the cloud lease flags (script.rs).
    pub target: script::TargetArgs,
    /// `--from NAME`: the acpmux session that sends `-p` (default:
    /// `ACPMUX_SESSION_NAME`, set in every acpmux agent's environment).
    pub from: Option<String>,
    /// `--class C`: what the sender asks (`acpmux send --class`).
    pub class: Option<String>,
    /// `--thread T`: the sender's thread.
    pub thread: Option<String>,
}

impl Args {
    /// Who sends the `-p` message: `--from`, else the acpmux session this
    /// runs in, else the coding agent it runs under (`caller.rs`); None for
    /// the person at a terminal.
    pub(super) fn sender(
        &self,
        env: &dyn Fn(&str) -> Option<String>,
        host: &dyn Fn() -> Option<String>,
    ) -> Option<AgentSender> {
        caller::sender(
            self.from.as_deref(),
            self.class.as_deref(),
            self.thread.as_deref(),
            env,
            host,
        )
    }
}

/// `cmux [global options] chief …`; `None` when `args` names another scope.
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let (scope, rest) = command_args.split_first()?;
    (scope == "chief").then(|| run(global, rest))
}

/// `cmux avatar set|get` (participant-avatars-v1): a person's or a Chief's picture.
pub(super) fn run_avatar_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let (scope, rest) = command_args.split_first()?;
    (scope == "avatar").then(|| avatar::run(&global, rest))
}

/// A `cmux chief` usage error: the `--json` envelope under `--json`, else
/// the usage and then the error, so the last line says what was wrong and
/// what to run (docs/cli-conventions.md in cmuxterm-hq). Exit 2.
pub(super) fn usage_failure(global: &GlobalArgs, error: &str, usage: &str) -> i32 {
    match global.output {
        OutputMode::Json | OutputMode::JsonLines => super::wire::print_local_error(
            &serde_json::json!({
                "code": "usage.invalid",
                "message": format!("{error}; run `cmux chief --help` for its usage"),
                "details": {},
                "retryable": false,
            }),
            global.output,
            2,
        ),
        OutputMode::Human | OutputMode::Quiet => {
            eprintln!("{usage}\n\ncmux: {error}; run `cmux chief --help` for its usage");
            2
        }
    }
}

pub(super) fn parse_args(args: &[String]) -> Result<Args, String> {
    let mut parsed =
        Args { history: 20, timeout_secs: Some(DEFAULT_TIMEOUT_SECS), ..Args::default() };
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        let (flag, inline) = match arg.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (arg, None),
        };
        let first = parsed.control.is_none() && parsed.prompt.is_none();
        let mut value = || -> Result<String, String> {
            if let Some(value) = inline.clone() {
                return Ok(value);
            }
            index += 1;
            args.get(index).cloned().ok_or_else(|| format!("{flag} needs a value"))
        };
        match flag {
            "engine" if first => parsed.control = Some(control::Control::Engine(Vec::new())),
            "stop" if first => parsed.control = Some(control::Control::Stop(None)),
            "shutdown" if first => parsed.shutdown = true,
            name if !name.starts_with('-')
                && matches!(parsed.control, Some(control::Control::Stop(None))) =>
            {
                parsed.control = Some(control::Control::Stop(Some(name.to_owned())));
            }
            "--harness"
            | "--model"
            | "--effort"
            | "--speed"
            | "--compactor-speed"
            | "--compactor-harness"
            | "--compactor-model"
            | "--reactions-can-wake"
            | "--classifier-harness"
            | "--classifier-model"
            | "--classifier-prompt"
            | "--mode" => {
                // `--mode`: the Chief turns' permission mode (cmux#37392).
                let key = match flag {
                    "--mode" => "permission_mode".to_owned(),
                    _ => flag.trim_start_matches("--").replace('-', "_"),
                };
                let value = value()?;
                match &mut parsed.control {
                    Some(control::Control::Engine(changes)) => changes.push((key, value)),
                    _ => return Err(format!("{flag} goes with `cmux chief engine`")),
                }
            }
            "-h" | "--help" | "help" => parsed.help = true,
            "-p" | "--prompt" => parsed.prompt = Some(value()?),
            "--from" => parsed.from = Some(value()?),
            "--class" => parsed.class = Some(value()?),
            "--thread" => parsed.thread = Some(value()?),
            "--timeout" => {
                parsed.timeout_secs = crate::cli::chat_send::timeout_secs(&value()?)?;
            }
            "--chief-home" => parsed.chief_home = Some(value()?.into()),
            "--chief" | "--to" => {
                let id = value()?;
                // `--chief --json` is a missing id, not a Chief named `--json`.
                if inline.is_none() && id.starts_with('-') {
                    return Err("--chief needs a Chief id (cmux chief list)".into());
                }
                parsed.chief = Some(id);
            }
            "--no-wait-agents" => parsed.no_wait_agents = true,
            "--no-wait" => parsed.no_wait = true,
            "--chat" | "--cloud" | "--cloud-api" | "--cloud-token-file" | "--cloud-auth" => {
                parsed.target.flag(flag, &mut value)?;
            }
            "--history" => {
                let text = value()?;
                let n: usize =
                    text.parse().map_err(|_| format!("--history takes a count, not {text}"))?;
                parsed.history = n.min(500);
            }
            other => return Err(format!("unknown argument {other}")),
        }
        index += 1;
    }
    // `-p TEXT --chief NAME` (or `--to NAME`): that Chief's chat, by its id or name.
    if parsed.control.is_none()
        && let Some(chief) = parsed.chief.take()
    {
        if parsed.target.chat.is_some() {
            return Err("--chief and --chat name the same thing; give one".into());
        }
        parsed.target.chat = Some(chief);
    }
    Ok(parsed)
}

fn run(global: GlobalArgs, args: &[String]) -> i32 {
    // The CLI as a whole defers termination signals to its own watchers;
    // the chat and pipe mode end at once on SIGTERM, SIGINT or SIGHUP (the
    // chat reads Ctrl+C as a key in raw mode).
    if crate::restore_default_termination_signals().is_err() {
        return 130;
    }
    let m = messages();
    if args.first().is_some_and(|word| registry::WORDS.contains(&word.as_str())) {
        return registry::run(&global, args);
    }
    if args.first().is_some_and(|word| word == "primary") {
        return primary::run(&global, &args[1..]);
    }
    if args.first().is_some_and(|word| word == "move") {
        return relocate::run(&global, &args[1..]);
    }
    if args.first().is_some_and(|word| word == "acp") {
        return acp::run(&global, args.get(1..).unwrap_or_default());
    }
    if args.first().is_some_and(|word| word == "usage") {
        return usage::run(&global, &args[1..]);
    }
    if args.first().is_some_and(|word| script::WORDS.contains(&word.as_str())) {
        return script::run(&global, args);
    }
    let args = match parse_args(args) {
        Ok(args) => args,
        Err(error) => return usage_failure(&global, &error, m.usage),
    };
    if args.help {
        // The cmux app's `chief …` verbs too (cli/app_action_help.rs).
        let usage = super::app_action_help::append("chief", m.usage);
        println!("{}", usage.as_deref().unwrap_or(m.usage));
        return 0;
    }
    let word = match &args.control {
        _ if args.shutdown => Some("shutdown"),
        Some(control::Control::Engine(changes)) if !changes.is_empty() => Some("engine"),
        Some(control::Control::Stop(_)) => Some("stop"),
        _ => None,
    };
    if let Some(refusal) =
        word.and_then(|word| registry::agent_control_refusal(&format!("cmux chief {word}"), word))
    {
        return super::wire::print_operation_error(&refusal, global.output);
    }
    if args.shutdown {
        return shutdown::run(&global, args.chief_home.as_deref());
    }
    if let Some(control) = &args.control {
        return control::run(
            &global,
            args.chief_home.as_deref(),
            control,
            args.chief.as_deref(),
            global.output,
        );
    }
    // cx-tgf4h: with agents off in this build session no Chief turn can
    // run; refuse before anything starts or is sent (a send would wait for
    // a reply that never comes).
    if cmux_tui_core::agent_launch::disabled() {
        let refusal = cmux_tui_core::agent_launch::refusal(m.agents_disabled);
        return super::wire::print_operation_error(&refusal, global.output);
    }
    let stdin_tty = std::io::stdin().is_terminal();
    let pipe_mode = args.prompt.is_some() || !stdin_tty;
    if !pipe_mode && !std::io::stdout().is_terminal() {
        eprintln!("cmux: {}", m.needs_tty);
        return 2;
    }
    let tail = if pipe_mode { (!args.no_wait).then_some(0) } else { Some(args.history) };
    let target = match args.target.resolve() {
        Ok(target) => target,
        Err(error) => {
            eprintln!("cmux: {error}");
            return 2;
        }
    };
    let sender = if pipe_mode {
        args.sender(&|key| std::env::var(key).ok(), &caller::host_name)
    } else {
        None
    };
    if target.cloud && sender.is_some() && !args.no_wait {
        eprintln!("cmux: {}", script_text::text().cloud_agent_pipe);
        return 2;
    }
    let mut session = match Session::open(&global, tail, args.chief_home.as_deref(), &target) {
        Ok(session) => session,
        Err((code, message)) => {
            eprintln!("cmux: {message}");
            return code;
        }
    };
    if pipe_mode {
        let text = match args.prompt.clone() {
            Some(text) => text,
            None => {
                let mut text = String::new();
                if let Err(error) = std::io::Read::read_to_string(&mut std::io::stdin(), &mut text)
                {
                    eprintln!("cmux: {error}");
                    return 2;
                }
                text
            }
        };
        session.sender = sender;
        pipe::run(session, &text, &args, global.output)
    } else {
        tui::run(session)
    }
}

/// Which chat a `cmux chief` command opens, and on which owner.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct ChatTarget {
    /// `--chat ID`: that conversation; none: the Chief conversation (local)
    /// or the newest chat with a Chief (cloud).
    pub chat: Option<String>,
    /// `--cloud`: the cloud owners through the daemon's cloud proxy.
    pub cloud: bool,
    /// `--cloud-api` with a token or tailnet auth: the lease to set first.
    pub lease: Option<backend::CloudLease>,
}

/// The chat on one daemon: a request connection, and the event stream on
/// its own connection feeding `rx`.
struct Session {
    client: backend::ChatClient,
    conversation: String,
    /// The chat's summary when it opened (title, participants).
    summary: Value,
    /// The chat's Chief (`backend::chief_of`).
    chief: String,
    socket: std::path::PathBuf,
    derived: bool,
    tx: Sender<Input>,
    rx: Receiver<Input>,
    /// Ends the current event stream when replaced or dropped.
    _events: Option<link::EventsHandle>,
    /// The agent this CLI sends for (`--from`, the acpmux session it runs
    /// in, or `chief acp`'s prompt sender); None: the person.
    sender: Option<AgentSender>,
}

impl Session {
    /// A post-only pipe selects its destination without a subscription.
    fn open(
        global: &GlobalArgs,
        tail: Option<usize>,
        chief_home: Option<&std::path::Path>,
        target: &ChatTarget,
    ) -> Result<Self, (i32, String)> {
        let mut session = Self::connect(global, chief_home, target)?;
        match tail {
            Some(tail) => session.open_chat(target.chat.as_deref(), tail)?,
            None => session.select(target.chat.as_deref())?,
        }
        Ok(session)
    }

    /// The request connection only (scripts that need no stream yet).
    fn connect(
        global: &GlobalArgs,
        chief_home: Option<&std::path::Path>,
        chat: &ChatTarget,
    ) -> Result<Self, (i32, String)> {
        let m = messages();
        if global.machine.is_some() {
            return Err((2, m.machine_unsupported.into()));
        }
        let (socket, derived) = match target(global, chief_home)? {
            Target::Explicit(socket, derived) => (socket, derived),
            Target::Home(home) => (launch::ensure(&home).map_err(|why| (3, why))?, true),
        };
        let mut control = Link::connect(&socket, derived)
            .map_err(|error| (3, super::wire::connect_failure(&socket, &error)))?;
        // The chat names its connection `chief-chat` for as long as it runs: a DEV app restarts a
        // keyless Chief owner only while no such client is attached (CmuxNextDaemon
        // OwnerIdleProbe). Best effort: a daemon that refuses it still serves the chat.
        let named = json!({"client": "current", "name": "cmux chief", "kind": CHAT_CLIENT_KIND});
        let _ = control.call("client.metadata.update", named, None);
        let owner = if chat.cloud { backend::Owner::Cloud } else { backend::Owner::Local };
        let mut client = backend::ChatClient { link: control, owner };
        if let Some(lease) = &chat.lease {
            client.lease(lease).map_err(|e| {
                (1, script_text::text().lease_failed.replace("{reason}", &e.to_string()))
            })?;
        }
        let (tx, rx) = channel();
        Ok(Self {
            client,
            conversation: String::new(),
            summary: Value::Null,
            chief: adapter::AGENT_MUX.into(),
            socket,
            derived,
            tx,
            rx,
            _events: None,
            sender: None,
        })
    }

    /// The daemon refusal of a chat request as the CLI says it.
    fn failed(&self, error: LinkError) -> (i32, String) {
        let m = messages();
        match error {
            LinkError::Transport(message) => (3, message),
            LinkError::Rejected { code, .. } if code.starts_with("validation.invalid") => {
                // A daemon of another build: run its CLI (cli/skew.rs), else
                // name the exact fix. Stopping is enough: opening the Chief
                // again starts the home daemon with this build.
                let _ = super::skew::reexec_at_dead_end_on(&self.socket);
                let stop =
                    super::fix_command::stop_daemon(&super::fix_command::this_cli(), &self.socket);
                (1, m.no_conversations.replace("{stop}", &stop))
            }
            LinkError::Rejected { code, .. } if code.contains("forbidden") => {
                (1, script_text::text().cloud_app_lease.to_owned())
            }
            rejected => (1, rejected.to_string()),
        }
    }

    /// Finds the chat `chat` names (or the default one) and opens its event
    /// stream, ending the stream of the chat open before.
    fn open_chat(&mut self, chat: Option<&str>, tail: usize) -> Result<(), (i32, String)> {
        self.select(chat)?;
        self._events = None;
        self.reopen(tail).map_err(|e| self.failed(e))
    }

    /// Makes the chat `chat` names (or the default one) current, with no
    /// event stream.
    fn select(&mut self, chat: Option<&str>) -> Result<(), (i32, String)> {
        let chats = self.client.chats().map_err(|e| self.failed(e))?;
        let summary = pick_chat(&chats, chat, self.client.owner).map_err(|why| (1, why))?;
        self.conversation = summary.get("id").and_then(Value::as_str).unwrap_or("").to_owned();
        self.chief = backend::chief_of(&summary);
        self.summary = summary;
        Ok(())
    }

    /// Opens the event stream again after it ended with a gap: a fresh
    /// snapshot of the last `tail` messages, then live items.
    fn reopen(&mut self, tail: usize) -> Result<(), LinkError> {
        let link = Link::connect(&self.socket, self.derived)
            .map_err(|e| LinkError::Transport(e.to_string()))?;
        let client = backend::ChatClient { link, owner: self.client.owner };
        self._events = Some(client.into_events(&self.conversation, tail, self.tx.clone())?);
        Ok(())
    }

    /// Sends `text` as the person; the new message's seq and id.
    fn send(&mut self, text: &str) -> Result<(u64, String), LinkError> {
        self.send_parts(vec![json!({"type": "text", "text": text})], None, None)
    }

    /// Use one attribution path for immediate, scheduled, threaded
    /// and cloud delivery, including attachment-only messages.
    fn outgoing(&self, parts: Vec<Value>) -> (String, Vec<Value>) {
        // Another agent's message carries its name, class and thread in its
        // `client_msg_id` and shows as `[from NAME] text`, so the Chief reads
        // it as that agent's words (no owner trust) and Home does not show it
        // as the owner's (`cmux_conversation::agent_sender`).
        let mut parts = parts;
        if let Some(sender) = &self.sender {
            let fields = parts.iter_mut().filter_map(Value::as_object_mut);
            if let Some(text) = fields.into_iter().find_map(|part| part.get_mut("text"))
                && let Some(words) = text.as_str()
            {
                *text = json!(sender.labelled(words));
            }
        }
        let key = match &self.sender {
            Some(sender) => sender.client_msg_id(&uuid::Uuid::new_v4().simple().to_string()),
            // Old CLI relays and people shared cli-<uuid>. Give a fresh
            // owner paste an unambiguous key even after attachment spill.
            None => format!("cli-person-{}", uuid::Uuid::new_v4().simple()),
        };
        (key, parts)
    }

    /// Sends `parts` (a reply to `reply_to`, in the thread of `thread_root`,
    /// when given); the new message's seq and id.
    fn send_parts(
        &mut self,
        parts: Vec<Value>,
        reply_to: Option<Value>,
        thread_root: Option<&str>,
    ) -> Result<(u64, String), LinkError> {
        let (key, parts) = self.outgoing(parts);
        let message = match self.client.owner {
            // `conversation.send` takes no thread root: a thread reply is the op.
            backend::Owner::Local if thread_root.is_none() => {
                let params = link::send_parts_params(&self.conversation, parts, reply_to);
                let result = self.client.link.call("conversation.send", params, Some(&key))?;
                result.pointer("/value/message").cloned().unwrap_or(Value::Null)
            }
            _ => self.client.send(&self.conversation, &key, parts, reply_to, thread_root)?,
        };
        let seq = message.get("seq").and_then(Value::as_u64).unwrap_or(0);
        let id = message.get("id").and_then(Value::as_str).unwrap_or_default();
        Ok((seq, id.to_owned()))
    }

    /// Messages with seq in `after+1 .. before`, oldest first.
    fn between(&mut self, after: u64, before: u64) -> Result<Vec<Value>, LinkError> {
        let limit = before.saturating_sub(after + 1).clamp(1, 200) as usize;
        let messages = self.client.history(&self.conversation, before, limit)?;
        Ok(messages
            .into_iter()
            .filter(|m| m.get("seq").and_then(Value::as_u64).is_some_and(|s| s > after))
            .collect())
    }
}

/// The chat `chat` names among `chats` (an id, its Chief's agent id, a unique
/// title, or a unique title without its " Chief" ending: `codex` is "Codex
/// Chief"; `chief` is the default), or the default chat: the Chief
/// conversation (local), the newest chat with an agent (cloud).
fn pick_chat(chats: &[Value], chat: Option<&str>, owner: backend::Owner) -> Result<Value, String> {
    let t = script_text::text();
    let text = |c: &Value, key: &str| c.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    if let Some(wanted) = chat.map(str::trim).filter(|w| !w.eq_ignore_ascii_case("chief")) {
        if let Some(found) = chats
            .iter()
            .find(|c| text(c, "id") == wanted)
            .or_else(|| chats.iter().find(|c| backend::chief_of(c) == wanted))
        {
            return Ok(found.clone());
        }
        let short = |c: &Value| {
            let title = text(c, "title");
            let lower = title.to_ascii_lowercase();
            match lower.strip_suffix(" chief") {
                Some(head) if !head.trim().is_empty() => head.trim().to_owned(),
                _ => lower,
            }
        };
        let titled: Vec<&Value> =
            chats.iter().filter(|c| text(c, "title").eq_ignore_ascii_case(wanted)).collect();
        let titled = match titled.as_slice() {
            [] => chats.iter().filter(|c| short(c) == wanted.to_ascii_lowercase()).collect(),
            _ => titled,
        };
        return match titled.as_slice() {
            [one] => Ok((*one).clone()),
            [] => Err(t.no_such_chat.replace("{chat}", wanted)),
            _ => Err(t.ambiguous_chat.replace("{chat}", wanted)),
        };
    }
    match owner {
        backend::Owner::Local => {
            link::select_chief(chats).cloned().ok_or_else(|| messages().no_chief.to_owned())
        }
        backend::Owner::Cloud => chats
            .iter()
            .find(|c| {
                c.pointer("/inbox/dm_peer")
                    .and_then(Value::as_str)
                    .is_some_and(|peer| peer.starts_with("agent_"))
            })
            .or_else(|| chats.first())
            .cloned()
            .ok_or_else(|| t.no_cloud_chats.to_owned()),
    }
}

/// Where `cmux chief` connects.
pub(super) enum Target {
    /// `--socket` or `--session`: connect only, start nothing.
    Explicit(std::path::PathBuf, bool),
    /// The Chief home's conversation owner, started with its brain when
    /// they are not running.
    Home(home::ChiefHome),
}

fn target(
    global: &GlobalArgs,
    chief_home: Option<&std::path::Path>,
) -> Result<Target, (i32, String)> {
    let m = messages();
    if global.socket.is_some() || global.session.is_some() {
        if chief_home.is_some() {
            return Err((2, m.home_and_socket.into()));
        }
        let (socket, derived) =
            super::wire::resolve_socket_with_origin(global).map_err(|error| {
                (super::wire::RESOLVE_FAILURE_EXIT, super::wire::resolve_failure_message(&error))
            })?;
        if link::is_brain_socket(&socket) {
            return Err((1, m.brain_socket.replace("{socket}", &socket.display().to_string())));
        }
        return Ok(Target::Explicit(socket, derived));
    }
    let user_home = std::env::var_os("HOME").map(std::path::PathBuf::from).unwrap_or_default();
    let cwd = std::env::current_dir().unwrap_or_default();
    let home = home::ChiefHome::resolve(chief_home, |k| std::env::var(k).ok(), &user_home, &cwd);
    if link::is_brain_socket(&home.root) {
        return Err((1, m.brain_socket.replace("{socket}", &home.root.display().to_string())));
    }
    // cmux NEXT adopts the shared Chief home once (build_adopt.rs).
    if !home.isolated {
        crate::build_adopt::chief_for_cli(&home.root);
    }
    Ok(Target::Home(home))
}

/// Whether the output mode prints JSON.
pub(super) fn json_output(output: OutputMode) -> bool {
    matches!(output, OutputMode::Json | OutputMode::JsonLines)
}

/// The Chief conversation owner's state dir (`<Chief home>/tui`, no `--chief-home`): one of the
/// roots whose stores a rollback must keep readable (cli/app/nightly/frozen.rs).
pub(crate) fn conversation_state_dir(
    user_home: &std::path::Path,
    cwd: &std::path::Path,
) -> std::path::PathBuf {
    home::ChiefHome::resolve(None, |k| std::env::var(k).ok(), user_home, cwd).state_dir()
}

/// The person's Chief home this build resolves (no `--chief-home`; None for
/// an isolated launch or without `HOME`): the app's one-time adoption at
/// launch (build_adopt.rs).
pub(crate) fn home_for_adopt() -> Option<std::path::PathBuf> {
    let user_home = std::env::var_os("HOME").map(std::path::PathBuf::from)?;
    let cwd = std::env::current_dir().unwrap_or_default();
    let home = home::ChiefHome::resolve(None, |k| std::env::var(k).ok(), &user_home, &cwd);
    (!home.isolated).then_some(home.root)
}
