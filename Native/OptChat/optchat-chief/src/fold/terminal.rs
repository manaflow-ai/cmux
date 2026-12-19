//! Some ACP adapters (notably Pi) deliver a shell's output in terminal
//! increments and only the exit code at completion. Keep a bounded preview
//! per call until the fold can emit one result, including for a follow-up
//! session which no longer has the original adapter's tool history.

use std::collections::VecDeque;

use optchat_core::CAP;
use serde_json::Value;

#[derive(Debug, Default)]
pub(super) struct TerminalOutput {
    head: String,
    tail: VecDeque<char>,
    seen: usize,
}

impl TerminalOutput {
    /// Only the terminal-in-a-tool-call extension carries these increments.
    /// Codex's terminal_output_delta accompanies a cumulative content snapshot.
    pub(super) fn observe(&mut self, id: &str, update: &Value) {
        let Some(output) = update.pointer("/_meta/terminal_output") else {
            return;
        };
        if output.get("terminal_id").and_then(Value::as_str) != Some(id) {
            return;
        }
        let Some(data) = output.get("data").and_then(Value::as_str) else {
            return;
        };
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

    /// A real final result supersedes the stream. Retain acpmux's normalized
    /// exit code when that is the only payload in rawOutput.
    pub(super) fn finish(mut self, raw: Option<&Value>) -> Option<String> {
        if self.seen == 0 {
            return None;
        }
        let suffix = match raw {
            None | Some(Value::Null) => String::new(),
            Some(Value::String(s)) if s.is_empty() => String::new(),
            Some(Value::Object(obj)) if obj.is_empty() => String::new(),
            Some(value @ Value::Object(obj))
                if obj.len() == 1 && obj.get("exit_code").is_some_and(Value::is_i64) =>
            {
                format!("\n{value}")
            }
            _ => return None,
        };
        let extra = suffix.len(); // ASCII exit metadata
        if self.seen + extra > CAP {
            let marker = "\n[... terminal output truncated ...]\n";
            self.head.push_str(marker);
            let keep = CAP - CAP / 2 - marker.len() - extra;
            self.tail.drain(..self.tail.len() - keep);
        }
        self.head.extend(self.tail);
        self.head.push_str(&suffix);
        Some(self.head)
    }
}
