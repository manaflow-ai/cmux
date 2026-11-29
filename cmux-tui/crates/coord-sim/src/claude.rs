//! `coord-sim claude`: a stand-in for Claude Code's stream-json stdio (an acpmux `claude-stdio`
//! harness), to measure what a busy Claude session costs the daemon beyond its transcript.
//!
//! The ACP stand-in (`agent.rs`) streams a script's records, but acpmux answers none of the
//! callbacks a real Claude session sends it: every tool call's PreToolUse hooks (the repo-sync
//! readiness check, the policy gate, the session-tool plugin) and PostToolUse hooks run inside the
//! daemon (`claude_stdio/hook_callback.rs`). Leo's Mac read acpmux at 47 % CPU with about 25 live
//! sessions where the ACP stand-ins read 11.8 % (cmux-session-cost-constant p5, 2026-11-29), so
//! this one calls them as Claude Code does.
//!
//!   coord-sim claude [--tool-every-ms 1000] [--turn-ms 20000]   (the daemon appends Claude's own flags)
//!
//! It answers every control request with success, keeps the hooks `initialize` registers, and
//! for each prompt runs a turn of `turn-ms` with one tool call every `tool-every-ms`: the
//! assistant's `tool_use`, each matching PreToolUse callback (awaiting its answer, as Claude does
//! before it runs the tool), the `tool_result`, each matching PostToolUse callback, a streamed text
//! delta, then the turn's `result`. Prompts that arrive during a turn run after it, in order.
use crate::flag_or;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, Write};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// How long one callback may go unanswered before the tool runs anyway (Claude's own timeouts are
/// 10 to 90 s; a stand-in that waited that long would only hide a stall in its numbers).
const CALLBACK_WAIT: Duration = Duration::from_secs(15);

/// The tools a busy session cycles through, with the input fields the hooks read.
const TOOLS: &[&str] = &["Bash", "Read", "Edit", "Grep", "Read", "Bash", "Glob", "Write"];

struct Hook {
    matcher: Option<String>,
    ids: Vec<String>,
}

impl Hook {
    fn matches(&self, tool: &str) -> bool {
        match self.matcher.as_deref() {
            None | Some("*") | Some("") => true,
            Some(m) => m.split('|').any(|t| t == tool),
        }
    }
}

pub fn run(args: &[String]) -> Result<(), String> {
    let every = Duration::from_millis(flag_or(args, "--tool-every-ms", 1000u64)?.max(10));
    let turn = Duration::from_millis(flag_or(args, "--turn-ms", 20_000u64)?);
    let session = format!("sim-claude-{}", std::process::id());
    let cwd = std::env::current_dir().map_err(|e| e.to_string())?.display().to_string();
    let (tx, rx) = mpsc::channel::<Value>();
    // stdin is read on a thread of this scope, which joins it before `run` returns: the reader ends
    // when stdin closes (the daemon went away) or `rx` is dropped, as agent.rs's scope does.
    std::thread::scope(|s| {
        s.spawn(move || {
            for line in std::io::stdin().lock().lines() {
                let Ok(line) = line else { break };
                if let Ok(v) = serde_json::from_str::<Value>(&line)
                    && tx.send(v).is_err()
                {
                    break;
                }
            }
        });
        // A failed write (stdout gone) can leave the reader blocked on a stdin still open: end the
        // process then, as returning from `run` did, rather than wait on that join.
        if let Err(e) = serve(rx, &session, &cwd, every, turn) {
            eprintln!("coord-sim claude: {e}");
            std::process::exit(1);
        }
        Ok(())
    })
}

/// The stand-in's loop: answers control requests and runs turns until stdin closes.
fn serve(
    rx: mpsc::Receiver<Value>,
    session: &str,
    cwd: &str,
    every: Duration,
    turn: Duration,
) -> Result<(), String> {
    let mut out = std::io::stdout().lock();
    let mut s =
        Stand { hooks: HashMap::new(), queued: VecDeque::new(), answers: HashMap::new(), next: 0 };
    loop {
        let msg = match s.queued.pop_front() {
            Some(m) => m,
            None => match rx.recv() {
                Ok(m) => m,
                Err(_) => return Ok(()),
            },
        };
        match msg["type"].as_str() {
            Some("control_request") => s.control(&mut out, &msg, session)?,
            Some("user") => s.turn(&mut out, &rx, session, cwd, every, turn)?,
            _ => {}
        }
    }
}

struct Stand {
    /// Hook event name to its registered entries (`initialize`'s `hooks`).
    hooks: HashMap<String, Vec<Hook>>,
    /// Lines read while a turn waited on callback answers, handled after it.
    queued: VecDeque<Value>,
    /// Callback answers by request id that arrived before their wait.
    answers: HashMap<String, Value>,
    next: u64,
}

fn send(out: &mut impl Write, v: &Value) -> Result<(), String> {
    writeln!(out, "{v}").and_then(|_| out.flush()).map_err(|e| format!("stdout: {e}"))
}

impl Stand {
    fn control(&mut self, out: &mut impl Write, msg: &Value, session: &str) -> Result<(), String> {
        let req = &msg["request"];
        let rid = msg["request_id"].as_str().unwrap_or("");
        if req["subtype"] == "initialize"
            && let Some(hooks) = req["hooks"].as_object()
        {
            for (event, entries) in hooks {
                let list = entries
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|e| Hook {
                        matcher: e["matcher"].as_str().map(String::from),
                        ids: e["hookCallbackIds"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|i| i.as_str().map(String::from))
                            .collect(),
                    })
                    .collect();
                self.hooks.insert(event.clone(), list);
            }
        }
        let response = if req["subtype"] == "initialize" {
            json!({"commands": [], "models": [], "account": {}, "session_id": session})
        } else {
            json!({})
        };
        send(
            out,
            &json!({"type": "control_response",
            "response": {"subtype": "success", "request_id": rid, "response": response}}),
        )
    }

    /// Every callback registered for `event` that matches `tool`, each awaited before the next.
    fn callbacks(
        &mut self,
        out: &mut impl Write,
        rx: &mpsc::Receiver<Value>,
        event: &str,
        tool: &str,
        input: &Value,
        tool_id: &str,
    ) -> Result<(), String> {
        let ids: Vec<String> = self
            .hooks
            .get(event)
            .into_iter()
            .flatten()
            .filter(|h| h.matches(tool))
            .flat_map(|h| h.ids.iter().cloned())
            .collect();
        for id in ids {
            self.next += 1;
            let rid = format!("hook-{}", self.next);
            send(
                out,
                &json!({"type": "control_request", "request_id": rid, "request": {
                "subtype": "hook_callback", "callback_id": id, "tool_use_id": tool_id, "input": input}}),
            )?;
            let deadline = Instant::now() + CALLBACK_WAIT;
            while !self.answers.contains_key(&rid) {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    break;
                }
                match rx.recv_timeout(left) {
                    Ok(m) if m["type"] == "control_response" => {
                        let r = m["response"]["request_id"].as_str().unwrap_or("").to_owned();
                        self.answers.insert(r, m);
                    }
                    Ok(m) => self.queued.push_back(m),
                    Err(mpsc::RecvTimeoutError::Timeout) => break,
                    Err(mpsc::RecvTimeoutError::Disconnected) => return Err("stdin closed".into()),
                }
            }
            self.answers.remove(&rid);
        }
        Ok(())
    }

    fn turn(
        &mut self,
        out: &mut impl Write,
        rx: &mpsc::Receiver<Value>,
        session: &str,
        cwd: &str,
        every: Duration,
        length: Duration,
    ) -> Result<(), String> {
        send(
            out,
            &json!({"type": "system", "subtype": "init", "session_id": session, "model": "sim",
            "permissionMode": "bypassPermissions", "tools": TOOLS, "mcp_servers": [], "cwd": cwd}),
        )?;
        let started = Instant::now();
        let mut i = 0usize;
        while started.elapsed() < length {
            let at = Instant::now();
            // Control requests (an interrupt, a mode change) are answered between tools.
            while let Ok(m) = rx.try_recv() {
                if m["type"] == "control_request" {
                    self.control(out, &m, session)?;
                } else {
                    self.queued.push_back(m);
                }
            }
            let tool = TOOLS[i % TOOLS.len()];
            self.next += 1;
            let tool_id = format!("toolu_sim{:08}", self.next);
            let file = format!("{cwd}/src/file{}.rs", i % 7);
            let tool_input = match tool {
                "Bash" => json!({"command": "cargo check", "description": "Check"}),
                "Grep" => json!({"pattern": "fn main", "path": cwd}),
                "Glob" => json!({"pattern": "src/**/*.rs"}),
                "Edit" => json!({"file_path": file, "old_string": "a", "new_string": "b"}),
                "Write" => json!({"file_path": file, "content": "fn main() {}\n"}),
                _ => json!({"file_path": file}),
            };
            send(
                out,
                &json!({"type": "assistant", "session_id": session, "parent_tool_use_id": null,
                "message": {"id": format!("msg_{tool_id}"), "role": "assistant", "model": "sim",
                    "content": [{"type": "tool_use", "id": tool_id, "name": tool, "input": tool_input}]}}),
            )?;
            let mut hook_input = json!({"session_id": session, "cwd": cwd, "hook_event_name": "PreToolUse",
                "tool_name": tool, "tool_input": tool_input, "tool_use_id": tool_id,
                "permission_mode": "bypassPermissions", "transcript_path": ""});
            self.callbacks(out, rx, "PreToolUse", tool, &hook_input, &tool_id)?;
            let result = "ok\n".repeat(20);
            send(
                out,
                &json!({"type": "user", "session_id": session, "parent_tool_use_id": null,
                "message": {"role": "user", "content": [
                    {"type": "tool_result", "tool_use_id": tool_id, "content": result}]}}),
            )?;
            hook_input["hook_event_name"] = json!("PostToolUse");
            hook_input["tool_response"] = json!({"stdout": result});
            self.callbacks(out, rx, "PostToolUse", tool, &hook_input, &tool_id)?;
            send(
                out,
                &json!({"type": "stream_event", "session_id": session, "event": {
                "type": "content_block_delta", "index": 0,
                "delta": {"type": "text_delta", "text": format!("step {i} done. ")}}}),
            )?;
            i += 1;
            std::thread::sleep(every.saturating_sub(at.elapsed()));
        }
        send(
            out,
            &json!({"type": "result", "subtype": "success", "is_error": false, "session_id": session,
            "result": format!("{i} tool calls"), "num_turns": i, "duration_api_ms": 1,
            "usage": {"input_tokens": 1, "output_tokens": 1}}),
        )
    }
}
