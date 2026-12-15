//! The `send` tool: one message, or a batch (`messages`), to sessions by name or by tag, with
//! each message's text inline or read from a file. Coordinators batch-sent through a shell
//! function (`s(){ acpmux send --no-wait --from X "$1" "$(cat "$2")"; }`), which a chat draws as
//! raw shell; this is the same send as one tool call the chat draws as message cards (Leo,
//! 2026-10-30: "acpmux batch send tools given to you rendered consistently with other stuff").
//!
//! Every message goes through this daemon's outbox, as `acpmux send --no-wait` does
//! (`cli/run/send_async.rs`). A batch sends to each session in turn and to different sessions
//! side by side ([`in_order`]), sharing one [`STATUS_WAIT`] deadline rather than spending that
//! wait on each message. A bad recipient is its own row's error; the rest still go.
//!
//! A message may be a tool's notice (`notice`: `{sender?, host?, severity, title, links?}`, as
//! `acpmux send --notice`, `cli/send_notice.rs`): the text is its body, the prompt the rendered
//! notice, and the receiver's chat draws it as a notice row. Its sender defaults to this session's
//! name, its host to this machine.
//!
//! The call without `messages` and `tag` keeps its first shape: the same result fields and text,
//! the same errors. A tag or a batch answers with `results`, one row per recipient.

use super::*;
use cmux_json::JsonSet as _;
use futures::{FutureExt as _, StreamExt as _};
use std::collections::{BTreeMap, BTreeSet};

/// Work in flight, not a limit on messages or recipients. Large batches keep taking turns in
/// this window until every target has a result, without flooding the daemon's connection.
const SEND_CONCURRENCY: usize = 32;
/// Files past this inline threshold are streamed as attachments, never refused.
const INLINE_FILE_BYTES: u64 = 256 << 10;
/// How long a batch gives each session name to resolve to its id ([`aliases`]), before its
/// own wait for the deliveries.
const RESOLVE_WAIT: Duration = Duration::from_secs(10);
/// The whole `send` call, inside the shortest MCP tool timeout of the harnesses (Codex: 60 s,
/// `acpmux_mcp.rs` `STATUS_WAIT`). Every step's bound is cut to what is left of it (RFD 0050
/// rule 5: an inner bound is shorter than the outer that calls it, so the error names the step
/// that ran out and the harness never times the call out first).
const CALL_BUDGET: Duration = Duration::from_secs(50);
const _: () = assert!(
    RESOLVE_WAIT.as_millis() + STATUS_WAIT.as_millis() + RELAY_WAIT.as_millis()
        <= CALL_BUDGET.as_millis(),
    "resolve, settle and relay must fit in the call's budget"
);
/// How long a send waits for the next daemon when the one it reached updates or restarts under
/// it ([`queue`]); it goes to the relay only once that runs out, so the two never add up.
const RESTART_WAIT: Duration = RELAY_WAIT;
const _: () = assert!(CALL_BUDGET.as_millis() < 60_000, "the call must end before Codex's 60 s");

pub(super) fn tool() -> Value {
    json!({
        "name": "send",
        "description": "Message another agent session (or host/name on a peer): the `cmux agent send` front door, not a shell command; for several, batch them in one call with messages. Returns promptId and deliveryId in seconds (the outbox retries). class question or block: the answer comes back as a report, so do not poll; else read replies with last. Steers into a running turn unless steer: false.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "to": {"type": "string", "description": "Session name, id, or host/name (as ls lists them)."},
                "text": {"type": "string", "description": "The message, self-contained."},
                "steer": {"type": "boolean", "description": "true (default): into a running turn at its next tool step; false: after it."},
                "class": {"type": "string", "enum": ["block", "question", "result", "fyi", "blocker", "action"], "description": "block/blocker: you are stuck until it acts; question: you wait on its answer (both wake it). result/action (default): wakes it only if you started it or gave it work. fyi: wakes no one."},
                "pr": {"type": "integer", "description": "The PR it is about; the receiver's inbox threads by it."},
                "thread": {"type": "string", "description": "A topic or an inbox_read threadId (default: the PR its first line names, else all yours)."},
                "file": {"type": "string", "description": "Instead of text: a file with it, any size."},
                "attach": {"type": "array", "items": {"type": "string"}, "description": "Absolute file paths, any size: images inline, others as links. Never a provider file id (libfile_...)."},
                "tag": {"type": "string", "description": "Instead of to: every live session with this tag (key or key=value), not you."},
                "supersede": {"type": "string", "description": "A key: replaces your message still queued at the receiver under it."},
                "notice": notice_schema("Send as a tool's notice (severity, title, links); text is its body."),
                "messages": {
                    "type": "array",
                    "description": "A batch, sent in order; the fields above are each item's defaults.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "to": {"type": "string"},
                            "tag": {"type": "string"},
                            "text": {"type": "string"},
                            "file": {"type": "string"},
                            "attach": {"type": "array", "items": {"type": "string"}},
                            "steer": {"type": "boolean"},
                            "class": {"type": "string"},
                            "pr": {"type": "integer"},
                            "thread": {"type": "string"},
                            "supersede": {"type": "string"},
                            "notice": {"type": "object"}
                        }
                    }
                }
            }
        }
    })
}

/// The `notice` argument's schema.
fn notice_schema(description: &str) -> Value {
    json!({
        "type": "object",
        "description": description,
        "properties": {
            "sender": {"type": "string", "description": "A tool or role, at most 64 characters (default: this session)."},
            "host": {"type": "string"},
            "severity": {"type": "string", "enum": crate::prompt_provenance::NOTICE_SEVERITIES},
            "title": {"type": "string", "description": "One line, at most 200 characters."},
            "condition": {"type": "string", "description": "Stable cause key shared by repeated notices."},
            "links": {
                "type": "array",
                "maxItems": crate::prompt_provenance::MAX_NOTICE_LINKS,
                "items": {
                    "type": "object",
                    "properties": {"url": {"type": "string", "description": "https only."}, "label": {"type": "string"}},
                    "required": ["url"]
                }
            }
        },
        "required": ["severity", "title"]
    })
}

/// A `notice` argument as the daemon takes it (`prompt_provenance::notice_of`): `None` when
/// absent or null. Its sender defaults to this session's name (or `ACPMUX_FROM`), its host to
/// this machine; a link may be `{url, label?}` or an `acpmux send --link` string.
pub(super) fn notice_arg(
    given: Option<&Value>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Option<Value>, String> {
    let raw = match given {
        None | Some(Value::Null) => return Ok(None),
        Some(Value::Object(raw)) => raw,
        Some(_) => return Err("notice must be an object".to_owned()),
    };
    let mut raw = Value::Object(raw.clone());
    if raw.get("sender").is_none_or(Value::is_null) {
        let sender = crate::cli::send_notice::default_sender(None, &env)
            .ok_or_else(|| "notice.sender is required outside an acpmux session".to_owned())?;
        raw.set("sender", json!(sender));
    }
    if raw.get("host").is_none_or(Value::is_null) {
        let here = crate::host_pressure::host_name();
        let here = here.strip_suffix(".local").unwrap_or(&here).to_owned();
        let mut with_host = raw.clone();
        with_host.set("host", json!(here));
        if crate::cli::send_notice::checked(with_host.clone()).is_ok() {
            raw = with_host;
        }
    }
    if let Some(links) = raw.get_mut("links").and_then(Value::as_array_mut) {
        for link in links.iter_mut() {
            if let Some(text) = link.as_str() {
                *link = crate::prompt_provenance::notice_link(text);
            }
        }
    }
    crate::cli::send_notice::checked(raw).map(|n| Some(n.0))
}

/// One message as the caller gave it, defaults applied.
#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct Item {
    pub to: Option<String>,
    pub tag: Option<String>,
    pub text: Option<String>,
    pub file: Option<String>,
    /// Files sent with the message (`acpmux send --attach`): absolute paths.
    pub attach: Vec<std::path::PathBuf>,
    pub steer: bool,
    pub class: Option<String>,
    pub pr: Option<u64>,
    pub thread: Option<String>,
    pub supersede: Option<String>,
    /// A tool's notice ([`notice_arg`]): the message is its body.
    pub notice: Option<Value>,
}

/// One recipient's message, ready to queue.
pub(super) struct Target {
    pub index: usize,
    /// The session as the caller named it, or as its tag listed it.
    pub to: String,
    /// What the outbox routes it by: the name, an id, or a peer's `peer/id`.
    pub key: String,
    pub tag: Option<String>,
    pub text: String,
    /// The validated descriptor, shared until every recipient has uploaded it.
    pub file: Option<Arc<MessageFile>>,
    pub item: Item,
}

/// Keep the opened file: replacing its path cannot substitute another user's bytes.
#[derive(Debug)]
pub(super) struct MessageFile {
    path: std::path::PathBuf,
    size: u64,
    /// Only inline text needs spooling; file inputs keep their original descriptor.
    _spool: Option<tempfile::TempDir>,
    // try_clone shares a cursor. Hold this lock through an upload so batch recipients
    // cannot move each other's cursor; unrelated message files still upload in parallel.
    file: tokio::sync::Mutex<std::fs::File>,
}

impl Target {
    /// Its result row, before the outbox answered.
    pub(super) fn row(&self, ok: bool, status: &str, error: Option<String>) -> Value {
        let mut row = json!({"index": self.index, "to": self.to, "target": self.key,
            "tag": self.tag, "ok": ok, "promptId": null, "deliveryId": null, "status": status});
        if let Some(error) = error {
            row.set("error", json!(error));
        }
        row
    }
}

/// `send`'s entry: the first shape when the call names one session, else the batch. `sub` is
/// the Claude Code subagent whose call this is (`subagent_call.rs`): each message names it as
/// its sender, so the replies that come back as reports reach it, not its lead.
pub(super) async fn send(daemon: &Arc<Client>, args: &Value, sub: Option<&Value>) -> Value {
    if args.get("messages").is_none() && arg(args, "tag").is_none() {
        return send_one(daemon, args, sub).await;
    }
    send_batch(daemon, args, sub).await
}

/// The items of a call: `messages`, each over the top-level defaults, or the call itself.
pub(super) fn items(args: &Value) -> Result<Vec<Result<Item, String>>, String> {
    let Some(messages) = args.get("messages") else {
        return Ok(vec![item_of(args, None)]);
    };
    let Some(list) = messages.as_array() else {
        return Err("messages must be an array of objects".to_owned());
    };
    if list.is_empty() {
        return Err("messages is empty".to_owned());
    }
    Ok(list
        .iter()
        .map(
            |m| {
                if m.is_object() { item_of(m, Some(args)) } else { Err("not an object".to_owned()) }
            },
        )
        .collect())
}

/// An item from `own`'s fields over `defaults`'. The recipient (to or tag) and the message
/// (text or file) each come whole from the item when it names one, else from the defaults.
fn item_of(own: &Value, defaults: Option<&Value>) -> Result<Item, String> {
    let field = |key: &str| own.get(key).or_else(|| defaults.and_then(|d| d.get(key)));
    let who = pick(own, defaults, "to", "tag");
    let body = pick(own, defaults, "text", "file");
    let class_of = json!({"class": field("class").cloned().unwrap_or(Value::Null)});
    let item = Item {
        to: arg(who, "to").map(str::to_owned),
        tag: arg(who, "tag").map(str::to_owned),
        text: body.get("text").and_then(Value::as_str).map(str::to_owned),
        file: arg(body, "file").map(str::to_owned),
        attach: attach_arg(field("attach"))?,
        steer: field("steer").and_then(Value::as_bool).unwrap_or(true),
        class: send_class(&class_of)?,
        pr: field("pr").and_then(Value::as_u64),
        thread: field("thread")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .map(str::to_owned),
        supersede: field("supersede")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .map(str::to_owned),
        notice: notice_arg(field("notice"), crate::tool_env::var)?,
    };
    match (&item.to, &item.tag) {
        (Some(_), Some(_)) => return Err("give to or tag, not both".to_owned()),
        (None, None) => return Err("to (or tag) is required".to_owned()),
        _ => {}
    }
    match (&item.text, &item.file) {
        (Some(_), Some(_)) => Err("give text or file, not both".to_owned()),
        // A notice's title says it: its body may be empty.
        (None, None) if item.notice.is_some() => Ok(Item { text: Some(String::new()), ..item }),
        (None, None) => Err("text (or file) is required".to_owned()),
        _ => Ok(item),
    }
}

/// `attach`: absolute file paths, or none.
fn attach_arg(raw: Option<&Value>) -> Result<Vec<std::path::PathBuf>, String> {
    let Some(raw) = raw.filter(|v| !v.is_null()) else { return Ok(Vec::new()) };
    let refused = || "attach must be a list of absolute file paths".to_owned();
    raw.as_array()
        .ok_or_else(refused)?
        .iter()
        .map(|p| p.as_str().map(std::path::PathBuf::from).filter(|p| p.is_absolute()))
        .collect::<Option<_>>()
        .ok_or_else(refused)
}

/// Where an item's pair of fields (to or tag, text or file) comes from: the item when it gives
/// either, else the defaults.
fn pick<'v>(own: &'v Value, defaults: Option<&'v Value>, a: &str, b: &str) -> &'v Value {
    let given = |k: &str| own.get(k).is_some_and(|v| !v.is_null());
    match defaults {
        Some(d) if !given(a) && !given(b) => d,
        _ => own,
    }
}

/// The message and optional upload; a notice renders over the inline text or file instruction.
pub(super) async fn body(item: &mut Item) -> Result<(String, Option<Arc<MessageFile>>), String> {
    let (text, file) = match (item.text.take(), &item.file) {
        (Some(text), _) => (text, None),
        (None, Some(path)) => {
            let path = path.clone();
            tokio::task::spawn_blocking(move || read_message_file(&path))
                .await
                .map_err(|e| format!("cannot read message file: {e}"))??
        }
        (None, None) => return Err("text (or file) is required".to_owned()),
    };
    // Spool a large notice body before rendering its header, so rendering does not
    // allocate another full copy. Its metadata and read instruction stay inline.
    let (mut text, file) = if item.notice.is_some() && file.is_none() && text_needs_file(&text) {
        tokio::task::spawn_blocking(move || spool_message(text))
            .await
            .map_err(|e| format!("cannot prepare message: {e}"))??
    } else {
        (text, file)
    };
    if let Some(notice) = &item.notice {
        text = crate::prompt_provenance::notice_text(notice, &text);
    } else if text.trim().is_empty() {
        return Err(
            if item.file.is_some() { "the file is empty" } else { "text is empty" }.to_owned()
        );
    }
    if file.is_none() && text_needs_file(&text) {
        return tokio::task::spawn_blocking(move || spool_message(text))
            .await
            .map_err(|e| format!("cannot prepare message: {e}"))?;
    }
    Ok((text, file))
}

/// Count JSON string bytes without allocating an escaped copy. Leave room for the
/// prompt's fields and provenance on each RPC hop, including the durable outbox.
pub(super) fn text_needs_file(text: &str) -> bool {
    let budget = crate::rpc::MAX_MESSAGE_BYTES.saturating_sub(128 << 10);
    text.bytes()
        .try_fold(2usize, |n, b| {
            let escaped = match b {
                b'"' | b'\\' | 8 | 9 | 10 | 12 | 13 => 2,
                0..=31 => 6,
                _ => 1,
            };
            n.checked_add(escaped).filter(|&n| n <= budget)
        })
        .is_none()
}

fn spool_message(text: String) -> Result<(String, Option<Arc<MessageFile>>), String> {
    use std::io::Write;
    let spool = tempfile::Builder::new()
        .prefix("acpmux-message-")
        .tempdir()
        .map_err(|e| format!("cannot spool message: {e}"))?;
    let path = spool.path().join("message.txt");
    // A temporary folder, not the home: `home_fs` opens it by path, as before. The detector
    // reads the spool's path as the home's (#41462 review F2), and going through `home_fs`
    // keeps it a rule with no exception.
    let mut file = crate::home_fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .map_err(|e| format!("cannot spool message: {e}"))?;
    // The MCP parser already owns text. Move it here, without another full copy,
    // then release it as soon as the spool is ready for the chunked uploader.
    for chunk in text.as_bytes().chunks(crate::hub::file_uploads::CHUNK_BYTES) {
        file.write_all(chunk).map_err(|e| format!("cannot spool message: {e}"))?;
    }
    Ok((
        "Read the complete message in the attached file before acting.".into(),
        Some(Arc::new(MessageFile {
            path,
            size: text.len() as u64,
            _spool: Some(spool),
            file: tokio::sync::Mutex::new(file),
        })),
    ))
}

/// A message file: a regular file of this user's. A relative
/// path is from this server's folder, which it inherits from the chat's agent. Another user's
/// file is refused even when it is readable: a message goes to other sessions and peers, so it
/// carries only the sender's own files.
pub(super) fn read_message_file(path: &str) -> Result<(String, Option<Arc<MessageFile>>), String> {
    use cmux_tui_util::retry::{Attempt, Patience};
    // A file still being written (its size moved while it was read) is read again once it
    // settles, for a couple of seconds, instead of asking the agent to send it again.
    let changed = changed_while_read(&std::path::Path::new(path).display());
    Patience::new("the message file to finish writing", std::time::Duration::from_secs(2))
        .quiet()
        .run(|| {
            read_message_file_once(path)
                .map_err(|e| if e == changed { Attempt::Retry(e) } else { Attempt::Fail(e) })
        })
}

/// [`read_message_file`]'s refusal of a file whose size moved while it was read.
fn changed_while_read(shown: &impl std::fmt::Display) -> String {
    format!("{shown} kept changing while it was read: another program is still writing it")
}

/// One read of [`read_message_file`].
fn read_message_file_once(path: &str) -> Result<(String, Option<Arc<MessageFile>>), String> {
    use std::io::Read;
    let path = std::path::Path::new(path);
    let shown = path.display();
    let mut open = std::fs::OpenOptions::new();
    open.read(true);
    // Non-blocking, so a FIFO at the path is refused below instead of waiting for a writer.
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut open, libc::O_NONBLOCK);
    let mut file = open.open(path).map_err(|e| format!("cannot read {shown}: {e}"))?;
    // The open file's own metadata, so what is checked is what is read.
    let meta = file.metadata().map_err(|e| format!("cannot read {shown}: {e}"))?;
    if !meta.is_file() {
        return Err(format!("{shown} is not a regular file"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        // SAFETY: geteuid has no preconditions.
        let me = unsafe { libc::geteuid() };
        if meta.uid() != me {
            return Err(format!("{shown} is not your file: send only files you own"));
        }
    }
    let mut bytes = Vec::new();
    // Probe the open descriptor, so growth after metadata also takes the upload path.
    (&mut file)
        .take(INLINE_FILE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("cannot read {shown}: {e}"))?;
    if bytes.len() as u64 > INLINE_FILE_BYTES {
        return Ok((
            "Read the complete message in the attached file before acting.".into(),
            Some(Arc::new(MessageFile {
                path: path.to_owned(),
                size: meta.len().max(bytes.len() as u64),
                _spool: None,
                file: tokio::sync::Mutex::new(file),
            })),
        ));
    }
    if bytes.len() as u64 != meta.len() {
        return Err(changed_while_read(&shown));
    }
    let text = String::from_utf8(bytes).map_err(|_| {
        format!("{shown} is not UTF-8 text: send a binary file with acpmux send --attach")
    })?;
    Ok((text, None))
}

/// Preparation has no send receipt yet. Report the phase that used the remaining budget,
/// without starting any new asynchronous work after the deadline.
async fn prepare_before<T, F>(
    deadline: tokio::time::Instant,
    phase: &str,
    work: F,
) -> Result<T, String>
where
    F: std::future::Future<Output = Result<T, String>>,
{
    if tokio::time::Instant::now() >= deadline {
        return Err(format!("send budget expired before {phase}"));
    }
    tokio::time::timeout_at(deadline, work)
        .await
        .map_err(|_| format!("send budget expired during {phase}"))?
}

/// `send` with one session (the first shape): its result fields, text and errors are the ones
/// this tool always gave; only `file` and `supersede` are new.
async fn send_one(daemon: &Arc<Client>, args: &Value, sub: Option<&Value>) -> Value {
    let call_end = tokio::time::Instant::now() + CALL_BUDGET;
    if arg(args, "to").is_none()
        || (args.get("text").and_then(Value::as_str).is_none()
            && arg(args, "file").is_none()
            && args.get("notice").is_none_or(Value::is_null))
    {
        return error_result("to and text are required".to_owned());
    }
    let mut item = match item_of(args, None) {
        Ok(item) => item,
        Err(e) => return error_result(e),
    };
    let (text, file) = match prepare_before(call_end, "message preparation", body(&mut item)).await
    {
        Ok(body) => body,
        Err(e) => return error_result(e),
    };
    let to = item.to.clone().unwrap_or_default();
    let key = match crate::cli::orchestrate::expand_session_key(&to) {
        Ok(key) => key,
        Err(e) => return refusal(e),
    };
    let target = Target { index: 0, to: to.clone(), key: key.clone(), tag: None, text, file, item };
    let (daemon, prompt, queued) = match queue(daemon, &target, sub, None, call_end).await {
        Ok(sent) => sent,
        Err(e) => {
            return match relay(&target, &e, sub, call_end).await {
                Some(row) if row_ok(&row) => {
                    let text_of = |k: &str| row.get(k).and_then(Value::as_str).unwrap_or_default();
                    ok(
                        format!(
                            "Sent to {to} through the send relay (no session here or on a peer): {}",
                            text_of("deliveryId")
                        ),
                        json!({"deliveryId": text_of("deliveryId"), "target": key, "status": "relayed",
                               "delivery": "relayed"}),
                    )
                }
                Some(row) => error_result(format!(
                    "Not sent to {to}: {}",
                    row.get("error").and_then(Value::as_str).unwrap_or("the send relay refused it")
                )),
                None => refusal(e),
            };
        }
    };
    let deadline = (tokio::time::Instant::now() + STATUS_WAIT).min(call_end);
    let row = settle(&daemon, &target, &prompt, queued, deadline, true).await;
    let field = |k: &str| row.get(k).cloned().unwrap_or(Value::Null);
    let text_of = |k: &str| row.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
    let delivery = text_of("deliveryId");
    if !row_ok(&row) {
        let error = row.get("error").and_then(Value::as_str).unwrap_or("delivery failed");
        return error_result(format!("Not sent to {to} (delivery {delivery}): {error}"));
    }
    let mut structured = json!({"deliveryId": delivery, "target": key, "sessionId": field("sessionId"),
        "promptId": prompt.id, "status": field("status"), "accepted": field("accepted"),
        "delivery": field("delivery")});
    if target.item.supersede.is_some() {
        structured.set("replaced", field("replaced"));
        structured.set("replacedPromptIds", field("replacedPromptIds"));
    }
    ok(sent_line(&row), structured)
}

/// `send` with `messages` or `tag`: every item's recipients, then the messages, a row per
/// recipient; an item that names no one is one row with its error.
async fn send_batch(daemon: &Arc<Client>, args: &Value, sub: Option<&Value>) -> Value {
    let call_end = tokio::time::Instant::now() + CALL_BUDGET;
    let items = match items(args) {
        Ok(items) => items,
        Err(e) => return error_result(e),
    };
    let mut sessions: Option<Vec<Value>> = None;
    let mut targets = Vec::new();
    let mut rows: BTreeMap<(usize, usize), Value> = BTreeMap::new();
    for (index, item) in items.into_iter().enumerate() {
        let failed = |to: &str, tag: Option<&str>, error: String| {
            json!({"index": index, "to": to, "tag": tag, "ok": false, "promptId": null,
                "deliveryId": null, "status": "failed", "error": error})
        };
        let mut item = match item {
            Ok(item) => item,
            Err(e) => {
                rows.insert((index, 0), failed("", None, e));
                continue;
            }
        };
        let (to, tag) = (item.to.clone().unwrap_or_default(), item.tag.clone());
        let (text, file) =
            match prepare_before(call_end, "message preparation", body(&mut item)).await {
                Ok(body) => body,
                Err(e) => {
                    rows.insert((index, 0), failed(&to, tag.as_deref(), e));
                    continue;
                }
            };
        let recipients = match &tag {
            None => crate::cli::orchestrate::expand_session_key(&to)
                .map(|key| vec![(key, to.clone())])
                .map_err(|e| format!("{e:#}")),
            Some(tag) => {
                prepare_before(
                    call_end,
                    "tag expansion",
                    tag_recipients(daemon, &mut sessions, tag),
                )
                .await
            }
        };
        match recipients {
            Ok(list) => targets.extend(list.into_iter().map(|(key, name)| Target {
                index,
                to: name,
                key,
                tag: tag.clone(),
                text: text.clone(),
                file: file.clone(),
                item: item.clone(),
            })),
            Err(e) => {
                rows.insert((index, 0), failed(tag.as_deref().unwrap_or(&to), tag.as_deref(), e));
            }
        }
    }
    let chains = same_session(&aliases(daemon, &targets, call_end).await);
    let now = tokio::time::Instant::now();
    let deadline = now.checked_add(STATUS_WAIT).unwrap_or(now).min(call_end);
    let targets: Arc<[Target]> = targets.into();
    let sub = sub.cloned().map(Arc::new);
    // Materialize owned, Send futures before buffering: a lazy iterator borrowing the
    // request makes the enclosing MCP server's Send bound depend on those borrow lifetimes.
    let deliveries: Vec<_> = chains
        .into_iter()
        .map(|chain| {
            let daemon = Arc::clone(daemon);
            let targets = Arc::clone(&targets);
            let sub = sub.clone();
            async move {
                let daemon = &daemon;
                let sub = sub.as_deref();
                in_order(&targets, chain, deadline, move |target, wait, after| async move {
                    match queue(daemon, target, sub, after.as_deref(), call_end).await {
                        Ok((daemon, prompt, queued)) => {
                            settle(&daemon, target, &prompt, queued, deadline, !wait.is_zero())
                                .await
                        }
                        Err(e) => match relay(target, &e, sub, call_end).await {
                            Some(row) => row,
                            None => target.row(false, "failed", Some(format!("{e:#}"))),
                        },
                    }
                })
                .await
            }
            .boxed()
        })
        .collect();
    let sent = futures::stream::iter(deliveries)
        .buffer_unordered(SEND_CONCURRENCY)
        .collect::<Vec<_>>()
        .await;
    for (seat, row) in sent.into_iter().flatten() {
        let index = targets.get(seat).map_or(0, |t| t.index);
        rows.insert((index, seat.saturating_add(1)), row);
    }
    batch_result(rows.into_values().collect())
}

/// The batch's targets in chains, each the seats (indexes into `targets`) of one session in the
/// order given. `aliases` holds, per target, every name it may go by ([`aliases`]); two targets
/// that share one, directly or through others, are one chain.
pub(super) fn same_session(aliases: &[Vec<String>]) -> Vec<Vec<usize>> {
    // Union-find over the seats: each seat joins the first seat that had any of its aliases.
    let mut parent: Vec<usize> = (0..aliases.len()).collect();
    fn root(parent: &[usize], mut seat: usize) -> usize {
        while let Some(&up) = parent.get(seat) {
            if up == seat {
                break;
            }
            seat = up;
        }
        seat
    }
    let mut first: BTreeMap<&str, usize> = BTreeMap::new();
    for (seat, names) in aliases.iter().enumerate() {
        for name in names {
            match first.get(name.as_str()) {
                Some(&other) => {
                    let (a, b) = (root(&parent, other), root(&parent, seat));
                    // The older seat stays the root, so a chain's order is its first seat's.
                    if let Some(slot) = parent.get_mut(a.max(b)) {
                        *slot = a.min(b);
                    }
                }
                None => {
                    first.insert(name, seat);
                }
            }
        }
    }
    let mut chains: BTreeMap<usize, Vec<usize>> = BTreeMap::new();
    for seat in 0..aliases.len() {
        chains.entry(root(&parent, seat)).or_default().push(seat);
    }
    chains.into_values().collect()
}

fn resolve_deadline(call_end: tokio::time::Instant) -> tokio::time::Instant {
    (tokio::time::Instant::now() + RESOLVE_WAIT).min(call_end)
}

/// Every name each target may go by, so a session named two ways (its name, its id,
/// `host/name`, a tag's `peer/id`) is one chain: its key and name, and for a named target its
/// session id, resolved (each distinct name once, in bounded windows within [`RESOLVE_WAIT`]) to the
/// form a tag's target has (`peer/id` on a peer, as [`crate::session_identity::routed_id`] gives).
/// A name that resolves to nothing cannot be told apart from any session it might be: all such
/// names are one chain, and one on a peer (`host/...`) also joins every target on that host.
pub(super) async fn aliases(
    daemon: &Arc<Client>,
    targets: &[Target],
    call_end: tokio::time::Instant,
) -> Vec<Vec<String>> {
    let mut names: Vec<String> =
        targets.iter().filter(|t| t.tag.is_none()).map(|t| t.key.clone()).collect();
    names.sort_unstable();
    names.dedup();
    let deadline = resolve_deadline(call_end);
    let lookups: Vec<_> = names
        .into_iter()
        .map(|name| {
            let daemon = Arc::clone(daemon);
            async move {
                if tokio::time::Instant::now() >= deadline {
                    return (name, None, true);
                }
                let id = tokio::time::timeout_at(
                    deadline,
                    crate::resolve::control_route(&daemon, &name),
                )
                .await
                .ok()
                .and_then(Result::ok)
                .and_then(|(id, current)| current.then_some(id));
                (name, id, false)
            }
            .boxed()
        })
        .collect();
    let looked: Vec<(String, Option<String>, bool)> =
        futures::stream::iter(lookups).buffer_unordered(SEND_CONCURRENCY).collect::<Vec<_>>().await;
    // A name never looked up (the shared deadline passed first) could be any session, including
    // one another name of the batch resolved to: the whole batch is then one chain, so one
    // session never gets two chains sending at once.
    let skipped = looked.iter().any(|(_, _, skipped)| *skipped);
    let resolved: BTreeMap<String, Option<String>> =
        looked.into_iter().map(|(name, id, _)| (name, id)).collect();
    let unresolved =
        |t: &Target| t.tag.is_none() && !matches!(resolved.get(t.key.as_str()), Some(Some(_)));
    // An unresolved name can be the same session as another target only when one of the two
    // names it by id: two names on one host, or a bare name and `host/name` with another last
    // part, are two sessions. So an unresolved `host/ID` joins every target on its host, an
    // unresolved bare id joins every target, and any other unresolved name only the targets with
    // its last part (`lane-q`, `host-b/lane-q`; any target by that last part joins them, since
    // a bare name may resolve to a session on a peer). Before, every unresolved name was one chain
    // and joined its whole host, so a batch to 9 lanes on other hosts sent 7 (cmuxterm-hq#17418).
    let host_of = |key: &str| key.split_once('/').map(|(host, _)| format!("\0host:{host}"));
    let leaf = |key: &str| key.rsplit_once('/').map_or(key, |(_, leaf)| leaf).to_owned();
    let by_id = |key: &str| uuid::Uuid::try_parse(&leaf(key)).is_ok();
    let id_hosts: BTreeSet<String> = targets
        .iter()
        .filter(|t| unresolved(t) && by_id(&t.key))
        .filter_map(|t| host_of(&t.key))
        .collect();
    let bare_id = targets.iter().any(|t| unresolved(t) && by_id(&t.key) && !t.key.contains('/'));
    targets
        .iter()
        .map(|t| {
            let mut names = vec![t.key.clone(), t.to.clone()];
            if let Some(Some(id)) = resolved.get(t.key.as_str()).filter(|_| t.tag.is_none()) {
                names.push(id.clone());
            }
            if skipped || (bare_id && unresolved(t)) {
                names.push("\0unresolved".to_owned());
            }
            if !by_id(&t.key) {
                names.push(format!("\0name:{}", leaf(&t.key)));
            }
            for key in [&t.key, &t.to] {
                if let Some(host) = host_of(key)
                    && id_hosts.contains(&host)
                {
                    names.push(host);
                }
            }
            names
        })
        .collect()
}

/// One session's messages, in order: each is queued once the one before it settled (the
/// receiver took it, or refused it), since the outbox runs each delivery on its own and retries
/// it, so two queued at once could arrive swapped, and a `supersede` correction be replaced by the
/// order it corrects. One whose predecessor is still on its way at `deadline` is queued anyway,
/// held in the outbox behind that delivery (`after`, `server/outbox.rs`) until it settles: its
/// row is `queued` with `after` naming it, never an error asking the sender to send it again
/// (before, it was, and one batch took 4 calls, cmuxterm-hq#17418). Chains to different
/// sessions run in bounded windows with one shared [`STATUS_WAIT`] deadline.
pub(super) async fn in_order<'t, F, Fut>(
    targets: &'t [Target],
    chain: Vec<usize>,
    deadline: tokio::time::Instant,
    send: F,
) -> Vec<(usize, Value)>
where
    F: Fn(&'t Target, Duration, Option<String>) -> Fut,
    Fut: std::future::Future<Output = Value>,
{
    let mut rows = Vec::new();
    let mut before: Option<String> = None;
    for seat in chain {
        let Some(target) = targets.get(seat) else { continue };
        let wait = if before.is_some() {
            Duration::ZERO
        } else {
            deadline.saturating_duration_since(tokio::time::Instant::now())
        };
        let mut row = send(target, wait, before.clone()).await;
        if let (Some(delivery), Some(fields)) = (&before, row.as_object_mut())
            && fields.get("ok") == Some(&json!(true))
        {
            fields.insert("after".into(), json!(delivery));
        }
        let status = row.get("status").and_then(Value::as_str).unwrap_or_default();
        // A refused middle send does not settle the earlier delivery it was waiting behind.
        if !matches!(status, "failed" | "held") {
            before = (status != "delivered")
                .then(|| {
                    row.get("deliveryId").and_then(Value::as_str).unwrap_or_default().to_owned()
                })
                .filter(|id| !id.is_empty());
        }
        rows.push((seat, row));
    }
    rows
}

/// A tag's recipients, `(key, name)`, from one session list per call (`fanout::tag_targets`).
async fn tag_recipients(
    daemon: &Arc<Client>,
    sessions: &mut Option<Vec<Value>>,
    tag: &str,
) -> Result<Vec<(String, String)>, String> {
    if sessions.is_none() {
        let listed = daemon
            .whole_list(method::MUX_SESSIONS, json!({}))
            .await
            .map_err(|e| format!("cannot list the sessions: {e:#}"))?;
        *sessions =
            Some(listed.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default());
    }
    let all = sessions.as_deref().unwrap_or_default();
    let own = crate::tool_env::var(SESSION_ENV);
    let found = crate::cli::run::fanout::tag_targets(all, tag, own.as_deref());
    if found.is_empty() {
        return Err(format!("no live session carries the tag {tag}"));
    }
    Ok(found)
}

/// How long a relayed send may take (`relay`), cut to what is left of [`CALL_BUDGET`].
const RELAY_WAIT: Duration = Duration::from_secs(25);

/// The deadline of a relayed send started now: [`RELAY_WAIT`], never past the call's end.
fn relay_deadline(call_end: tokio::time::Instant) -> tokio::time::Instant {
    (tokio::time::Instant::now() + RELAY_WAIT).min(call_end)
}

/// A message the outbox refused because its target names no session here and no peer lists it,
/// handed to the configured send relay as `acpmux send` does (`cli/send_relay.rs`): its row, or
/// None when there is no relay, the refusal was another one, or it carries a file (the relay
/// carries text only). The relay's sender is the session this tool runs for, and the send is a
/// line in the cross-host audit log. Leo, 2026-11-05, on sends between lane machines: "Just do
/// what's expected. Just do the magic."
pub(super) async fn relay(
    target: &Target,
    e: &anyhow::Error,
    sub: Option<&Value>,
    call_end: tokio::time::Instant,
) -> Option<Value> {
    if target.file.is_some() || !format!("{e:#}").to_lowercase().contains("no session") {
        return None;
    }
    // The relay carries text alone: a send with files is refused, never sent without them.
    if !target.item.attach.is_empty() {
        let why = "no session here or on a peer, and the send relay carries no attachments";
        return Some(target.row(false, "failed", Some(format!("{why}: {e:#}"))));
    }
    let relay = crate::send_relay::configured()?;
    // The session's name when its environment has one, else its id (an MCP server's environment
    // carries ACPMUX_SESSION_ID alone), so the relay always names the sender.
    let from = crate::send_relay::sender(None, crate::tool_env::var).or_else(|| {
        crate::tool_env::var(SESSION_ENV).map(|v| v.trim().to_owned()).filter(|v| !v.is_empty())
    });
    // The subagent that made the call (`subagent_call.rs`), named to the relay as a label.
    // parse_item already validated the explicit class; aliases use the canonical wire value.
    let class = target.item.class.as_deref().and_then(crate::prompt_class::PromptClass::parse);
    let from = crate::send_relay::RelayMetadata::new(from, sub, class);
    let (session, text) = (target.key.clone(), target.text.clone());
    if call_end <= tokio::time::Instant::now() {
        let why = format!(
            "the call's {}s budget ran out before the send relay was tried: {e:#}",
            CALL_BUDGET.as_secs()
        );
        return Some(target.row(false, "failed", Some(why)));
    }
    let deadline = relay_deadline(call_end);
    let done = tokio::task::spawn_blocking(move || {
        let done = crate::send_relay::relay_with_deadline(
            &relay,
            &session,
            &text,
            &from,
            true,
            Some(deadline),
        );
        if let Ok(done) = &done {
            crate::send_relay::audit_sent(&session, &text, &from, done);
        }
        done
    })
    .await;
    Some(match done {
        Ok(Ok(done)) if done.status == 0 => {
            let mut row = target.row(true, "relayed", None);
            row.set("deliveryId", json!(done.output.unwrap_or_default().trim()));
            row.set("delivery", json!("relayed"));
            row
        }
        Ok(Ok(done)) => {
            let why = done.stderr.filter(|s| !s.is_empty()).unwrap_or_default();
            let why = why.lines().last().unwrap_or("").to_owned();
            target.row(
                false,
                "failed",
                Some(format!("the send relay refused it (exit {}): {why}", done.status)),
            )
        }
        Ok(Err(e)) => target.row(false, "failed", Some(format!("the send relay: {e:#}"))),
        Err(e) => target.row(false, "failed", Some(format!("the send relay: {e}"))),
    })
}

/// Hand one message to the outbox (`_acpmux/send_queue`), from subagent `sub` when one sends it.
async fn queue(
    daemon: &Arc<Client>,
    target: &Target,
    sub: Option<&Value>,
    after: Option<&str>,
    call_end: tokio::time::Instant,
) -> Result<(Arc<Client>, PromptId, Value)> {
    if tokio::time::Instant::now() >= call_end {
        anyhow::bail!("send budget expired before queueing");
    }
    let mut prompt = PromptId::new(None);
    prompt.subagent = sub.cloned();
    // Outside an acpmux session, where this server's MCP client or harness says it came from
    // (`sender_harness.rs`): self-reported, shown beside the message.
    prompt.sender_harness = crate::sender_harness::of_this_mcp_server();
    prompt.class = target.item.class.clone();
    prompt.pr = target.item.pr;
    prompt.thread = target.item.thread.clone();
    prompt.supersede = target.item.supersede.clone();
    prompt.notice = target.item.notice.clone();
    if let Some(file) = &target.file {
        let held = file.file.lock().await;
        prompt.attachments = crate::attach::reference_for(
            daemon,
            &target.key,
            &file.path,
            held.try_clone()?,
            file.size,
            &|line| eprintln!("{line}"),
        )
        .await?;
    }
    // Any size and number, as `acpmux send --attach`: inline when they fit, else uploaded to the
    // chat first and named by reference (`attach.rs`).
    if !target.item.attach.is_empty() {
        let blocks = crate::attach::blocks_for(
            daemon,
            &target.key,
            &target.text,
            &target.item.attach,
            &|line| eprintln!("{line}"),
        )
        .await?;
        prompt.attachments.extend(blocks);
    }
    // Through a daemon update or restart: the same prompt id again, `resend: true`, to the next
    // daemon until `call_end` (Leo, 2026-11-27: "ok well we should be able to just hold those
    // messages"). The outbox runs an id once, so the message lands exactly once.
    let deadline = call_end.min(tokio::time::Instant::now() + RESTART_WAIT);
    let (daemon, queued) = crate::output::through_restart(daemon, deadline, |daemon, resend| {
        let mut prompt = prompt.clone();
        prompt.resend |= resend;
        let mut request = prompt.params(&target.key, &target.text, target.item.steer, None);
        if let Some(after) = after
            && let Some(mux) = request.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut)
        {
            mux.insert(crate::hub::outbox::AFTER_KEY.into(), json!(after));
        }
        async move { daemon.request(method::MUX_SEND_QUEUE, json!({"request": request})).await }
    })
    .await?;
    Ok((daemon, prompt, queued))
}

/// Read optional delivery progress within the shared absolute deadline. The queue receipt
/// is already valid: a slow or unavailable status lookup cannot erase it.
async fn status_before<F, Fut>(
    queued: Value,
    deadline: tokio::time::Instant,
    wait_for_delivery: bool,
    read: F,
) -> Value
where
    F: FnOnce(Value) -> Fut,
    Fut: std::future::Future<Output = Result<Value>>,
{
    let now = tokio::time::Instant::now();
    if now >= deadline {
        return queued;
    }
    let wait = if wait_for_delivery { deadline - now } else { Duration::ZERO };
    let wait_ms = u64::try_from(wait.as_millis()).unwrap_or(u64::MAX);
    let delivery = queued.get("deliveryId").and_then(Value::as_str).unwrap_or_default();
    let ask = json!({"deliveryId": delivery, "waitMs": wait_ms});
    tokio::time::timeout_at(deadline, read(ask)).await.ok().and_then(Result::ok).unwrap_or(queued)
}

/// Read a queued message's delivery progress within the shared deadline; its row.
async fn settle(
    daemon: &Arc<Client>,
    target: &Target,
    prompt: &PromptId,
    queued: Value,
    deadline: tokio::time::Instant,
    wait_for_delivery: bool,
) -> Value {
    let delivery = queued.get("deliveryId").and_then(Value::as_str).unwrap_or_default().to_owned();
    // The mesh relay's note of a class it carried in the text or a supersede key it dropped
    // (`server/mesh_send.rs`).
    let notes: Vec<(&str, Value)> = ["classInline", "supersedeDropped", "note"]
        .into_iter()
        .filter_map(|key| queued.get(key).map(|v| (key, v.clone())))
        .collect();
    let status = status_before(queued, deadline, wait_for_delivery, |ask| {
        daemon.request(method::MUX_SEND_STATUS, ask)
    })
    .await;
    let state = status.get("status").and_then(Value::as_str).unwrap_or("queued").to_owned();
    let accepted = status.get("accepted").cloned().unwrap_or(Value::Null);
    let session_id = accepted.get("sessionId").cloned().unwrap_or_else(|| json!(target.key));
    // A refusal the target gave at once (its folder's trust, a paused agent pair) is this row's
    // error, as `acpmux send --no-wait` says it.
    let refused = matches!(state.as_str(), "failed" | "held");
    let error = refused.then(|| {
        status.get("error").and_then(Value::as_str).unwrap_or("delivery failed").to_owned()
    });
    let mut row = target.row(!refused, &state, error);
    for (key, v) in notes {
        row.set(key, v);
    }
    row.set("promptId", json!(prompt.id));
    row.set("deliveryId", json!(delivery));
    row.set("sessionId", session_id);
    if refused {
        row.set("accepted", accepted);
        return row;
    }
    let how = if state != "delivered" {
        "sending"
    } else if accepted.get("steer") == Some(&json!(true)) {
        "next_step"
    } else if accepted.get("queued") == Some(&json!(true)) {
        "queued"
    } else {
        "started"
    };
    row.set("delivery", json!(how));
    if target.item.supersede.is_some() {
        // null until delivered, or when the target's daemon predates the key.
        row.set("replaced", accepted.get("replaced").cloned().unwrap_or(Value::Null));
        row.set(
            "replacedPromptIds",
            accepted.get("replacedPromptIds").cloned().unwrap_or(Value::Null),
        );
    }
    row.set("accepted", accepted);
    row
}

fn row_ok(row: &Value) -> bool {
    row.get("ok").and_then(Value::as_bool).unwrap_or(false)
}

/// One row's line, as the first shape always said it.
fn sent_line(row: &Value) -> String {
    let s = |k: &str| row.get(k).and_then(Value::as_str).unwrap_or_default();
    let (to, prompt_id, delivery) = (s("to"), s("promptId"), s("deliveryId"));
    // The target's given name, from its acceptance, first: "Sent to Mango · HOST/NAME".
    let given = row
        .pointer("/accepted/displayName")
        .and_then(Value::as_str)
        .filter(|n| crate::session_handle::valid(n));
    let label = crate::prompt_provenance::display_label(given, to);
    let to = label.as_str();
    if !row_ok(row) {
        if to.is_empty() {
            let index = row.get("index").cloned().unwrap_or(Value::Null);
            return format!("Not sent (messages[{index}]): {}", s("error"));
        }
        return format!("Not sent to {to}: {}", s("error"));
    }
    let accepted = row.get("accepted").unwrap_or(&Value::Null);
    let how = match s("delivery") {
        "next_step" => "steered into its running turn: it reads it at its next tool step",
        "queued" if accepted.get(crate::rpc::HELD_IN_INBOX) == Some(&json!(true)) => {
            "held in its inbox (receiver idle, not woken)"
        }
        "queued" if accepted.get("inbox") == Some(&json!(true)) => "accepted into its inbox",
        "queued" => "queued behind its running turn: it reads it when that turn ends",
        "started" => "it started a turn with it",
        "relayed" => {
            return format!(
                "Sent to {to} through the send relay (no session here or on a peer): delivery {delivery}."
            );
        }
        _ => {
            return format!(
                "On its way to {to} (delivery {delivery}, promptId {prompt_id}): this daemon keeps \
delivering it, retrying while the target is slow or its peer is down. Do not send it again; \
send_status with this deliveryId says where it is."
            );
        }
    };
    format!("Sent to {to}: {how} (promptId {prompt_id}).")
}

/// The batch's result: a line per row and `results`; an error only when nothing went.
fn batch_result(results: Vec<Value>) -> Value {
    let sent = results.iter().filter(|r| row_ok(r)).count();
    let failed = results.len().saturating_sub(sent);
    let mut lines: Vec<String> = results.iter().map(sent_line).collect();
    lines.push(format!("{sent} of {} sent.", results.len()));
    let structured = json!({"results": results, "sent": sent, "failed": failed});
    let mut out = ok(lines.join("\n"), structured);
    if sent == 0 {
        out.set("isError", json!(true));
    }
    out
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_send_sent_line_tests.rs"]
mod sent_line_tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "acpmux_mcp_send_budget_nesting_tests.rs"]
mod budget_nesting_tests;
