//! Part of `Hub`; see `hub/mod.rs`. The agent's state updates a chat's log leaves out when they
//! repeat what it last logged.
//!
//! A harness sends its whole state again and again: Claude Code's `session_info_update` with its
//! tools, MCP servers, plugins and skills (`_meta.claude`) at every turn's system/init, the turn's
//! context breakdown (`_meta.acpmux.contextBreakdown`) after it, and an `available_commands_update`
//! with every slash command each time its process starts. Those two `session_info_update` shapes
//! alternate, so a record is never equal to the one before it, while each section is. On Leo's Mac
//! (2026-11-08) they were ~55 MB a day (2,568 records, ~21 KB each) and ~30 MB a day (415, up to
//! 730 KB each) of acpmux's log.
//!
//! The same lists come twice more at each process start, in the answers to acpmux's own
//! `initialize`: Claude Code's raw `control_response` (its slash commands, agents and models) and
//! the ACP `initialize` response translated from it (the commands again, under `_meta.claude`).
//! Agents stop when idle and start again at the next prompt, so on a busy machine (2026-11-11) a
//! chat started about twice in 16 minutes, and these two answers were ~84 KB per start and 36% of
//! the event log's bytes (57 starts of 29 chats), every one the same lists as the start before
//! (cmuxterm-hq#9263). Nothing reads them back from the log: the chat's commands are its meta's
//! (`available_commands_update`, `permissions.rs`), and the response's other fields stay.
//!
//! Each section below is compared with the last one logged for the session, as a hash of its JSON:
//! an unchanged section is left out of the record, and a record left with nothing is not logged.
//! The session's state is not built from the log: `on_update` takes every update as the agent
//! sends it (`permissions.rs`), so the meta a client attaches with is the same.

use sha2::{Digest, Sha256};
use std::collections::HashMap;

use serde_json::Value;

/// The sections compared, by update kind: JSON pointers into the update, each compared whole.
/// Of system/init's `_meta.claude` only its lists are: its `model` and `version` stay on every
/// record, as a paged attach finds the chat's session start in its newest page
/// (`webviews/.../sessionStart.ts`; review F1 on #39147).
const SECTIONS: &[(&str, &[&str])] = &[
    ("available_commands_update", &["/availableCommands"]),
    (
        "session_info_update",
        &[
            "/_meta/claude/tools",
            "/_meta/claude/mcp_servers",
            "/_meta/claude/plugins",
            "/_meta/claude/skills",
            "/_meta/acpmux/contextBreakdown",
            "/_meta/acpmux/usageLimits",
        ],
    ),
    // Claude Code's answer to acpmux's `initialize` control request, as the log keeps its raw
    // line (`claude.control_response`).
    (
        "claude.control_response",
        &["/response/response/commands", "/response/response/agents", "/response/response/models"],
    ),
    // The ACP `initialize` response (the whole JSON-RPC message, `in` `response`).
    ("response", &["/result/_meta/claude/commands"]),
];

/// The sections a session last logged, as hashes of their JSON.
#[derive(Default)]
pub(crate) struct UpdateRepeats {
    logged: HashMap<&'static str, [u8; 32]>,
}

/// What [`UpdateRepeats::leave_out_repeats`] found: whether nothing is left to log, and the
/// sections to record as the last logged once the update is ([`UpdateRepeats::note_logged`]), so a
/// write that failed and is retried is compared with what the log holds.
#[must_use]
pub(crate) struct Repeats {
    pub(crate) nothing_left: bool,
    changed: Vec<(&'static str, [u8; 32])>,
}

impl Repeats {
    /// Whether no section hashes changed and therefore [`UpdateRepeats::note_logged`] is a no-op.
    pub(crate) fn is_empty(&self) -> bool {
        self.changed.is_empty()
    }
}

impl UpdateRepeats {
    /// Whether `kind` has any repeat-deduplicated sections (`SECTIONS`), letting callers skip
    /// locking on high-frequency kinds such as `agent_message_chunk`.
    pub(crate) fn tracks_kind(kind: &str) -> bool {
        SECTIONS.iter().any(|(k, _)| *k == kind)
    }

    /// Leaves out of `update` (a `session/update`'s `update` of `kind`) each section the session
    /// last logged the same.
    pub(crate) fn leave_out_repeats(&self, kind: &str, update: &mut Value) -> Repeats {
        let mut found = Repeats { nothing_left: false, changed: Vec::new() };
        let Some((_, sections)) = SECTIONS.iter().find(|(k, _)| *k == kind) else { return found };
        let mut left_out = false;
        for &pointer in *sections {
            let Some(section) = update.pointer(pointer) else { continue };
            let hash = sha256_json(section);
            if self.logged.get(pointer) == Some(&hash) {
                remove(update, pointer);
                left_out = true;
            } else {
                found.changed.push((pointer, hash));
            }
        }
        found.nothing_left = left_out && is_empty(update);
        found
    }

    /// The update [`Self::leave_out_repeats`] trimmed is in the log: its sections are the last
    /// logged.
    pub(crate) fn note_logged(&mut self, repeats: Repeats) {
        self.logged.extend(repeats.changed);
    }
}

/// Stack-buffered `std::io::Write` sink over `Sha256`, hashing JSON directly in 4 KiB chunks
/// without heap-allocating a `Vec<u8>` for multi-hundred-KB sections.
struct Sha256Writer {
    hasher: Sha256,
    buf: [u8; 4096],
    len: usize,
}

impl Sha256Writer {
    fn new() -> Self {
        Self { hasher: Sha256::new(), buf: [0; 4096], len: 0 }
    }

    #[inline]
    fn flush_buf(&mut self) {
        if let Some(filled) = self.buf.get(..self.len)
            && !filled.is_empty()
        {
            self.hasher.update(filled);
        }
        self.len = 0;
    }

    #[inline]
    fn write_bytes(&mut self, src: &[u8]) {
        if src.len() >= self.buf.len().saturating_sub(self.len) {
            self.flush_buf();
            if src.len() >= self.buf.len() {
                self.hasher.update(src);
                return;
            }
        }
        let end = self.len.saturating_add(src.len());
        if let Some(dst) = self.buf.get_mut(self.len..end) {
            dst.copy_from_slice(src);
            self.len = end;
        }
    }

    fn finalize(mut self) -> [u8; 32] {
        self.flush_buf();
        self.hasher.finalize().into()
    }
}

impl std::io::Write for Sha256Writer {
    #[inline]
    fn write(&mut self, src: &[u8]) -> std::io::Result<usize> {
        self.write_bytes(src);
        Ok(src.len())
    }

    #[inline]
    fn write_all(&mut self, src: &[u8]) -> std::io::Result<()> {
        self.write_bytes(src);
        Ok(())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.flush_buf();
        Ok(())
    }
}

/// SHA-256 of `value`'s compact JSON representation without intermediate heap allocation.
pub(crate) fn sha256_json(value: &Value) -> [u8; 32] {
    let mut writer = Sha256Writer::new();
    if serde_json::to_writer(&mut writer, value).is_err() {
        return Sha256::digest([]).into();
    }
    writer.finalize()
}

/// Removes the value at `pointer`, and each object on its path it leaves empty.
fn remove(value: &mut Value, pointer: &str) {
    let Some((parent, key)) = pointer.rsplit_once('/') else { return };
    if let Some(object) = value.pointer_mut(parent).and_then(Value::as_object_mut) {
        object.remove(key);
        if object.is_empty() && !parent.is_empty() {
            remove(value, parent);
        }
    }
}

/// An update that says nothing but its kind (a null field, such as the `title` Claude Code's
/// system/init update carries, sets nothing).
fn is_empty(update: &Value) -> bool {
    update.as_object().is_none_or(|fields| {
        fields.iter().all(|(key, value)| key == "sessionUpdate" || value.is_null())
    })
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "update_repeats_tests.rs"]
mod tests;
