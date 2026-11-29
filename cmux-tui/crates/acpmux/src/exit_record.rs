//! Exit records: a session's end reaches the session that started it, the way `wait()` hands a
//! child's exit status to its parent (RFD 0177 §5, build 5, in cmuxterm-hq
//! `docs/rfd/0177-kernel-proc-lifecycle.md`).
//!
//! Leo, 2026-11-24: "also try to fix up whateve occured that closed the lanes when they weren't
//! finished? we need to be more persistent somehow when agents die but they have important work".
//! Every close already writes its close record (`close_why.rs`): who closed it, why, and whether
//! its work was done. Before this, that record stayed in the closed chat: a lane closed with an
//! open PR or a goal reached no parent (lane death watch never reads a closed row, and the lane's
//! report link is retired with the close). Now the close also makes an **exit record** and the
//! daemon puts it in the parent's chat once (`hub/exit_notify.rs`). The record holds:
//!
//! - its exit class: `done`, `dropped`, `crashed` (the harness ended it) or `killed` (anything
//!   else closed it with its work unfinished);
//! - the close's reason and closer;
//! - what it owned: the pull requests its reports named, its goal, the role addresses it claimed,
//!   its folder;
//! - its checkpoint: the harness transcript id and the command that reads its log;
//! - its death record ([`Death`], RFD 0179 idea 18): the tool call it slept on at the close
//!   (`turn.wchan`) and the host's pressure then, kept in its own log as `mux/death_record`.
//!
//! A parent that is closed passes the record up to its own parent, the way an orphan reparents
//! (at most [`MAX_HOPS`]). This module is the pure part: no hub, no clock.

use crate::close_why::CloseRecord;
use crate::protocol::session::Wchan;
use crate::store::SessionMeta;
use serde::Serialize;

/// The provenance kind of the notice (`hub/queue_origin.rs` lists it as acpmux's own).
pub const KIND: &str = "exit_record";

/// Parents walked up past closed ones at most.
pub const MAX_HOPS: usize = 8;

/// The tags that name who started a session, first found wins (`lane_death_watch.rs` reads the
/// same ones from a peer's row).
pub const PARENT_TAGS: [&str; 3] =
    ["mux.parent", crate::meta_fields::SPAWNED_BY_TAG, "lane.reportsTo"];

/// Whether exit records are delivered (`ACPMUX_EXIT_RECORDS=0` turns it off).
pub fn enabled() -> bool {
    std::env::var("ACPMUX_EXIT_RECORDS").map_or(true, |v| v.trim() != "0")
}

/// How a session ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ExitClass {
    /// Its closer said its work was done.
    Done,
    /// Closed with nothing anyone waits on.
    Dropped,
    /// Its harness ended and took the chat with it, work unfinished.
    Crashed,
    /// Something else closed it with its work unfinished.
    Killed,
}

impl ExitClass {
    pub fn of(close: &CloseRecord) -> Self {
        match close.outcome.as_str() {
            "done" => Self::Done,
            "dropped" => Self::Dropped,
            _ if close.actor.kind == "harness_exit" => Self::Crashed,
            _ => Self::Killed,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Done => "done",
            Self::Dropped => "dropped",
            Self::Crashed => "crashed",
            Self::Killed => "killed",
        }
    }
}

/// What a session owned when it ended.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Owned {
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub prs: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub goal: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub roles: Vec<String>,
    pub folder: String,
}

impl Owned {
    /// Whether it owned anything someone has to pick up (its folder alone is not).
    pub fn any(&self) -> bool {
        !self.prs.is_empty() || self.goal.is_some() || !self.roles.is_empty()
    }
}

/// What a session was doing and how its host stood when it ended: its death record (RFD 0179
/// idea 18, kdump and pstore adapted). No memory image (the transcript is that, and it survives);
/// its `/proc` row as of the close, kept. Read before the close kills its agent, which may end
/// the turn (`turns/close.rs`); the host is read after, off the close (`Hub::exit_record_soon`).
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Death {
    /// Whether a turn ran when it closed.
    pub in_turn: bool,
    /// Its turn's oldest tool call in flight (`turn.wchan`, idea 12); None with none in flight.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wchan: Option<Wchan>,
    /// How many tool calls its turn had in flight.
    #[serde(skip_serializing_if = "is_zero")]
    pub calls_in_flight: usize,
    /// The host's pressure as `daemon status` reports it (`host_pressure::Meter`); None before
    /// its first sample.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<HostAt>,
}

fn is_zero(n: &usize) -> bool {
    *n == 0
}

/// The host's pressure at a death: the fields of the meter's verdict a cause needs.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostAt {
    /// `normal`, `warn`, `critical` or `unknown`.
    pub pressure: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub load1: Option<f64>,
    pub cores: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub available_ram_fraction: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub swap_mb_per_min: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cpu_busy_pct: Option<f64>,
    /// Why it was over budget, one phrase each; empty within it.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub over: Vec<String>,
}

impl HostAt {
    pub fn of(v: &crate::host_pressure::Verdict) -> Self {
        Self {
            pressure: v.pressure.to_owned(),
            load1: v.load1,
            cores: v.cores,
            available_ram_fraction: v.available_ram_fraction,
            swap_mb_per_min: v.swap_mb_per_min,
            cpu_busy_pct: v.cpu_busy_pct,
            over: v.over.clone(),
        }
    }
}

impl Death {
    /// One sentence for the parent, or empty when it knows nothing: what the session slept on
    /// at `closed_at` and how the host stood.
    pub fn words(&self, closed_at: u64) -> String {
        let mut out = String::new();
        if let Some(w) = &self.wchan {
            let title = w.title.as_deref().map_or_else(
                || "an untitled tool call".to_owned(),
                |t| format!("`{}`", cut(t, 120)),
            );
            let age = closed_at.saturating_sub(w.started_at);
            out.push_str(&format!(" It died in {title}, {} in", span(age)));
            match w.bound_ms {
                Some(b) if age > b => out.push_str(&format!(", past its {} bound", span(b))),
                Some(b) => out.push_str(&format!(" of its {} bound", span(b))),
                None => out.push_str(", no bound declared"),
            }
            if self.calls_in_flight > 1 {
                out.push_str(&format!(" ({} calls in flight)", self.calls_in_flight));
            }
            out.push('.');
        } else if self.in_turn {
            out.push_str(" It died mid-turn with no tool call in flight.");
        }
        if let Some(h) = &self.host {
            out.push_str(&format!(" Host: {}", h.pressure));
            if let Some(l) = h.load1 {
                out.push_str(&format!(", load {l:.1} on {} cores", h.cores));
            }
            if let Some(r) = h.available_ram_fraction {
                out.push_str(&format!(", {:.0}% RAM free", r * 100.0));
            }
            if !h.over.is_empty() {
                out.push_str(&format!(" ({})", h.over.join("; ")));
            }
            out.push('.');
        }
        out
    }
}

/// `ms` as people say it: `45s`, `12m`, `3h05m`.
fn span(ms: u64) -> String {
    let s = ms / 1000;
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m", s / 60),
        _ => format!("{}h{:02}m", s / 3600, s % 3600 / 60),
    }
}

/// One session's exit record.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExitRecord {
    pub session: String,
    pub name: String,
    pub class: ExitClass,
    pub close: CloseRecord,
    pub owned: Owned,
    /// The harness transcript id (`claude --resume` / Codex thread), when it had one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transcript: Option<String>,
    pub harness: String,
    /// Its taint letters (`SessionMeta::taint`, RFD 0179 idea 11), sorted; empty for none.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub taint: String,
    /// Its death record: what it slept on and the host's pressure.
    pub death: Death,
}

/// The goal a session holds unfinished: its harness goal not done, else its `goal` tag.
fn open_goal(meta: &SessionMeta) -> Option<String> {
    if let Some(g) = &meta.goal
        && g.status != crate::goal::GoalStatus::Done
    {
        return Some(g.objective.clone());
    }
    meta.tags.get("goal").map(|t| t.value.trim().to_owned()).filter(|s| !s.is_empty())
}

impl ExitRecord {
    /// The record of `meta`'s close; `prs` are the pull requests its lane reports named.
    pub fn new(meta: &SessionMeta, close: CloseRecord, prs: Vec<String>) -> Self {
        Self {
            session: meta.id.clone(),
            name: meta.name.clone(),
            class: ExitClass::of(&close),
            owned: Owned {
                prs,
                goal: open_goal(meta),
                roles: meta.roles.iter().map(|r| r.address.clone()).collect(),
                folder: meta.cwd.display().to_string(),
            },
            close,
            transcript: meta.agent_session_id.clone(),
            harness: meta.harness.clone(),
            taint: meta.taint.keys().map(String::as_str).collect(),
            death: Death::default(),
        }
    }

    /// This record with its death record.
    pub fn with_death(mut self, death: Death) -> Self {
        self.death = death;
        self
    }

    /// The prompt id: the same for every try of this close, so a resend never doubles it.
    pub fn prompt_id(&self) -> String {
        format!("exit-{}-{}", self.session, self.close.closed_at)
    }

    /// The text the parent reads. `via` names the closed sessions it passed through on its way
    /// up, nearest first.
    pub fn text(&self, via: &[String]) -> String {
        let mut out = format!(
            "[exit] `{}`, which {}, ended {}: {} (closed by {}).",
            self.name,
            if via.is_empty() {
                "you started".to_owned()
            } else {
                format!("`{}` started (closed, so it comes to you)", via.join("` < `"))
            },
            self.class.as_str(),
            self.close.reason,
            self.close.actor.kind,
        );
        let o = &self.owned;
        if o.any() {
            let mut owned = vec![];
            if !o.prs.is_empty() {
                owned.push(format!("PRs {}", o.prs.join(", ")));
            }
            if let Some(g) = &o.goal {
                owned.push(format!("goal \"{}\"", cut(g, 160)));
            }
            if !o.roles.is_empty() {
                owned.push(format!("roles {}", o.roles.join(", ")));
            }
            out.push_str(&format!(" It owned: {}; that work is yours now.", owned.join("; ")));
        }
        if !self.taint.is_empty() {
            out.push_str(&format!(" Tainted `{}`: {}.", self.taint, taint_words(&self.taint)));
        }
        out.push_str(&self.death.words(self.close.closed_at));
        out.push_str(&format!(" Folder: `{}`.", o.folder));
        if let Some(t) = &self.transcript {
            out.push_str(&format!(" Checkpoint: {} transcript `{t}`;", self.harness));
        } else {
            out.push_str(" Checkpoint:");
        }
        out.push_str(&format!(" read it with `acpmux session tail {}`.", self.name));
        out
    }
}

/// What each of `letters` (`hub/taint.rs`) means, in a parent's words: "it overrode a guard".
fn taint_words(letters: &str) -> String {
    let words: Vec<&str> = letters
        .chars()
        .map(|c| match c {
            'A' => "it ran an admin merge",
            'O' => "it overrode a guard",
            'R' => "it forced a rerun",
            _ => "it ran something unusual",
        })
        .collect();
    words.join(", ")
}

/// `s` cut to `n` characters, with `…` when cut.
fn cut(s: &str, n: usize) -> String {
    if s.chars().count() <= n {
        return s.to_owned();
    }
    let mut out: String = s.chars().take(n).collect();
    out.push('…');
    out
}

/// The parent `meta`'s tags name, first found wins.
pub fn parent_tag(meta: &SessionMeta) -> Option<String> {
    PARENT_TAGS
        .iter()
        .find_map(|t| meta.tags.get(*t).map(|v| v.value.trim()).filter(|s| !s.is_empty()))
        .map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::close_why::{CloseActor, CloseWhy};
    use serde_json::{Value, json};

    fn meta(tags: Value) -> SessionMeta {
        let mut m: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "s1", "name": "lane-a", "harness": "claude",
            "cwd": "/w/lane-a", "createdAt": 1, "updatedAt": 1, "status": "idle",
            "agentSessionId": "t-1",
        }))
        .unwrap();
        m.tags = serde_json::from_value(tags).unwrap();
        m
    }

    #[test]
    fn the_class_follows_the_outcome_and_the_closer() {
        let lane = meta(json!({"lane.reportsTo": {"value": "coord"}}));
        let class = |why: CloseWhy| ExitClass::of(&CloseRecord::new(why, &lane, 5));
        assert_eq!(class(CloseWhy::by("cli", "x").outcome("done")), ExitClass::Done);
        assert_eq!(class(CloseWhy::by("cli", "x").outcome("dropped")), ExitClass::Dropped);
        assert_eq!(class(CloseWhy::by("harness_exit", "exit 1")), ExitClass::Crashed);
        assert_eq!(class(CloseWhy::by("ttl", "idle")), ExitClass::Killed);
        let plain = meta(json!({}));
        assert_eq!(
            ExitClass::of(&CloseRecord::new(CloseWhy::by("ttl", "idle"), &plain, 5)),
            ExitClass::Dropped
        );
    }

    #[test]
    fn the_record_names_owned_work_and_its_checkpoint() {
        let m =
            meta(json!({"spawnedBy": {"value": "coord"}, "goal": {"value": "ship exit records"}}));
        let close =
            CloseRecord::new(CloseWhy::actor(CloseActor::new("ttl")).outcome("unfinished"), &m, 42);
        let r = ExitRecord::new(&m, close, vec!["https://github.com/o/r/pull/7".into()]);
        assert_eq!(r.prompt_id(), "exit-s1-42");
        assert_eq!(r.class, ExitClass::Killed);
        assert!(r.owned.any());
        let text = r.text(&[]);
        assert_eq!(
            text,
            "[exit] `lane-a`, which you started, ended killed: unrecorded (closed by ttl). It \
owned: PRs https://github.com/o/r/pull/7; goal \"ship exit records\"; that work is yours now. \
Folder: `/w/lane-a`. Checkpoint: claude transcript `t-1`; read it with `acpmux session tail \
lane-a`."
        );
        let up = r.text(&["mid".into(), "coord".into()]);
        assert!(up.contains("which `mid` < `coord` started (closed, so it comes to you)"), "{up}");
        let v = serde_json::to_value(&r).unwrap();
        assert_eq!(v["class"], "killed");
        assert_eq!(v["owned"]["goal"], "ship exit records");
        assert_eq!(v["transcript"], "t-1");
        assert!(v.get("taint").is_none(), "an untainted record has no taint: {v}");
    }

    #[test]
    fn a_tainted_session_s_record_says_so() {
        let mut m = meta(json!({}));
        m.taint = [("O".to_owned(), 3), ("R".to_owned(), 4)].into();
        let close = CloseRecord::new(CloseWhy::by("cli", "x").outcome("done"), &m, 9);
        let r = ExitRecord::new(&m, close, vec![]);
        assert_eq!(r.taint, "OR");
        let text = r.text(&[]);
        assert!(
            text.contains(" Tainted `OR`: it overrode a guard, it forced a rerun. Folder:"),
            "{text}"
        );
        assert_eq!(serde_json::to_value(&r).unwrap()["taint"], "OR");
    }

    #[test]
    fn the_death_record_names_what_it_slept_on_and_the_host() {
        let m = meta(json!({}));
        let close = CloseRecord::new(CloseWhy::by("ttl", "idle"), &m, 20 * 60_000);
        let quiet = ExitRecord::new(&m, close.clone(), vec![]);
        assert_eq!(quiet.death.words(close.closed_at), "", "nothing known, nothing said");
        let v = serde_json::to_value(&quiet).unwrap();
        assert_eq!(v["death"], json!({"inTurn": false}));
        let call = |bound_ms| Wchan {
            tool_call_id: "c1".into(),
            title: Some("cargo test".into()),
            started_at: 5 * 60_000,
            bound_ms,
        };
        let host = HostAt {
            pressure: "critical".into(),
            load1: Some(41.25),
            cores: 8,
            available_ram_fraction: Some(0.04),
            over: vec!["load 41.2 > 16".into()],
            ..HostAt::default()
        };
        let death = Death {
            in_turn: true,
            wchan: Some(call(Some(10 * 60_000))),
            calls_in_flight: 2,
            host: Some(host),
        };
        let r = ExitRecord::new(&m, close.clone(), vec![]).with_death(death);
        let text = r.text(&[]);
        assert!(
            text.contains(
                " It died in `cargo test`, 15m in, past its 10m bound (2 calls in \
flight). Host: critical, load 41.2 on 8 cores, 4% RAM free (load 41.2 > 16). Folder:"
            ),
            "{text}"
        );
        let v = serde_json::to_value(&r).unwrap();
        assert_eq!(v["death"]["wchan"]["title"], "cargo test");
        assert_eq!(v["death"]["callsInFlight"], 2);
        assert_eq!(v["death"]["host"]["pressure"], "critical");
        let within =
            Death { in_turn: true, wchan: Some(call(Some(3_600_000))), ..Death::default() };
        assert_eq!(
            within.words(close.closed_at),
            " It died in `cargo test`, 15m in of its 1h00m bound."
        );
        let unbound = Death { in_turn: true, wchan: Some(call(None)), ..Death::default() };
        assert_eq!(
            unbound.words(close.closed_at),
            " It died in `cargo test`, 15m in, no bound declared."
        );
        let idle_turn = Death { in_turn: true, ..Death::default() };
        assert_eq!(
            idle_turn.words(close.closed_at),
            " It died mid-turn with no tool call in flight."
        );
    }

    #[test]
    fn the_parent_tag_reads_in_order() {
        assert_eq!(parent_tag(&meta(json!({}))), None);
        let m = meta(json!({"lane.reportsTo": {"value": "lead"}, "spawnedBy": {"value": " "}}));
        assert_eq!(parent_tag(&m).as_deref(), Some("lead"));
        let m =
            meta(json!({"lane.reportsTo": {"value": "lead"}, "mux.parent": {"value": "chief"}}));
        assert_eq!(parent_tag(&m).as_deref(), Some("chief"));
    }
}
