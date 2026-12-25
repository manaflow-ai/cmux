//! What a new tab or pane opens, where, and on which engine; which tab and
//! pane moves, numbers, duplicates and restarts do; and the terminal verbs'
//! tables. The app reads the facts (its pane and tab models, the settings,
//! the URL resolver's answers), asks here, and acts on the answer: the
//! daemon command, the strip change, the refusal's localized text.
//!
//! Each refusal is a key the app maps to its `RefusalStrings` text.

use serde::{Deserialize, Serialize};

#[path = "tabs_agent_key.rs"]
pub mod agent_key;
#[path = "tabs_approval.rs"]
pub mod approval;
#[path = "tabs_draft.rs"]
pub mod draft;
#[path = "tabs_group_drop.rs"]
pub mod group_drop;
#[path = "tabs_groups.rs"]
pub mod groups;
#[path = "tabs_layout.rs"]
pub mod layout;
#[path = "tabs_page_closes.rs"]
pub mod page_closes;
#[path = "tabs_panes.rs"]
pub mod panes;
#[path = "tabs_place.rs"]
pub mod place;
#[path = "tabs_plus_menu.rs"]
pub mod plus_menu;
#[path = "tabs_selection.rs"]
pub mod selection;
#[path = "tabs_strip.rs"]
pub mod strip;
#[path = "tabs_type_ahead.rs"]
pub mod type_ahead;

// MARK: New tab kind

/// What a pane's selected tab is, as a new tab reads it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SelectedKind {
    Pty,
    Browser,
    /// Any other tab, or none (an empty pane).
    #[default]
    #[serde(other)]
    Other,
}

/// What Cmd-T opens in a pane.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind")]
pub enum NewTabKind {
    Terminal,
    /// A browser tab on `engine` (None: `browser.defaultEngine`).
    Browser {
        engine: Option<String>,
    },
    Agent,
    /// The New Tab page, to pick the kind.
    Page,
}

/// The facts of the tab a new tab opens next to.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NewTabFacts {
    pub selected_kind: SelectedKind,
    /// The selected browser tab's engine.
    pub engine: Option<String>,
    /// A session-local browser tab (no daemon record).
    pub local_browser: bool,
    /// An agent chat tab (counted only where the caller counts it: a person's run).
    pub agent: bool,
    /// That agent tab still shows its New Tab page.
    pub new_tab_page: bool,
    /// A person's run (not the CLI, MCP or a script).
    pub user: bool,
    /// Cmd-T itself (`newTab.default`), which gives a person the New Tab page.
    pub follows_setting: bool,
    /// A shown pane whose daemon holds agent tabs (so also the New Tab page).
    pub can_host_agent: bool,
    /// The person works terminal-first (`tabs.newTabTemplate` `terminal`, picked at the first run,
    /// cmux#48416): their Cmd-T opens a terminal, not the New Tab page.
    pub terminal_first: bool,
}

/// The kind of the selected tab, as the person sees it: an agent tab gets an
/// agent tab (its New Tab page, the page), a browser tab (daemon or
/// session-local) a browser tab on its engine, so cookies and extensions
/// stay in that engine; a terminal, a remote terminal or an empty pane a
/// terminal tab.
pub fn same_kind(facts: &NewTabFacts) -> NewTabKind {
    if facts.agent {
        return if facts.new_tab_page { NewTabKind::Page } else { NewTabKind::Agent };
    }
    if facts.selected_kind == SelectedKind::Browser {
        return NewTabKind::Browser { engine: facts.engine.clone() };
    }
    if facts.local_browser {
        return NewTabKind::Browser { engine: None };
    }
    NewTabKind::Terminal
}

/// What a new tab opens: a person's Cmd-T the New Tab page (Leo
/// 2026-10-12), or a terminal for a person who chose to work terminal-first
/// (cmux#48416), else [`same_kind`]. An agent tab or the page needs a pane
/// that hosts agent tabs; elsewhere a terminal.
pub fn new_tab_kind(facts: &NewTabFacts) -> NewTabKind {
    let kind = match (facts.user && facts.follows_setting, facts.terminal_first) {
        (true, true) => NewTabKind::Terminal,
        (true, false) => NewTabKind::Page,
        (false, _) => same_kind(facts),
    };
    match kind {
        NewTabKind::Agent | NewTabKind::Page if !facts.can_host_agent => NewTabKind::Terminal,
        kind => kind,
    }
}

// MARK: Browser open plan

/// One resolution of typed text into a URL, as the app's URL resolver read
/// it for one engine.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Resolution {
    /// The URL to load (absolute string).
    pub url: String,
    /// The agent URL policy refuses it (Chromium's own pages).
    pub agent_refuses: bool,
    /// Where a `chrome://` page opens (ChromiumPageRoute); None for any other URL.
    pub route: Option<PageRoute>,
    /// The cmux page of a [`PageRoute::CmuxPage`].
    pub page: Option<String>,
}

/// Where a Chromium internal page opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PageRoute {
    /// cmux's own page for the same data, in a browser tab.
    CmuxPage,
    /// Settings, Browser section.
    BrowserSettings,
    /// cmux's Passwords page.
    PasswordsPage,
    /// Chromium's own page, in a Chromium tab.
    Chromium,
}

/// The facts of an `openBrowser` run's `url` and `engine` arguments.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BrowserOpenFacts {
    /// The `url` argument was given.
    pub has_text: bool,
    /// The `engine` argument.
    pub engine: Option<String>,
    /// An agent's run (anything but a person's).
    pub agent: bool,
    /// The typed text names a Chromium internal page.
    pub chromium_internal: bool,
    /// That page is one cmux shows itself (any tab opens it).
    pub cmux_owned: bool,
    /// The text resolved for a WebKit tab; None: not a URL there.
    pub webkit: Option<Resolution>,
    /// The text resolved for a Chromium tab; None: not a URL there.
    pub chromium: Option<Resolution>,
}

/// What `openBrowser` does with its arguments, before any pane or daemon work.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "plan")]
pub enum BrowserOpen {
    Refuse {
        reason: BrowserRefusal,
    },
    /// A tab loading `url` (None: the default page) on `engine`.
    Open {
        url: Option<String>,
        engine: Option<String>,
    },
    /// `chrome://settings`: Settings > Browser opens instead of a tab.
    BrowserSettings,
    /// `chrome://password-manager`: the Passwords page opens instead of a tab.
    PasswordsPage,
}

/// Why `openBrowser` refuses.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum BrowserRefusal {
    /// The text is no URL on the engine.
    InvalidUrl,
    /// Agents never open Chromium's own pages (plans/cmux-next/passwords.md, section 2).
    AgentChromiumPage,
}

/// The engine tag of Chromium tabs.
pub const CHROMIUM: &str = "cef";
/// The engine tag of WebKit tabs.
pub const WEBKIT: &str = "webkit";

/// The plan of an `openBrowser` run. A Chromium internal page opens in a
/// Chromium tab (never searched in WebKit); a page cmux shows itself opens in
/// any tab. An explicit Chromium request never silently becomes WebKit.
pub fn browser_open(facts: &BrowserOpenFacts) -> BrowserOpen {
    let mut engine = facts.engine.clone();
    if engine.is_none() && facts.has_text && facts.chromium_internal && !facts.cmux_owned {
        engine = Some(CHROMIUM.to_owned());
    }
    if !facts.has_text {
        return BrowserOpen::Open { url: None, engine };
    }
    let resolved =
        if engine.as_deref() == Some(CHROMIUM) { &facts.chromium } else { &facts.webkit };
    let Some(resolved) = resolved else {
        return BrowserOpen::Refuse { reason: BrowserRefusal::InvalidUrl };
    };
    if facts.agent && resolved.agent_refuses {
        return BrowserOpen::Refuse { reason: BrowserRefusal::AgentChromiumPage };
    }
    let url = match resolved.route {
        Some(PageRoute::CmuxPage) => resolved.page.clone().or_else(|| Some(resolved.url.clone())),
        Some(PageRoute::BrowserSettings) => return BrowserOpen::BrowserSettings,
        Some(PageRoute::PasswordsPage) => return BrowserOpen::PasswordsPage,
        Some(PageRoute::Chromium) | None => Some(resolved.url.clone()),
    };
    BrowserOpen::Open { url, engine }
}

/// The facts of where a new browser tab opens.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BrowserPlacementFacts {
    /// The CLI, MCP or a script runs it.
    pub scripted: bool,
    /// The run may change the view.
    pub allows_view_change: bool,
    /// The tab opens in the pane that has the person's focus.
    pub focused_here: bool,
    /// An agent's tab beside its chat.
    pub beside_caller: bool,
    /// That tab goes into a new column beside the chat.
    pub new_column_beside: bool,
    /// The run asked for a background tab.
    pub opens_in_background: bool,
}

/// How a new browser tab opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BrowserPlacement {
    /// Unselected: an agent never swaps out the page the person works in
    /// (plans/cmux-next/agent-browser-passkey-DESIGN.md 3.1).
    pub background: bool,
    /// An agent's tab: no saved password fills in it (plans/cmux-next/browser.md).
    pub agent_driven: bool,
}

pub fn browser_placement(facts: BrowserPlacementFacts) -> BrowserPlacement {
    let person_is_here = facts.scripted && !facts.allows_view_change && facts.focused_here;
    BrowserPlacement {
        background: (facts.beside_caller && facts.new_column_beside)
            || facts.opens_in_background
            || person_is_here,
        agent_driven: facts.scripted,
    }
}

/// The facts of Open in Chromium / Open in WebKit on a tab.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ReopenFacts {
    pub is_browser: bool,
    /// The tab's engine tag (anything but `cef` is WebKit).
    pub current: Option<String>,
    /// The engine asked for.
    pub target: String,
    /// The tab reaches this Mac's localhost through Chromium's proxy.
    pub proxied: bool,
    /// Chromium is not available here.
    pub chromium_unavailable: bool,
}

/// What reopening a tab on the other engine does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "decision", content = "reason")]
pub enum Reopen {
    Refuse(ReopenRefusal),
    /// Already on that engine: nothing to do.
    Same,
    /// Opens the page on the other engine, then closes the original.
    Reopen,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ReopenRefusal {
    NotABrowserTab,
    ProxiedTabStaysInChromium,
    /// The app names Chromium's own reason.
    ChromiumUnavailable,
}

pub fn reopen(facts: &ReopenFacts) -> Reopen {
    if !facts.is_browser {
        return Reopen::Refuse(ReopenRefusal::NotABrowserTab);
    }
    let current = if facts.current.as_deref() == Some(CHROMIUM) { CHROMIUM } else { WEBKIT };
    let target = if facts.target == CHROMIUM { CHROMIUM } else { WEBKIT };
    if current == target {
        return Reopen::Same;
    }
    if target == WEBKIT && facts.proxied {
        return Reopen::Refuse(ReopenRefusal::ProxiedTabStaysInChromium);
    }
    if target == CHROMIUM && facts.chromium_unavailable {
        return Reopen::Refuse(ReopenRefusal::ChromiumUnavailable);
    }
    Reopen::Reopen
}

// MARK: Open Terminal as Chat

/// What Open Terminal as Chat does with the focused terminal's agent status.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "route")]
pub enum TerminalChat {
    /// The terminal reports no agent session.
    NoSession,
    /// The terminal's agent is not one acpmux can resume ([`harness`]).
    UnsupportedHarness,
    /// A chat resumes this session over ACP (acpmux adopt); the app shows the
    /// tab that already resumes it, else opens one.
    Adopt { harness: String, session: String },
}

/// The route of a terminal whose agent is `agent` with the harness's own
/// session id `session` (a hook report's `agent_session_id`).
pub fn terminal_chat(agent: Option<&str>, session: Option<&str>) -> TerminalChat {
    let Some(session) = session.map(str::trim).filter(|s| !s.is_empty()) else {
        return TerminalChat::NoSession;
    };
    match harness(agent) {
        // An agent the daemon found by its screen alone has reported no session yet: its
        // report names its process instead (`pid:<n>`), which no harness resumes.
        Some(_) if !is_session_id(session) => TerminalChat::NoSession,
        Some(harness) => {
            TerminalChat::Adopt { harness: harness.to_owned(), session: session.to_owned() }
        }
        None => TerminalChat::UnsupportedHarness,
    }
}

/// Whether `id` can be a harness's own session id: letters, digits, `-` and `_`, at most 128 of
/// them. acpmux adopts no other (acpmux `adopt::is_bare_id`), so a switch is never offered that
/// it would refuse.
fn is_session_id(id: &str) -> bool {
    id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// The acpmux harness of a terminal agent's name; None for agents acpmux does not adopt.
/// Each one here is a store acpmux finds a session in (acpmux `adopt::has_store`) with a resume
/// command a terminal runs (acpmux `release_to_watch::resume_argv`), so it switches both ways.
pub fn harness(agent: Option<&str>) -> Option<&'static str> {
    let agent = agent?;
    if agent.eq_ignore_ascii_case("claude")
        || agent.eq_ignore_ascii_case("claude-code")
        || agent.eq_ignore_ascii_case("claude_code")
    {
        Some("claude")
    } else if agent.eq_ignore_ascii_case("codex") {
        Some("codex")
    } else if agent.eq_ignore_ascii_case("antigravity") || agent.eq_ignore_ascii_case("agy") {
        Some("antigravity")
    } else {
        None
    }
}

/// Whether a chat of `harness` follows a terminal that runs its conversation: acpmux reads the
/// harness's transcript as the terminal writes it (acpmux `adopt::reads_transcript`), so the
/// terminal and the chat are two live views of one session and a swap stops nothing. Any other
/// harness keeps its conversation in a store only its own process reads: one process runs it at
/// a time, and a swap hands it over (the terminal's agent ends and the chat loads the
/// conversation, or the chat lets go and the terminal resumes it).
pub fn follows_terminal(harness: &str) -> bool {
    matches!(harness, "claude" | "codex")
}

// MARK: Toggle Terminal and Chat

/// The focused tab, as Toggle Terminal and Chat reads it.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ToggleFacts {
    /// A terminal tab: `agent` and `session` are its agent's report.
    pub terminal: bool,
    /// An agent chat tab: `agent` and `session` are the outside session it resumes, or for a
    /// chat started in cmux its own harness and conversation id, if any.
    pub chat: bool,
    pub agent: Option<String>,
    pub session: Option<String>,
    /// A chat: another live terminal reports its session.
    pub running: bool,
    /// A chat: its turn is still running. It no longer refuses the toggle: the new terminal
    /// waits for the turn (`acpmux resume-here`, which asks acpmux `_acpmux/release_to_watch`).
    /// A terminal: its agent runs a turn or waits on the person in one.
    pub busy: bool,
    /// A chat: the session's hand-off to a terminal an earlier Toggle started, if any.
    pub hand_off: Option<HandOff>,
    /// Whether `hand_off`'s terminal tab is still open.
    pub hand_off_open: bool,
    /// Now, in seconds since 1970 (`hand_off`'s clock).
    pub now: f64,
    /// A chat: the device asking cannot start a terminal for its session (the phone, which has
    /// no `acpmux resume-here`; a Mac whose chat runs on another machine's acpmux). With no
    /// terminal running the session, such a chat is only a chat and offers no toggle (Leo,
    /// 2026-11-17: "just... stop showijg the toggle on gui").
    pub cannot_start_terminal: bool,
    /// The device asking runs the hand-off: for a terminal, it can end the agent that runs in it;
    /// for a chat, it can give the chat's conversation to a terminal it starts. False (the
    /// default) on a device that cannot (the phone; a Mac whose terminal runs on another
    /// machine) and in an app built before the hand-off, which sends no such fact: a session its
    /// chat cannot follow ([`follows_terminal`]) then switches nowhere, and a chat that follows
    /// a terminal only watches it, the answers such an app always had.
    pub hands_over: bool,
    /// A chat: its agent runs work in the background that ends with it (a process it started, a
    /// subagent; acpmux's `workingBelow`).
    pub background_work: bool,
    /// A chat: a terminal holds its conversation (acpmux tags the chat `held: terminal` while
    /// the terminal process it handed the conversation to runs).
    pub held: bool,
    /// A terminal: Switch to Terminal on the conversation's chat opened it, in that chat's place
    /// (the conversation has one tab). Switch to Chat there puts the chat back in its place, so
    /// the chat takes the conversation over also where it could follow the terminal
    /// ([`follows_terminal`]), unless the terminal's agent runs a turn: then the chat follows
    /// that turn beside the terminal and nothing is cut off.
    pub own_terminal: bool,
    /// A terminal: the conversation's own chat asks for it back (Take Over in the chat that
    /// follows the terminal, or a reply typed there). The person asked for the chat to run the
    /// conversation, so it takes over also where it could go on following, and asks first
    /// when that cuts a turn.
    pub asks_back: bool,
}

/// A chat's session handed to a new terminal (its acpmux run stopped, the
/// harness's resume typed there), until that terminal's hooks report it.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HandOff {
    /// Seconds since 1970 after which the hand-off is over, reported or not.
    pub deadline: f64,
    /// The terminal tab resuming the session; None while the chat's run stops.
    pub tab: Option<String>,
}

/// What Toggle Terminal and Chat does: the same agent session swaps between
/// its terminal and its chat view, both ways.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "route")]
pub enum TerminalChatToggle {
    /// Neither a terminal nor an agent chat.
    NotAgentTab,
    /// A terminal with no agent session, or a chat that resumes no terminal's session.
    NoSession,
    /// The terminal's agent is not one acpmux can resume ([`harness`]).
    UnsupportedHarness,
    /// The terminal's session shows as its chat (Open Terminal as Chat's adopt). `takes_over`:
    /// the chat takes the conversation: the terminal's agent ends first, then the chat loads
    /// it. That is every switch of a chat that cannot follow the terminal
    /// ([`follows_terminal`]), and for one that can, the switch on the idle terminal a hand-off
    /// opened in the chat's place (`own_terminal`: one tab). False: the terminal keeps
    /// running it and the chat watches. `cuts_turn`: taking over now ends a turn the terminal's
    /// agent still runs, so the person confirms first; a turn is never cut off without their
    /// word.
    ToChat {
        harness: String,
        session: String,
        // Both left out when false, so an app built against the route without them reads the
        // same answer.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        takes_over: bool,
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        cuts_turn: bool,
    },
    /// The chat shows the live terminal running the session it resumes.
    ToTerminal { harness: String, session: String },
    /// No terminal runs the chat's session: a new terminal resumes it beside the chat, at
    /// once, even mid-turn. Its `acpmux resume-here` shows the running turn, waits for it
    /// to end (never cut off), then runs the harness's resume command while the same chat
    /// goes on as a View Only watch of the terminal (acpmux `_acpmux/release_to_watch`).
    /// `stops_work`: the chat's agent runs work in the background (a process, a subagent) that
    /// ends with it when the terminal takes the conversation, so the person confirms first;
    /// without their word the hand-off waits for that work instead.
    ResumeInTerminal {
        harness: String,
        session: String,
        // Left out when false, so an app built against the route without it reads the same answer.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        stops_work: bool,
    },
    /// An earlier Toggle is handing the session to a terminal: that terminal
    /// shows (`tab`), or nothing while the chat's run stops.
    HandingOff { tab: Option<String> },
    /// Not returned since the mid-turn hand-off: a chat mid-turn resumes in a terminal too.
    /// Kept so an app built against the older route still decodes every answer.
    Busy,
    /// A chat no terminal runs, on a device that cannot start one (`cannot_start_terminal`):
    /// only a chat, so no toggle shows, never a dead end a person can tap into.
    NoTerminal,
}

impl TerminalChatToggle {
    /// Whether the tab shows the switch (the Mac's tab right-click row and the chat's own row,
    /// the phone's Show Chat / Show Terminal row): on every tab the action does something on.
    /// A terminal running its session switches to its chat; a chat switches to the terminal
    /// that runs it, to the one an earlier switch is handing it to, or to a new terminal that
    /// resumes it (user 2026-12-02: Switch to Terminal on every chat that can go to one; before,
    /// a chat no terminal ran showed none, Leo 2026-11-17). A device that cannot start a
    /// terminal answers [`TerminalChatToggle::NoTerminal`] for such a chat, so none shows there.
    pub fn shows_toggle(&self) -> bool {
        matches!(
            self,
            TerminalChatToggle::ToChat { .. }
                | TerminalChatToggle::ToTerminal { .. }
                | TerminalChatToggle::HandingOff { .. }
                | TerminalChatToggle::ResumeInTerminal { .. }
        )
    }
}

pub fn terminal_chat_toggle(facts: &ToggleFacts) -> TerminalChatToggle {
    let (agent, session) = (facts.agent.as_deref(), facts.session.as_deref());
    if facts.terminal {
        return match terminal_chat(agent, session) {
            TerminalChat::NoSession => TerminalChatToggle::NoSession,
            TerminalChat::UnsupportedHarness => TerminalChatToggle::UnsupportedHarness,
            TerminalChat::Adopt { harness, session } => {
                let follows = follows_terminal(&harness);
                // Two processes never run one conversation its chat cannot follow: with no way
                // to end the terminal's agent, this device has no chat of it.
                if !follows && !facts.hands_over {
                    return TerminalChatToggle::UnsupportedHarness;
                }
                // One tab: the terminal a hand-off opened gives its place back to its chat. A
                // chat that follows it takes over only an idle agent, and with no question: a
                // turn it can follow is never cut off. Its own chat that asks for the
                // conversation takes it, with the question for a turn.
                let takes_over = !follows
                    || (facts.hands_over
                        && (facts.asks_back || (facts.own_terminal && !facts.busy)));
                let cuts_turn = takes_over && facts.busy;
                TerminalChatToggle::ToChat { harness, session, takes_over, cuts_turn }
            }
        };
    }
    if !facts.chat {
        return TerminalChatToggle::NotAgentTab;
    }
    // Only a conversation of a harness with a resume command resumes in a terminal.
    // A chat's session is its own record, not a terminal's report: no marker to rule out.
    let (Some(harness), Some(session)) =
        (harness(agent), session.map(str::trim).filter(|s| !s.is_empty()))
    else {
        return TerminalChatToggle::NoSession;
    };
    let (harness, session) = (harness.to_owned(), session.to_owned());
    // A live terminal reporting the session wins over any hand-off record. Only one process
    // runs a conversation its chat cannot follow, so there the report counts only while that
    // chat is held: a chat that runs the conversation itself has no terminal to show, whatever
    // a terminal still reports (an agent that ended with its app, a tab restored at its shell).
    if facts.running && (follows_terminal(&harness) || facts.held) {
        return TerminalChatToggle::ToTerminal { harness, session };
    }
    // A second Toggle meanwhile must not resume the session twice. Before its terminal
    // exists the hand-off ends at its deadline; once it exists, it lasts while that terminal
    // is open: a turn the hand-off waits for may run longer than any deadline.
    if let Some(hand_off) = &facts.hand_off {
        let lasts = match hand_off.tab {
            None => facts.now < hand_off.deadline,
            Some(_) => facts.hand_off_open,
        };
        if lasts {
            return TerminalChatToggle::HandingOff { tab: hand_off.tab.clone() };
        }
    }
    // A held chat does not run its conversation: a terminal does. When that terminal is in no
    // tab this app knows, nothing resumes the conversation a second time (acpmux refuses a
    // release while the terminal's agent runs it, `adopt.live`): the chat takes it back first.
    if facts.held {
        return TerminalChatToggle::NoTerminal;
    }
    // Nothing here can start the terminal: the chat is only a chat. The same for a conversation
    // only one process runs, where this device does not run the hand-off.
    if facts.cannot_start_terminal || !(follows_terminal(&harness) || facts.hands_over) {
        return TerminalChatToggle::NoTerminal;
    }
    // Mid-turn too: the new terminal waits for the turn instead of cutting it off.
    TerminalChatToggle::ResumeInTerminal { harness, session, stops_work: facts.background_work }
}

// MARK: Duplicate Tab

/// The facts of one tab Duplicate Tab acts on.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DuplicateFacts {
    /// A daemon browser tab.
    pub browser: bool,
    /// A session-local browser tab.
    pub local_browser: bool,
    pub agent: bool,
    /// A session-local page tab (Settings, History, ...).
    pub local_page: bool,
    /// A daemon tab that shows an internal page.
    pub page: bool,
}

/// What Duplicate Tab does with one tab.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Duplicate {
    /// Same engine as the original, next to it, with its history.
    Browser,
    /// A new browser tab on the session-local tab's page.
    LocalBrowser,
    Agent,
    /// One tab per page per window: the page is already there.
    Skip,
    /// A terminal in the original's folder.
    Terminal,
}

/// A page tab, which Duplicate Tab leaves alone; a browser or agent tab
/// duplicates even when it shows a page.
pub fn is_page_tab(tab: DuplicateFacts) -> bool {
    !(tab.browser || tab.local_browser || tab.agent) && (tab.local_page || tab.page)
}

/// What Duplicate Tab does with each tab; None (a refusal: a page tab opens
/// once) when every tab is a page tab, or there is none.
pub fn duplicate(tabs: &[DuplicateFacts]) -> Option<Vec<Duplicate>> {
    if tabs.iter().all(|tab| is_page_tab(*tab)) {
        return None;
    }
    Some(
        tabs.iter()
            .map(|tab| {
                if tab.browser {
                    Duplicate::Browser
                } else if tab.local_browser {
                    Duplicate::LocalBrowser
                } else if tab.agent {
                    Duplicate::Agent
                } else if is_page_tab(*tab) {
                    Duplicate::Skip
                } else {
                    Duplicate::Terminal
                }
            })
            .collect(),
    )
}

// MARK: Numbers and moves

/// The tab a select-by-number picks among `count` shown tabs: 9 is always the
/// last, a number past the end the last too, a number below 1 the first.
/// None when there is no tab.
pub fn tab_by_number(number: i64, count: usize) -> Option<usize> {
    let last = count.checked_sub(1)?;
    if number >= 9 {
        return Some(last);
    }
    let index = usize::try_from(number.max(1).saturating_sub(1)).unwrap_or(0);
    Some(index.min(last))
}

/// The pane a focus-by-number picks among `count` panes in Focus Next Pane's
/// order: 9 is always the last; None for a number with no pane.
pub fn pane_by_number(number: i64, count: usize) -> Option<usize> {
    let index = if number >= 9 {
        count.checked_sub(1)?
    } else {
        usize::try_from(number.checked_sub(1)?).ok()?
    };
    (index < count).then_some(index)
}

/// A pane edge, as the daemon's split names it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Edge {
    Left,
    Right,
    Top,
    Bottom,
}

/// The edge of a move's `direction` argument (`left`, `up`, `down`; anything
/// else is right).
pub fn edge_of_argument(direction: Option<&str>) -> Edge {
    match direction {
        Some("left") => Edge::Left,
        Some("up") => Edge::Top,
        Some("down") => Edge::Bottom,
        _ => Edge::Right,
    }
}

/// The facts of a Move Tab (or Tab Group) to New Split.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MoveToSplitFacts {
    /// The `direction` argument.
    pub direction: Option<String>,
    /// A whole tab group moves.
    pub group: bool,
    /// The tabs of the source pane.
    pub tabs_in_pane: usize,
    /// The source pane is the chat dock.
    pub chat_dock: bool,
    /// The moving tab is an agent chat.
    pub chat: bool,
    /// The dock's column handle is known.
    pub dock_column: bool,
    /// The source pane's dock takes a pane moved below it (an unpinned chat dock on a daemon with
    /// `dock-column-drop-split-v1`, #78918).
    pub grows_dock: bool,
}

/// Where a Move to New Split goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "decision")]
pub enum MoveToSplit {
    /// The chat dock never splits (ChatDockRules).
    Refuse,
    /// A new split on `edge` of the source pane.
    Split { edge: Edge },
    /// A chat moved out of the dock to its right while the dock keeps another
    /// tab: a new column right after the dock, so a docked chat's subagents
    /// open beside it.
    ColumnAfterDock,
}

pub fn move_to_split(facts: &MoveToSplitFacts) -> MoveToSplit {
    let edge = edge_of_argument(facts.direction.as_deref());
    if facts.group {
        return if facts.chat_dock { MoveToSplit::Refuse } else { MoveToSplit::Split { edge } };
    }
    if edge == Edge::Right
        && facts.tabs_in_pane > 1
        && facts.chat_dock
        && facts.chat
        && facts.dock_column
    {
        return MoveToSplit::ColumnAfterDock;
    }
    // Down, while the pane keeps another tab: a new pane below in the dock, as Split Down's (#78918).
    if edge == Edge::Bottom && facts.tabs_in_pane > 1 && facts.chat_dock && facts.grows_dock {
        return MoveToSplit::Split { edge };
    }
    // Every other split of the dock, a lone docked chat's too (the dock would close).
    if facts.chat_dock {
        return MoveToSplit::Refuse;
    }
    MoveToSplit::Split { edge }
}

/// The collapsed state a collapse, expand or toggle (`value` None) sets on a
/// group now `current`; None when it would change nothing.
pub fn group_collapse(value: Option<bool>, current: bool) -> Option<bool> {
    let collapsed = value.unwrap_or(!current);
    (collapsed != current).then_some(collapsed)
}

// MARK: Restart, icons, identifiers

/// A tab's kind as Restart reads it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RestartFacts {
    /// A daemon terminal tab.
    pub pty: bool,
    /// Its shell ended.
    pub dead: bool,
    /// Its host link failed.
    pub failed: bool,
}

/// Why a tab cannot restart.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RestartRefusal {
    NotATerminal,
    TabNotDead,
}

/// `tab.restart`: a daemon terminal tab whose shell ended, or whose host link
/// failed, restarts; None when it can.
pub fn restart_refusal(tab: RestartFacts) -> Option<RestartRefusal> {
    if !tab.pty {
        return Some(RestartRefusal::NotATerminal);
    }
    if !(tab.dead || tab.failed) {
        return Some(RestartRefusal::TabNotDead);
    }
    None
}

/// The undo an icon change offers.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum IconUndo {
    /// "Icon Set".
    Set,
    /// "Icon Removed".
    Remove,
}

/// The undo step of a change from `previous` to `icon` (None removes it): a
/// person's change that changed something offers its inverse; automation
/// offers none (RECOVERABLE-BY-DEFAULT).
pub fn icon_undo(user: bool, previous: Option<&str>, icon: Option<&str>) -> Option<IconUndo> {
    if !user || previous == icon {
        return None;
    }
    Some(if icon.is_none() { IconUndo::Remove } else { IconUndo::Set })
}

/// Copy Workspace ID (and with `refs`, the `--target` form first): one block
/// per workspace public id, a blank line between them (classic's
/// `WorkspaceSurfaceIdentifierClipboardText`).
pub fn workspace_id_text(workspaces: &[String], refs: bool) -> String {
    workspaces
        .iter()
        .map(|id| {
            if refs {
                format!("workspace_ref=workspace:{id}\nworkspace_id={id}")
            } else {
                format!("workspace_id={id}")
            }
        })
        .collect::<Vec<_>>()
        .join("\n\n")
}

/// Copy IDs on a tab: its workspace (when known), pane and tab ids.
pub fn identifiers_text(workspace: Option<&str>, pane: &str, surface: &str) -> String {
    let mut lines: Vec<String> = Vec::new();
    if let Some(workspace) = workspace {
        lines.push(format!("workspace_id={workspace}"));
    }
    lines.push(format!("pane_id={pane}"));
    lines.push(format!("surface_id={surface}"));
    lines.join("\n")
}

#[cfg(test)]
#[path = "tabs_tests.rs"]
mod tests;
