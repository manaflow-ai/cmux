//! What one workspace row draws (moved from Swift `WorkspaceRowContent`'s decisions,
//! `WorkspaceRowContent.swift` and `+Layout.swift`). Swift sends the workspace's plain facts
//! (its times already worded, since the date formatters stay in Swift) and the shown elements;
//! Rust decides the second line, the one-line status, the badge, the activity and the bar.

use serde::{Deserialize, Serialize};

use super::badges::State;
use super::title::{SEPARATOR, folded, trimmed};

/// A row's facts, as `SidebarWorkspace` holds them.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Facts {
    pub title: String,
    pub directory: Option<String>,
    pub branch: Option<String>,
    pub process: Option<String>,
    /// The hooks' status line.
    pub status: Option<String>,
    pub ports: Option<String>,
    pub notification_text: Option<String>,
    pub pull_request: Option<String>,
    pub stage: Option<String>,
    pub last_message: Option<String>,
    pub description: Option<String>,
    /// The last activity worded for the second line (`activityText`); nil without one.
    pub last_activity: Option<String>,
    pub tab_count: i64,
    /// The reported entries' display texts; nil when nothing is reported.
    pub entries: Option<Vec<String>>,
    /// The reported log line's text, when one is reported (`reported.log`).
    pub log: Option<String>,
    pub has_log: bool,
    pub has_progress_label: bool,
    pub agent_working: bool,
    pub activity: Option<State>,
    /// The progress has a value.
    pub progress_value: bool,
    pub progress_error: bool,
    pub has_progress: bool,
    pub placeholder: bool,
}

impl Facts {
    fn activity(&self) -> State {
        self.activity.unwrap_or(State::Idle)
    }

    fn has_entries(&self) -> bool {
        self.entries.as_ref().is_some_and(|e| !e.is_empty())
    }
}

/// `nonEmpty`.
fn non_empty(text: Option<&str>) -> Option<String> {
    text.filter(|t| !t.is_empty()).map(str::to_owned)
}

/// The activity a row shows (`activity`): loading only with work or progress shown, agent work
/// only with `working` on.
pub fn activity(state: State, working: bool, progress: bool) -> State {
    match state {
        State::Idle | State::Waiting { .. } | State::Error | State::Success => state,
        State::Busy { .. } | State::Paused { .. } => {
            if working || progress {
                state
            } else {
                State::Idle
            }
        }
        State::Working { .. } => {
            if working {
                state
            } else {
                State::Idle
            }
        }
    }
}

/// The progress draws as a bar (`bar`): a value, an error, or a placeholder's loading bar.
pub fn bar(facts: &Facts) -> bool {
    facts.has_progress && (facts.progress_value || facts.progress_error || facts.placeholder)
}

/// The description's first non-empty line, trimmed (`descriptionLine`).
pub fn description_line(description: Option<&str>) -> Option<String> {
    description?
        .split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}'])
        .map(|line| line.trim_matches(|c: char| c.is_whitespace() && c != '\n'))
        .find(|line| !line.is_empty())
        .map(str::to_owned)
}

/// Drops the synthetic "local · <title>" label (`nonRedundantDetail`).
pub fn non_redundant_detail(detail: Option<&str>, title: &str) -> Option<String> {
    let detail = non_empty(detail)?;
    let parts: Vec<&str> = detail.split(SEPARATOR).map(trimmed).collect();
    if let [first, second] = parts.as_slice()
        && first.to_lowercase() == "local"
        && second.to_lowercase() == trimmed(title).to_lowercase()
    {
        return None;
    }
    Some(detail)
}

/// Two titles name the same thing (`sameTitle`): equal trimmed, ignoring case and diacritics.
pub fn same_title(a: &str, b: &str) -> bool {
    let a = trimmed(a);
    !a.is_empty() && folded(a) == folded(trimmed(b))
}

/// The Priority chip a row may carry (`rowChip`): only what asks for the person.
pub fn row_chip(state: Option<&str>) -> Option<String> {
    state.filter(|s| matches!(*s, "needsYou" | "failed" | "lost" | "ciFailing")).map(str::to_owned)
}

/// One second-line element's text (`text(of:in:now:)`).
fn text_of(element: &str, facts: &Facts) -> Option<String> {
    match element {
        "directory" => non_empty(facts.directory.as_deref()),
        "branch" => non_empty(facts.branch.as_deref()),
        "process" => non_empty(facts.process.as_deref()),
        "agentStatus" => {
            if facts.has_entries() {
                None
            } else {
                non_empty(facts.status.as_deref())
            }
        }
        "ports" => non_empty(facts.ports.as_deref()),
        "lastActivity" => facts.last_activity.clone(),
        "notification" => non_empty(facts.notification_text.as_deref()),
        _ => None,
    }
}

/// `row`'s inputs: the facts and the resolved `sidebar.workspaceRow` elements.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct RowRequest {
    pub facts: Facts,
    /// The elements the person turned on (`WorkspaceRowElement` raw values).
    pub shown: Vec<String>,
    /// The second line's elements in order.
    pub second_line: Vec<String>,
}

/// Which parts of the reported status the row's block draws (`status`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct StatusBlock {
    pub entries: bool,
    pub log: bool,
    pub progress_label: bool,
}

/// A compact row's content.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Row {
    pub icon: bool,
    pub detail: Option<String>,
    pub tab_count: bool,
    pub badge: Option<String>,
    pub activity: State,
    pub progress: bool,
    pub shows_working: bool,
    /// Nil: no status block.
    pub status: Option<StatusBlock>,
    pub trailing_status: Option<String>,
    /// The row's age shows on the right (`badgeTime`).
    pub badge_time: bool,
}

/// A compact row (`init(_:preferences:...)` without a layout).
pub fn row(request: &RowRequest) -> Row {
    let facts = &request.facts;
    let shows = |element: &str| request.shown.iter().any(|e| e == element);
    let second: Vec<(&str, String)> = request
        .second_line
        .iter()
        .filter_map(|element| text_of(element, facts).map(|text| (element.as_str(), text)))
        .collect();
    let mut items: Vec<String> = second.iter().map(|(_, text)| text.clone()).collect();
    let mut status = facts.entries.as_ref().map(|entries| StatusBlock {
        entries: shows("agentStatus") && !entries.is_empty(),
        log: shows("log") && facts.has_log,
        progress_label: shows("progress") && facts.has_progress_label,
    });
    status = status.filter(|b| b.entries || b.log || b.progress_label);
    let mut trailing = None;
    if second.iter().all(|(element, _)| *element == "agentStatus") {
        if let (Some((_, line)), None) = (second.first(), status) {
            trailing = Some(line.clone());
            items.clear();
        } else if let Some(block) = status
            && !block.log
            && !block.progress_label
            && let Some([only]) = facts.entries.as_deref()
        {
            trailing = Some(only.clone());
            status = None;
        }
    }
    let working = facts.agent_working && shows("working");
    let joined = (!items.is_empty()).then(|| items.join(SEPARATOR));
    Row {
        icon: shows("icon"),
        detail: non_redundant_detail(joined.as_deref(), &facts.title),
        tab_count: shows("tabCount"),
        badge: if shows("pullRequest") { non_empty(facts.pull_request.as_deref()) } else { None },
        activity: activity(facts.activity(), working, shows("progress")),
        progress: shows("progress") && bar(facts),
        shows_working: working,
        status,
        trailing_status: trailing,
        badge_time: !request.second_line.iter().any(|e| e == "lastActivity"),
    }
}

/// `expanded`'s inputs.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct ExpandedRequest {
    pub facts: Facts,
    pub machine: Option<String>,
    pub shows_notification: bool,
    pub shows_pull_request: bool,
}

/// An expanded row's content (`init(expanded:...)`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Expanded {
    pub detail: Option<String>,
    pub meta: Option<String>,
    pub activity: State,
    pub progress: bool,
}

/// An expanded row: the notification, description, last message, status or place; the
/// computer, stage and pull request below.
pub fn expanded(request: &ExpandedRequest) -> Expanded {
    let facts = &request.facts;
    let place: Vec<String> = [facts.directory.as_deref(), facts.branch.as_deref()]
        .into_iter()
        .filter_map(non_empty)
        .collect();
    let meta: Vec<String> = [
        non_empty(request.machine.as_deref()),
        non_empty(facts.stage.as_deref()),
        if request.shows_pull_request { non_empty(facts.pull_request.as_deref()) } else { None },
    ]
    .into_iter()
    .flatten()
    .collect();
    let detail = request
        .shows_notification
        .then(|| non_empty(facts.notification_text.as_deref()))
        .flatten()
        .or_else(|| description_line(facts.description.as_deref()))
        .or_else(|| non_empty(facts.last_message.as_deref()))
        .or_else(|| non_empty(facts.status.as_deref()))
        .or_else(|| (!place.is_empty()).then(|| place.join(SEPARATOR)));
    Expanded {
        detail: non_redundant_detail(detail.as_deref(), &facts.title),
        meta: (!meta.is_empty()).then(|| meta.join(SEPARATOR)),
        activity: activity(facts.activity(), facts.agent_working, true),
        progress: bar(facts),
    }
}

/// `layout`'s inputs: a row template's lines of tokens (`WorkspaceRowLayout`) and its slots.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct LayoutRequest {
    pub facts: Facts,
    pub lines: Vec<Vec<String>>,
    pub icon: bool,
    pub working: bool,
    pub progress: bool,
    /// `SidebarWorkspaceStatus.visibleEntryLimit`.
    pub entry_limit: usize,
}

/// One title part: the row's name (nil) or a fact's text.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TitlePart {
    pub text: Option<String>,
}

/// A templated row's content (`init(_:layout:now:)`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Layout {
    pub icon: bool,
    pub activity: State,
    pub progress: bool,
    pub shows_working: bool,
    pub title_parts: Vec<TitlePart>,
    pub detail: Option<String>,
    pub meta: Option<String>,
}

fn layout_text(token: &str, facts: &Facts, limit: usize) -> Option<String> {
    match token {
        "tabCount" => Some(facts.tab_count.to_string()),
        "pullRequest" => non_empty(facts.pull_request.as_deref()),
        "log" => non_empty(facts.log.as_deref()),
        "agentStatus" => {
            let entries: Vec<&str> = facts
                .entries
                .iter()
                .flatten()
                .take(limit)
                .map(String::as_str)
                .collect();
            if entries.is_empty() {
                non_empty(facts.status.as_deref())
            } else {
                Some(entries.join(SEPARATOR))
            }
        }
        "icon" | "progress" | "working" => None,
        other => text_of(other, facts),
    }
}

/// A row drawn from a template.
pub fn layout(request: &LayoutRequest) -> Layout {
    let facts = &request.facts;
    let working = facts.agent_working && request.working;
    let title_parts = request
        .lines
        .first()
        .into_iter()
        .flatten()
        .filter_map(|token| {
            if token == "name" {
                Some(TitlePart { text: None })
            } else {
                layout_text(token, facts, request.entry_limit).map(|t| TitlePart { text: Some(t) })
            }
        })
        .collect();
    let mut lines = request.lines.iter().skip(1).filter_map(|tokens| {
        let text = tokens
            .iter()
            .filter_map(|t| layout_text(t, facts, request.entry_limit))
            .collect::<Vec<_>>()
            .join(SEPARATOR);
        (!text.is_empty()).then_some(text)
    });
    Layout {
        icon: request.icon,
        activity: activity(facts.activity(), working, request.progress),
        progress: request.progress && bar(facts),
        shows_working: working,
        title_parts,
        detail: lines.next(),
        meta: lines.next(),
    }
}
