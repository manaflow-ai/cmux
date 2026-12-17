//! `cmux agent message` and `cmux agent inbox` (plans/feat-agent-rooms).
//!
//! A message is stored by the daemon first (`agent.message.send`), so it
//! survives a restart. The daemon's delivery pump is the one path to acpmux
//! recipients (it hands a message over under the lock an unsend takes); the
//! CLI waits for it and reports each acpmux delivery as the pump left it. A
//! terminal agent takes its messages from the daemon through its hooks. Messages reach agents as their own input or
//! context, never as keystrokes typed into a terminal.

use std::io::{BufReader, Read};
use std::time::Duration;

use cmux_tui_core::resource::ResourceOperation;
use serde_json::{Map, Value, json};

#[cfg(unix)]
use super::codex_app_server;
use super::resolve::{Failure, call_as_on};
use super::{GlobalArgs, OutputMode, UsageError};

/// Every delivery state `agent inbox --state` takes.
const DELIVERY_STATES: [&str; 8] =
    ["held", "queued", "delivered", "acknowledged", "failed", "unsent", "retracted", "declined"];
/// UTF-8 bytes of one body; the daemon enforces the same limit.
pub(super) const MAX_BODY_BYTES: usize = 32 * 1024;
/// Queued messages one send hands a Codex terminal agent, oldest first.
const DELIVERY_BATCH: u32 = 50;
/// How long a send waits for the daemon's pump to hand its message to each
/// acpmux recipient: acpmux names the session (2 s), then accepts the
/// prompt (10 s).
const PUMP_WAIT: Duration = Duration::from_secs(15);
const PUMP_POLL: Duration = Duration::from_millis(50);
const READ_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Body {
    Text(String),
    /// `-`: read the body from standard input.
    Stdin,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct MessagePlan {
    /// `None` for a reply, which goes to its parent's sender.
    pub target: Option<String>,
    pub body: Body,
    pub from: Option<String>,
    pub thread: Option<String>,
    pub reply_to: Option<String>,
    pub idempotency_key: Option<String>,
    /// `target` is an `acp:` id the caller already resolved and scoped (`cmux agents chat
    /// send`, which may find the chat in the app's own acpmux rather than the caller's): it is
    /// sent as is, and the daemon resolves and delivers it in its own acpmux.
    pub target_resolved: bool,
    /// The acpmux the daemon delivers in, when the caller knows it (`cmux agents chat send`
    /// found the chat there): a named send presents that home's sender token. None: this CLI's
    /// own acpmux.
    pub acpmux: Option<std::path::PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct InboxPlan {
    /// `None`: the caller's own address, else every message.
    pub target: Option<String>,
    pub state: Option<String>,
    pub limit: Option<u32>,
    pub ack: bool,
}

/// `agent message <target> [--from NAME] [--thread ID] <text…|->` and
/// `agent message --reply-to ID [--from NAME] <text…|->`. Text after `--`
/// is taken as it is, so it may start with a dash.
pub(super) fn parse_message(
    words: &[&str],
    argv: Option<Vec<String>>,
    from: Option<String>,
    thread: Option<String>,
    reply_to: Option<String>,
) -> Result<MessagePlan, UsageError> {
    let mut words: Vec<String> = words.iter().map(|word| (*word).to_owned()).collect();
    let target = if reply_to.is_some() {
        if thread.is_some() {
            return Err(UsageError::new("a reply stays in its parent's thread; drop --thread"));
        }
        if words.first().is_some_and(|word| {
            word.starts_with("term_") || word.starts_with("agent_") || word.starts_with("acp:")
        }) {
            return Err(UsageError::new(
                "a reply goes to its parent's sender; drop the agent, or put the text after --",
            ));
        }
        None
    } else if words.is_empty() {
        return Err(UsageError::new(
            "name the agent to message: a terminal (term_...), an agent (agent_...), or an \
             acpmux session",
        ));
    } else {
        Some(words.remove(0))
    };
    words.extend(argv.unwrap_or_default());
    let body = match words.as_slice() {
        [] => return Err(UsageError::new("the message is empty; give text, or - to read stdin")),
        [dash] if dash == "-" => Body::Stdin,
        _ => Body::Text(words.join(" ")),
    };
    if let Some(name) = &from
        && (name.trim().is_empty() || name.chars().count() > 64 || name.contains('\n'))
    {
        return Err(UsageError::new("--from must be one line of at most 64 characters"));
    }
    Ok(MessagePlan {
        target,
        body,
        from,
        thread,
        reply_to,
        idempotency_key: None,
        target_resolved: false,
        acpmux: None,
    })
}

pub(super) fn parse_inbox(
    words: &[&str],
    state: Option<String>,
    limit: Option<String>,
    ack: bool,
) -> Result<InboxPlan, UsageError> {
    let target = match words {
        [] => None,
        [target] => Some((*target).to_owned()),
        _ => return Err(UsageError::new("agent inbox takes at most one agent")),
    };
    if let Some(state) = &state
        && !DELIVERY_STATES.contains(&state.as_str())
    {
        return Err(UsageError::new(format!(
            "--state must be one of {}",
            DELIVERY_STATES.join(", ")
        )));
    }
    let limit = limit
        .map(|value| {
            value
                .parse::<u32>()
                .ok()
                .filter(|limit| (1..=1000).contains(limit))
                .ok_or_else(|| UsageError::new("--limit must be a number from 1 to 1000"))
        })
        .transpose()?;
    Ok(InboxPlan { target, state, limit, ack })
}

/// The address this process's inbox has: its acpmux session, else its
/// terminal. An agent acpmux started from a cmux terminal inherits that
/// terminal's variables, so the session wins. A send never names it: the
/// daemon takes the sender from the launch credential.
fn own_address() -> Option<String> {
    if let Some(session) = env_value("ACPMUX_SESSION_ID") {
        return Some(format!("acp:{session}"));
    }
    env_value("CMUX_TUI_TERMINAL_ID").filter(|terminal| terminal.starts_with("term_"))
}

fn env_value(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.trim().is_empty())
}

type Reader = BufReader<Box<dyn cmux_tui_core::platform::transport::Stream>>;

struct Connection {
    reader: Reader,
    /// The daemon's socket, named in an older daemon's restart fix.
    socket: std::path::PathBuf,
    route: Map<String, Value>,
    /// This process's launch credential, for its own terminal's session only.
    credential: Option<String>,
}

impl Connection {
    fn open(global: &GlobalArgs) -> Result<Self, Failure> {
        let (socket, derived) =
            super::wire::resolve_socket_with_origin(global).map_err(|error| Failure::Local {
                error: super::wire::resolve_failure(&error),
                exit: super::wire::RESOLVE_FAILURE_EXIT,
            })?;
        let stream =
            cmux_tui_core::server::connect_session_socket(&socket, derived).map_err(|error| {
                Failure::Transport(format!(
                    "cannot connect to session socket {}: {error}",
                    socket.display()
                ))
            })?;
        let _ = stream.set_read_timeout(Some(READ_TIMEOUT));
        let mut reader = BufReader::new(stream);
        let credential = super::launch_credential::for_connection(&mut reader, &socket);
        let mut route = Map::new();
        route.insert(
            "machine".into(),
            Value::String(global.machine.clone().unwrap_or_else(|| "current".into())),
        );
        route.insert(
            "session".into(),
            Value::String(global.session.clone().unwrap_or_else(|| "current".into())),
        );
        Ok(Self { reader, socket, route, credential })
    }

    fn read(&mut self, operation: ResourceOperation, fields: Value) -> Result<Value, Failure> {
        let params = self.params(fields);
        call_as_on(&mut self.reader, Some(&self.socket), operation, params, None, None)
    }

    fn mutate(
        &mut self,
        operation: ResourceOperation,
        fields: Value,
        key: Option<&str>,
    ) -> Result<Value, Failure> {
        let key = match key {
            Some(key) => key.to_owned(),
            None => super::wire::random_idempotency_key()
                .map_err(|error| Failure::Transport(format!("cmux: {error}")))?,
        };
        let params = self.params(fields);
        let credential = self.credential.as_deref();
        let socket = Some(self.socket.as_path());
        let result =
            call_as_on(&mut self.reader, socket, operation, params, Some(&key), credential)?;
        Ok(result.get("value").cloned().unwrap_or(Value::Null))
    }

    fn params(&self, fields: Value) -> Map<String, Value> {
        let mut params = self.route.clone();
        if let Value::Object(fields) = fields {
            params.extend(fields);
        }
        params
    }
}

fn not_found(message: String, target: &str) -> Failure {
    Failure::Resource(json!({
        "code": "selector.not_found",
        "message": message,
        "details": {"scope": "agent", "selector": target},
        "retryable": false,
    }))
}

/// The address `target` names: a terminal id as it is, an agent id as its
/// terminal, anything else as an acpmux session (`acp:` optional).
fn resolve_target(connection: &mut Connection, target: &str) -> Result<String, Failure> {
    if target.starts_with("term_") {
        return Ok(target.to_owned());
    }
    if target.starts_with("agent_") {
        let agents = connection.read(ResourceOperation::AgentList, json!({}))?;
        return agents
            .as_array()
            .into_iter()
            .flatten()
            .find(|agent| agent.get("id").and_then(Value::as_str) == Some(target))
            .and_then(|agent| agent.get("terminal_id").and_then(Value::as_str))
            .map(str::to_owned)
            .ok_or_else(|| not_found(format!("no agent {target:?} in this session"), target));
    }
    let key = target.strip_prefix("acp:").unwrap_or(target);
    acp::resolve(key).map(|id| format!("acp:{id}")).map_err(|error| {
        not_found(
            format!(
                "no agent matches {target:?}: give a terminal (term_...), an agent \
                 (agent_...), or an acpmux session name ({error})"
            ),
            target,
        )
    })
}

pub(super) fn read_body(body: Body) -> Result<String, UsageError> {
    let text = match body {
        Body::Text(text) => text,
        Body::Stdin => {
            let mut bytes = Vec::new();
            std::io::stdin()
                .take(MAX_BODY_BYTES as u64 + 2)
                .read_to_end(&mut bytes)
                .map_err(|error| UsageError::new(format!("cannot read stdin: {error}")))?;
            String::from_utf8(bytes)
                .map_err(|_| UsageError::new("the message on stdin is not UTF-8"))?
        }
    };
    // Shells and editors end text with a newline; the message is the text.
    let text = text.replace("\r\n", "\n");
    let text = text.trim_end_matches('\n').to_owned();
    if text.trim().is_empty() {
        return Err(UsageError::new("the message is empty"));
    }
    if text.len() > MAX_BODY_BYTES {
        return Err(UsageError::new(format!("the message is longer than {MAX_BODY_BYTES} bytes")));
    }
    Ok(text)
}

pub(super) fn run_message(global: GlobalArgs, plan: MessagePlan) -> i32 {
    let output = global.output;
    let body = match read_body(plan.body.clone()) {
        Ok(body) => body,
        Err(error) => {
            eprintln!("cmux: {}", error.0);
            return 2;
        }
    };
    match send_and_deliver(&global, &plan, body) {
        Ok(sent) => {
            match output {
                OutputMode::Human => println!("{}", sent_summary(&sent.message)),
                OutputMode::Quiet => {}
                _ => println!("{}", sent.message),
            }
            for problem in &sent.problems {
                eprintln!("cmux: {problem}");
            }
            i32::from(sent.failed)
        }
        Err(failure) => failure.report(output),
    }
}

/// A sent message as it ends up, what went wrong delivering it or the
/// recipients' older queued messages, and whether it failed itself.
#[derive(Debug, Default)]
pub(super) struct Sent {
    pub message: Value,
    pub problems: Vec<String>,
    pub failed: bool,
}

/// Store the message, then report how it reached its recipients.
/// `cmux agents chat send` and the `agents_chat_send` tool send through here
/// too (agents/chat.rs).
pub(super) fn send_and_deliver(
    global: &GlobalArgs,
    plan: &MessagePlan,
    body: String,
) -> Result<Sent, Failure> {
    let mut connection = Connection::open(global)?;
    let mut fields = Map::new();
    if let Some(target) = &plan.target {
        let recipient = if plan.target_resolved {
            target.clone()
        } else {
            resolve_target(&mut connection, target)?
        };
        fields.insert("recipients".into(), json!([recipient]));
    }
    fields.insert("body".into(), Value::String(body));
    for (key, value) in
        [("sender_name", &plan.from), ("thread_id", &plan.thread), ("in_reply_to", &plan.reply_to)]
    {
        if let Some(value) = value {
            fields.insert(key.into(), Value::String(value.clone()));
        }
    }
    // A named send presents the host sender token of the acpmux the daemon delivers in, which
    // the daemon hands to acpmux with the message and never keeps (cmux-tui-core
    // `agent_message_sender_token.rs`): acpmux labels the named sender verified by it, as an
    // `acpmux send --from` (manaflow-ai/cmux handbook: a send proves its sender only when asked).
    if plan.from.is_some()
        && let Some(token) = sender_token_for(plan.acpmux.as_deref())
    {
        fields.insert("sender_token".into(), token.to_value());
    }
    let key = plan.idempotency_key.as_deref().or(global.idempotency_key.as_deref());
    let message =
        connection.mutate(ResourceOperation::AgentMessageSend, Value::Object(fields), key)?;
    let recipients: Vec<String> = message["recipients"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect();
    let mut sent = Sent { message, ..Sent::default() };
    deliver_to_codex_terminals(&mut connection, &recipients, &mut sent);
    await_pump(&mut connection, &recipients, &mut sent);
    Ok(sent)
}

/// The host sender token a named send presents: the one of the home that serves `acpmux`, else
/// this CLI's own acpmux (`acpmux::sender_token::for_socket`).
fn sender_token_for(acpmux: Option<&std::path::Path>) -> Option<acpmux::sender_token::Presented> {
    crate::acp::configure_home();
    let own;
    let socket = match acpmux {
        Some(socket) => socket,
        None => {
            own = acpmux::config::socket_path();
            &own
        }
    };
    acpmux::sender_token::for_socket(socket)
}

/// Wait for the daemon's pump to hand the sent message to its acpmux
/// recipients, and report a delivery that failed or still waits. The
/// message is stored by now: a problem here is reported with it, so the
/// caller sees its id instead of sending it again.
fn await_pump(connection: &mut Connection, recipients: &[String], sent: &mut Sent) {
    let acp: Vec<&String> = recipients
        .iter()
        .filter(|recipient| recipient.starts_with("acp:"))
        .filter(|recipient| delivery_state(&sent.message, recipient) == Some("queued"))
        .collect();
    if acp.is_empty() {
        return;
    }
    let id = sent.message["id"].as_str().unwrap_or_default().to_owned();
    let sender = sent.message["sender"].clone();
    let deadline = std::time::Instant::now() + PUMP_WAIT;
    loop {
        match connection
            .read(ResourceOperation::AgentMessageList, json!({"sender": sender, "limit": 50}))
        {
            Ok(listed) => {
                let current = listed.as_array().into_iter().flatten().find(|m| m["id"] == *id);
                if let Some(current) = current {
                    sent.message = current.clone();
                }
            }
            Err(failure) => {
                sent.problems.push(format!(
                    "could not read how message {id} was delivered: {}",
                    failure_text(&failure)
                ));
                return;
            }
        }
        let waiting = acp.iter().any(|r| delivery_state(&sent.message, r) == Some("queued"));
        if !waiting || std::time::Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(PUMP_POLL);
    }
    for recipient in acp {
        match delivery_state(&sent.message, recipient) {
            Some("failed") => {
                let error = sent.message["deliveries"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .find(|delivery| delivery["recipient"] == recipient.as_str())
                    .and_then(|delivery| delivery["error"].as_str())
                    .unwrap_or("acpmux refused it")
                    .to_owned();
                sent.problems.push(format!(
                    "message {id} was stored but not delivered to {recipient}: {error}"
                ));
                sent.failed = true;
            }
            Some("queued") => sent.problems.push(format!(
                "message {id} is queued for {recipient}; the daemon delivers it once acpmux \
                 takes it"
            )),
            _ => {}
        }
    }
}

/// Windows has no Codex app-server socket: messages stay queued for the agents' hooks.
#[cfg(not(unix))]
fn deliver_to_codex_terminals(_: &mut Connection, _: &[String], _: &mut Sent) {}

/// Hand the queued messages of each Codex terminal agent among `recipients`
/// to Codex through its shared app-server (`codex_app_server`). Other terminal
/// agents, and a Codex agent the daemon cannot reach now, keep them queued
/// for their hooks.
#[cfg(unix)]
fn deliver_to_codex_terminals(connection: &mut Connection, recipients: &[String], sent: &mut Sent) {
    let terminals: Vec<&String> =
        recipients.iter().filter(|recipient| recipient.starts_with("term_")).collect();
    if terminals.is_empty() {
        return;
    }
    let Ok(agents) = connection.read(ResourceOperation::AgentList, json!({})) else {
        return;
    };
    for terminal in terminals {
        let Some(thread) = codex_thread(&agents, terminal) else { continue };
        let session = match codex_app_server::open(&thread) {
            Ok(session) => session,
            Err(codex_app_server::Unavailable::NoDaemon) => continue,
            Err(codex_app_server::Unavailable::Thread(reason)) => {
                sent.problems
                    .push(format!("messages for {terminal} stay queued for its hooks: {reason}"));
                continue;
            }
        };
        let Ok(queued) = connection.read(
            ResourceOperation::AgentMessageList,
            json!({
                "recipient": terminal,
                "state": "queued",
                "oldest_first": true,
                "limit": DELIVERY_BATCH,
            }),
        ) else {
            continue;
        };
        deliver_codex_batch(
            queued.as_array().cloned().unwrap_or_default(),
            terminal,
            sent,
            |text, id| session.send(text, id),
            |fields| connection.mutate(ResourceOperation::AgentMessageMark, fields, None),
        );
    }
}

/// The Codex thread of the newest live Codex agent in `terminal`, from
/// `agent.list` (the hooks record it as `agent_session_id`).
fn codex_thread(agents: &Value, terminal: &str) -> Option<String> {
    let updated = |agent: &Value| -> f64 {
        let value = &agent["updated_at_ms"];
        value.as_f64().or_else(|| value.as_str()?.parse().ok()).unwrap_or(0.0)
    };
    agents
        .as_array()?
        .iter()
        .filter(|agent| {
            agent["terminal_id"] == terminal
                && agent["extra"]["agent"] == "codex"
                && agent["state"] != "done"
        })
        .max_by(|left, right| updated(left).total_cmp(&updated(right)))
        .and_then(|agent| agent["extra"]["agent_session_id"].as_str())
        .filter(|thread| !thread.is_empty())
        .map(str::to_owned)
}

/// Claim the oldest queued messages that fit in one input by marking them
/// delivered, then hand the claimed ones to Codex as one input. A message
/// another sender or a hook claimed first is not marked again (its attempt
/// count does not move), so it is left out. Claiming first also means the
/// hook that the new turn fires finds nothing to repeat. A failed hand-over
/// marks the claimed messages failed.
fn deliver_codex_batch(
    queued: Vec<Value>,
    terminal: &str,
    sent: &mut Sent,
    send: impl FnOnce(&str, &str) -> Result<&'static str, String>,
    mut mark: impl FnMut(Value) -> Result<Value, Failure>,
) {
    let batch = cmux_tui_core::agent_message_prompt::batch(queued);
    if batch.is_empty() {
        return;
    }
    let ids: Vec<&str> = batch.iter().filter_map(|message| message["id"].as_str()).collect();
    let claim = mark(json!({
        "ids": ids,
        "recipient": terminal,
        "state": "delivered",
        "via": "codex.app-server",
    }));
    let claimed = match &claim {
        Ok(marked) => claimed(&batch, marked, terminal),
        Err(_) => Vec::new(),
    };
    record_mark(claim, terminal, &ids.join(", "), sent);
    let Some(last) = claimed.last() else { return };
    let client_id = last["id"].as_str().unwrap_or_default().to_owned();
    let claimed_ids: Vec<&str> =
        claimed.iter().filter_map(|message| message["id"].as_str()).collect();
    let text = cmux_tui_core::agent_message_prompt::render(&claimed);
    if let Err(error) = send(&text, &client_id) {
        let own_id = sent.message["id"].as_str().unwrap_or_default().to_owned();
        sent.failed |= claimed_ids.contains(&own_id.as_str());
        sent.problems.push(format!(
            "{} could not be handed to Codex in {terminal}: {error}",
            claimed_ids.join(", ")
        ));
        let failed = mark(json!({
            "ids": claimed_ids,
            "recipient": terminal,
            "state": "failed",
            "via": "codex.app-server",
            "error": truncate(&error, 1024),
        }));
        record_mark(failed, terminal, &claimed_ids.join(", "), sent);
    }
}

/// The messages of `batch` whose receipt for `recipient` this mark moved:
/// its attempt count went up. The store counts attempts as strings.
fn claimed(batch: &[Value], marked: &Value, recipient: &str) -> Vec<Value> {
    let attempts = |message: &Value| -> Option<u64> {
        message["deliveries"]
            .as_array()?
            .iter()
            .find(|delivery| delivery["recipient"] == recipient)
            .and_then(|delivery| {
                let value = &delivery["attempts"];
                value.as_u64().or_else(|| value.as_str()?.parse().ok())
            })
    };
    let after: Vec<&Value> = marked.as_array().into_iter().flatten().collect();
    batch
        .iter()
        .filter(|message| {
            after
                .iter()
                .find(|value| value["id"] == message["id"])
                .is_some_and(|value| attempts(value).unwrap_or(0) > attempts(message).unwrap_or(0))
        })
        .cloned()
        .collect()
}

/// Take the sent message's receipts from a mark result, or report a mark
/// that failed.
fn record_mark(marked: Result<Value, Failure>, recipient: &str, ids: &str, sent: &mut Sent) {
    let own_id = sent.message["id"].as_str().unwrap_or_default().to_owned();
    match marked {
        Ok(marked) => {
            if let Some(current) =
                marked.as_array().into_iter().flatten().find(|value| value["id"] == own_id.as_str())
            {
                sent.message = current.clone();
            }
        }
        // Another sender may have recorded this delivery first.
        Err(failure) => sent.problems.push(format!(
            "could not record the delivery of {ids} to {recipient}: {}",
            failure_text(&failure)
        )),
    }
}

fn failure_text(failure: &Failure) -> String {
    match failure {
        Failure::Resource(error) | Failure::Local { error, .. } => {
            error["message"].as_str().map_or_else(|| error.to_string(), str::to_owned)
        }
        Failure::Transport(message) => message.clone(),
        Failure::Refused => "session is busy".into(),
        Failure::AppAction { action, .. } => format!("{action} is an app action"),
    }
}

fn truncate(text: &str, max_bytes: usize) -> String {
    let mut end = text.len().min(max_bytes);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

fn sent_summary(message: &Value) -> String {
    let id = message["id"].as_str().unwrap_or_default();
    let deliveries: Vec<String> = message["deliveries"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|delivery| {
            let recipient = delivery["recipient"].as_str().unwrap_or_default();
            let state = delivery["state"].as_str().unwrap_or_default();
            match state {
                "queued" if recipient.starts_with("term_") => {
                    format!("queued for {recipient}; it reaches the agent at its next hook")
                }
                "held" => format!("held for {recipient} until you approve it in the cmux app"),
                _ => format!("{state} to {recipient}"),
            }
        })
        .collect();
    format!("Sent {id}: {}.", deliveries.join(", "))
}

pub(super) fn run_inbox(global: GlobalArgs, plan: InboxPlan) -> i32 {
    let output = global.output;
    match inbox(&global, &plan) {
        Ok((messages, recipient)) => match output {
            OutputMode::Human => {
                print!("{}", inbox_text(&messages, recipient.as_deref()));
                0
            }
            OutputMode::Quiet => 0,
            _ => {
                println!("{}", Value::Array(messages));
                0
            }
        },
        Err(failure) => failure.report(output),
    }
}

/// The messages, and the recipient whose inbox they are when there is one.
fn inbox(global: &GlobalArgs, plan: &InboxPlan) -> Result<(Vec<Value>, Option<String>), Failure> {
    let mut connection = Connection::open(global)?;
    let recipient = match &plan.target {
        Some(target) => Some(resolve_target(&mut connection, target)?),
        None => own_address(),
    };
    if plan.ack && recipient.is_none() {
        return Err(Failure::Resource(json!({
            "code": "validation.invalid",
            "message": "--ack needs an inbox: name the agent, or run it from an agent's terminal",
            "details": {},
            "retryable": false,
        })));
    }
    let mut fields = Map::new();
    if let Some(recipient) = &recipient {
        fields.insert("recipient".into(), Value::String(recipient.clone()));
    }
    if let Some(state) = &plan.state {
        fields.insert("state".into(), Value::String(state.clone()));
    }
    fields.insert("limit".into(), json!(plan.limit.unwrap_or(50)));
    let mut messages = connection
        .read(ResourceOperation::AgentMessageList, Value::Object(fields))?
        .as_array()
        .cloned()
        .unwrap_or_default();
    if plan.ack
        && let Some(recipient) = &recipient
    {
        let unread: Vec<String> = messages
            .iter()
            .filter(|message| {
                matches!(
                    delivery_state(message, recipient),
                    Some("queued" | "delivered" | "failed")
                )
            })
            .filter_map(|message| message["id"].as_str().map(str::to_owned))
            .collect();
        if !unread.is_empty() {
            let marked = connection.mutate(
                ResourceOperation::AgentMessageMark,
                json!({"ids": unread, "recipient": recipient, "state": "acknowledged", "via": "cli.inbox"}),
                None,
            )?;
            for value in marked.as_array().into_iter().flatten() {
                if let Some(row) = messages.iter_mut().find(|message| message["id"] == value["id"])
                {
                    *row = value.clone();
                }
            }
        }
    }
    Ok((messages, recipient))
}

fn delivery_state<'a>(message: &'a Value, recipient: &str) -> Option<&'a str> {
    message["deliveries"]
        .as_array()?
        .iter()
        .find(|delivery| delivery["recipient"] == recipient)?["state"]
        .as_str()
}

/// One line per message, newest first:
/// `<state> <id>  <sender>: <first line of the body>`.
fn inbox_text(messages: &[Value], recipient: Option<&str>) -> String {
    if messages.is_empty() {
        return "No messages.\n".to_owned();
    }
    let mut text = String::new();
    for message in messages {
        let state = match recipient {
            Some(recipient) => delivery_state(message, recipient),
            None => message["deliveries"][0]["state"].as_str(),
        }
        .unwrap_or("-");
        let sender = message["sender_name"]
            .as_str()
            .or_else(|| message["sender"].as_str())
            .unwrap_or_default();
        let line = message["body"]
            .as_str()
            .unwrap_or_default()
            .lines()
            .find(|line| !line.trim().is_empty())
            .unwrap_or_default();
        let line = if line.chars().count() > 79 {
            format!("{}…", line.chars().take(79).collect::<String>())
        } else {
            line.to_owned()
        };
        let id = message["id"].as_str().unwrap_or_default();
        text.push_str(&format!("{state:<12} {id}  {sender}: {line}\n"));
    }
    text
}

#[cfg(unix)]
pub(super) mod acp {
    //! acpmux, linked into this binary, reached at the same home `cmux acp`
    //! uses. A message never starts the acpmux daemon: an acpmux recipient
    //! exists only while its daemon runs.

    use serde_json::Value;

    fn runtime() -> Result<tokio::runtime::Runtime, String> {
        crate::acp::configure_home();
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|error| error.to_string())
    }

    /// The id of the session `key` names.
    pub(super) fn resolve(key: &str) -> Result<String, String> {
        runtime()?.block_on(async {
            let client = acpmux::deliver::connect().await.map_err(|error| format!("{error:#}"))?;
            acpmux::deliver::resolve_session(&client, key)
                .await
                .map(|(id, _name)| id)
                .map_err(|error| format!("{error:#}"))
        })
    }

    /// The running daemon's session summaries, without starting it.
    pub(in crate::cli) fn sessions() -> Result<Vec<Value>, String> {
        runtime()?.block_on(async {
            let client = acpmux::deliver::connect().await.map_err(|error| format!("{error:#}"))?;
            acpmux::deliver::sessions(&client).await.map_err(|error| format!("{error:#}"))
        })
    }
}

#[cfg(not(unix))]
pub(super) mod acp {
    const UNSUPPORTED: &str = "acpmux sessions are not available on this platform";

    use serde_json::Value;

    pub(super) fn resolve(_key: &str) -> Result<String, String> {
        Err(UNSUPPORTED.to_owned())
    }

    pub(in crate::cli) fn sessions() -> Result<Vec<Value>, String> {
        Err(UNSUPPORTED.to_owned())
    }
}
