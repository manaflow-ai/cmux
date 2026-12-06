//! The obligation ledger: every red and every ask the Chief holds gets
//! exactly one owner with a clock (Leo, 2026-12: replace the catch-all
//! coordinators with Chief, "so every red and every ask gets exactly one
//! owner with a clock").
//!
//! A row joins `HostState::obligations` from `cmux chief obligate` (the
//! `obligation` tool on the host socket), from the NOW feed (a red whose
//! owner is a group: "the coordinators", a coordinator fallback, UNOWNED),
//! or from a `spawn` that names a `topic`. A row is held while its owner
//! lives: a subagent (`a12`) while it works, a named lane or a dated hold
//! until its lease. A row nobody holds is due: when it is due and no turn
//! runs, the host starts one turn on an `[overdue] KEY` note. That turn
//! assigns it (a spawn on the topic, a claim naming a live lane, a dated
//! hold) or leaves it due again in [`RETRY`]; after [`MAX_TRIES`] turns it
//! waits quietly for a change (no turn loops). A spawn on a topic whose
//! holder is a live subagent joins that subagent instead of starting one.

use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{Brain, Phase, Source, now_ms};
use crate::state::Obligation;

/// The first word of an overdue turn's note.
pub const OVERDUE_TAG: &str = "[overdue]";

/// A row that turn did not assign is due again this much later.
pub const RETRY: Duration = Duration::from_secs(30 * 60);

/// A running turn moves a due row this much later.
pub const BUSY_WAIT: Duration = Duration::from_secs(120);

/// A claim with no lease named lasts this long.
pub const DEFAULT_LEASE: Duration = Duration::from_secs(4 * 3600);

/// Overdue turns per row before it waits quietly for a change.
pub const MAX_TRIES: u32 = 4;

/// How often a subagent owner is checked for being alive.
pub const OWNER_CHECK: Duration = Duration::from_secs(600);

/// How often the feed runs.
pub const FEED_EVERY: Duration = Duration::from_secs(15 * 60);

/// The longest the feed command runs.
pub const FEED_TIMEOUT: Duration = Duration::from_secs(120);

/// The rows one overdue note names at most.
const NOTE_ROWS: usize = 20;

/// The owner a topic spawn reserves a row under while its session starts.
const STARTING: &str = "(starting)";

/// The sources a row may come from.
pub const SOURCES: [&str; 6] = [
    "now-red",
    "leo-ask",
    "feed-slo",
    "start-failed",
    "manual",
    "spawn",
];

/// One `obligation` call (the model tool, the owner CLI).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ObligationCall {
    /// `list`, `add`, `claim`, `hold`, `done`, `ingest` or `feed`.
    pub action: String,
    pub key: Option<String>,
    pub text: Option<String>,
    pub source: Option<String>,
    pub owner: Option<String>,
    /// `claim`: the lease; `hold`: how long it holds.
    pub minutes: Option<u64>,
    /// `hold`, `done`: why.
    pub why: Option<String>,
    /// `feed`: the command (`off` clears it); `ingest`: the feed's JSON.
    pub command: Option<String>,
    pub json: bool,
}

impl ObligationCall {
    pub fn parse(args: &Value) -> Result<ObligationCall, String> {
        let text = |key: &str| {
            args.get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|t| !t.is_empty())
                .map(str::to_owned)
        };
        let call = ObligationCall {
            action: text("action").unwrap_or_else(|| "list".to_owned()),
            key: text("key"),
            text: text("text"),
            source: text("source"),
            owner: text("owner"),
            minutes: args.get("minutes").and_then(|m| {
                m.as_u64()
                    .or_else(|| m.as_str().and_then(|s| s.trim().parse().ok()))
            }),
            why: text("why"),
            command: text("command").or_else(|| {
                // `ingest` takes the feed's JSON as an object too.
                args.get("feed")
                    .filter(|f| f.is_object())
                    .map(Value::to_string)
            }),
            json: args.get("json").and_then(Value::as_bool).unwrap_or(false),
        };
        let needs = |field: &Option<String>, name: &str| {
            if field.is_none() {
                Err(format!("obligation {}: `{name}` is required", call.action))
            } else {
                Ok(())
            }
        };
        match call.action.as_str() {
            "list" => {}
            "add" => {
                needs(&call.key, "key")?;
                needs(&call.text, "text")?;
                if let Some(source) = &call.source
                    && !SOURCES.contains(&source.as_str())
                {
                    return Err(format!(
                        "obligation add: `source` is one of {}",
                        SOURCES.join(", ")
                    ));
                }
            }
            "claim" => {
                needs(&call.key, "key")?;
                needs(&call.owner, "owner")?;
            }
            "hold" => {
                needs(&call.key, "key")?;
                needs(&call.why, "why")?;
                if call.minutes.is_none_or(|m| m == 0) {
                    return Err("obligation hold: `minutes` must be a positive number".into());
                }
            }
            "done" => needs(&call.key, "key")?,
            "ingest" => needs(&call.command, "feed")?,
            "feed" => {}
            other => {
                return Err(format!(
                    "obligation: unknown action `{other}` (list, add, claim, hold, done, ingest, feed)"
                ));
            }
        }
        Ok(call)
    }

    pub fn to_json(&self) -> Value {
        let mut v = json!({"tool": "obligation", "action": self.action});
        for (name, field) in [
            ("key", &self.key),
            ("text", &self.text),
            ("source", &self.source),
            ("owner", &self.owner),
            ("why", &self.why),
            ("command", &self.command),
        ] {
            if let Some(value) = field {
                v[name] = json!(value);
            }
        }
        if let Some(m) = self.minutes {
            v["minutes"] = json!(m);
        }
        if self.json {
            v["json"] = json!(true);
        }
        v
    }
}

/// One red of the feed (`tools/now status --breakage --json`'s `reds`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FeedRed {
    pub key: String,
    pub what: String,
    pub owner: String,
}

/// The feed's reds; Err when it is not the feed's JSON.
pub fn parse_feed(text: &str) -> Result<Vec<FeedRed>, String> {
    let v: Value =
        serde_json::from_str(text.trim()).map_err(|e| format!("the feed printed no JSON: {e}"))?;
    let reds = v
        .get("reds")
        .and_then(Value::as_array)
        .ok_or("the feed's JSON has no `reds` list")?;
    Ok(reds
        .iter()
        .filter_map(|r| {
            let s = |k: &str| {
                r.get(k)
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_owned()
            };
            let key = s("key");
            (!key.is_empty()).then(|| FeedRed {
                what: s("what"),
                owner: s("owner"),
                key,
            })
        })
        .collect())
}

/// A NOW owner that is a group, a fallback or nobody: the Chief holds it.
pub fn group_owned(owner: &str) -> bool {
    let o = owner.trim().to_ascii_lowercase();
    o.is_empty()
        || o == "unowned"
        || o.starts_with("the coordinators")
        || o.contains("coordinator fallback")
        || o.starts_with("chief")
}

/// What a `spawn` on a topic finds.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TopicHolder {
    /// A live subagent holds it: the spawn joins it.
    Joined(String),
    /// A named lane or a dated hold holds it: nothing starts.
    Held(String),
    /// Nobody: the spawn starts and its first subagent takes the row.
    Open,
}

fn minutes_from(now: u64, at: u64) -> u64 {
    at.saturating_sub(now) / 60_000
}

impl Brain {
    /// The ledger's rows.
    pub fn obligations(&self) -> &[Obligation] {
        &self.state.obligations
    }

    /// Whether `owner` holds its row now.
    fn owner_live(&self, row: &Obligation, now: u64) -> bool {
        if row.hold.is_some() {
            return row.lease_until_ms.is_some_and(|t| t > now);
        }
        let Some(owner) = row.owner.as_deref() else {
            return false;
        };
        if let Some((_, sub)) = self.state.sub(owner) {
            return sub.still_works() && !sub.cancelled;
        }
        row.lease_until_ms.is_some_and(|t| t > now)
    }

    /// Adds `key` (or refreshes its text); a new or unheld row is due now.
    fn obligate(&mut self, key: &str, source: &str, text: &str, now: u64) -> bool {
        if let Some(row) = self.state.obligations.iter_mut().find(|r| r.key == key) {
            if row.text != text && !text.is_empty() {
                row.text = text.to_owned();
            }
            return false;
        }
        self.state.obligations.push(Obligation {
            key: key.to_owned(),
            source: source.to_owned(),
            text: text.to_owned(),
            due_ms: now,
            since_ms: now,
            ..Obligation::default()
        });
        true
    }

    /// `key` is held by `owner` until `until` (None: while the subagent works).
    fn claim(
        &mut self,
        key: &str,
        owner: &str,
        until: Option<u64>,
        now: u64,
    ) -> Result<(), String> {
        let row = self
            .state
            .obligations
            .iter_mut()
            .find(|r| r.key == key)
            .ok_or_else(|| format!("no obligation `{key}`"))?;
        row.owner = Some(owner.to_owned());
        row.lease_until_ms = until;
        row.hold = None;
        row.tries = 0;
        row.due_ms = now;
        Ok(())
    }

    /// The `obligation` tool and the owner CLI.
    pub(super) fn obligation(
        &mut self,
        call: super::obligations::ObligationCall,
    ) -> Result<String, String> {
        self.obligation_at(call, now_ms())
    }

    pub fn obligation_at(&mut self, call: ObligationCall, now: u64) -> Result<String, String> {
        let key = call.key.clone().unwrap_or_default();
        let answer = match call.action.as_str() {
            "list" => return Ok(self.obligation_list(now, call.json)),
            "add" => {
                let source = call.source.as_deref().unwrap_or("manual");
                let text = call.text.as_deref().unwrap_or("");
                if self.obligate(&key, source, text, now) {
                    format!("obligation {key} added; it is due now with no owner")
                } else {
                    format!("obligation {key} is already in the ledger")
                }
            }
            "claim" => {
                let owner = call.owner.clone().unwrap_or_default();
                let sub = self.state.sub(&owner).is_some();
                let until = if sub {
                    None
                } else {
                    let lease = call
                        .minutes
                        .map_or(DEFAULT_LEASE, |m| Duration::from_secs(m * 60));
                    Some(now + lease.as_millis() as u64)
                };
                self.claim(&key, &owner, until, now)?;
                match until {
                    Some(t) => format!(
                        "{key} is {owner}'s until {} ({} min); it is due again then unless claimed again",
                        stamp(t),
                        minutes_from(now, t)
                    ),
                    None => format!("{key} is {owner}'s while it works"),
                }
            }
            "hold" => {
                let minutes = call.minutes.unwrap_or(0);
                let until = now + minutes * 60_000;
                let row = self
                    .state
                    .obligations
                    .iter_mut()
                    .find(|r| r.key == key)
                    .ok_or_else(|| format!("no obligation `{key}`"))?;
                row.hold = call.why.clone();
                row.owner = None;
                row.lease_until_ms = Some(until);
                row.tries = 0;
                format!(
                    "{key} is held until {}: {}",
                    stamp(until),
                    call.why.unwrap_or_default()
                )
            }
            "done" => {
                let before = self.state.obligations.len();
                self.state.obligations.retain(|r| r.key != key);
                if before == self.state.obligations.len() {
                    return Err(format!("no obligation `{key}`"));
                }
                format!("{key} is done and left the ledger")
            }
            "ingest" => {
                let reds = parse_feed(call.command.as_deref().unwrap_or(""))?;
                let (added, closed) = self.ingest_reds(&reds, now);
                format!(
                    "ingested {} reds: {added} added, {closed} closed",
                    reds.len()
                )
            }
            "feed" => match call.command.as_deref() {
                None => {
                    return Ok(match self.feed_command() {
                        Some(c) => format!(
                            "the feed runs `{c}` every {} min",
                            FEED_EVERY.as_secs() / 60
                        ),
                        None => "no feed".to_owned(),
                    });
                }
                Some("off") => {
                    self.state.obligation_feed = None;
                    "the feed is off".to_owned()
                }
                Some(command) => {
                    self.state.obligation_feed = Some(command.to_owned());
                    self.obligation_feed_at = Some(now);
                    format!(
                        "the feed runs `{command}` now and every {} min",
                        FEED_EVERY.as_secs() / 60
                    )
                }
            },
            other => return Err(format!("obligation: unknown action `{other}`")),
        };
        self.save();
        Ok(answer)
    }

    /// The ledger, one row a line (or a JSON array).
    fn obligation_list(&self, now: u64, as_json: bool) -> String {
        let rows = &self.state.obligations;
        if as_json {
            let list: Vec<Value> = rows
                .iter()
                .map(|r| {
                    json!({
                        "key": r.key,
                        "source": r.source,
                        "text": r.text,
                        "owner": r.owner,
                        "lease_until_ms": r.lease_until_ms,
                        "hold": r.hold,
                        "due_ms": r.due_ms,
                        "since_ms": r.since_ms,
                        "tries": r.tries,
                        "held": self.owner_live(r, now),
                    })
                })
                .collect();
            return Value::Array(list).to_string();
        }
        if rows.is_empty() {
            return "no obligations".to_owned();
        }
        rows.iter()
            .map(|r| {
                let who = if let Some(why) = &r.hold {
                    format!(
                        "held until {} ({why})",
                        r.lease_until_ms.map(stamp).unwrap_or_default()
                    )
                } else {
                    match (&r.owner, self.owner_live(r, now)) {
                        (Some(o), true) => match r.lease_until_ms {
                            Some(t) => format!("owner {o} until {}", stamp(t)),
                            None => format!("owner {o}"),
                        },
                        (Some(o), false) => format!("NO OWNER ({o} lapsed)"),
                        (None, _) => "NO OWNER".to_owned(),
                    }
                };
                format!("{} [{}] {} — {}", r.key, r.source, who, r.text)
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// One pass of the feed: group-owned reds join; rows of an earlier pass
    /// that are green now, or named to a real owner, leave.
    pub fn ingest_reds(&mut self, reds: &[FeedRed], now: u64) -> (usize, usize) {
        let mut added = 0;
        for red in reds.iter().filter(|r| group_owned(&r.owner)) {
            if self.obligate(&red.key, "now-red", &red.what, now) {
                added += 1;
            }
        }
        let before = self.state.obligations.len();
        self.state.obligations.retain(|row| {
            row.source != "now-red"
                || reds
                    .iter()
                    .any(|r| r.key == row.key && group_owned(&r.owner))
        });
        let closed = before - self.state.obligations.len();
        if added + closed > 0 {
            (self.log)(&format!("obligations: {added} reds joined, {closed} left"));
        }
        self.save();
        (added, closed)
    }

    /// Subagent `id` ended its run: rows it held for its spawn close; any
    /// other row it held is due again soon unless it goes on.
    pub(super) fn obligation_owner_finished(&mut self, id: &str) {
        let now = now_ms();
        let works = self.state.sub(id).is_some_and(|(_, s)| s.still_works());
        if works {
            return;
        }
        let mut changed = false;
        self.state.obligations.retain(|r| {
            let closes = r.owner.as_deref() == Some(id) && r.source == "spawn";
            changed |= closes;
            !closes
        });
        for row in self.state.obligations.iter_mut() {
            if row.owner.as_deref() == Some(id) {
                row.owner = None;
                row.due_ms = now + OWNER_CHECK.as_millis() as u64;
                changed = true;
            }
        }
        if changed {
            self.save();
        }
    }

    /// The holder a `spawn` on `topic` meets. Open reserves the row for the
    /// spawn while its session starts.
    pub fn obligation_topic(&mut self, topic: &str, task: &str) -> TopicHolder {
        let now = now_ms();
        if let Some(row) = self.state.obligations.iter().find(|r| r.key == topic)
            && self.owner_live(row, now)
        {
            let owner = row.owner.clone().unwrap_or_default();
            if self.state.sub(&owner).is_some() {
                return TopicHolder::Joined(owner);
            }
            if let Some(why) = &row.hold {
                return TopicHolder::Held(format!(
                    "held until {}: {why}",
                    row.lease_until_ms.map(stamp).unwrap_or_default()
                ));
            }
            if owner != STARTING {
                return TopicHolder::Held(format!(
                    "held by {owner} until {}",
                    row.lease_until_ms.map(stamp).unwrap_or_default()
                ));
            }
            return TopicHolder::Held("another spawn on this topic is starting".to_owned());
        }
        let first_line = task
            .lines()
            .next()
            .unwrap_or("")
            .chars()
            .take(200)
            .collect::<String>();
        self.obligate(topic, "spawn", &first_line, now);
        let _ = self.claim(
            topic,
            STARTING,
            Some(now + BUSY_WAIT.as_millis() as u64),
            now,
        );
        self.save();
        TopicHolder::Open
    }

    /// A spawn on `topic` started subagent `id`: it holds the row.
    pub(super) fn obligation_spawned(&mut self, topic: &str, id: &str) {
        let now = now_ms();
        let task = self
            .state
            .sub(id)
            .map(|(_, s)| s.task.clone())
            .unwrap_or_default();
        self.obligate(topic, "spawn", task.lines().next().unwrap_or(""), now);
        let _ = self.claim(topic, id, None, now);
        self.save();
    }

    /// The feed command, if any.
    pub(super) fn feed_command(&self) -> Option<String> {
        self.state
            .obligation_feed
            .clone()
            .or_else(|| std::env::var("CHIEF_OBLIGATION_FEED").ok())
            .map(|c| c.trim().to_owned())
            .filter(|c| !c.is_empty())
    }

    /// When the ledger next needs the host.
    pub(super) fn next_obligation_due(&self) -> Option<Instant> {
        let now = now_ms();
        let rows = self.state.obligations.iter().filter_map(|r| {
            if !self.owner_live(r, now) {
                return (r.tries < MAX_TRIES).then_some(r.due_ms);
            }
            match (&r.owner, r.lease_until_ms) {
                (_, Some(t)) => Some(t),
                (Some(_), None) => Some(now + OWNER_CHECK.as_millis() as u64),
                (None, None) => None,
            }
        });
        let feed = self.feed_command().and(if self.obligation_feed_running {
            None
        } else {
            Some(self.obligation_feed_at.unwrap_or(now))
        });
        let at = rows.chain(feed).min()?;
        Some(Instant::now() + Duration::from_millis(at.saturating_sub(now)))
    }

    /// Runs the feed when it is due, off the brain thread.
    pub fn fire_obligation_feed_at(&mut self, now: u64) {
        let Some(command) = self.feed_command() else {
            return;
        };
        if self.obligation_feed_running || self.obligation_feed_at.is_some_and(|t| t > now) {
            return;
        }
        self.obligation_feed_running = true;
        self.obligation_feed_at = Some(now + FEED_EVERY.as_millis() as u64);
        let tx = self.tx.clone();
        std::thread::spawn(move || {
            let result = run_feed(&command).and_then(|out| parse_feed(&out));
            let _ = tx.send(super::Input::ObligationFeed(result));
        });
    }

    /// The feed's pass came back.
    pub(super) fn obligation_feed_done(&mut self, result: Result<Vec<FeedRed>, String>) {
        self.obligation_feed_running = false;
        match result {
            Ok(reds) => {
                self.ingest_reds(&reds, now_ms());
            }
            Err(e) => (self.log)(&format!("obligation feed failed: {e}")),
        }
    }

    /// Fires the ledger at `now` (ms since the epoch): a row whose owner
    /// died is due again; due rows with no owner start one `[overdue]`
    /// turn, and are due again in [`RETRY`] unless that turn assigns them.
    pub fn fire_obligations_at(&mut self, now: u64) {
        let mut changed = false;
        let live: Vec<bool> = self
            .state
            .obligations
            .iter()
            .map(|r| self.owner_live(r, now))
            .collect();
        for (row, live) in self.state.obligations.iter_mut().zip(&live) {
            if *live || (row.owner.is_none() && row.hold.is_none()) {
                continue;
            }
            // The owner died or its lease or hold lapsed: nobody holds it.
            (self.log)(&format!(
                "obligation {}: {} lapsed; due again",
                row.key,
                row.owner.as_deref().or(row.hold.as_deref()).unwrap_or("")
            ));
            row.owner = None;
            row.hold = None;
            row.lease_until_ms = None;
            row.tries = 0;
            row.due_ms = now;
            changed = true;
        }
        let due = |r: &Obligation| {
            r.owner.is_none() && r.hold.is_none() && r.due_ms <= now && r.tries < MAX_TRIES
        };
        if !self.state.obligations.iter().any(due) {
            if changed {
                self.save();
            }
            return;
        }
        if self.budget_held() {
            let later = now + RETRY.as_millis() as u64;
            for r in self.state.obligations.iter_mut().filter(|r| due(r)) {
                r.due_ms = later;
            }
            self.save();
            (self.log)("obligations wait: the loop guard refuses the Chief's messages");
            return;
        }
        if self.phase != Phase::Idle || self.resume_at.is_some() {
            let later = now + BUSY_WAIT.as_millis() as u64;
            for r in self.state.obligations.iter_mut().filter(|r| due(r)) {
                r.due_ms = later;
            }
            self.save();
            return;
        }
        let retry = now + RETRY.as_millis() as u64;
        let mut named: Vec<Obligation> = Vec::new();
        for r in self.state.obligations.iter_mut().filter(|r| due(r)) {
            r.tries += 1;
            r.due_ms = retry;
            if named.len() < NOTE_ROWS {
                named.push(r.clone());
            }
        }
        let total = self
            .state
            .obligations
            .iter()
            .filter(|r| r.due_ms == retry)
            .count();
        (self.log)(&format!(
            "obligations with no owner: {}; starting one turn",
            named
                .iter()
                .map(|r| r.key.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        ));
        self.queue
            .retain(|q| !(matches!(q.source, Source::Note) && q.text.starts_with(OVERDUE_TAG)));
        self.save();
        self.queue(overdue_note(&named, total), Source::Note);
    }
}

/// The `[overdue]` note: the keys, what each is, and how to assign them.
pub fn overdue_note(rows: &[Obligation], total: usize) -> String {
    let keys = rows
        .iter()
        .map(|r| r.key.as_str())
        .collect::<Vec<_>>()
        .join(" ");
    let mut note = format!(
        "{OVERDUE_TAG} {keys}\nThese obligations have no owner. Give each exactly one owner with a clock now: `spawn` with `topic` set to its key, `obligation` claim naming a live lane with a lease, or `obligation` hold with minutes and why. One you do not assign is due again in 30 minutes.\n"
    );
    for r in rows {
        note.push_str(&format!("- {} [{}]: {}\n", r.key, r.source, r.text));
    }
    if total > rows.len() {
        note.push_str(&format!(
            "({} more; `obligation` list shows them)\n",
            total - rows.len()
        ));
    }
    note
}

/// `at` (ms since the epoch) as local `YYYY-MM-DD HH:MM`.
fn stamp(at: u64) -> String {
    chrono::DateTime::from_timestamp_millis(at as i64)
        .map(|t| {
            t.with_timezone(&chrono::Local)
                .format("%Y-%m-%d %H:%M")
                .to_string()
        })
        .unwrap_or_default()
}

/// Runs the feed command in `sh -c`; its stdout, or why it failed.
fn run_feed(command: &str) -> Result<String, String> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    let mut child = Command::new("/bin/sh")
        .arg("-c")
        .arg(command)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("starting `{command}`: {e}"))?;
    let mut stdout = child.stdout.take().ok_or("no stdout")?;
    let reader = std::thread::spawn(move || {
        let mut out = String::new();
        let _ = stdout.read_to_string(&mut out);
        out
    });
    let began = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if began.elapsed() > FEED_TIMEOUT => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("`{command}` ran past {} s", FEED_TIMEOUT.as_secs()));
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(250)),
            Err(e) => return Err(e.to_string()),
        }
    }
    reader
        .join()
        .map_err(|_| "reading the feed failed".to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn group_owners_are_the_chiefs() {
        assert!(group_owned(
            "the coordinators (cosmic-gray/interim-coord-2) (reason: x; one assigns an owner)"
        ));
        assert!(group_owned("claude-sr2-coord (coordinator fallback)"));
        assert!(group_owned("UNOWNED"));
        assert!(group_owned(""));
        assert!(!group_owned("cmux34/lane-ci-fix"));
    }

    #[test]
    fn feed_parses_now_json() {
        let reds = parse_feed(
            r#"{"at":"x","reds":[{"key":"ci:a","what":"red","owner":"UNOWNED"},{"key":"","what":"skip"}]}"#,
        )
        .unwrap();
        assert_eq!(reds.len(), 1);
        assert_eq!(reds[0].key, "ci:a");
        assert!(parse_feed("not json").is_err());
    }

    #[test]
    fn calls_parse_and_check() {
        let add =
            ObligationCall::parse(&json!({"action": "add", "key": "k", "text": "t"})).unwrap();
        assert_eq!(add.key.as_deref(), Some("k"));
        assert!(ObligationCall::parse(&json!({"action": "add", "key": "k"})).is_err());
        assert!(ObligationCall::parse(&json!({"action": "hold", "key": "k", "why": "w"})).is_err());
        assert!(
            ObligationCall::parse(
                &json!({"action": "add", "key": "k", "text": "t", "source": "x"})
            )
            .is_err()
        );
        let hold = ObligationCall::parse(
            &json!({"action": "hold", "key": "k", "why": "w", "minutes": "30"}),
        )
        .unwrap();
        assert_eq!(hold.minutes, Some(30));
        assert_eq!(ObligationCall::parse(&hold.to_json()).unwrap(), hold);
    }

    #[test]
    fn note_names_every_key() {
        let rows = vec![Obligation {
            key: "ci:a".into(),
            source: "now-red".into(),
            text: "nightly red".into(),
            ..Obligation::default()
        }];
        let note = overdue_note(&rows, 3);
        assert!(note.starts_with("[overdue] ci:a\n"));
        assert!(note.contains("2 more"));
    }
}
