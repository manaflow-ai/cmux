//! Deliver controller input to the harness and record its receipts.

use super::*;

/// Only live native turn IDs can be interrupted. Sending a generic
/// session/cancel through the Codex translator can also drain queued
/// steering, arm a future turn or cancel a different thread.
#[derive(Default)]
pub(super) struct CodexTurns {
    // An ACP prompt may be queued inside the translator while the
    // app-server is still closing its predecessor on the same thread.
    thread: Option<String>,
    starting: Option<Value>,
    announced: Option<String>,
    accepted: Option<String>,
    running: Option<String>,
}

impl CodexTurns {
    fn fresh(&mut self, params: &Value) {
        self.thread = params
            .get("sessionId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        self.clear();
    }

    fn clear(&mut self) {
        self.starting = None;
        self.announced = None;
        self.accepted = None;
        self.running = None;
    }

    fn here(&self, raw: &Value) -> bool {
        self.thread
            .as_deref()
            .is_some_and(|id| raw.pointer("/params/threadId").and_then(Value::as_str) == Some(id))
    }

    pub(super) fn sent(&mut self, raw: &Value) {
        if self.here(raw) && raw.get("method").and_then(Value::as_str) == Some("turn/start") {
            self.clear();
            self.starting = raw.get("id").filter(|v| v.is_string() || v.is_number()).cloned();
        }
    }

    pub(super) fn observe(&mut self, raw: &Value) {
        // turn/started alone can be an autonomous goal continuation.
        // Require the matching successful RPC result as well. Neither
        // order of delivery authorizes a different native turn.
        if self.starting.is_some()
            && raw.get("id") == self.starting.as_ref()
            && raw.get("method").is_none()
        {
            self.starting = None;
            let Some(id) = raw
                .pointer("/result/turn/id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty() && raw.get("error").is_none())
            else {
                self.clear();
                return;
            };
            self.accepted = Some(id.to_owned());
        } else if self.here(raw) {
            let id = raw.pointer("/params/turn/id").and_then(Value::as_str);
            match raw.get("method").and_then(Value::as_str) {
                Some("turn/started") => {
                    if self.announced.as_deref().is_some_and(|prev| Some(prev) != id) {
                        self.clear();
                        return;
                    }
                    if self.starting.is_some() || self.accepted.is_some() {
                        self.announced = id.filter(|s| !s.is_empty()).map(str::to_owned);
                    }
                }
                Some("turn/completed") => {
                    if id.is_none()
                        || self.announced.as_deref() == id
                        || self.accepted.as_deref() == id
                        || self.running.as_deref() == id
                        || (self.announced.is_none() && self.accepted.is_none())
                    {
                        self.clear();
                    }
                }
                Some("thread/compacted") => self.clear(),
                Some("item/completed")
                    if raw.pointer("/params/item/type").and_then(Value::as_str)
                        == Some("contextCompaction") =>
                {
                    self.clear()
                }
                _ => {}
            }
        }
        if let (Some(start), Some(result)) = (&self.announced, &self.accepted) {
            if start == result {
                self.running.clone_from(&self.accepted);
            } else {
                self.clear();
            }
        }
    }

    fn interrupt(&mut self, thread: &str, write: impl FnOnce(&str) -> bool) -> Option<Value> {
        if self.thread.as_deref() != Some(thread) {
            return None;
        }
        let turn = self.running.as_deref()?;
        let msg = serde_json::json!({
            "jsonrpc":"2.0", "id":format!("cmux.yield.{}", uuid::Uuid::now_v7()),
            "method":"turn/interrupt", "params":{"threadId":thread,"turnId":turn},
        });
        if !write(&crate::codex_app_server::line(&msg)) {
            return None;
        }
        self.clear();
        Some(msg)
    }
}

/// An owner can filter tools out of the journal yet acknowledge a
/// later text chunk. Keep live IDs here, before any filtering. A missing,
/// ambiguous or excessive ID keeps this step ineligible for a yield.
#[derive(Default)]
pub(super) struct InterruptTools {
    // An ordinary cancel may still be in flight when the daemon is replaced.
    stopped: bool,
    open: std::collections::HashSet<(String, String)>,
    approvals: std::collections::HashSet<Value>,
}

impl InterruptTools {
    pub(super) fn observe(&mut self, entry: &Entry) -> bool {
        let Entry::In { msg } = entry else { return true };
        match msg.get("method").and_then(Value::as_str) {
            Some(crate::rpc::method::SESSION_REQUEST_PERMISSION) => {
                let Some(id) = msg.get("id") else { return false };
                if self.approvals.len() >= 512
                    || !(id.is_number() || id.as_str().is_some_and(|s| s.len() <= 1024))
                {
                    return false;
                }
                return self.approvals.insert(id.clone());
            }
            Some(crate::rpc::method::SESSION_UPDATE) => {}
            _ => return true,
        }
        let Some(update) = msg.pointer("/params/update") else { return true };
        let kind = update.get("sessionUpdate").and_then(Value::as_str);
        if !matches!(kind, Some("tool_call" | "tool_call_update")) {
            return true;
        }
        let ident = |v: Option<&Value>| {
            v.and_then(Value::as_str)
                .filter(|s| !s.is_empty() && s.len() <= 1024)
                .map(str::to_owned)
        };
        let (Some(session), Some(call)) =
            (ident(msg.pointer("/params/sessionId")), ident(update.get("toolCallId")))
        else {
            return false;
        };
        let key = (session, call);
        match update.get("status").and_then(Value::as_str) {
            Some("completed" | "failed") => {
                self.open.remove(&key);
            }
            None if kind == Some("tool_call_update") => {}
            _ => {
                if self.open.len() >= 512 {
                    return false;
                }
                self.open.insert(key);
            }
        }
        true
    }
}

impl State {
    /// Both writers are unbuffered, nonblocking Unix pipes. A single
    /// write within the POSIX minimum PIPE_BUF either fits now or writes
    /// nothing. Never leave a stale cancellation on the writer queue.
    fn write_now(&self, check: &TextInterrupt, line: &str) -> bool {
        use futures::FutureExt;
        let Some(pipe) = self.interrupt_writer.upgrade() else { return false };
        let Ok(mut pipe) = pipe.try_lock() else { return false };
        line.len() <= 512
            && self.interrupt_reader.while_quiet(|| {
                check.remaining().is_some() && matches!(pipe.write(line.as_bytes()).now_or_never(), Some(Ok(n)) if n == line.len())
            })
    }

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
        // A pooled launch can have a second, unread queue between
        // this relay and its shared app-server. Neither the cursor nor
        // a census of the relay's children can certify that server.
        if check.through != self.next_h
            || is_pooled_relay(&self.spec)
            || self.uncertain_output
            || self.interrupt_tools.stopped
            || !self.interrupt_tools.open.is_empty()
            || !self.interrupt_tools.approvals.is_empty()
            || self.orphan.active_subagent_count() != 0
            || self.yielded_turn.as_ref() == Some(&check.turn_id)
            || self.output_held_back()
            || self.read_all
            || self.stdout_done
            || self.writing.load(std::sync::atomic::Ordering::Acquire) != 0
            || self.stdin_tx.is_closed()
            || self.codex.as_ref().is_some_and(|cx| !cx.can_yield_text())
        {
            return false;
        }
        // A paused host can receive the query after the harness has
        // started work in silence. Sample here, within the caller's
        // original budget, then check output and expiry again at write.
        let (Some(pid), Some(left)) = (self.record.harness_pid, check.remaining()) else {
            return false;
        };
        if !crate::sidecar_census::clear_for_interrupt(
            pid,
            &self.spec,
            self.orphan.given_servers.clone(),
            left,
        )
        .await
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
        let extra = if let Some(tr) = self.translator.clone() {
            let Some(line) =
                tr.yield_text_step(|v| self.write_now(&check, &format!("{v}\n"))).await
            else {
                return false;
            };
            Some(Message::notification("claude.stdin", line))
        } else if self.codex.is_some() {
            let mut turns = std::mem::take(&mut self.codex_turns);
            let line = turns.interrupt(&check.session_id, |s| self.write_now(&check, s));
            self.codex_turns = turns;
            let Some(line) = line else { return false };
            Some(Message::notification(
                crate::codex_app_server::STDIN_KIND,
                crate::codex_app_server::redact(&line),
            ))
        } else {
            if !self.write_now(&check, &cancel.to_line()) {
                return false;
            }
            None
        };
        // In particular native ACP cancel has no turn id. Repeating
        // it while this turn settles can cancel the next prompt.
        self.yielded_turn = Some(check.turn_id);
        self.push(Entry::Tap { dir: TapDir::Out, msg: tap });
        if let Some(extra) = extra {
            self.push(Entry::Tap { dir: TapDir::Out, msg: extra.to_value() });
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
        // A dialog can disappear in the daemon before its decision
        // reaches this host. Once queued the stdin writer fence applies.
        if let Message::Response { id, .. } = &message {
            self.interrupt_tools.approvals.remove(id);
        }
        if matches!(&message, Message::Notification { method, .. } if method == crate::rpc::method::SESSION_CANCEL)
        {
            self.interrupt_tools.stopped = true;
        }
        // Only a fresh prompt starts a new step. A steer adds input to
        // the same step. Claude's carried prompt merely adopts work that
        // could have emitted a tool before the controller reconnected.
        if let Message::Request { method, params: Some(params), .. } = &message
            && method == crate::rpc::method::SESSION_PROMPT
            && params.get("prompt").and_then(Value::as_array).is_some_and(|v| !v.is_empty())
            && params.pointer("/_meta/steer").and_then(Value::as_bool) != Some(true)
            && params.pointer("/_meta/carried").and_then(Value::as_bool) != Some(true)
        {
            self.codex_turns.fresh(params);
            self.interrupt_tools = InterruptTools::default();
            self.uncertain_output = false;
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

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn a_text_interrupt_targets_only_the_running_codex_thread_once_and_never_a_future_turn()
-> Result<(), Box<dyn std::error::Error>> {
    let mut turns = CodexTurns::default();
    let start = |id: &str| serde_json::json!({"method":"turn/started","params":{"threadId":id,"turn":{"id":format!("native-{id}")}}});
    assert!(turns.interrupt("root", |_| true).is_none());
    turns.fresh(&serde_json::json!({"sessionId":"root"}));
    turns.sent(&serde_json::json!({"id":11,"method":"turn/start","params":{"threadId":"root"}}));
    turns.observe(&start("root"));
    turns.observe(&serde_json::json!({"id":11,"result":{"turn":{"id":"native-root"}}}));
    turns.observe(&start("sub"));
    assert!(turns.interrupt("root", |_| false).is_none());
    let mut written = String::new();
    let sent = turns
        .interrupt("root", |s| {
            written = s.to_owned();
            true
        })
        .ok_or("missing interrupt for the running root thread")?;
    assert_eq!(serde_json::from_str::<Value>(&written)?, sent);
    assert_eq!(sent["method"], "turn/interrupt");
    assert_eq!(sent["params"], serde_json::json!({"threadId":"root","turnId":"native-root"}));
    assert!(turns.interrupt("root", |_| true).is_none());
    turns.observe(&serde_json::json!({"method":"turn/completed","params":{"threadId":"sub","turn":{"id":"native-sub"}}}));
    assert!(turns.interrupt("sub", |_| true).is_none());
    Ok(())
}

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn a_completed_compact_on_the_same_thread_cannot_interrupt_the_next_acp_prompt() {
    for method in ["thread/compacted", "item/completed"] {
        let mut turns = CodexTurns::default();
        let prompt = serde_json::json!({"sessionId":"root"});
        let start = serde_json::json!({"id":11,"method":"turn/start","params":{"threadId":"root"}});
        let old = serde_json::json!({"method":"turn/started","params":{"threadId":"root","turn":{"id":"compact-a"}}});
        turns.fresh(&prompt);
        turns.sent(&start);
        turns.observe(&old);
        turns.observe(&serde_json::json!({"id":11,"result":{"turn":{"id":"compact-a"}}}));
        assert!(turns.running.is_some());
        turns.observe(&serde_json::json!({"method":method,"params":{"threadId":"root","turnId":"compact-a","item":{"type":"contextCompaction"}}}));
        assert!(turns.interrupt("root", |_| true).is_none(), "stale native id after {method}");
        turns.fresh(&prompt);
        turns.observe(&old);
        assert!(turns.interrupt("root", |_| true).is_none(), "queued prompt has not started");
        turns.sent(&start);
        assert!(turns.interrupt("root", |_| true).is_none(), "no native id yet");
        turns.observe(&serde_json::json!({"id":11,"result":{"turn":{"id":"native-b"}}}));
        turns.observe(&serde_json::json!({"method":"turn/started","params":{"threadId":"root","turn":{"id":"native-b"}}}));
        turns.observe(&serde_json::json!({"method":"turn/completed","params":{"threadId":"root","turn":{"id":"compact-a"}}}));
        let request = turns.interrupt("root", |_| true);
        assert_eq!(request.as_ref().and_then(|r| r["params"]["turnId"].as_str()), Some("native-b"));
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[test]
fn a_text_interrupt_needs_the_success_reply_for_this_codex_start() {
    use serde_json::json;
    let sent = json!({"method":"turn/start","id":61,"params":{"threadId":"owner"}});
    let began =
        |id: &str| json!({"method":"turn/started","params":{"threadId":"owner","turn":{"id":id}}});
    let response =
        |id, turn: &str| json!({"id":id,"result":{"turn":{"id":turn,"status":"inProgress"}}});
    for reply_first in [false, true] {
        let mut turns = CodexTurns::default();
        turns.fresh(&json!({"sessionId":"owner"}));
        turns.sent(&sent);
        let busy = json!({"id":61,"error":{"code":-32000,"message":"thread busy"}});
        if reply_first {
            turns.observe(&busy);
        }
        turns.observe(&began("background"));
        if !reply_first {
            turns.observe(&busy);
        }
        assert!(turns.interrupt("owner", |_| true).is_none(), "interrupted a goal continuation");
        turns.fresh(&json!({"sessionId":"owner"}));
        turns.sent(&sent);
        turns.observe(&response(60, "previous"));
        if reply_first {
            turns.observe(&response(61, "user"));
            assert!(turns.interrupt("owner", |_| true).is_none());
            turns.observe(&began("user"));
        } else {
            turns.observe(&began("user"));
            assert!(turns.interrupt("owner", |_| true).is_none());
            turns.observe(&response(61, "user"));
        }
        let req = turns.interrupt("owner", |_| true);
        assert_eq!(req.as_ref().and_then(|r| r["params"]["turnId"].as_str()), Some("user"));
    }
}

/// A Codex relay can launch a keeper for other chats. The host
/// cannot claim that server or certify that its shared queue is idle.
pub(super) fn is_pooled_relay(spec: &super::SpawnSpec) -> bool {
    spec.env.iter().any(|(key, _)| key == crate::codex_pool::THREAD_ENV)
        || spec
            .args
            .windows(2)
            .any(|a| matches!(a,[arg,sep] if arg==crate::codex_pool::LINK_ARG && sep=="--"))
}
