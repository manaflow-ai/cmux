//! What closing tabs asks first and whether it earns an undo toast.
//!
//! A closed terminal ends after the daemon's reap grace, so a person's close
//! asks only while a closing terminal is doing work (#17501, as classic
//! #17430): an agent at work in it (`app.warnBeforeClosingAgentSession`), else
//! a foreground program (`app.warnBeforeClosingTab`). The app asks the daemon
//! what each terminal [`reads`] names runs, then asks [`warning`] for the
//! question. Cmd-Shift-T reopens every close, so the undo toast is only for a
//! close that is costly to get back ([`toast`]; Lawrence 2026-10-12: "this
//! toast shows up too often"; 2026-11-09: one idle terminal's toast is an
//! unnecessary dialog).

use serde::{Deserialize, Serialize};

/// The New Tab page's addresses (WebKit's blank page, Chromium's New Tab page).
const NEW_TAB_PAGES: [&str; 3] = ["about:blank", "chrome://newtab/", "chrome://newtab"];

/// What a tab is, as its close reads it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TabKind {
    /// A terminal.
    Pty,
    Browser,
    /// Any other tab (a chat, a file, a diff).
    #[default]
    #[serde(other)]
    Other,
}

/// The facts of one closing tab.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ClosingTab {
    pub kind: TabKind,
    pub dead: bool,
    /// An internal page (Settings, History, What's New, an app's page).
    pub page: bool,
    /// A new chat still on its New Tab page.
    pub new_tab_page: bool,
    /// A browser tab's address.
    pub url: Option<String>,
    /// A new chat's typed text from before it has a session.
    pub unsent_draft: bool,
    /// The agent in the tab is working or waiting on a permission answer.
    pub agent_at_work: bool,
    /// That agent's name (`claude`), when it has one.
    pub agent: Option<String>,
    /// The status map says the tab works or waits on the person.
    pub status_working: bool,
}

impl ClosingTab {
    fn is_live_terminal(&self) -> bool {
        self.kind == TabKind::Pty && !self.dead
    }
}

/// Whether `url` is the New Tab page or the blank page.
pub fn is_new_tab_page(url: &str) -> bool {
    let url = url.to_lowercase();
    NEW_TAB_PAGES.contains(&url.as_str())
}

/// A tab that reopens with nothing lost: a page, a New Tab or blank page, a
/// dead tab. A new chat with typed text is not (its tab is still a New Tab page).
pub fn reopens_free(tab: &ClosingTab) -> bool {
    if tab.unsent_draft {
        return false;
    }
    if tab.dead || tab.page || tab.new_tab_page {
        return true;
    }
    if tab.kind != TabKind::Browser {
        return false;
    }
    let url = tab.url.as_deref().unwrap_or("");
    url.is_empty() || is_new_tab_page(url)
}

/// Whether a close earns the undo toast.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "decision")]
pub enum Toast {
    Show,
    Skip,
}

/// The toast decision for closing `tabs` together: several real tabs in one
/// gesture, an agent at work, or a new chat's unsent text show it. One tab
/// that is not working (an idle terminal, a terminal running a program, a
/// page) never does: Cmd-Z and Reopen Closed bring it back, and the close's
/// own question (`app.warnBeforeClosingTab`) is where a program is named.
pub fn toast(tabs: &[ClosingTab]) -> Toast {
    let real: Vec<&ClosingTab> = tabs.iter().filter(|tab| !reopens_free(tab)).collect();
    let working = |tab: &&ClosingTab| tab.agent_at_work || tab.status_working || tab.unsent_draft;
    if real.len() >= 2 || real.iter().any(working) { Toast::Show } else { Toast::Skip }
}

/// The close warning settings. Both are required on the wire: the app's
/// fallback when settings are not loaded is on, so a missing field is a bug,
/// never "off".
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Warnings {
    /// `app.warnBeforeClosingTab`.
    pub warn_tab: bool,
    /// `app.warnBeforeClosingAgentSession`.
    pub warn_agent: bool,
}

/// What a close must read before it knows its question.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Reads {
    /// The working agents of the closing live terminals, as the question names
    /// them (nil: an unnamed agent, "The agent").
    pub agents: Vec<Option<String>>,
    /// The closing live terminals with no working agent (indices into the
    /// closing tabs): the daemon is asked what each runs, when `warn_tab`.
    pub others: Vec<usize>,
}

/// What closing `tabs` reads, or None when it can never ask (no live
/// terminal, or both warnings off). A terminal with a working agent is that
/// agent's question, never the program one.
pub fn reads(tabs: &[ClosingTab], warnings: Warnings) -> Option<Reads> {
    if !(warnings.warn_tab || warnings.warn_agent) || !tabs.iter().any(ClosingTab::is_live_terminal)
    {
        return None;
    }
    let mut agents = Vec::new();
    let mut others = Vec::new();
    for (index, tab) in tabs.iter().enumerate().filter(|(_, tab)| tab.is_live_terminal()) {
        if tab.agent_at_work {
            agents.push(display_name(tab.agent.as_deref()));
        } else if warnings.warn_tab {
            // Only the program warning reads what a terminal runs.
            others.push(index);
        }
    }
    Some(Reads { agents, others })
}

/// An agent's name as a question shows it: "claude" reads "Claude"; an
/// unnamed agent is None (the app says "The agent").
pub fn display_name(agent: Option<&str>) -> Option<String> {
    let mut chars = agent?.chars();
    let first = chars.next()?;
    Some(first.to_uppercase().chain(chars).collect())
}

/// What the daemon said one asked terminal runs.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct TerminalAnswer {
    /// The tab's title, named when the terminal gave no answer.
    pub title: String,
    /// False: no answer in time (the daemon is slow or not connected), which
    /// never confirms that no program runs.
    pub answered: bool,
    /// The foreground program; None for the shell only.
    pub program: Option<String>,
}

/// The one question a close of live terminals asks.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum Warning {
    /// The agent working in a closing terminal (the first, if several); None
    /// for an unnamed agent.
    Agent { name: Option<String> },
    /// Foreground programs in the closing terminals, unique and sorted, and
    /// the titles of the closing terminals that gave no answer (a tab title
    /// is not a program: the question names them apart).
    Programs { programs: Vec<String>, unanswered: Vec<String> },
}

/// The question for a close, or None to close at once. `agents` is
/// [`Reads::agents`]; `answers` what the terminals of [`Reads::others`] said.
/// With `unanswered_asks` (a person's close), a terminal that gave no answer
/// asks by its title: only a confirmed "no program" closes without the
/// question (lead, #31875).
pub fn warning(
    agents: &[Option<String>],
    answers: &[TerminalAnswer],
    unanswered_asks: bool,
    warnings: Warnings,
) -> Option<Warning> {
    if warnings.warn_agent
        && let Some(name) = agents.first()
    {
        return Some(Warning::Agent { name: name.clone() });
    }
    let mut programs: Vec<String> =
        answers.iter().filter(|a| a.answered).filter_map(|a| a.program.clone()).collect();
    programs.sort();
    programs.dedup();
    let unanswered: Vec<String> = if unanswered_asks {
        answers.iter().filter(|a| !a.answered).map(|a| a.title.clone()).collect()
    } else {
        Vec::new()
    };
    if warnings.warn_tab && (!programs.is_empty() || !unanswered.is_empty()) {
        return Some(Warning::Programs { programs, unanswered });
    }
    None
}

/// What a close knows of one closing terminal before the daemon's read
/// ([`runs_known_program`]).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ProgramFacts {
    /// Its shell reported a running quiet command (OSC 133 C, the daemon's
    /// `busy`) at this time.
    pub command_since_ms: Option<u64>,
    /// Its shell reported a running interactive command (alternate screen or
    /// mouse: htop, vim, less) at this time: the daemon's activity `in_use`,
    /// which has no `busy`.
    pub in_use_since_ms: Option<u64>,
    /// Its shell shows a prompt since this time.
    pub prompt_since_ms: Option<u64>,
    /// An agent reports from it (hooks): `Some(true)` once its session ended (`done`).
    pub agent_done: Option<bool>,
    /// It reports a program status (OSC 7501 `programStatus`).
    pub program_status: bool,
}

/// A terminal known to run a program in front: its shell reported a running
/// command (quiet or interactive), or an agent reports from it (idle between
/// turns too, but not `done`, its session's end) or it reports a program
/// status, while no prompt shows. An agent launched as the terminal's program has no shell to report
/// a command; a shell back at its prompt after its agent quit shows the prompt.
pub fn runs_known_program(tab: &ProgramFacts) -> bool {
    tab.command_since_ms.is_some()
        || tab.in_use_since_ms.is_some()
        || tab.prompt_since_ms.is_none() && (tab.agent_done == Some(false) || tab.program_status)
}

/// Whether the close's question is known before the daemon's read: an agent
/// at work in a closing terminal (with `warn_agent`), or a read terminal (one
/// of `reads.others`, indices into `tabs`) known to run a program in front.
/// Such a close keeps its tabs in place through the read and the question; a
/// shell at its prompt is not known, so that close takes its tabs out at once
/// (SL-3, #31875).
pub fn known_to_ask(reads: &Reads, tabs: &[ProgramFacts], warnings: Warnings) -> bool {
    warnings.warn_agent && !reads.agents.is_empty()
        || reads.others.iter().any(|&index| tabs.get(index).is_some_and(runs_known_program))
}

/// `app.closeAgentChat`: what a close of an agent chat tab does to its acpmux
/// session. The chat's record and history stay whichever it is: Reopen Closed
/// and Chats resume an ended session on its next prompt (acpmux kill without
/// purge). Unknown values read as the default, `keep` (design-propose
/// dp-c1de3b0fe3: closes never ask by default, Lawrence 2026-10-07).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ChatSessionClose {
    /// The close ends the session's agent.
    End,
    /// A person's close asks which, idle chats included.
    Ask,
    /// The session keeps running with no tab (its agent hibernates once idle).
    #[default]
    #[serde(other)]
    Keep,
}

/// One closing agent chat tab, as its close reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ClosingChat {
    /// It shows an acpmux session this app can end (a new chat has none yet).
    pub session: bool,
    /// Its agent is working or waits on the person.
    pub at_work: bool,
    /// That agent's name (`claude`), when it has one.
    pub agent: Option<String>,
}

/// What closing agent chat tabs does to their sessions.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum ChatClose {
    /// Close; every session keeps running.
    Keep,
    /// Close and end the closing chats' sessions.
    End,
    /// Ask Keep Running or End Session first (`ask`). `working`: a closing chat's agent is at
    /// work, named by `agent` (None: unnamed), so ending it stops that work.
    Choose { count: usize, working: bool, agent: Option<String> },
    /// `end` with a working agent and `app.warnBeforeClosingAgentSession` on: confirm that the
    /// close stops its work. None names an unnamed agent.
    ConfirmEnd { agent: Option<String> },
}

/// The chat part of a close of `chats` (every closing agent chat tab). Only chats with a
/// session count; with none the close keeps. `user`: a person's close, the only one that asks
/// (automation never does: `ask` keeps for it, `end` ends).
pub fn chat_close(
    chats: &[ClosingChat],
    setting: ChatSessionClose,
    warn_agent: bool,
    user: bool,
) -> ChatClose {
    let live: Vec<&ClosingChat> = chats.iter().filter(|chat| chat.session).collect();
    if live.is_empty() {
        return ChatClose::Keep;
    }
    let working = live.iter().find(|chat| chat.at_work);
    let agent = working.and_then(|chat| display_name(chat.agent.as_deref()));
    match (setting, user) {
        (ChatSessionClose::Keep, _) | (ChatSessionClose::Ask, false) => ChatClose::Keep,
        (ChatSessionClose::End, false) => ChatClose::End,
        (ChatSessionClose::End, true) if warn_agent && working.is_some() => {
            ChatClose::ConfirmEnd { agent }
        }
        (ChatSessionClose::End, true) => ChatClose::End,
        (ChatSessionClose::Ask, true) => {
            ChatClose::Choose { count: live.len(), working: working.is_some(), agent }
        }
    }
}

#[cfg(test)]
#[path = "close_tests.rs"]
mod tests;
