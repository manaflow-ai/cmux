//! Toggle Terminal and Chat on the phone: one tab, two live views of one Claude Code or
//! Codex session (Leo, 2026-11-12: terminal and GUI are two live views of one harness
//! session, instant both ways, mid-turn). A tab opens on its own kind, a terminal on its
//! terminal (Leo, 2026-11-15: "can we not have it instantly drop you into the guinview of the
//! terminal in iOS").
//!
//! The toggle shows only where both faces work. A tab where one face cannot show offers no
//! toggle at all, so no tap ever lands on a face that only says why it cannot show (Leo,
//! 2026-11-17: "bro this is pretty goofy / why is this even a behaviour that happens / just...
//! stop showijg the toggle on gui."). On the phone the toggle is off until the person turns it
//! on in Settings (Leo, 2026-11-17: "the toggle js just so a** rn it needs more baking tiem").
//!
//! The Mac's route decides whether a tab is half of a terminal and chat pair
//! (`cmux-window-rules` `tabs::terminal_chat_toggle`, the one the Mac's
//! `palette.toggleTerminalChat` asks). This module asks that same route and says what it
//! means on the phone, where a pair is one tab with two faces, both kept built:
//! - which faces a tab offers and which one it opens on ([`terminal_chat_faces`]);
//! - what a tap on a face does ([`terminal_chat_swap`]);
//! - which of the Mac's acpmux chats already shows a harness session, so the phone
//!   shows that one instead of asking for another ([`terminal_chat_session`]).
//!
//! Swift only binds: it reads the tab's facts, shows what these answer and sends the
//! acpmux adopt the Mac sends (`session/new` with `_meta.acpmux.adopt {harness,
//! agentSessionId, watch: true}`) when the chat face needs a chat.

use cmux_window_rules::tabs::{self, TerminalChatToggle, ToggleFacts};

/// One face of a terminal and chat pair.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum TabFace {
    Terminal,
    Chat,
}

/// The facts of one tab, as the phone reads them.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TerminalChatFacts {
    /// The person turned Terminal and Chat on in Settings (off by default). Off, no tab
    /// offers the toggle: every tab shows only its own kind.
    pub toggle_on: bool,
    /// A terminal tab: `agent` and `session` are its agent's report (the hook's agent and
    /// `agent_session_id`).
    pub terminal: bool,
    /// An agent chat tab: `agent` is its harness and `session` the harness session its
    /// acpmux chat resumes or watches (acpmux `agentSessionId`), if any.
    pub chat: bool,
    pub agent: Option<String>,
    pub session: Option<String>,
    /// A chat: a terminal tab the phone lists reports `session`.
    pub running: bool,
    /// A terminal: no chat of the Mac shows `session`, and the Mac's acpmux refused to
    /// make a View Only one for the phone (`remote.adopt_refused`: a remote device adopts
    /// no local session). The tab is only a terminal.
    pub chat_refused: bool,
}

/// What a tab offers.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TerminalChatFaces {
    /// The tab offers its page menu's Show Chat / Show Terminal row: both faces work.
    pub offered: bool,
    /// The face the tab opens on when the person chose none: the tab's own kind (a
    /// terminal on its terminal, a chat on its chat).
    pub default_face: TabFace,
    /// Whether each face can show: both on a pair, else only `default_face`.
    pub chat_enabled: bool,
    pub terminal_enabled: bool,
    /// The acpmux harness (`claude` or `codex`) and the harness's session id of the pair.
    pub harness: Option<String>,
    pub session: Option<String>,
}

/// What a tap on face `to` does.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TerminalChatSwap {
    /// Nothing: that face shows already, or the tab offers no toggle.
    Stay,
    /// The tab shows `face`. Both faces stay built, so this is a flag flip with no reload.
    Show { face: TabFace },
    /// A chat's terminal face is the terminal tab running its session: that tab shows, on
    /// its terminal face (the Mac's Toggle reveals that terminal too).
    RevealTerminal { harness: String, session: String },
}

/// One of the Mac's acpmux chats (`_acpmux/sessions`), as far as the pairing needs it.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TerminalChatCandidate {
    /// The acpmux session id.
    pub session_id: String,
    /// Its harness (`claude`, `codex`, a profile of one).
    pub harness: String,
    /// The harness's own session id it resumes or watches (`agentSessionId`).
    pub agent_session_id: Option<String>,
    /// A View Only chat (`watching`): it follows the transcript the terminal writes.
    pub watching: bool,
    /// Its status (`closed` chats are skipped).
    pub status: String,
}

fn route(facts: &TerminalChatFacts) -> TerminalChatToggle {
    tabs::terminal_chat_toggle(&ToggleFacts {
        terminal: facts.terminal,
        chat: facts.chat,
        agent: facts.agent.clone(),
        session: facts.session.clone(),
        running: facts.running,
        // The phone has no `acpmux resume-here`: a chat no terminal runs is only a chat.
        cannot_start_terminal: true,
        ..ToggleFacts::default()
    })
}

/// The faces `facts`' tab offers.
#[uniffi::export]
pub fn terminal_chat_faces(facts: TerminalChatFacts) -> TerminalChatFaces {
    let own = if facts.chat && !facts.terminal { TabFace::Chat } else { TabFace::Terminal };
    let none = TerminalChatFaces {
        offered: false,
        default_face: own,
        chat_enabled: own == TabFace::Chat,
        terminal_enabled: own == TabFace::Terminal,
        harness: None,
        session: None,
    };
    if !facts.toggle_on {
        return none;
    }
    match route(&facts) {
        // Both faces work: the terminal's chat is a View Only chat of its session, a chat's
        // terminal is the live terminal running its session.
        TerminalChatToggle::ToChat { .. } if facts.chat_refused => none,
        TerminalChatToggle::ToChat { harness, session }
        | TerminalChatToggle::ToTerminal { harness, session } => TerminalChatFaces {
            offered: true,
            default_face: own,
            chat_enabled: true,
            terminal_enabled: true,
            harness: Some(harness),
            session: Some(session),
        },
        // One face cannot show here, so the tab is only its own kind: no toggle.
        TerminalChatToggle::NotAgentTab
        | TerminalChatToggle::NoSession
        | TerminalChatToggle::UnsupportedHarness
        | TerminalChatToggle::NoTerminal
        | TerminalChatToggle::ResumeInTerminal { .. }
        | TerminalChatToggle::HandingOff { .. }
        | TerminalChatToggle::Busy => none,
    }
}

/// What a tap on face `to` does on a tab showing `shown`.
#[uniffi::export]
pub fn terminal_chat_swap(facts: TerminalChatFacts, shown: TabFace, to: TabFace) -> TerminalChatSwap {
    let faces = terminal_chat_faces(facts.clone());
    if !faces.offered || shown == to {
        return TerminalChatSwap::Stay;
    }
    // A terminal tab holds both faces itself: its chat is a View Only chat of its session.
    if facts.terminal || to == TabFace::Chat {
        return TerminalChatSwap::Show { face: to };
    }
    // A chat tab's terminal face is the terminal that runs its session.
    match (faces.harness, faces.session) {
        (Some(harness), Some(session)) => TerminalChatSwap::RevealTerminal { harness, session },
        _ => TerminalChatSwap::Stay,
    }
}

/// The chat among `chats` that already shows `harness` session `session`, if any: a View
/// Only chat first (it follows the terminal), else one that resumed it and is not closed.
/// acpmux would answer an adopt of the session with the same chat
/// (`hub/adoption.rs` `adopted_session`); this spares the phone that round trip.
#[uniffi::export]
pub fn terminal_chat_session(
    chats: Vec<TerminalChatCandidate>,
    harness: String,
    session: String,
) -> Option<String> {
    let family = tabs::harness(Some(&harness))?;
    let session = session.trim();
    if session.is_empty() {
        return None;
    }
    let shows = |chat: &&TerminalChatCandidate| {
        chat.status != "closed"
            && chat.agent_session_id.as_deref().map(str::trim) == Some(session)
            && family_of(&chat.harness) == Some(family)
    };
    let best = chats.iter().filter(shows).max_by_key(|chat| chat.watching)?;
    Some(best.session_id.clone())
}

/// Which chat a terminal tab's chat face shows, and what the phone keeps of it on disk
/// ([`terminal_chat_pairing`]).
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TerminalChatPairing {
    /// The acpmux chat the face shows; None: none yet (the phone asks the Mac for one).
    pub chat: Option<String>,
    /// The phone keeps `chat` as the tab's pairing (it is new, or another than the kept one).
    pub keep: bool,
    /// The kept pairing is stale (the Mac closed or dropped that chat): the phone forgets it.
    pub forget: bool,
}

/// The chat terminal `harness` session `session` shows, and the pairing the phone keeps
/// for a relaunch with the Mac out of reach (Leo, 2026-11-14: less reliant on the Mac and on
/// the network; a relaunch offline draws the chat's kept turns at once).
///
/// In order: the Mac's own chat of the session ([`terminal_chat_session`] over `chats`), then
/// the chat this phone had the Mac open (`opened`), then the `kept` pairing. A kept chat the
/// Mac's list shows closed, watching another session or of another harness is stale; so is
/// one missing from a whole list (`listed_whole`: every chat of the Mac is in `chats`).
/// Offline the list is empty and not whole, so the kept chat shows.
#[uniffi::export]
pub fn terminal_chat_pairing(
    chats: Vec<TerminalChatCandidate>,
    listed_whole: bool,
    harness: String,
    session: String,
    opened: Option<String>,
    kept: Option<String>,
) -> TerminalChatPairing {
    let named =
        |chat: Option<String>| chat.map(|chat| chat.trim().to_owned()).filter(|chat| !chat.is_empty());
    let kept = named(kept);
    let found =
        terminal_chat_session(chats.clone(), harness.clone(), session.clone()).or_else(|| named(opened));
    if let Some(chat) = found {
        let keep = kept.as_deref() != Some(chat.as_str());
        return TerminalChatPairing { chat: Some(chat), keep, forget: false };
    }
    let Some(kept) = kept else { return TerminalChatPairing::default() };
    let family = family_of(&harness);
    let stale = match chats.iter().find(|chat| chat.session_id == kept) {
        Some(chat) => {
            chat.status == "closed"
                || chat.agent_session_id.as_deref().map(str::trim) != Some(session.trim())
                || family_of(&chat.harness) != family
        }
        None => listed_whole,
    };
    if stale {
        return TerminalChatPairing { chat: None, keep: false, forget: true };
    }
    TerminalChatPairing { chat: Some(kept), keep: false, forget: false }
}

/// The acpmux harness (`claude` or `codex`) an agent or chat harness names, a profile
/// (`claude-cr`) as its family; None for one acpmux does not adopt.
#[uniffi::export]
pub fn terminal_chat_harness(agent: String) -> Option<String> {
    family_of(&agent).map(str::to_owned)
}

/// The acpmux family of a chat's harness: a profile (`claude-cr`) is its family's.
fn family_of(harness: &str) -> Option<&'static str> {
    tabs::harness(Some(harness)).or_else(|| {
        let head = harness.split(['-', '_', ':']).next()?;
        tabs::harness(Some(head))
    })
}

#[cfg(test)]
#[path = "terminal_chat_tests.rs"]
mod tests;
