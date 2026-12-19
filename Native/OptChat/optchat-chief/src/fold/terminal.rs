//! Some ACP adapters (notably Pi) deliver a shell's output in terminal
//! increments and only the exit code at completion. Keep a bounded preview
//! per call until the fold can emit one result, including for a follow-up
//! session which no longer has the original adapter's tool history.

use std::collections::{BTreeSet, VecDeque};

use optchat_core::CAP;
use serde_json::Value;

#[derive(Clone, Debug, Default)]
pub(super) struct TerminalOutput {
    /// Some bridges allocate a separate ID for this call's terminal.
    binding: Option<String>,
    head: String,
    tail: VecDeque<char>,
    seen: usize,
    /// Last event before the first required binding or output.
    pub(super) after: Option<u64>,
}

impl TerminalOutput {
    /// Only the terminal-in-a-tool-call extension carries these increments.
    /// Codex's terminal_output_delta accompanies a cumulative content snapshot.
    pub(super) fn observe(
        &mut self,
        id: &str,
        update: &Value,
        seq: u64,
        cursors: &mut BTreeSet<u64>,
    ) {
        let declaration = update
            .pointer("/_meta/terminal_info/terminal_id")
            .and_then(Value::as_str)
            .or_else(|| {
                update.get("content")?.as_array()?.iter().find_map(|item| {
                    (item.get("type")?.as_str()? == "terminal")
                        .then(|| item.get("terminalId")?.as_str())
                        .flatten()
                })
            })
            .filter(|s| !s.is_empty());
        if let Some(bound) = declaration
            && self.binding.is_none()
            && self.seen == 0
        {
            self.binding = Some(bound.to_owned());
            // The implicit same-ID form is reconstructible from the
            // first output. A distinct ID needs the earlier declaration.
            if bound != id {
                self.remember(seq, cursors);
            }
        }
        let Some(output) = update.pointer("/_meta/terminal_output") else {
            return;
        };
        if output.get("terminal_id").and_then(Value::as_str)
            != Some(self.binding.as_deref().unwrap_or(id))
        {
            return;
        }
        let Some(data) = output.get("data").and_then(Value::as_str) else {
            return;
        };
        if !data.is_empty() {
            self.remember(seq, cursors);
        }
        for ch in data.chars() {
            if self.seen < CAP / 2 {
                self.head.push(ch);
            } else {
                if self.tail.len() == CAP - CAP / 2 {
                    self.tail.pop_front();
                }
                self.tail.push_back(ch);
            }
            self.seen += 1;
        }
    }

    fn remember(&mut self, seq: u64, cursors: &mut BTreeSet<u64>) {
        if self.after.is_none() {
            let cursor = seq.saturating_sub(1);
            self.after = Some(cursor);
            cursors.insert(cursor);
        }
    }

    /// The run displays the actual output and the exit code in separate
    /// fields. Only the plain-text memory entry needs a nonzero status.
    pub(super) fn finish(self, update: &Value, failed: bool) -> Preview {
        let status = update
            .pointer("/rawOutput/exit_code")
            .or_else(|| update.pointer("/rawOutput/exitCode"))
            .and_then(Value::as_i64)
            .filter(|code| *code != 0)
            .map(|code| format!("\n[exit code {code}]"))
            .unwrap_or_default();
        let extra = status.len() + if failed { "error: ".len() } else { 0 };
        self.preview(extra, status)
    }

    pub(super) fn incomplete(self) -> String {
        let status = "\n[incomplete terminal output, exit unknown]".to_owned();
        let preview = self.preview(status.len(), status);
        preview.text + &preview.status
    }

    fn preview(mut self, extra: usize, status: String) -> Preview {
        let truncated = self.seen + extra > CAP;
        if truncated {
            let marker = "\n[...]\n";
            self.head.push_str(marker);
            let keep = CAP - CAP / 2 - marker.len() - extra;
            self.tail.drain(..self.tail.len() - keep);
        }
        self.head.extend(self.tail);
        Preview {
            text: self.head,
            status,
            truncated,
        }
    }

    pub(super) fn has_output(&self) -> bool {
        self.seen != 0
    }
}

pub(super) struct Preview {
    pub text: String,
    pub status: String,
    pub truncated: bool,
}

/// Prefer a complete result. A terminal reference, empty content or
/// acpmux's normalized exit code alone does not describe the output.
pub(super) fn exit_only(update: &Value) -> bool {
    if update
        .get("content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .any(|item| {
            item.get("type").and_then(Value::as_str) == Some("diff")
                || item
                    .get("content")
                    .unwrap_or(item)
                    .get("text")
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.is_empty())
        })
    {
        return false;
    }
    match update.get("rawOutput") {
        None | Some(Value::Null) => true,
        Some(Value::String(s)) => s.is_empty(),
        Some(Value::Object(obj)) => {
            obj.is_empty()
                || (obj.len() == 1
                    && obj
                        .get("exit_code")
                        .or_else(|| obj.get("exitCode"))
                        .is_some_and(Value::is_i64))
        }
        _ => false,
    }
}
