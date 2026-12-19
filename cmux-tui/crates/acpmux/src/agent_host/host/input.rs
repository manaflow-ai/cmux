//! Deliver controller input to the harness and record its receipts.

use super::*;

impl State {
    /// Logs a line's receipt (`WRITTEN_METHOD`) as an entry, which reaches this controller or
    /// the next one exactly once.
    pub(super) fn receipt(&mut self, receipt: u64, written: bool) {
        self.orphan.unwritten = self.orphan.unwritten.saturating_sub(1);
        let note = serde_json::json!({"receipt": receipt, "written": written});
        self.push(Entry::Tap {
            dir: TapDir::Out,
            msg: Message::notification(crate::agent_host::WRITTEN_METHOD, note).to_value(),
        });
    }

    /// The translator's stdin replies worked out off the stdout reader ([`Event::ClaudeReplies`]).
    pub(super) async fn write_late_claude_replies(&mut self) {
        let Some(tr) = self.translator.clone() else { return };
        match contained(tr.take_stdin_replies()).await {
            Ok(replies) => replies.into_iter().for_each(|l| self.write_claude_line(l)),
            Err(why) => self.translator_panicked("Claude", &why),
        }
    }

    pub(super) fn write_claude_line(&mut self, line: Value) {
        self.push(Entry::Tap {
            dir: TapDir::Out,
            msg: Message::notification("claude.stdin", line.clone()).to_value(),
        });
        let mut s = line.to_string();
        s.push('\n');
        self.send_line(s);
    }

    pub(super) fn send_line(&self, line: String) {
        self.writing.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let _ = self.stdin_tx.send(Stdin::Line(line));
    }

    // Only the controller's exact observed prefix is eligible. The
    // outbound tap advances that prefix before another frame can run.
    pub(super) async fn interrupt_text(&mut self, check: TextInterrupt) -> bool {
        if check.through != self.next_h
            || self.writing.load(std::sync::atomic::Ordering::Acquire) != 0
            || self.stdin_tx.is_closed()
            || self.codex.as_ref().is_some_and(|cx| !cx.can_yield_text())
        {
            return false;
        }
        let cancel = Message::notification(
            crate::rpc::method::SESSION_CANCEL,
            serde_json::json!({"sessionId": check.session_id}),
        );
        let mut tap = cancel.to_value();
        let Some(params) = tap.get_mut("params").and_then(Value::as_object_mut) else {
            return false;
        };
        params.insert("_meta".into(), serde_json::json!({"acpmux":{"yieldedTurn":check.turn_id}}));
        if let Some(tr) = self.translator.clone() {
            let Some(line) = tr.yield_text_step().await else { return false };
            self.push(Entry::Tap { dir: TapDir::Out, msg: tap });
            self.write_claude_line(line);
        } else {
            self.forward_line(cancel, tap).await;
        }
        true
    }

    pub(super) async fn on_line(&mut self, msg: Value) {
        let Ok(message) = Message::from_value(msg) else { return };
        let tap = message.to_value();
        self.forward_line(message, tap).await;
    }

    async fn forward_line(&mut self, message: Message, tap: Value) {
        if let Message::Request { id, .. } = &message
            && let Some(n) = id.as_i64()
        {
            self.max_out_id = self.max_out_id.max(n);
        }
        self.orphan.note_request(&message);
        if let Some(cx) = self.codex.clone() {
            self.push(Entry::Tap { dir: TapDir::Out, msg: crate::codex_app_server::redact(&tap) });
            // Answers and updates the translator gives itself go out as if Codex sent them.
            match contained_sync(|| cx.from_client(&message.to_value())) {
                Ok(outs) => self.codex_out(outs),
                Err(why) => {
                    self.translator_panicked("Codex", &why);
                    self.request_failed(&message);
                }
            }
            return;
        }
        let Some(tr) = self.translator.clone() else {
            self.push(Entry::Tap { dir: TapDir::Out, msg: tap });
            self.send_line(message.to_line());
            return;
        };
        self.push(Entry::Tap { dir: TapDir::Out, msg: tap });
        let outbound = match contained(tr.outbound(&message)).await {
            Ok(outbound) => outbound,
            Err(why) => {
                self.translator_panicked("Claude", &why);
                return self.request_failed(&message);
            }
        };
        match outbound {
            Outbound::Lines(lines) => {
                for l in lines {
                    self.write_claude_line(l);
                }
            }
            // An immediate local answer, as if Claude replied.
            Outbound::Reply(reply) => self.push(Entry::In { msg: reply.to_value() }),
            // Written first, so Claude Code reads them; then answered without it.
            Outbound::LinesThenReply(lines, reply) => {
                for l in lines {
                    self.write_claude_line(l);
                }
                self.push(Entry::In { msg: reply.to_value() });
            }
        }
    }
}
