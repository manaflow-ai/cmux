//! Where a chat runs, and who may move it: Local, Cloud or AutoCloud, at any point
//! (`_acpmux/chat_move`, `acpmux session place`, `cmux chat move --on`, the agent's `move_chat`).
//!
//! Leo, 2026-11-25: "cli stuff/agents being able to toggle to and from and whatever autocloud and
//! such".
//!
//! The three places are the three states Auto mode already has (`auto_session/`), so a move is
//! one `_acpmux/auto_session/set`: the store's epoch-fenced handoff (RFD 0025's move), never a
//! second one.
//!
//! | place | `autoSession` row | set |
//! | --- | --- | --- |
//! | local | `auto: false` | `{mode: "local"}` |
//! | auto (AutoCloud) | `auto: true, keepInCloud: false` | `{mode: "auto"}` |
//! | cloud | `auto: true, keepInCloud: true` | `{mode: "cloud"}` |
//!
//! The set is by `mode` (`auto_session/surface.rs`), which also moves the chat: `cloud` takes
//! it to the Cloud machine now, and `local` brings a chat the Cloud has home before Auto goes
//! off. The set's `auto` and `keepInCloud` are the row the chat ends in.
//!
//! Who may ask ([`consent`]):
//!
//! - The person (the app's pane, a proven connection, their own terminal): any move.
//! - A chat's own agent, for its own chat only: off the Mac (to `auto` or `cloud`, or between the
//!   two) only while the person's `cloud.autoCloud` setting is on, since that setting is their
//!   standing yes to the Cloud running their chats. Back to `local` too ("to and from"): only a
//!   chat with Auto on is anywhere else, and Auto's own return already brings the Cloud's work
//!   into the Mac's folder. A move the agent may not make on its own is asked of the person
//!   ([`MoveAsks`]): the app shows the ask in the chat (a card, or a notification when no tab
//!   shows the chat), the call answers `asked` with the ask's id ("asked; approve in cmux (ask
//!   ID)", or waits for the answer with `wait`), and only the person's Move makes it. Leo,
//!   2026-12-03: "but i didnt see an approval dialogue".
//! - On a Cloud machine, the person's `cloud.autoCloud` setting is theirs to read on the Mac:
//!   a chat there was sent by the person, which is that yes (`Asker::Agent`'s `auto_cloud`). The
//!   machine moves a chat it runs home to the laptop that stands by, where it runs as `auto`
//!   (`cmux chat move --on local` there again makes it this Mac only), or between `cloud` and
//!   `auto` (the store takes `move` and `keep` from the chat's holder).
//! - A connection on the agent's side that names no chat (an agent's shell running `cmux chat
//!   move`): asked of the person, as above.
//! - An agent, for a chat in its own tree, as for its own chat (Leo, on the refusal "an agent may
//!   move only its own chat": "this feels too restrictive"): a chat it created (`acpmux new` from
//!   its shell, its `start_session`), its sub-sessions and forks, and theirs in turn
//!   ([`in_tree_of`]; the daemon's links are each chat's lineage parent, `parentId` and
//!   `createdBy.session`).
//! - Anyone else's agent, for a chat outside its tree: refused, and the refusal names the
//!   person's command for that chat.
//!
//! The agent's half has a kill switch: `CMUX_AGENT_CHAT_MOVE=off` (or `0`, `false`) makes every
//! agent ask go to the person. The person's moves stay.

use std::collections::HashMap;

use serde_json::{Value, json};

/// Why an agent's move of a chat outside its tree is refused ([`in_tree_of`]).
pub const NOT_IN_TREE: &str = "an agent may move only its own chat, a chat it created, or a \
     sub-session or fork in its tree, and this chat is none of those";

/// The most chats [`in_tree_of`] reads: a link loop in a hand-edited store ends here.
pub const TREE_READS: usize = 1024;

/// Whether chat `target` is in the tree of the agent of chat `caller`: `caller` itself, or a chat
/// `caller` made, directly or through chats it made. `makers(id)` names the chats that made chat
/// `id`: the agent that started it (its lineage parent, `createdBy.session`) and the chat it was
/// forked from (`parentId`). A sibling, a parent, or a chat of another tree is not the caller's.
pub fn in_tree_of(caller: &str, target: &str, makers: impl Fn(&str) -> Vec<String>) -> bool {
    if caller == target {
        return true;
    }
    let mut seen = std::collections::HashSet::from([target.to_owned()]);
    let mut next = vec![target.to_owned()];
    let mut reads = 0;
    while let Some(id) = next.pop() {
        reads += 1;
        if reads > TREE_READS {
            return false;
        }
        for up in makers(&id) {
            if up == caller {
                return true;
            }
            if seen.insert(up.clone()) {
                next.push(up);
            }
        }
    }
    false
}

/// The agent's half of moves is on unless this says `off`, `0` or `false`.
pub const AGENT_KILL_SWITCH: &str = "CMUX_AGENT_CHAT_MOVE";

/// Where a chat runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Place {
    /// On this machine, Auto off.
    Local,
    /// In the Cloud, staying there when the Mac comes back (Auto on, `keepInCloud`).
    Cloud,
    /// AutoCloud: here while the Mac is up, in the Cloud while it sleeps (Auto on).
    Auto,
}

impl Place {
    pub const ALL: [Place; 3] = [Place::Local, Place::Cloud, Place::Auto];

    /// `local`, `cloud` or `auto`, and the spellings people use for them.
    pub fn parse(word: &str) -> Option<Self> {
        match word.trim().to_ascii_lowercase().as_str() {
            "local" | "here" | "mac" | "laptop" => Some(Self::Local),
            "cloud" => Some(Self::Cloud),
            "auto" | "autocloud" | "auto-cloud" | "auto_cloud" => Some(Self::Auto),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Cloud => "cloud",
            Self::Auto => "auto",
        }
    }

    /// The place a chat's `autoSession` row says it is in (`AutoRecord::row`): its `mode`, which
    /// reads `local` from the moment a chat is asked home; for a row with no `mode`, the two
    /// fields a mode stands for.
    pub fn of_row(row: &Value) -> Self {
        let mode = row["mode"].as_str();
        if let Some(place) = Self::ALL.into_iter().find(|place| Some(place.as_str()) == mode) {
            return place;
        }
        match (row["auto"].as_bool(), row["keepInCloud"].as_bool()) {
            (Some(true), Some(true)) => Self::Cloud,
            (Some(true), _) => Self::Auto,
            _ => Self::Local,
        }
    }

    /// The `_acpmux/auto_session/set` params that put a chat here: its `mode`, which the set
    /// reads alone, and the row's two fields the mode stands for.
    pub fn set_params(self, session: &str) -> Value {
        let (auto, keep) = match self {
            Self::Local => (false, false),
            Self::Cloud => (true, true),
            Self::Auto => (true, false),
        };
        json!({"sessionId": session, "mode": self.as_str(), "auto": auto, "keepInCloud": keep})
    }
}

/// Who asks for a move.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Asker {
    /// The person.
    Person,
    /// An agent: whether the chat is its own or in its tree ([`in_tree_of`]), the person's
    /// `cloud.autoCloud` setting, and whether the kill switch is off (agent moves on).
    Agent { own_chat: bool, auto_cloud: bool, enabled: bool },
    /// A connection on the agent's side that named no chat (an agent's shell running `cmux chat
    /// move`): the person decides.
    Unnamed,
}

/// What a move ask comes to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Consent {
    /// Already there: nothing to do.
    Already,
    /// Move it.
    Go,
    /// Only the person may: the daemon asks them in the app ([`MoveAsks`]). Why, for the ask.
    NeedsPerson(&'static str),
    /// Never, for this asker.
    Refused(&'static str),
}

/// Whether `asker` may move a chat from `from` to `to` (module docs).
pub fn consent(from: Place, to: Place, asker: Asker) -> Consent {
    match asker {
        Asker::Person => {
            if from == to {
                Consent::Already
            } else {
                Consent::Go
            }
        }
        Asker::Unnamed => {
            if from == to {
                Consent::Already
            } else {
                Consent::NeedsPerson("the move was asked from a shell that names no chat")
            }
        }
        Asker::Agent { own_chat: false, .. } => Consent::Refused(NOT_IN_TREE),
        Asker::Agent { own_chat: true, auto_cloud, enabled } => {
            if from == to {
                Consent::Already
            } else if !enabled {
                Consent::NeedsPerson("agent moves are switched off (CMUX_AGENT_CHAT_MOVE=off)")
            } else if to == Place::Local {
                // Home: the chat has Auto on (it is not local), whose return writes the Cloud's
                // work into the folder anyway.
                Consent::Go
            } else if !auto_cloud {
                Consent::NeedsPerson("AutoCloud is off in the person's settings (cloud.autoCloud)")
            } else {
                Consent::Go
            }
        }
    }
}

/// Whether the agent's half of moves is on: [`AGENT_KILL_SWITCH`] unset or anything but off.
pub fn agent_moves_enabled() -> bool {
    agent_moves_enabled_by(std::env::var(AGENT_KILL_SWITCH).ok().as_deref())
}

pub fn agent_moves_enabled_by(value: Option<&str>) -> bool {
    !matches!(
        value.map(|v| v.trim().to_ascii_lowercase()).as_deref(),
        Some("off" | "0" | "false" | "no")
    )
}

/// The command the person runs to make a move themselves.
pub fn person_command(session: &str, to: Place) -> String {
    format!("cmux chat move {session} --on {}", to.as_str())
}

/// The answer for a move that is already made.
pub fn already(from: Place, to: Place) -> Value {
    json!({"status": "already", "from": from.as_str(), "to": to.as_str()})
}

/// What the CLI prints for an open ask.
pub fn asked_message(id: &str) -> String {
    format!("asked; approve in cmux (ask {id})")
}

/// The answer for a move asked of the person: the ask's id, and the command that makes the move
/// from the person's own terminal instead.
pub fn asked(ask: &MoveAsk) -> Value {
    json!({
        "status": "asked",
        "askId": ask.id,
        "from": ask.from.as_str(),
        "to": ask.to.as_str(),
        "why": ask.why,
        "message": asked_message(&ask.id),
        "command": person_command(&ask.session, ask.to),
    })
}

/// One move asked of the person.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MoveAsk {
    pub id: String,
    pub session: String,
    pub from: Place,
    pub to: Place,
    pub why: &'static str,
    /// What the agent said the move is for, shown on the ask.
    pub reason: String,
}

impl MoveAsk {
    /// The ask as the app reads it (`_acpmux/chat_move/asks` and its notification).
    pub fn to_json(&self) -> Value {
        json!({
            "askId": self.id,
            "sessionId": self.session,
            "from": self.from.as_str(),
            "to": self.to.as_str(),
            "why": self.why,
            "reason": self.reason,
            "message": asked_message(&self.id),
        })
    }
}

/// The person's answer to an ask.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    Approve,
    Decline,
}

/// The open asks, one per chat: asking again for the same place answers the same ask (an agent
/// that retries never stacks cards); asking for another place replaces it.
#[derive(Debug, Default)]
pub struct MoveAsks {
    open: HashMap<String, MoveAsk>,
    next: u64,
}

impl MoveAsks {
    /// Opens an ask for `session` to `to`, or answers the open one for that place. The bool is
    /// whether the ask is new (the app is told only then).
    pub fn raise(
        &mut self,
        session: &str,
        from: Place,
        to: Place,
        why: &'static str,
        reason: &str,
    ) -> (MoveAsk, bool) {
        if let Some(open) = self.open.get(session).filter(|a| a.to == to) {
            return (open.clone(), false);
        }
        self.next += 1;
        let id = format!("mv-{:x}{:x}", std::process::id() & 0xfff, self.next);
        let ask =
            MoveAsk { id, session: session.to_owned(), from, to, why, reason: reason.to_owned() };
        self.open.insert(session.to_owned(), ask.clone());
        (ask, true)
    }

    /// The person answered ask `id`: it closes, and is returned when it was open.
    pub fn answer(&mut self, id: &str) -> Option<MoveAsk> {
        let session = self.open.values().find(|a| a.id == id)?.session.clone();
        self.open.remove(&session)
    }

    /// The open ask for `session`, if any (a move made another way closes it).
    pub fn close_session(&mut self, session: &str) -> Option<MoveAsk> {
        self.open.remove(session)
    }

    pub fn get(&self, id: &str) -> Option<&MoveAsk> {
        self.open.values().find(|a| a.id == id)
    }

    /// Every open ask, oldest first (an app that connects after the ask still shows it).
    pub fn list(&self) -> Vec<MoveAsk> {
        let mut all: Vec<MoveAsk> = self.open.values().cloned().collect();
        all.sort_by(|a, b| a.id.len().cmp(&b.id.len()).then_with(|| a.id.cmp(&b.id)));
        all
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "chat_place_tests.rs"]
mod tests;
