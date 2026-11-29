//! Agent messages (`cmux agent message`) for the agent in this terminal,
//! handed over as the hook's output: extra context for a submitted prompt,
//! or, for codex, a reason to keep going instead of stopping. Delivery is at
//! least once: the output is written before the messages are marked
//! delivered, so a lost mark means the agent may see a message twice, never
//! that it misses one.
//!
//! The installed command for these events prints `{}` only when this helper
//! fails, so on success the helper prints exactly one JSON object itself.

use super::*;
use cmux_json::JsonSet as _;

/// Queued messages one hook asks the daemon for, oldest first.
const PAGE: u64 = 50;
const DEADLINE: Duration = Duration::from_millis(1500);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Delivery {
    /// `UserPromptSubmit`: `hookSpecificOutput.additionalContext`.
    PromptContext { via: &'static str },
    /// codex `Stop`: `{"decision":"block","reason":…}` continues the turn.
    /// Messages delivered earlier count as read once a turn ends.
    ContinueTurn,
    /// claude `SessionStart`: cmux's line under Claude Code's startup banner
    /// (`session_banner`), as `systemMessage`, which the person sees and the
    /// model does not. It carries no agent messages.
    SessionBanner,
    /// The Codex shim's `SessionStart`: where the agent runs, as
    /// `additionalContext` (session_context.rs). It carries no agent messages.
    SessionContext,
}

impl Delivery {
    pub(super) fn for_event(source: &str, native_event: &str) -> Option<Self> {
        match (source, native_event) {
            ("claude", "UserPromptSubmit") => {
                Some(Self::PromptContext { via: "claude.prompt-submit" })
            }
            ("codex", "UserPromptSubmit") => {
                Some(Self::PromptContext { via: "codex.prompt-submit" })
            }
            ("codex", "Stop") => Some(Self::ContinueTurn),
            ("claude", "SessionStart") => Some(Self::SessionBanner),
            _ => None,
        }
    }

    fn via(self) -> &'static str {
        match self {
            Self::PromptContext { via } => via,
            Self::ContinueTurn => "codex.stop",
            Self::SessionBanner => "claude.session-start",
            Self::SessionContext => "codex.session-start",
        }
    }

    pub(super) fn output(self, text: Option<&str>) -> Value {
        match (self, text) {
            (_, None) => json!({}),
            (Self::PromptContext { .. }, Some(text)) => json!({
                "hookSpecificOutput": {
                    "hookEventName": "UserPromptSubmit",
                    "additionalContext": text,
                }
            }),
            (Self::ContinueTurn, Some(text)) => json!({"decision": "block", "reason": text}),
            (Self::SessionBanner, Some(text)) => json!({"systemMessage": text}),
            (Self::SessionContext, text) => session_context::output(text),
        }
    }
}

/// The empty object for an event that delivers messages, when there are
/// none to hand over.
pub(super) fn print_nothing(delivery: Option<Delivery>) {
    if let Some(delivery) = delivery {
        print_output(&delivery.output(None));
    }
}

fn print_output(value: &Value) {
    super::answer_deadline::answer(|| {
        let mut stdout = io::stdout().lock();
        let _ = writeln!(stdout, "{value}");
        let _ = stdout.flush();
    });
}

pub(super) fn deliver(delivery: Delivery, socket: &Path, terminal: Option<&str>) {
    let Some(terminal) = terminal.filter(|terminal| terminal.starts_with("term_")) else {
        print_nothing(Some(delivery));
        return;
    };
    let deadline = super::answer_deadline::within(DEADLINE);
    if delivery == Delivery::ContinueTurn {
        let _ = acknowledge_delivered(socket, terminal, deadline);
    }
    let messages = match queued(socket, terminal, deadline) {
        Ok(messages) => messages,
        Err(_) => {
            print_nothing(Some(delivery));
            return;
        }
    };
    let batch = cmux_tui_core::agent_message_prompt::batch(messages);
    if batch.is_empty() {
        print_nothing(Some(delivery));
        return;
    }
    let text = cmux_tui_core::agent_message_prompt::render(&batch);
    print_output(&delivery.output(Some(&text)));
    let ids: Vec<&str> = batch.iter().filter_map(|message| message["id"].as_str()).collect();
    let _ = request(
        socket,
        "agent.message.mark",
        json!({"ids": ids, "recipient": terminal, "state": "delivered", "via": delivery.via()}),
        true,
        deadline,
    );
}

/// claude `SessionStart` in a cmux terminal: the startup line for how this
/// session compacts (`session_banner`), or the empty object.
pub(super) fn session_banner(terminal: Option<&str>, source: &str) {
    let line = terminal
        .filter(|terminal| terminal.starts_with("term_"))
        .and_then(|_| session_banner::message(session_banner::from_environment(), source));
    print_output(&Delivery::SessionBanner.output(line));
}

fn queued(socket: &Path, terminal: &str, deadline: Instant) -> anyhow::Result<Vec<Value>> {
    let listed = request(
        socket,
        "agent.message.list",
        json!({"recipient": terminal, "state": "queued", "oldest_first": true, "limit": PAGE}),
        false,
        deadline,
    )?;
    Ok(listed.as_array().cloned().unwrap_or_default())
}

fn acknowledge_delivered(socket: &Path, terminal: &str, deadline: Instant) -> anyhow::Result<()> {
    let listed = request(
        socket,
        "agent.message.list",
        json!({"recipient": terminal, "state": "delivered", "limit": 1000}),
        false,
        deadline,
    )?;
    let ids: Vec<&str> = listed
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|message| message["id"].as_str())
        .collect();
    if !ids.is_empty() {
        request(
            socket,
            "agent.message.mark",
            json!({"ids": ids, "recipient": terminal, "state": "acknowledged", "via": "codex.stop"}),
            true,
            deadline,
        )?;
    }
    Ok(())
}

/// One `cmux.protocol/2` request on its own connection.
pub(super) fn request(
    socket: &Path,
    operation: &str,
    params: Value,
    mutation: bool,
    deadline: Instant,
) -> anyhow::Result<Value> {
    Connection::open(socket, deadline)?.request(operation, params, mutation)
}

/// One connection to the session that carries `cmux.protocol/2` requests one
/// after the other, all before one deadline. A hook that reads more than one
/// record uses one of these: the daemon has a limit of connections, and a
/// connection for each record is refused when many agents start at one time.
pub(super) struct Connection {
    /// `None` when the connection cannot carry a request: a write or a read
    /// on it failed, the daemon refused it, or a reply was not the answer to
    /// its request.
    stream: Option<BufReader<Box<dyn transport::Stream>>>,
    deadline: Instant,
}

impl Connection {
    pub(super) fn open(socket: &Path, deadline: Instant) -> anyhow::Result<Self> {
        let stream = connect_before(socket, deadline).map_err(attempt_error)?;
        Ok(Self { stream: Some(BufReader::new(stream)), deadline })
    }

    /// Sends one request and returns its result. A request that the session
    /// answers with an error leaves the connection open for the next one.
    pub(super) fn request(
        &mut self,
        operation: &str,
        mut params: Value,
        mutation: bool,
    ) -> anyhow::Result<Value> {
        let (request_id, idempotency_key) = random_identifiers()?;
        params.set("machine", json!("current"));
        params.set("session", json!("current"));
        let mut request = json!({
            "protocol": "cmux.protocol/2",
            "type": "request",
            "id": request_id,
            "operation": operation,
            "params": params,
        });
        if mutation {
            request.set("idempotency_key", Value::String(idempotency_key));
        }
        let mut encoded = serde_json::to_vec(&request)?;
        encoded.push(b'\n');
        // The stream comes back only after the answer to this request: each
        // early return below leaves the connection closed.
        let Some(mut stream) = self.stream.take() else {
            bail!("{operation} was not sent: the connection is closed");
        };
        let deadline = self.deadline;
        let mut attempt = || -> Result<Vec<u8>, AppendAttemptError> {
            // Bound the read before writing: read_before
            // only shrinks this bound, since macOS refuses the option once the
            // daemon has answered and closed.
            stream
                .get_ref()
                .set_read_timeout(Some(remaining_before(deadline)?))
                .map_err(|error| AppendAttemptError::Retryable(error.into()))?;
            write_before(&mut **stream.get_mut(), &encoded, deadline)?;
            read_before(&mut stream, deadline)
        };
        let response = attempt().map_err(attempt_error)?;
        let response: Value = serde_json::from_slice(&response)?;
        if let Some(busy) = journal_append::busy_line(&response) {
            bail!("{operation} was refused: {busy}");
        }
        if response.get("id").and_then(Value::as_str) != Some(request_id.as_str()) {
            bail!("{operation} returned a mismatched request id");
        }
        self.stream = Some(stream);
        if response.get("ok").and_then(Value::as_bool) != Some(true) {
            let message = response.pointer("/error/message").cloned().unwrap_or(Value::Null);
            bail!("{operation} failed: {message}");
        }
        let result = response.get("result").cloned().unwrap_or(Value::Null);
        Ok(if mutation { result.get("value").cloned().unwrap_or(Value::Null) } else { result })
    }
}

fn attempt_error(error: AppendAttemptError) -> anyhow::Error {
    match error {
        AppendAttemptError::Retryable(error) | AppendAttemptError::Fatal(error) => error,
    }
}
