//! Where a new terminal opens in a workspace whose chat runs on a Cloud machine, and how a terminal
//! waits for that machine to wake. Leo, 2026-12-01: "opening up a terminal in that sort of
//! workspace, we want to be able to like open up by default, like a new terminal would be inside
//! that VM ... right-click the new terminal button or whatever it is to be able to make a local
//! terminal."
//!
//! Every way of making a terminal (the strip's +, Ctrl-`, the palette, `cmux tab new-terminal`,
//! the chat header's Terminal) asks [`place`]; the app reads the facts and does what it answers.

use serde::{Deserialize, Serialize};

/// What the app knows when a person or a script asks for a new terminal in a pane.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PlaceFacts {
    /// The person asked for this Mac: the + menu's New Terminal Tab on This Mac, the palette's,
    /// or `cmux tab new-terminal --on-this-mac`.
    pub on_this_mac: bool,
    /// `newTerminal.opensOnChatMachine` (on by default): a Cloud chat's workspace opens its
    /// terminals on the chat's machine.
    pub opens_on_chat_machine: bool,
    /// The pane's own session is this Mac's (false: the pane is in a Cloud machine's workspace,
    /// whose own terminals already run there).
    pub pane_on_this_mac: bool,
    /// The selected tab shows another machine's terminal (an SSH or Cloud terminal tab): its machine.
    pub selected_machine: Option<String>,
    /// The Cloud machine the workspace's chat runs on, when a tab of this Mac shows that chat.
    pub chat_machine: Option<String>,
}

/// Where the new terminal runs.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "place")]
pub enum Place {
    /// On the pane's own session, as a plain new tab.
    Pane,
    /// On `machine`, as a terminal tab of this pane that runs there. `chat` is true when it is the
    /// chat's machine (the terminal starts in the agent's folder).
    Machine { machine: String, chat: bool },
    /// On this Mac, as a terminal tab inside a Cloud machine's workspace.
    ThisMac,
}

/// Where a new terminal in a pane runs.
///
/// - Asked for this Mac: this Mac (the pane's own tab when the pane is this Mac's).
/// - Beside another machine's terminal: that machine, as before (cx-2s5t).
/// - In a workspace of this Mac whose chat runs on a Cloud machine: that machine, unless the
///   setting is off.
/// - With the setting off, a Cloud machine's own workspace opens its terminals on this Mac too.
/// - Else the pane's own session.
pub fn place(facts: &PlaceFacts) -> Place {
    if facts.on_this_mac {
        return if facts.pane_on_this_mac { Place::Pane } else { Place::ThisMac };
    }
    if let Some(machine) = facts.selected_machine.as_deref().filter(|id| !id.is_empty()) {
        return Place::Machine { machine: machine.to_owned(), chat: false };
    }
    if !facts.opens_on_chat_machine {
        return if facts.pane_on_this_mac { Place::Pane } else { Place::ThisMac };
    }
    match facts.chat_machine.as_deref().filter(|id| !id.is_empty()) {
        Some(machine) if facts.pane_on_this_mac => {
            Place::Machine { machine: machine.to_owned(), chat: true }
        }
        _ => Place::Pane,
    }
}

/// What a terminal waiting on a Cloud machine sees on each change.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WakeFacts {
    /// The machine's daemon is connected, its tree is loaded and it named its session: it answers.
    pub answers: bool,
    /// The machine is paused (idle auto-pause or a person's pause).
    pub paused: bool,
    /// A resume or a connect is under way.
    pub waking: bool,
    /// The link to the machine ended and refuses a retry (signed out, deleted, no access).
    pub refused: bool,
    /// The machine is gone from the list.
    pub gone: bool,
    /// Milliseconds since the terminal asked.
    pub elapsed_ms: u64,
}

/// What the waiting terminal does next.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "step")]
pub enum WakeStep {
    /// The machine answers: open the terminal now.
    Open,
    /// Resume the paused machine, then wait (says "Waking <machine>").
    Resume,
    /// Connect to the running machine, then wait (says "Waking <machine>").
    Connect,
    /// Keep waiting: a resume or connect is under way.
    Wait,
    /// Stop and say why.
    GiveUp { reason: WakeRefusal },
}

/// Why a terminal stopped waiting.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum WakeRefusal {
    /// The machine is gone.
    Gone,
    /// The machine refuses this Mac (signed out, no access).
    Refused,
    /// The machine did not answer within [`WAKE_DEADLINE_MS`].
    TimedOut,
}

/// How long a terminal waits for a waking machine to answer. A resume answers "running" before
/// its daemon does (the first-time walk-through, 2026-12-01: "running" while exec timed out for
/// three minutes), so the wait is on the daemon's own answer, not on the machine's status.
pub const WAKE_DEADLINE_MS: u64 = 240_000;

/// One step of a terminal's wait for its Cloud machine.
pub fn wake_step(facts: WakeFacts) -> WakeStep {
    if facts.answers {
        return WakeStep::Open;
    }
    if facts.gone {
        return WakeStep::GiveUp { reason: WakeRefusal::Gone };
    }
    if facts.refused {
        return WakeStep::GiveUp { reason: WakeRefusal::Refused };
    }
    if facts.elapsed_ms >= WAKE_DEADLINE_MS {
        return WakeStep::GiveUp { reason: WakeRefusal::TimedOut };
    }
    if facts.waking {
        return WakeStep::Wait;
    }
    if facts.paused { WakeStep::Resume } else { WakeStep::Connect }
}

#[cfg(test)]
#[path = "new_terminal_tests.rs"]
mod tests;
