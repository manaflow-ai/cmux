//! One tab row of the workspace hover card: the facts its detail line says,
//! in order, which of them is the place (the one part that may shorten), its
//! trailing column and its state word.
//!
//! Moved from cmux-next macOS `WorkspaceTabHoverCardLine.swift`
//! (`init(_:style:now:machine:)`, `text`, `pagePlace`, `machineText`,
//! `machineWord`, `stateWord`, `kindWord`, `title`, `shortSessionName`). The
//! app keeps the width fitting (`detail(fitting:font:)`, `fit`), which
//! measures text in an `NSFont`, and its localized words: it passes them in
//! `Words`, with the tab's age text and its running-work count line already
//! made. The app reaches these rules through `cmux_layout_reducer_json`
//! (`sidebar_tab_hover_line`).

use serde::{Deserialize, Serialize};

/// What a tab is (`SidebarTabKind`; `other` covers `.other(_)`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TabKind {
    Terminal,
    Browser,
    RemoteTerminal,
    Conversation,
    AgentChat,
    NewTab,
    Other,
}

impl TabKind {
    fn is_chat(self) -> bool {
        matches!(self, Self::AgentChat | Self::Conversation)
    }
}

/// A tab's state as the line reads it (`StatusIndicatorState`, reduced).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TabState {
    #[default]
    Idle,
    Busy,
    Paused,
    Working,
    Waiting,
    Error,
    Success,
}

impl TabState {
    /// `isWorking || isLoading`: a spinner beside the title says it.
    fn spins(self) -> bool {
        matches!(self, Self::Working | Self::Busy)
    }
}

/// One fact a tab row may show (`WorkspaceTabHoverCardStyle.Field`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Field {
    Kind,
    Place,
    Branch,
    State,
    Time,
    Model,
    Command,
    Machine,
}

/// Where a machine runs (`SidebarMachine.Kind`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MachineKind {
    #[default]
    Local,
    Cloud,
    Ssh,
    Server,
}

/// The tab's workspace's machine, as the card's header names it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Machine {
    pub kind: MachineKind,
    #[serde(default)]
    pub name: String,
}

/// A tab's facts (`SidebarTab`), with its age text already made (`age`, nil
/// under a minute or with no activity) and its running-work line (`work`,
/// nil when nothing runs).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Tab {
    pub title: String,
    pub kind: Option<TabKind>,
    pub state: TabState,
    pub folder: Option<String>,
    pub host: Option<String>,
    pub path: Option<String>,
    pub branch: Option<String>,
    pub model: Option<String>,
    pub command: Option<String>,
    pub machine: Option<String>,
    pub age: Option<String>,
    pub work: Option<String>,
}

impl Tab {
    fn kind(&self) -> TabKind {
        self.kind.unwrap_or(TabKind::Other)
    }
}

/// The card's style (`WorkspaceTabHoverCardStyle`): the detail line's
/// fields in order, the trailing column's, and whether a tab here names
/// this Mac.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Style {
    pub detail: Vec<Field>,
    #[serde(default)]
    pub trailing: Option<Field>,
    #[serde(default)]
    pub names_local_machine: bool,
}

/// The localized words the line uses (`Strings`). `activity` is
/// `Strings.activity(state)` for the tab's state (nil when idle).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Words {
    pub this_mac: String,
    pub cloud: String,
    pub new_tab: String,
    pub paused: String,
    pub working: String,
    pub done: String,
    pub activity: Option<String>,
    pub kind_terminal: String,
    pub kind_remote_terminal: String,
    pub kind_browser: String,
    pub kind_agent_chat: String,
    pub kind_tab: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Request {
    pub tab: Tab,
    pub style: Style,
    #[serde(default)]
    pub machine: Option<Machine>,
    pub words: Words,
}

/// The line: its parts in order, the place's index, the trailing text and the
/// state word (for its tint).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Line {
    pub parts: Vec<String>,
    pub place_index: Option<usize>,
    pub trailing: Option<String>,
    pub state_word: Option<String>,
    /// The row's title (`title(_:)`): "New Tab" for a blank page, a chat's
    /// short session name.
    pub title: String,
}

pub fn respond(request: Request) -> Line {
    line(&request.tab, &request.style, request.machine.as_ref(), &request.words)
}

/// Swift's `caseInsensitiveCompare(_:) == .orderedSame`.
fn same_text(a: &str, b: &str) -> bool {
    a == b || a.to_lowercase() == b.to_lowercase()
}

fn non_empty(text: Option<&str>) -> Option<String> {
    text.filter(|t| !t.is_empty()).map(str::to_owned)
}

pub fn line(tab: &Tab, style: &Style, machine: Option<&Machine>, words: &Words) -> Line {
    let mut parts: Vec<String> = Vec::new();
    let mut place_index = None;
    let title = title(tab, words);
    for &field in style.detail.iter().filter(|f| Some(**f) != style.trailing) {
        let Some(text) = text(field, tab, machine, style, words) else { continue };
        // Never the same text twice: a part that repeats the title says nothing.
        if same_text(&text, &title) || parts.contains(&text) {
            continue;
        }
        if field == Field::Place {
            place_index = Some(parts.len());
        }
        parts.push(text);
    }
    // The chat's running subagents and commands come first and never shorten.
    if let Some(work) = non_empty(tab.work.as_deref()) {
        parts.insert(0, work);
        place_index = place_index.map(|i| i + 1);
    }
    Line {
        parts,
        place_index,
        trailing: style.trailing.and_then(|f| text(f, tab, machine, style, words)),
        state_word: state_word(tab.state, words),
        title,
    }
}

/// One fact of `tab` as the card writes it; None when the tab has none.
pub fn text(
    field: Field,
    tab: &Tab,
    machine: Option<&Machine>,
    style: &Style,
    words: &Words,
) -> Option<String> {
    let kind = tab.kind();
    match field {
        Field::Kind => Some(kind_word(kind, words).to_owned()),
        Field::Place if kind == TabKind::Browser => page_place(tab, words),
        Field::Place => non_empty(tab.folder.as_deref()),
        Field::Branch => non_empty(tab.branch.as_deref()),
        Field::State if tab.state.spins() => None,
        Field::State => state_word(tab.state, words),
        Field::Time => tab.age.clone(),
        Field::Model if kind.is_chat() => non_empty(tab.model.as_deref()),
        Field::Command if matches!(kind, TabKind::Terminal | TabKind::RemoteTerminal) => {
            non_empty(tab.command.as_deref())
        }
        Field::Model | Field::Command => None,
        Field::Machine => machine_text(tab, machine, style.names_local_machine, words),
    }
}

/// A page's place: host and path, or only the path when the title already is
/// the host.
pub fn page_place(tab: &Tab, words: &Words) -> Option<String> {
    let host = non_empty(tab.host.as_deref())?;
    let path = tab.path.as_deref().unwrap_or("");
    if same_text(&host, &title(tab, words)) {
        return non_empty(Some(path));
    }
    Some(host + path)
}

/// Where a chat or terminal tab runs; None for pages and New Tab pages. A
/// Cloud or remote workspace names its machine once, in the card's header, so
/// a tab there names one only when it runs somewhere else.
pub fn machine_text(
    tab: &Tab,
    workspace: Option<&Machine>,
    names_local: bool,
    words: &Words,
) -> Option<String> {
    match tab.kind() {
        TabKind::Terminal
        | TabKind::RemoteTerminal
        | TabKind::AgentChat
        | TabKind::Conversation => {}
        TabKind::Browser | TabKind::NewTab | TabKind::Other => return None,
    }
    let own = non_empty(tab.machine.as_deref());
    if let Some(workspace) = workspace.filter(|w| w.kind != MachineKind::Local) {
        let own = own?;
        let header = machine_word(workspace, words);
        let same = same_text(header, &own) || same_text(&workspace.name, &own);
        return if same { None } else { Some(own) };
    }
    if own.is_some() {
        return own;
    }
    workspace?;
    names_local.then(|| words.this_mac.clone())
}

/// A machine as the card's header names it.
pub fn machine_word<'a>(machine: &'a Machine, words: &'a Words) -> &'a str {
    match machine.kind {
        MachineKind::Local => &words.this_mac,
        MachineKind::Cloud => &words.cloud,
        MachineKind::Ssh | MachineKind::Server => &machine.name,
    }
}

/// The status a tab's row says; None for an idle tab.
pub fn state_word(state: TabState, words: &Words) -> Option<String> {
    match state {
        TabState::Paused => Some(words.paused.clone()),
        TabState::Working | TabState::Busy => Some(words.working.clone()),
        TabState::Success => Some(words.done.clone()),
        _ => words.activity.clone(),
    }
}

pub fn kind_word(kind: TabKind, words: &Words) -> &str {
    match kind {
        TabKind::Terminal => &words.kind_terminal,
        TabKind::RemoteTerminal => &words.kind_remote_terminal,
        TabKind::Browser => &words.kind_browser,
        TabKind::Conversation | TabKind::AgentChat => &words.kind_agent_chat,
        TabKind::NewTab | TabKind::Other => &words.kind_tab,
    }
}

/// The title a tab row shows: a blank page reads "New Tab".
pub fn title(tab: &Tab, words: &Words) -> String {
    if tab.kind() == TabKind::Browser && tab.title == "about:blank" {
        return words.new_tab.clone();
    }
    short_session_name(tab).unwrap_or_else(|| tab.title.clone())
}

/// A chat's session name without its lane prefix; a title with spaces is a
/// sentence and stays whole.
pub fn short_session_name(tab: &Tab) -> Option<String> {
    if !tab.kind().is_chat() || tab.title.contains(' ') {
        return None;
    }
    let last = tab.title.split('/').rfind(|s| !s.is_empty())?;
    (last != tab.title).then(|| last.to_owned())
}
