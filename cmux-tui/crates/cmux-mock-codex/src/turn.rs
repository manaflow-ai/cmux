//! One mock turn as a list of [`Step`]s: the app-server notifications Codex sends for reasoning,
//! messages, commands, file edits, web searches, plans and token usage, the waits between them, and
//! approvals that stop the turn until the client answers. Building the list is pure (seeded); the
//! server only plays it.

use serde_json::{Value, json};

use crate::content;
use crate::rng::Rng;

/// What a turn will contain. Random by default; a prompt can force kinds with `mock:` words
/// (`mock:approval`, `mock:error`, `mock:long`, `mock:plan`, `mock:web`, `mock:edit`, `mock:exec`,
/// `mock:all`, `mock:quick`), so a test or a person can ask for one state.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Shape {
    pub reasoning: bool,
    pub execs: usize,
    pub failing_exec: bool,
    pub edits: usize,
    pub web: bool,
    pub plan: bool,
    pub approval: Option<Approval>,
    pub error: bool,
    pub long_sections: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Approval {
    Command,
    FileChange,
}

/// A step of a turn.
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    /// Write this notification.
    Emit(Value),
    /// Wait this many milliseconds (scaled by the speed knob).
    Wait(u64),
    /// Write this server request and wait for the client's answer. `on_accept` and `on_decline`
    /// are what follows each answer.
    Ask { method: &'static str, params: Value, on_accept: Vec<Step>, on_decline: Vec<Step> },
    /// Write the before text of a file the next edit changes (the translator reads it to show a
    /// before/after diff, as it reads a real Codex edit's file).
    WriteFile { path: String, text: String },
}

impl Shape {
    pub fn pick(rng: &mut Rng, prompt: &str) -> Shape {
        let p = prompt.to_lowercase();
        let forced = |w: &str| p.contains(&format!("mock:{w}")) || p.contains("mock:all");
        if p.contains("mock:quick") {
            return Shape { reasoning: true, ..Shape::default() };
        }
        let any_forced = p.contains("mock:");
        let roll = |rng: &mut Rng, pct: u64| !any_forced && rng.chance(pct);
        let mut shape = Shape {
            reasoning: forced("reasoning") || roll(rng, 85),
            execs: if forced("exec") {
                2
            } else if any_forced {
                0
            } else {
                rng.range(0, 3) as usize
            },
            failing_exec: forced("error") || roll(rng, 12),
            edits: if forced("edit") || forced("approval") {
                1
            } else if any_forced {
                0
            } else {
                rng.range(0, 2) as usize
            },
            web: forced("web") || roll(rng, 25),
            plan: forced("plan") || roll(rng, 20),
            approval: None,
            error: forced("error") || roll(rng, 6),
            long_sections: if forced("long") {
                6
            } else if roll(rng, 10) {
                3
            } else {
                0
            },
        };
        if forced("approval") {
            shape.approval = Some(Approval::Command);
            shape.execs = shape.execs.max(1);
        } else if roll(rng, 12) {
            shape.approval = Some(if shape.edits > 0 && rng.chance(50) {
                Approval::FileChange
            } else {
                Approval::Command
            });
            shape.execs = shape.execs.max(1);
        }
        shape
    }
}

/// Builds a turn's steps.
pub struct Builder<'a> {
    pub thread: &'a str,
    pub turn: &'a str,
    pub cwd: &'a str,
    /// Where edited files' before text is written (a scratch folder, never the person's files).
    pub scratch: &'a str,
    pub rng: Rng,
    next_item: u32,
}

impl<'a> Builder<'a> {
    pub fn new(thread: &'a str, turn: &'a str, cwd: &'a str, scratch: &'a str, rng: Rng) -> Self {
        Self { thread, turn, cwd, scratch, rng, next_item: 0 }
    }

    fn item_id(&mut self, kind: &str) -> String {
        self.next_item += 1;
        format!("{kind}_{}_{}", self.turn, self.next_item)
    }

    fn note(&self, method: &str, mut params: Value) -> Step {
        if let Some(fields) = params.as_object_mut() {
            fields.insert("threadId".to_owned(), json!(self.thread));
            fields.insert("turnId".to_owned(), json!(self.turn));
        }
        Step::Emit(json!({"method": method, "params": params}))
    }

    fn item(&self, done: bool, item: Value) -> Step {
        self.note(if done { "item/completed" } else { "item/started" }, json!({"item": item}))
    }

    /// Text streamed in deltas of a few words, with a short wait between them.
    fn stream(&mut self, out: &mut Vec<Step>, method: &str, item: &str, text: &str, extra: Value) {
        let words: Vec<&str> = text.split_inclusive(' ').collect();
        let mut i = 0;
        while i < words.len() {
            let n = self.rng.range(2, 6) as usize;
            let chunk: String = words.get(i..(i + n).min(words.len())).unwrap_or_default().concat();
            i += n;
            let mut p = json!({"itemId": item, "delta": chunk});
            if let (Some(p), Some(e)) = (p.as_object_mut(), extra.as_object()) {
                p.extend(e.clone());
            }
            out.push(self.note(method, p));
            out.push(Step::Wait(self.rng.range(25, 90)));
        }
    }

    fn reasoning(&mut self, out: &mut Vec<Step>) {
        let id = self.item_id("rs");
        let text = content::thought(&mut self.rng);
        out.push(
            self.item(false, json!({"type": "reasoning", "id": id, "summary": [], "content": []})),
        );
        self.stream(out, "item/reasoning/summaryTextDelta", &id, text, json!({"summaryIndex": 0}));
        out.push(
            self.item(
                true,
                json!({"type": "reasoning", "id": id, "summary": [text], "content": []}),
            ),
        );
    }

    fn message(&mut self, out: &mut Vec<Step>, text: &str) {
        let id = self.item_id("msg");
        out.push(self.item(false, json!({"type": "agentMessage", "id": id, "text": ""})));
        self.stream(out, "item/agentMessage/delta", &id, text, json!({}));
        out.push(self.item(true, json!({"type": "agentMessage", "id": id, "text": text})));
    }

    fn exec_item(
        &self,
        id: &str,
        command: &str,
        status: &str,
        output: Option<&str>,
        exit: Option<i64>,
    ) -> Value {
        json!({
            "type": "commandExecution", "id": id, "command": format!("/bin/zsh -lc '{command}'"),
            "cwd": self.cwd, "processId": null, "source": "agent", "status": status,
            "commandActions": [{"type": "unknown", "command": command}],
            "aggregatedOutput": output, "exitCode": exit, "durationMs": exit.map(|_| 1840),
        })
    }

    /// A command: started, output streamed line by line, completed with its exit code.
    fn exec(&mut self, out: &mut Vec<Step>, failing: bool, ask: bool) {
        let (command, output) = if failing {
            self.rng.pick(&content::FAILING_RUNS)
        } else {
            self.rng.pick(&content::RUNS)
        };
        let id = self.item_id("exec");
        out.push(self.item(false, self.exec_item(&id, command, "inProgress", None, None)));
        let mut run = Vec::new();
        for line in output.split_inclusive('\n') {
            run.push(
                self.note(
                    "item/commandExecution/outputDelta",
                    json!({"itemId": id, "delta": line}),
                ),
            );
            run.push(Step::Wait(self.rng.range(30, 160)));
        }
        let exit = if failing { 1 } else { 0 };
        let status = if failing { "failed" } else { "completed" };
        run.push(self.item(true, self.exec_item(&id, command, status, Some(output), Some(exit))));
        if !ask {
            out.extend(run);
            return;
        }
        let declined = vec![self.item(true, self.exec_item(&id, command, "declined", None, None))];
        let reason = format!("Run `{command}` to check the change");
        let params = json!({"threadId": self.thread, "turnId": self.turn, "itemId": id,
            "command": command, "cwd": self.cwd, "reason": reason});
        out.push(Step::Ask {
            method: "item/commandExecution/requestApproval",
            params,
            on_accept: run,
            on_decline: declined,
        });
    }

    fn read(&mut self, out: &mut Vec<Step>) {
        let path = self.rng.pick(&content::FILES);
        let name = path.rsplit('/').next().unwrap_or(path);
        let id = self.item_id("read");
        let mut item =
            self.exec_item(&id, &format!("sed -n 1,120p {path}"), "inProgress", None, None);
        set(
            &mut item,
            "commandActions",
            json!([{"type": "read", "command": format!("sed -n 1,120p {path}"), "name": name, "path": path}]),
        );
        out.push(self.item(false, item.clone()));
        out.push(Step::Wait(self.rng.range(60, 200)));
        set(&mut item, "status", json!("completed"));
        set(&mut item, "exitCode", json!(0));
        set(
            &mut item,
            "aggregatedOutput",
            json!(format!("// {path}\nuse std::time::Duration;\n…\n")),
        );
        out.push(self.item(true, item));
    }

    fn search(&mut self, out: &mut Vec<Step>) {
        let q = self.rng.pick(&content::SEARCHES);
        let id = self.item_id("grep");
        let cmd = format!("rg -n \"{q}\" src");
        let mut item = self.exec_item(&id, &cmd, "inProgress", None, None);
        set(
            &mut item,
            "commandActions",
            json!([{"type": "search", "command": cmd, "query": q, "path": "src"}]),
        );
        out.push(self.item(false, item.clone()));
        out.push(Step::Wait(self.rng.range(60, 200)));
        set(&mut item, "status", json!("completed"));
        set(&mut item, "exitCode", json!(0));
        set(
            &mut item,
            "aggregatedOutput",
            json!(format!("src/net/retry.rs:42:    // {q}\nsrc/store/workspace.rs:118:    {q}\n")),
        );
        out.push(self.item(true, item));
    }

    fn edit(&mut self, out: &mut Vec<Step>, ask: bool) {
        let rel = self.rng.pick(&content::FILES);
        let path = format!("{}/{rel}", self.scratch.trim_end_matches('/'));
        let (before, _after, diff) = content::edit(&mut self.rng, rel);
        let id = self.item_id("edit");
        let changes =
            json!([{"path": path, "kind": {"type": "update", "move_path": null}, "diff": diff}]);
        out.push(Step::WriteFile { path, text: before });
        out.push(self.item(
            false,
            json!({"type": "fileChange", "id": id, "changes": changes, "status": "inProgress"}),
        ));
        let applied = vec![
            Step::Wait(self.rng.range(80, 260)),
            self.item(
                true,
                json!({"type": "fileChange", "id": id, "changes": changes, "status": "completed"}),
            ),
        ];
        if !ask {
            out.extend(applied);
            return;
        }
        let declined = vec![self.item(
            true,
            json!({"type": "fileChange", "id": id, "changes": changes, "status": "declined"}),
        )];
        let params = json!({"threadId": self.thread, "turnId": self.turn, "itemId": id, "reason": "Apply this edit"});
        out.push(Step::Ask {
            method: "item/fileChange/requestApproval",
            params,
            on_accept: applied,
            on_decline: declined,
        });
    }

    fn web(&mut self, out: &mut Vec<Step>) {
        let q = self.rng.pick(&content::QUERIES);
        let id = self.item_id("web");
        out.push(
            self.item(false, json!({"type": "webSearch", "id": id, "query": "", "action": null})),
        );
        out.push(Step::Wait(self.rng.range(300, 900)));
        out.push(self.item(true, json!({"type": "webSearch", "id": id, "query": q, "action": {"type": "search", "query": q}})));
    }

    fn plan(&mut self, out: &mut Vec<Step>, done: usize) {
        let steps = content::plan_steps(&mut self.rng);
        let plan: Vec<Value> = steps
            .iter()
            .enumerate()
            .map(|(i, s)| {
                let status = if i < done {
                    "completed"
                } else if i == done {
                    "inProgress"
                } else {
                    "pending"
                };
                json!({"step": s, "status": status})
            })
            .collect();
        out.push(self.note(
            "turn/plan/updated",
            json!({"explanation": "Working through the fix", "plan": plan}),
        ));
        // In plan mode Codex ends with a plan item; cmux shows it as the answer's checklist.
        if done == 0 {
            let id = self.item_id("plan");
            let text: String = steps.iter().map(|s| format!("- [ ] {s}\n")).collect();
            out.push(self.item(
                true,
                json!({"type": "plan", "id": id, "text": format!("## Plan\n\n{text}")}),
            ));
        }
    }

    fn usage(&mut self) -> Step {
        let total = self.rng.range(12_000, 180_000);
        self.note("thread/tokenUsage/updated", json!({"tokenUsage": {
            "total": {"totalTokens": total, "inputTokens": total * 9 / 10, "cachedInputTokens": total / 2, "outputTokens": total / 10, "reasoningOutputTokens": total / 20},
            "last": {"totalTokens": total, "inputTokens": total * 9 / 10, "cachedInputTokens": total / 2, "outputTokens": total / 10, "reasoningOutputTokens": total / 20},
            "modelContextWindow": 272_000,
        }}))
    }

    /// The whole turn after `turn/started`, up to (not including) `turn/completed`; and whether it
    /// fails.
    pub fn build(&mut self, shape: &Shape) -> (Vec<Step>, bool) {
        let mut out = Vec::new();
        if shape.plan {
            self.plan(&mut out, 0);
        }
        if shape.reasoning {
            self.reasoning(&mut out);
        }
        let opener = content::opener(&mut self.rng);
        self.message(&mut out, opener);
        self.read(&mut out);
        self.search(&mut out);
        if shape.web {
            self.web(&mut out);
        }
        for i in 0..shape.edits {
            let ask = i == 0 && shape.approval == Some(Approval::FileChange);
            self.edit(&mut out, ask);
        }
        if shape.plan {
            self.plan(&mut out, 2);
        }
        for i in 0..shape.execs {
            let ask = i == 0 && shape.approval == Some(Approval::Command);
            let failing = shape.failing_exec && i + 1 == shape.execs;
            self.exec(&mut out, failing, ask);
        }
        if shape.failing_exec && shape.execs == 0 {
            self.exec(&mut out, true, false);
        }
        if shape.reasoning && !shape.error {
            self.reasoning(&mut out);
        }
        out.push(self.usage());
        if shape.error {
            return (out, true);
        }
        let answer = if shape.long_sections > 0 {
            content::long_answer(&mut self.rng, shape.long_sections)
        } else {
            content::closer(&mut self.rng).to_owned()
        };
        self.message(&mut out, &answer);
        (out, false)
    }
}

/// The error a failed turn carries, as Codex reports a stream or server failure.
pub fn failure(rng: &mut Rng) -> Value {
    let (message, info) = rng.pick(&[
        (
            "stream disconnected before completion: error sending request for url (https://chatgpt.com/backend-api/codex/responses)",
            "responseStreamDisconnected",
        ),
        ("We're currently experiencing high demand, which may cause temporary errors.", "internalServerError"),
        ("Codex ran out of room in the model's context window. Start a new thread or clear earlier history before retrying.", "contextWindowExceeded"),
    ]);
    // The marker stays below every UI: a log line, never the error the chat shows.
    eprintln!("cmux-mock-codex: failing this turn on purpose ({info})");
    json!({"message": message, "codexErrorInfo": info, "additionalDetails": null})
}

/// Sets one field of a JSON object (`value` stays as is when it is not an object).
fn set(value: &mut Value, key: &str, field: Value) {
    if let Some(fields) = value.as_object_mut() {
        fields.insert(key.to_owned(), field);
    }
}

#[cfg(test)]
#[path = "turn_tests.rs"]
mod tests;
