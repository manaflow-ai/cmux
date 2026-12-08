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
//! Who may move a chat: anyone on this machine, the person or any agent, any chat, from the
//! app's pane, the person's terminal or an agent's shell (`cmux chat move ID --on PLACE`). Leo,
//! 2026-12-05: drop the agent chat-move refusal and the ask; he never asked for them, and agents
//! should just run the move. Every move is logged with who asked (the person, or the agent's chat)
//! and its `--reason` (`server/auto_gate.rs`). A remote connection or a peer is never served the
//! move (`auto_gate::request`), and `labs.autoCloud` still keeps AutoCloud off this Mac for
//! everyone.
//!
//! On a Cloud machine the machine moves a chat it runs home to the laptop that stands by, where it
//! runs as `auto` (`cmux chat move --on local` there again makes it this Mac only), or between
//! `cloud` and `auto` (the store takes `move` and `keep` from the chat's holder).

use serde_json::{Value, json};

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

/// The command that makes a move (the person or any agent may run it).
pub fn person_command(session: &str, to: Place) -> String {
    format!("cmux chat move {session} --on {}", to.as_str())
}

/// The answer for a move that is already made.
pub fn already(from: Place, to: Place) -> Value {
    json!({"status": "already", "from": from.as_str(), "to": to.as_str()})
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "chat_place_tests.rs"]
mod tests;
