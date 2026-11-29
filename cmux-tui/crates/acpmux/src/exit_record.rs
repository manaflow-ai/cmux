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
//! - its checkpoint: the harness transcript id and the command that reads its log.
//!
//! A parent that is closed passes the record up to its own parent, the way an orphan reparents
//! (at most [`MAX_HOPS`]). This module is the pure part: no hub, no clock.

use crate::close_why::CloseRecord;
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
    /// A goal tag an automatic take set ([`AUTO_TAKE`]), which the session never asked for: it is
    /// named, but it is not work the parent inherits.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_goal: Option<String>,
    pub folder: String,
}

impl Owned {
    /// Whether it owned anything someone has to pick up (its folder alone is not).
    pub fn any(&self) -> bool {
        !self.prs.is_empty() || self.goal.is_some() || !self.roles.is_empty()
    }
}

/// One session's exit record.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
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
}

/// The `goal.via` tag value an automatic goal take writes beside `goal`: the session was handed
/// the goal at the end of its first turn and never took it itself. A session that keeps the goal
/// drops the `goal.via` tag, and the goal is then its own.
pub const AUTO_TAKE: &str = "auto-take";

/// The session's `goal` tag, when set.
fn goal_tag(meta: &SessionMeta) -> Option<String> {
    meta.tags.get("goal").map(|t| t.value.trim().to_owned()).filter(|s| !s.is_empty())
}

/// Whether the `goal` tag came from an automatic take ([`AUTO_TAKE`]).
fn goal_auto_taken(meta: &SessionMeta) -> bool {
    meta.tags.get("goal.via").is_some_and(|t| t.value.trim() == AUTO_TAKE)
}

/// The goal a session holds unfinished: its harness goal not done, else its `goal` tag (unless an
/// automatic take set it).
fn open_goal(meta: &SessionMeta) -> Option<String> {
    if let Some(g) = &meta.goal
        && g.status != crate::goal::GoalStatus::Done
    {
        return Some(g.objective.clone());
    }
    if goal_auto_taken(meta) { None } else { goal_tag(meta) }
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
                auto_goal: if open_goal(meta).is_none() && goal_auto_taken(meta) {
                    goal_tag(meta)
                } else {
                    None
                },
                folder: meta.cwd.display().to_string(),
            },
            close,
            transcript: meta.agent_session_id.clone(),
            harness: meta.harness.clone(),
            taint: meta.taint.keys().map(String::as_str).collect(),
        }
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
        if let Some(g) = &o.auto_goal {
            out.push_str(&format!(
                " It held goal \"{}\" only because an automatic take gave it at its first turn; it \
never took it, so it is not handed to you (its lease lapses).",
                cut(g, 160)
            ));
        }
        if !self.taint.is_empty() {
            out.push_str(&format!(" Tainted `{}`: {}.", self.taint, taint_words(&self.taint)));
        }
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
    fn an_auto_taken_goal_is_named_but_not_handed_to_the_parent() {
        let m = meta(json!({
            "lane.reportsTo": {"value": "coord"},
            "goal": {"value": "infinite-chats"},
            "goal.via": {"value": AUTO_TAKE},
        }));
        let close =
            CloseRecord::new(CloseWhy::actor(CloseActor::new("cli")).outcome("unfinished"), &m, 7);
        let r = ExitRecord::new(&m, close, vec![]);
        assert_eq!(r.owned.goal, None);
        assert_eq!(r.owned.auto_goal.as_deref(), Some("infinite-chats"));
        assert!(!r.owned.any(), "an auto-taken goal alone is nothing to pick up");
        let text = r.text(&[]);
        assert!(!text.contains("yours now"), "{text}");
        assert!(
            text.contains("held goal \"infinite-chats\" only because an automatic take"),
            "{text}"
        );
        assert_eq!(serde_json::to_value(&r).unwrap()["owned"]["autoGoal"], "infinite-chats");

        // Kept (the goal.via tag dropped) or taken by hand: the goal is the session's, and passes up.
        let own = meta(json!({"goal": {"value": "infinite-chats"}}));
        let close = CloseRecord::new(CloseWhy::by("cli", "x").outcome("unfinished"), &own, 8);
        let r = ExitRecord::new(&own, close, vec![]);
        assert_eq!(r.owned.goal.as_deref(), Some("infinite-chats"));
        assert_eq!(r.owned.auto_goal, None);
        assert!(r.text(&[]).contains("that work is yours now"));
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
    fn the_parent_tag_reads_in_order() {
        assert_eq!(parent_tag(&meta(json!({}))), None);
        let m = meta(json!({"lane.reportsTo": {"value": "lead"}, "spawnedBy": {"value": " "}}));
        assert_eq!(parent_tag(&m).as_deref(), Some("lead"));
        let m =
            meta(json!({"lane.reportsTo": {"value": "lead"}, "mux.parent": {"value": "chief"}}));
        assert_eq!(parent_tag(&m).as_deref(), Some("chief"));
    }
}
