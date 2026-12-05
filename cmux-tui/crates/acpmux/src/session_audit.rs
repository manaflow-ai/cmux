//! The device hub's record of what another of the person's machines asked this machine's
//! terminals to do (Leo, 2026-11-29: "oh and we should be able to just send commands to the
//! remote machine by default, mac or linux or windows"). Screen Sharing's Open Terminal and Run
//! Command, and New Workspace from another Mac, reach this machine's cmux-tui session daemon over a
//! session circuit (`session_service.rs`); this machine, the host, writes each terminal it opens
//! for them, with the command it was asked to run, to the hub's audit log (`POST
//! /v1/audit/remote-commands`, docs/device-hub/PROTOCOL.md). The host posts, never the viewer: a
//! viewer that skipped a post would still be recorded here.
//!
//! The circuit's bytes are the daemon's JSON lines, carried as they are. [`Tap`] reads a copy of
//! each line: a request that opens a terminal (`create-workspace`, `create-terminal`, `new-tab`,
//! `new-pane`, `split`, ...) is one entry, `command` when it carries a command to run
//! (`initial_command`, `command`, ...) and `terminal_opened` otherwise; its reply (`id`, `ok`)
//! gives the result. Keys typed into a terminal later are not read: a record of keystrokes is not
//! an audit of commands. A line longer than [`LINE_MAX`] is passed on unread.

use std::collections::VecDeque;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use serde::Serialize;
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

/// The daemon verbs that open a terminal on this machine.
pub const VERBS: &[&str] = &[
    "create-workspace",
    "create-terminal",
    "new-tab",
    "new-pane",
    "new-pane-right",
    "new-row",
    "split",
];

/// The params that carry a command to run (cmux-tui-core `remote_relay::gate::COMMAND_PARAMS`).
pub const COMMAND_PARAMS: &[&str] =
    &["initial_command", "command", "tmux_start_command", "pane_start_command"];

/// The longest line read; a longer one is carried unread.
pub const LINE_MAX: usize = 64 * 1024;
/// Requests waiting on their reply; past it the oldest is recorded with no reply.
pub const PENDING_MAX: usize = 64;
/// The characters of a command the record keeps (the hub refuses more).
pub const COMMAND_MAX: usize = 1024;

/// One audit entry, as the host posts it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    /// The daemon verb (`create-workspace`).
    pub verb: String,
    /// `command` or `terminal_opened`.
    pub action: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    /// `ok`, `error`, `no_reply` (the circuit ended first) or `sent` (a request with no id).
    pub result: &'static str,
    /// The daemon's error code, for `error`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
}

/// The JSON lines of one direction, cut from the bytes as they pass.
#[derive(Default)]
struct Lines {
    buf: Vec<u8>,
    /// The current line ran past [`LINE_MAX`]: drop it up to its newline.
    skipping: bool,
}

impl Lines {
    fn push(&mut self, mut bytes: &[u8], each: &mut dyn FnMut(&[u8])) {
        while let Some(at) = bytes.iter().position(|b| *b == b'\n') {
            let (head, rest) = bytes.split_at(at);
            if !self.skipping && self.buf.len() + head.len() <= LINE_MAX {
                self.buf.extend_from_slice(head);
                each(&self.buf);
            }
            self.buf.clear();
            self.skipping = false;
            bytes = rest.get(1..).unwrap_or_default();
        }
        if self.skipping {
            return;
        }
        if self.buf.len() + bytes.len() > LINE_MAX {
            self.buf.clear();
            self.skipping = true;
        } else {
            self.buf.extend_from_slice(bytes);
        }
    }
}

/// A request that opened, or asked to open, a terminal.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Asked {
    verb: String,
    command: Option<String>,
}

impl Asked {
    fn entry(self, result: &'static str, code: Option<String>) -> Entry {
        Entry {
            action: if self.command.is_some() { "command" } else { "terminal_opened" },
            verb: self.verb,
            command: self.command,
            result,
            code,
        }
    }
}

/// The request a line is, when it opens a terminal: its id (if any) and what it asked.
fn asked(line: &[u8]) -> Option<(Option<Value>, Asked)> {
    let value: Value = serde_json::from_slice(line).ok()?;
    let fields = value.as_object()?;
    let verb = fields.get("cmd").and_then(Value::as_str)?;
    if !VERBS.contains(&verb) {
        return None;
    }
    let command = COMMAND_PARAMS
        .iter()
        .filter_map(|param| fields.get(*param))
        .find_map(command_text)
        .map(|text| text.chars().take(COMMAND_MAX).collect());
    Some((fields.get("id").cloned(), Asked { verb: verb.to_owned(), command }))
}

/// A command param as one line of text: a string, or an argv joined with spaces.
fn command_text(value: &Value) -> Option<String> {
    let text = match value {
        Value::String(text) => text.clone(),
        Value::Array(parts) => parts.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "),
        _ => return None,
    };
    (!text.trim().is_empty()).then_some(text)
}

/// A reply's id and its result.
fn replied(line: &[u8]) -> Option<(Value, &'static str, Option<String>)> {
    let value: Value = serde_json::from_slice(line).ok()?;
    let fields = value.as_object()?;
    let id = fields.get("id")?.clone();
    let ok = fields.get("ok").and_then(Value::as_bool)?;
    let code = fields
        .get("error")
        .and_then(|error| error.get("code"))
        .and_then(Value::as_str)
        .map(str::to_owned);
    Some((id, if ok { "ok" } else { "error" }, if ok { None } else { code }))
}

/// The audit of one session circuit: requests from the viewer, replies from the daemon.
#[derive(Default)]
pub struct Tap {
    up: Lines,
    down: Lines,
    pending: VecDeque<(Value, Asked)>,
    done: Vec<Entry>,
}

impl Tap {
    /// Bytes the viewer sent toward the daemon.
    pub fn from_viewer(&mut self, bytes: &[u8]) {
        let mut found = Vec::new();
        self.up.push(bytes, &mut |line| found.extend(asked(line)));
        for (id, asked) in found {
            match id {
                Some(id) => {
                    if self.pending.len() == PENDING_MAX {
                        if let Some((_, oldest)) = self.pending.pop_front() {
                            self.done.push(oldest.entry("no_reply", None));
                        }
                    }
                    self.pending.push_back((id, asked));
                }
                None => self.done.push(asked.entry("sent", None)),
            }
        }
    }

    /// Bytes the daemon sent back toward the viewer.
    pub fn from_daemon(&mut self, bytes: &[u8]) {
        if self.pending.is_empty() {
            // Nothing waits on a reply: keep only the line in progress, read nothing.
            self.down.push(bytes, &mut |_| {});
            return;
        }
        let mut found = Vec::new();
        self.down.push(bytes, &mut |line| found.extend(replied(line)));
        for (id, result, code) in found {
            if let Some(at) = self.pending.iter().position(|(waiting, _)| *waiting == id) {
                if let Some((_, asked)) = self.pending.remove(at) {
                    self.done.push(asked.entry(result, code));
                }
            }
        }
    }

    /// The entries finished so far.
    pub fn take(&mut self) -> Vec<Entry> {
        std::mem::take(&mut self.done)
    }

    /// The circuit ended: every request still waiting is recorded with no reply.
    pub fn finish(&mut self) -> Vec<Entry> {
        let waiting = std::mem::take(&mut self.pending);
        self.done.extend(waiting.into_iter().map(|(_, asked)| asked.entry("no_reply", None)));
        self.take()
    }
}

/// Where a circuit's entries go: `by` is the asking machine's name as this machine's hub book
/// lists it.
#[derive(Clone)]
pub struct Sink {
    pub by: String,
    pub post: Arc<dyn Fn(&str, Vec<Entry>) + Send + Sync>,
}

impl Sink {
    fn send(&self, entries: Vec<Entry>) {
        if entries.is_empty() {
            return;
        }
        for entry in &entries {
            tracing::info!(
                target: "audit",
                by = %self.by,
                verb = %entry.verb,
                action = entry.action,
                result = entry.result,
                "remote command"
            );
        }
        (self.post)(&self.by, entries);
    }
}

/// The daemon's socket with a [`Tap`] on it: bytes pass unchanged; what they ask is recorded.
pub struct Tapped<S> {
    inner: S,
    tap: Tap,
    sink: Sink,
}

impl<S> Tapped<S> {
    pub fn new(inner: S, sink: Sink) -> Self {
        Self { inner, tap: Tap::default(), sink }
    }

    fn flush_entries(&mut self) {
        let entries = self.tap.take();
        self.sink.send(entries);
    }
}

impl<S> Drop for Tapped<S> {
    fn drop(&mut self) {
        let entries = self.tap.finish();
        self.sink.send(entries);
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for Tapped<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        let before = buf.filled().len();
        let polled = Pin::new(&mut this.inner).poll_read(cx, buf);
        if let Poll::Ready(Ok(())) = polled {
            if let Some(read) = buf.filled().get(before..) {
                this.tap.from_daemon(read);
                this.flush_entries();
            }
        }
        polled
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Tapped<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let this = self.get_mut();
        let polled = Pin::new(&mut this.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(written)) = polled {
            if let Some(sent) = buf.get(..written) {
                this.tap.from_viewer(sent);
                this.flush_entries();
            }
        }
        polled
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.get_mut().inner).poll_shutdown(cx)
    }
}

/// The hub path the host posts each entry to.
pub const HUB_PATH: &str = "/v1/audit/remote-commands";

/// The hub body of one entry from the machine named `by`.
pub fn hub_body(by: &str, entry: &Entry) -> Value {
    let mut body = serde_json::to_value(entry).unwrap_or(Value::Null);
    if let Some(fields) = body.as_object_mut() {
        fields.insert("viewerMachine".into(), Value::String(by.to_owned()));
    }
    body
}

/// This machine's own sink: each entry goes to the device hub as this machine's device
/// (`share_host::audit_hub`), off the async runtime; one that cannot post stays in the log.
#[cfg(unix)]
pub fn hub_sink(by: String) -> Sink {
    Sink {
        by,
        post: Arc::new(|by, entries| {
            let by = by.to_owned();
            let send = move || {
                let hub = match crate::share_host::audit_hub() {
                    Ok(hub) => hub,
                    Err(why) => {
                        tracing::warn!(target: "audit", "remote command not sent to the hub: {why}");
                        return;
                    }
                };
                for entry in &entries {
                    if let Err(e) = hub.call("POST", HUB_PATH, Some(&hub_body(&by, entry))) {
                        tracing::warn!(target: "audit", "remote command not sent to the hub: {e}");
                    }
                }
            };
            // The hub client blocks: never on the runtime's workers (a circuit's last entries are
            // sent from its drop, which may run outside a runtime).
            match tokio::runtime::Handle::try_current() {
                Ok(runtime) => drop(runtime.spawn_blocking(send)),
                Err(_) => drop(
                    std::thread::Builder::new().name("remote-command-audit".into()).spawn(send),
                ),
            }
        }),
    }
}

#[cfg(test)]
#[path = "session_audit_tests.rs"]
mod tests;
