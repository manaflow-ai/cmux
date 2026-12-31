//! Emptying a machine (`acpmux machine drain HOST`, `cli/run/host_drain.rs`): what each of its
//! chats needs to leave without losing anything, decided here. Pure, so every class of thing
//! that holds a chat on a machine is judged in tests without a daemon.
//!
//! Leo, 2026-12-01, after a helper could not empty machines whose chats were held by background
//! tasks, scheduled wakes and other chats reporting to them: "i wonder if we can make tooling to
//! help this tho. cuz our cloud product and whatnot may want that kind of thing done". The same
//! question is asked when a machine is serviced, retired, or replaced by a bigger or smaller one.
//!
//! `session rebalance` (`rebalance.rs`) moves only a chat that holds nothing, and says of every
//! other one only that it stays. A drain has to end with the machine empty, so it says of each
//! chat what it holds and what happens to each thing, in four lists:
//!
//! - `carried`: it goes with the chat (its queue, draft and folder by the move itself, a running
//!   turn in a live drain, the waits `rearm.rs` starts again at the destination);
//! - `restarted`: stopped here and started again there from its recorded command;
//! - `waited`: the drain waits for it, with a bound, because it ends by itself (a turn, a task
//!   near its end, a person's answer);
//! - `lost`: it would end with the move. Nothing lands here unless `allow_loss` was asked, and
//!   then by name: a drain never ends a thing it did not name first.
//!
//! What holds a chat, and what a drain does with it:
//!
//! | Held by | Carried when | Otherwise |
//! | --- | --- | --- |
//! | a re-armable wait (`pr_wait`, `ci_wait`) | always (`_acpmux/bg/rearm`) | held when the destination does not re-arm |
//! | a timer (`sleep N` as a task) | [`Carries::sleeps`] | waited for when it ends within the bound, else held |
//! | any other task with a recorded command | `restart_tasks` and [`Carries::restart`] | waited for up to the bound, then held |
//! | work its harness runs (its own shells, subagents) | never: it ends with the process | waited for, then held; `allow_loss` names it lost |
//! | a /loop timer in the agent's process | [`Carries::timers`] | held; `allow_loss` names it lost |
//! | chats that report to it, or the one it reports to | [`Carries::links`] | held; `allow_loss` names the reports lost |
//! | a running turn | a live drain (`--deadline`) takes it between tool calls | waited for |
//! | a person's pending answer, a person's hold | never | waited for, then held |
//!
//! The run's side of a plan (a pass, a move's receipt, the report) is `host_drain_report.rs`.
//!
//! [`CARRIES`] is what this build's drain carries: a class it does not carry yet is said as
//! held, never as carried, so a dry run promises only what a run does.

use crate::rebalance::{self as rb, Target};
use serde_json::{Value, json};
use std::collections::BTreeMap;

/// A plan's and a receipt's schema name.
pub const SCHEMA: &str = "acpmux-host-drain/v1";
/// The plan shape version this build writes and reads.
pub const VERSION: u64 = 1;
/// How long a drain waits for a thing that ends by itself, by default.
pub const WAIT_SECS: u64 = 600;
/// A task command's length in a plan line.
const CUT: usize = 60;

/// How a plan says a chat waits for its running turn: the one wait a move does itself.
const TURN: &str = "its running turn";

/// Which classes this build's drain carries. A class turned on here must be carried by the run
/// (`cli/run/host_drain.rs`), not only planned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Carries {
    /// A `sleep N` task starts again at the destination with the time it has left.
    pub sleeps: bool,
    /// A task with a recorded command is stopped here and started again there.
    pub restart: bool,
    /// A /loop timer of the agent's process is registered again at the destination.
    pub timers: bool,
    /// Report links follow the chat by its session id.
    pub links: bool,
}

impl Carries {
    /// Only what a move itself carries.
    pub const NONE: Carries =
        Carries { sleeps: false, restart: false, timers: false, links: false };
    /// Every class, for the tests of what the plan says once a build carries it.
    #[cfg(test)]
    pub const ALL: Carries = Carries { sleeps: true, restart: true, timers: true, links: true };
}

/// What this build carries.
pub const CARRIES: Carries = Carries::NONE;

/// What the person asked of the drain.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Opts {
    /// A deadline was given: a running turn moves between its tool calls instead of being
    /// waited for.
    pub live: bool,
    /// Tasks with a recorded command may be stopped and started again at the destination.
    pub restart_tasks: bool,
    /// What cannot be carried may end with the move, once named.
    pub allow_loss: bool,
    /// The longest the drain waits for a thing that ends by itself.
    pub wait_ms: u64,
}

impl Default for Opts {
    fn default() -> Self {
        Opts { live: false, restart_tasks: false, allow_loss: false, wait_ms: WAIT_SECS * 1000 }
    }
}

/// Where the chats go.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum To {
    /// Each to a host with room, the most room first.
    Auto,
    /// All to this machine.
    Peer(String),
}

/// What the drain does with one chat.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    /// It moves now.
    Move,
    /// It moves once what it waits for ended; past the bound it stays, named.
    Wait,
    /// It stays, and `held` says why and what would move it.
    Held,
}

impl Verdict {
    pub fn as_str(self) -> &'static str {
        match self {
            Verdict::Move => "move",
            Verdict::Wait => "wait",
            Verdict::Held => "held",
        }
    }
}

/// One chat's part of the plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionPlan {
    pub session_id: String,
    pub name: String,
    pub status: String,
    pub verdict: Verdict,
    /// Where it goes; empty while held or when no machine has room.
    pub target: String,
    pub carried: Vec<String>,
    pub restarted: Vec<String>,
    pub waited: Vec<String>,
    pub lost: Vec<String>,
    /// Why it stays, each reason once.
    pub held: Vec<String>,
    /// The waits a move re-arms at its destination (`bgWaits` rows).
    pub waits: Vec<Value>,
}

impl SessionPlan {
    /// Whether it waits for nothing but its running turn, which `session move --after-turn`
    /// waits for itself.
    pub fn turn_only(&self) -> bool {
        !self.waited.is_empty() && self.waited.iter().all(|w| w.starts_with(TURN))
    }

    pub fn to_json(&self) -> Value {
        json!({
            "sessionId": self.session_id, "name": self.name, "status": self.status,
            "verdict": self.verdict.as_str(), "target": self.target, "carried": self.carried,
            "restarted": self.restarted, "waited": self.waited, "lost": self.lost,
            "held": self.held,
        })
    }
}

/// The whole plan for a machine.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plan {
    pub host: String,
    pub to: To,
    pub live: bool,
    pub sessions: Vec<SessionPlan>,
    /// Closed chats: their history is on this machine only and no move takes it.
    pub closed: usize,
    pub why: String,
}

impl Plan {
    pub fn count(&self, v: Verdict) -> usize {
        self.sessions.iter().filter(|s| s.verdict == v).count()
    }

    pub fn to_json(&self) -> Value {
        json!({
            "schema": SCHEMA, "version": VERSION, "host": self.host,
            "to": match &self.to { To::Auto => "auto", To::Peer(p) => p.as_str() },
            "mode": if self.live { "live" } else { "between-turns" },
            "sessions": self.sessions.iter().map(SessionPlan::to_json).collect::<Vec<_>>(),
            "move": self.count(Verdict::Move), "wait": self.count(Verdict::Wait),
            "held": self.count(Verdict::Held), "closed": self.closed, "why": self.why,
        })
    }

    /// The plan as a person reads it: a line for the machine, then each chat with its lists.
    pub fn lines(&self, acting: bool) -> Vec<String> {
        let mut out = vec![format!("{}: {}", self.host, self.why)];
        for s in &self.sessions {
            let head = match (s.verdict, s.target.is_empty()) {
                (Verdict::Held, _) => "stays".to_owned(),
                (Verdict::Move, false) if acting => format!("moves to {}", s.target),
                (Verdict::Move, false) => format!("would move to {}", s.target),
                (Verdict::Wait, false) => format!("moves to {} after a wait", s.target),
                (_, true) => "has no destination yet".to_owned(),
            };
            out.push(format!("  {} ({}, {}): {head}", s.name, s.session_id, s.status));
            for (label, list) in [
                ("carried", &s.carried),
                ("restarted", &s.restarted),
                ("waited for", &s.waited),
                ("lost", &s.lost),
                ("held by", &s.held),
            ] {
                for item in list {
                    out.push(format!("    {label}: {item}"));
                }
            }
        }
        if self.closed > 0 {
            out.push(format!(
                "  {} closed chat{}: history on this machine only; no move takes it",
                self.closed,
                if self.closed == 1 { "" } else { "s" }
            ));
        }
        out
    }
}

fn text<'a>(row: &'a Value, key: &str) -> &'a str {
    row.get(key).and_then(Value::as_str).unwrap_or("")
}

fn count(row: &Value, key: &str) -> Option<u64> {
    row.get(key).and_then(Value::as_u64)
}

fn truthy(row: &Value, key: &str) -> bool {
    row.get(key).is_some_and(|v| match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_u64() != Some(0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(_) => true,
    })
}

fn cut(text: &str) -> String {
    let line = text.lines().next().unwrap_or_default().trim();
    if line.chars().count() <= CUT {
        return line.to_owned();
    }
    let mut out: String = line.chars().take(CUT - 1).collect();
    out.push('…');
    out
}

/// A duration as a person reads it: `45s`, `12m`, `3h05m`.
pub fn span(ms: u64) -> String {
    let secs = ms / 1000;
    match secs {
        0..=89 => format!("{secs}s"),
        90..=5399 => format!("{}m", secs / 60),
        _ => format!("{}h{:02}m", secs / 3600, secs % 3600 / 60),
    }
}

/// A `sleep` task's whole time in ms, when `command` is one a drain reads as a timer: `sleep N`
/// with an optional `s`, `m`, `h` or `d`, alone or followed by one `echo` of plain words after
/// `;` or `&&`. Anything else a shell would read (a pipe, a `$`, a redirect, a second command) is
/// no timer: the task then counts as a command, which is never started again unasked.
pub fn sleep_ms(command: &str) -> Option<u64> {
    let plain = |s: &str| s.chars().all(|c| c.is_ascii_alphanumeric() || " ._/#:=-".contains(c));
    let command = command.trim();
    let (head, tail) = match command.split_once("&&").or_else(|| command.split_once(';')) {
        Some((h, t)) => (h.trim(), Some(t.trim())),
        None => (command, None),
    };
    if let Some(tail) = tail {
        let words = tail.strip_prefix("echo ")?;
        if !plain(words) {
            return None;
        }
    }
    let mut parts = head.split_whitespace();
    if parts.next() != Some("sleep") {
        return None;
    }
    let n = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let (digits, unit) = match n.char_indices().find(|(_, c)| !c.is_ascii_digit() && *c != '.') {
        Some((i, _)) => n.split_at(i),
        None => (n, "s"),
    };
    let scale = match unit {
        "s" => 1.0,
        "m" => 60.0,
        "h" => 3600.0,
        "d" => 86400.0,
        _ => return None,
    };
    let value: f64 = digits.parse().ok()?;
    (value.is_finite() && value >= 0.0)
        .then_some(crate::clock_text::f64_to_u64_sat(value * scale * 1000.0))
}

/// The names of the open chats in `rows` that report to `row`'s chat: their `lane.reportsTo`
/// tag or their `parent` names its session id.
pub fn reporters(row: &Value, rows: &[Value]) -> Vec<String> {
    let id = text(row, "sessionId");
    if id.is_empty() {
        return Vec::new();
    }
    rows.iter()
        .filter(|r| text(r, "sessionId") != id)
        .filter(|r| !matches!(text(r, "status"), "closed" | "archived") && !truthy(r, "movedTo"))
        .filter(|r| {
            r.pointer("/tags/lane.reportsTo").and_then(Value::as_str) == Some(id)
                || text(r, "parent") == id
        })
        .map(|r| {
            let name = text(r, "name");
            if name.is_empty() { text(r, "sessionId") } else { name }.to_owned()
        })
        .collect()
}

/// Whether the drain has anything to do with `row`: a chat of this machine that is not closed
/// and has not moved away.
pub fn in_scope(row: &Value) -> bool {
    row.get("peer").is_none_or(Value::is_null)
        && !matches!(text(row, "status"), "closed" | "archived" | "")
        && !truthy(row, "movedTo")
        && !rb::is_filler(row)
}

/// One chat's plan, with no destination yet. `interrupts`: its holder's answer to
/// `_acpmux/transfer_interrupts` (`hub/move_interrupts.rs`), when it gave one; `reporters`: the
/// chats that report to it ([`reporters`]).
pub fn session(
    row: &Value,
    interrupts: Option<&Value>,
    reporters: &[String],
    opts: &Opts,
    carries: &Carries,
    now_ms: u64,
) -> SessionPlan {
    let id = text(row, "sessionId").to_owned();
    let name = match text(row, "name") {
        "" => id.clone(),
        n => n.to_owned(),
    };
    let mut p = SessionPlan {
        session_id: id,
        name,
        status: text(row, "status").to_owned(),
        verdict: Verdict::Move,
        target: String::new(),
        carried: vec!["its history and folder".to_owned()],
        restarted: Vec::new(),
        waited: Vec::new(),
        lost: Vec::new(),
        held: Vec::new(),
        waits: Vec::new(),
    };
    let bound = span(opts.wait_ms);
    if truthy(row, "moving") {
        p.waited.push("a move of it that is under way".into());
    }
    if truthy(row, "starting") {
        p.waited.push("its start".into());
    }
    if let Some(n) = count(row, "queued").filter(|n| *n > 0) {
        p.carried.push(format!("{n} queued prompt{}", if n == 1 { "" } else { "s" }));
    }
    if truthy(row, "hasDraft") {
        p.carried.push("its draft".into());
    }
    if truthy(row, "shown") {
        p.carried.push("the clients showing it follow it to its new machine".into());
    }
    // A person's answer first: a turn that waits on one is not a turn the move can take along.
    let asks = count(row, "pendingPermissions").unwrap_or(0) > 0 || truthy(row, "waitingOn");
    let turn = truthy(row, "turn") || matches!(text(row, "status"), "running" | "waiting");
    if asks {
        p.waited.push(format!(
            "a person's answer to its question (up to {bound}; unanswered, it stays)"
        ));
    } else if turn && opts.live {
        p.carried
            .push("its running turn: it stops between two tool calls and goes on there".into());
    } else if turn {
        p.waited.push(format!("{TURN} (up to {bound}; a deadline moves it live)"));
    }
    if truthy(row, "personHold") {
        p.held.push("a person holds it: release the hold to move it".into());
    }
    tasks(&mut p, row, interrupts, opts, carries, now_ms);
    harness_work(&mut p, row, interrupts, opts);
    timers(&mut p, row, opts, carries, now_ms);
    links(&mut p, row, reporters, opts, carries);
    p.verdict = if !p.held.is_empty() {
        Verdict::Held
    } else if !p.waited.is_empty() {
        Verdict::Wait
    } else {
        Verdict::Move
    };
    p
}

/// The daemon's background tasks the chat runs: waits are carried, a timer and a command by
/// what this build carries and what was asked.
fn tasks(
    p: &mut SessionPlan,
    row: &Value,
    interrupts: Option<&Value>,
    opts: &Opts,
    carries: &Carries,
    now_ms: u64,
) {
    let Some(running) = count(row, rb::BG_TASKS) else {
        p.held.push(
            "its background tasks are unknown (its daemon predates session-bg-facts-v1): \
             update that daemon"
                .into(),
        );
        return;
    };
    if running == 0 {
        return;
    }
    let waits: Vec<Value> =
        row.get(rb::BG_WAITS).and_then(Value::as_array).cloned().unwrap_or_default();
    let wait_ids: Vec<&str> =
        waits.iter().filter_map(|w| w.get("id").and_then(Value::as_str)).collect();
    for w in &waits {
        let what = w.get("description").and_then(Value::as_str).filter(|d| !d.trim().is_empty());
        let kind = w.get("kind").and_then(Value::as_str).unwrap_or("wait");
        match crate::rearm::Wait::from_json(w) {
            Ok(wait) if wait.left_ms(now_ms) >= crate::rearm::MIN_LEFT_MS => {
                p.carried.push(format!(
                    "a wait ({}, {} left): started again there with the time it has left",
                    cut(what.unwrap_or(kind)),
                    span(wait.left_ms(now_ms))
                ));
            }
            Ok(_) => p
                .waited
                .push(format!("a wait that ends within a minute ({})", cut(what.unwrap_or(kind)))),
            Err(_) => p.held.push(format!(
                "a wait this acpmux does not re-arm ({}): it ends here first",
                cut(what.unwrap_or(kind))
            )),
        }
    }
    p.waits = waits.clone();
    let listed: Vec<&Value> = interrupts
        .and_then(|i| i.get("backgroundTasks"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|t| !wait_ids.contains(&text(t, "id")))
        .collect();
    let others = usize::try_from(running).unwrap_or(usize::MAX).saturating_sub(waits.len());
    if others > 0 && listed.is_empty() {
        // Its commands could not be read (an old holder, or none asked): never started again.
        p.waited.push(format!(
            "{others} background task{} whose command was not read (up to {}; still running, it stays)",
            if others == 1 { "" } else { "s" },
            span(opts.wait_ms)
        ));
        return;
    }
    for t in listed {
        let command = text(t, "command");
        let label = match t.get("description").and_then(Value::as_str) {
            Some(d) if !d.trim().is_empty() => format!("{} `{}`", cut(d), cut(command)),
            _ => format!("`{}`", cut(command)),
        };
        let ran = now_ms.saturating_sub(count(t, "startedAt").unwrap_or(now_ms));
        if let Some(total) = sleep_ms(command) {
            let left = total.saturating_sub(ran);
            if carries.sleeps {
                p.carried.push(format!(
                    "a timer {label} ({} left): started again there with the time it has left",
                    span(left)
                ));
            } else if left <= opts.wait_ms {
                p.waited.push(format!("a timer {label} that ends in {}", span(left)));
            } else if opts.allow_loss {
                p.lost.push(format!(
                    "a timer {label} ({} left): it rings here, for nobody",
                    span(left)
                ));
            } else {
                p.held.push(format!(
                    "a timer {label} with {} left: a move does not carry it yet",
                    span(left)
                ));
            }
            continue;
        }
        if opts.restart_tasks && carries.restart {
            p.restarted.push(format!(
                "task {label} (running {}): stopped here, started again there in its folder, \
                 its output so far kept",
                span(ran)
            ));
        } else if opts.allow_loss {
            p.lost.push(format!(
                "task {label} (running {}): it runs on here and its end reaches nobody",
                span(ran)
            ));
        } else {
            let after = if carries.restart {
                "still running, it stays unless --restart-tasks starts it again there"
            } else {
                "still running, it stays"
            };
            p.waited.push(format!(
                "task {label} (running {}; up to {}; {after})",
                span(ran),
                span(opts.wait_ms)
            ));
        }
    }
}

/// What the chat's own harness runs below it (its shells, its subagents): it ends with the
/// harness process, so it is waited for, and lost only by name.
fn harness_work(p: &mut SessionPlan, row: &Value, interrupts: Option<&Value>, opts: &Opts) {
    let listed = interrupts
        .and_then(|i| i.get("processes"))
        .and_then(Value::as_array)
        .map(|a| a.iter().map(|x| cut(text(x, "command"))).collect::<Vec<_>>());
    let commands = count(row, "commandsRunning").unwrap_or(0);
    let subagents = count(row, "subagentsRunning").unwrap_or(0);
    let what = match listed {
        Some(list) if !list.is_empty() || subagents > 0 => {
            let mut parts = Vec::new();
            if let Some(first) = list.first() {
                let more = if list.len() > 1 {
                    format!(" and {} more", list.len().saturating_sub(1))
                } else {
                    String::new()
                };
                parts.push(format!(
                    "{} background process{} of its agent (`{first}`{more})",
                    list.len(),
                    if list.len() == 1 { "" } else { "es" }
                ));
            }
            if subagents > 0 {
                parts
                    .push(format!("{subagents} subagent{}", if subagents == 1 { "" } else { "s" }));
            }
            parts.join(" and ")
        }
        Some(_) => return,
        None if commands.saturating_add(subagents) > 0 => {
            let total = commands.saturating_add(subagents);
            format!(
                "{total} thing{} its agent runs in the background",
                if total == 1 { "" } else { "s" }
            )
        }
        // Work below it with no task of the daemon's to explain it: the harness's own.
        None if row.get("workingBelow") == Some(&Value::Bool(true))
            && count(row, rb::BG_TASKS) == Some(0) =>
        {
            "work its agent runs in the background".to_owned()
        }
        None => return,
    };
    if opts.allow_loss {
        p.lost.push(format!("{what}: it ends with its agent's process here"));
    } else {
        p.waited.push(format!(
            "{what} (up to {}; still running, it stays unless --allow-loss)",
            span(opts.wait_ms)
        ));
    }
}

/// The /loop timers the agent's process holds (`goal.timers`, `claude_stdio/loops.rs`).
fn timers(p: &mut SessionPlan, row: &Value, opts: &Opts, carries: &Carries, now_ms: u64) {
    let Some(list) = row.pointer("/goal/timers").and_then(Value::as_array) else { return };
    for t in list {
        let at = t.get("at").and_then(Value::as_u64);
        let recurring = t.get("recurring").and_then(Value::as_bool) == Some(true);
        let what = match (recurring, at) {
            (true, Some(at)) => {
                format!("a repeating /loop timer (next in {})", span(at.saturating_sub(now_ms)))
            }
            (true, None) => "a repeating /loop timer".to_owned(),
            (false, Some(at)) => format!("a /loop wakeup in {}", span(at.saturating_sub(now_ms))),
            (false, None) => "a /loop wakeup".to_owned(),
        };
        let soon = !recurring && at.is_some_and(|at| at.saturating_sub(now_ms) <= opts.wait_ms);
        if carries.timers {
            p.carried.push(format!("{what}: registered again there, due at the same time"));
        } else if soon {
            p.waited.push(format!("{what}: it fires here first"));
        } else if opts.allow_loss {
            p.lost.push(format!("{what}: it lives in its agent's process and ends with it"));
        } else {
            p.held.push(format!(
                "{what}: it lives in its agent's process, and a move does not carry it yet"
            ));
        }
    }
}

/// The report links: the chats that report to this one, and the one it reports to.
fn links(p: &mut SessionPlan, row: &Value, reporters: &[String], opts: &Opts, carries: &Carries) {
    let mut each: Vec<String> = Vec::new();
    if !reporters.is_empty() {
        let shown: Vec<&str> = reporters.iter().take(3).map(String::as_str).collect();
        let more = if reporters.len() > 3 {
            format!(" and {} more", reporters.len().saturating_sub(3))
        } else {
            String::new()
        };
        each.push(format!(
            "{} chat{} report{} to it ({}{more})",
            reporters.len(),
            if reporters.len() == 1 { "" } else { "s" },
            if reporters.len() == 1 { "s" } else { "" },
            shown.join(", ")
        ));
    }
    let parent = row
        .pointer("/tags/lane.reportsTo")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| row.get("parent").and_then(Value::as_str).filter(|s| !s.is_empty()));
    if let Some(parent) = parent {
        each.push(format!("it reports to {parent}"));
    }
    for what in each {
        if carries.links {
            p.carried.push(format!("{what}: the link follows by session id"));
        } else if opts.allow_loss {
            p.lost.push(format!("{what}: those reports stop at the move"));
        } else {
            p.held.push(format!(
                "{what}: a report link ends when either side moves, and a move does not carry it yet"
            ));
        }
    }
}

/// What [`plan`] reads.
#[derive(Clone, Debug)]
pub struct Input<'a> {
    /// The machine to empty.
    pub host: &'a str,
    /// Its session list.
    pub rows: &'a [Value],
    /// Each chat's holder's answer to `_acpmux/transfer_interrupts`, by session id.
    pub interrupts: &'a BTreeMap<String, Value>,
    pub to: To,
    /// The hosts with room (`rebalance::targets`, re-arm marked); read only for [`To::Auto`].
    pub targets: Vec<Target>,
    /// Whether a named peer re-arms waits.
    pub peer_rearms: bool,
    pub opts: Opts,
    pub carries: Carries,
    pub now_ms: u64,
}

/// The plan for a machine: each chat in scope with what it holds, then a destination for every
/// one that leaves.
pub fn plan(input: Input<'_>) -> Plan {
    let Input { host, rows, interrupts, to, mut targets, peer_rearms, opts, carries, now_ms } =
        input;
    let (opts, carries) = (&opts, &carries);
    let mut sessions: Vec<SessionPlan> = Vec::new();
    for row in rows.iter().filter(|r| in_scope(r)) {
        let reporters = reporters(row, rows);
        let asked = interrupts.get(text(row, "sessionId"));
        let mut s = session(row, asked, &reporters, opts, carries, now_ms);
        if s.verdict != Verdict::Held {
            let needs_rearm = !s.waits.is_empty();
            // A chat with no agent process takes no lane where it lands.
            let takes_room = rb::counts_live(row);
            match &to {
                To::Peer(peer) if needs_rearm && !peer_rearms => {
                    s.held.push(format!(
                        "its waits need a destination that re-arms them, and {peer} does not"
                    ));
                }
                To::Peer(peer) => s.target = peer.clone(),
                To::Auto => {
                    let fit = |t: &&mut Target| {
                        (t.rearm || !needs_rearm) && (t.room >= 1.0 || !takes_room)
                    };
                    let any_room = targets.iter().any(|t| t.room >= 1.0);
                    match targets.iter_mut().find(fit) {
                        Some(t) => {
                            if takes_room {
                                t.room -= 1.0;
                            }
                            s.target = t.name.clone();
                        }
                        None if needs_rearm && any_room => s.held.push(
                            "its waits need a destination that re-arms them, and none with room does".into(),
                        ),
                        None => s.held.push(
                            "no machine has room for it: the drain asks for a fresh one, or name one with --to".into(),
                        ),
                    }
                }
            }
            if !s.held.is_empty() {
                s.verdict = Verdict::Held;
            }
        }
        sessions.push(s);
    }
    let closed = rows
        .iter()
        .filter(|r| r.get("peer").is_none_or(Value::is_null))
        .filter(|r| matches!(text(r, "status"), "closed" | "archived"))
        .count();
    let (moves, waits, held) = (
        sessions.iter().filter(|s| s.verdict == Verdict::Move).count(),
        sessions.iter().filter(|s| s.verdict == Verdict::Wait).count(),
        sessions.iter().filter(|s| s.verdict == Verdict::Held).count(),
    );
    let why = if sessions.is_empty() {
        "no chat left to move".to_owned()
    } else {
        format!(
            "{} chat{} to empty: {moves} move now, {waits} after a wait, {held} stay{}",
            sessions.len(),
            if sessions.len() == 1 { "" } else { "s" },
            if held == 0 { "" } else { " (each says what holds it)" }
        )
    };
    Plan { host: host.to_owned(), to, live: opts.live, sessions, closed, why }
}

#[path = "host_drain_report.rs"]
mod report;
pub use report::*;

#[cfg(test)]
#[path = "host_drain_tests.rs"]
mod tests;
