//! What a group's hover card says (CmuxNextDesign/HoverCards/GroupHoverCardSummary.swift and
//! GroupHoverCardStrings.swift, CmuxNextDesignTokens/HoverCards/GroupHoverCardOptions.swift and
//! GroupHoverCardMember.swift): its title and one block of lines per shown section.
//!
//! Stays in Swift: `GroupHoverCardView` (the drawing) and `String(localized:)` (these are the
//! English defaults). Times are seconds since 1970 (`Date.timeIntervalSince1970`).

use serde::{Deserialize, Serialize};

/// `GroupHoverCardSummary.Kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    WorkspaceGroup,
    TabGroup,
}

/// `GroupHoverCardSummary.Tone`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Tone {
    Secondary,
    Working,
    Attention,
    Danger,
}

/// `GroupHoverCardOptions.Section`, in its `allCases` order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Section {
    Status,
    Members,
    Activity,
    Git,
    Ports,
}

impl Section {
    /// `Section.allCases`.
    pub const ALL: [Section; 5] =
        [Section::Status, Section::Members, Section::Activity, Section::Git, Section::Ports];
}

/// `GroupHoverCardOptions.Order`: which section leads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Order {
    #[default]
    Status,
    Members,
    Activity,
}

impl Order {
    /// `Order.sections`: the lead, then the others in their usual order.
    pub fn sections(self) -> Vec<Section> {
        let lead = match self {
            Order::Status => Section::Status,
            Order::Members => Section::Members,
            Order::Activity => Section::Activity,
        };
        std::iter::once(lead).chain(Section::ALL.into_iter().filter(|&s| s != lead)).collect()
    }
}

/// The parts of `GroupHoverCardOptions` the summary reads.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Options {
    pub order: Order,
    /// The parts that show (a set: order and repeats do not matter).
    pub shown: Vec<Section>,
    pub max_members: i64,
}

/// `GroupHoverCardOptions.maxMembersRange`.
pub const MAX_MEMBERS_RANGE: (i64, i64) = (1, 50);

impl Default for Options {
    fn default() -> Self {
        Self { order: Order::Status, shown: Section::ALL.to_vec(), max_members: 8 }
    }
}

impl Options {
    /// `sections`: the shown parts, in the order the card shows them.
    pub fn sections(&self) -> Vec<Section> {
        self.order.sections().into_iter().filter(|s| self.shown.contains(s)).collect()
    }
}

/// `GroupHoverCardMember.Activity`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Activity {
    #[default]
    Idle,
    Working,
    Waiting,
    Failed,
}

/// `StatusIndicatorState`, as `Activity.init(_:)` reads it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum IndicatorState {
    Idle,
    Success,
    Busy,
    Paused,
    Working,
    Waiting,
    Error,
}

impl From<IndicatorState> for Activity {
    /// Busy, paused and working count as working.
    fn from(state: IndicatorState) -> Self {
        match state {
            IndicatorState::Idle | IndicatorState::Success => Activity::Idle,
            IndicatorState::Busy | IndicatorState::Paused | IndicatorState::Working => {
                Activity::Working
            }
            IndicatorState::Waiting => Activity::Waiting,
            IndicatorState::Error => Activity::Failed,
        }
    }
}

/// `GroupHoverCardMember`.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Member {
    pub title: String,
    pub activity: Activity,
    pub unread: i64,
    /// Seconds since 1970; none when unknown.
    pub last_activity: Option<f64>,
    pub branch: Option<String>,
    /// ":3000, :5173".
    pub ports: Option<String>,
}

/// `GroupHoverCardSummary.Block`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Block {
    pub section: Section,
    pub lines: Vec<String>,
    pub tone: Tone,
}

/// `GroupHoverCardSummary`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Summary {
    pub title: String,
    pub blocks: Vec<Block>,
    /// `lines`: the title, then every block's lines.
    pub lines: Vec<String>,
}

/// `GroupHoverCardSummary.maxListed`: the most values one line names before "+N more".
pub const MAX_LISTED: usize = 4;

/// The `GroupHoverCardStrings` words.
pub mod strings {
    use super::Kind;

    pub const ALL_IDLE: &str = "All idle";
    pub const JUST_NOW: &str = "Just now";

    pub fn count(kind: Kind, count: usize) -> String {
        match kind {
            Kind::WorkspaceGroup => format!("Workspaces: {count}"),
            Kind::TabGroup => format!("Tabs: {count}"),
        }
    }
    pub fn working(count: usize) -> String {
        format!("Working: {count}")
    }
    pub fn waiting(count: usize) -> String {
        format!("Waiting: {count}")
    }
    pub fn failed(count: usize) -> String {
        format!("Failed: {count}")
    }
    pub fn unread(count: i64) -> String {
        format!("Unread: {count}")
    }
    pub fn more(count: usize) -> String {
        format!("+{count} more")
    }
    pub fn latest(title: &str, age: &str) -> String {
        format!("Latest: {title} \u{00B7} {age}")
    }
    pub fn branches(list: &str) -> String {
        format!("Branches: {list}")
    }
    pub fn ports(list: &str) -> String {
        format!("Ports: {list}")
    }
}

/// `GroupHoverCardSummary.make(title:kind:members:options:now:)`.
pub fn summary(
    title: &str,
    kind: Kind,
    members: &[Member],
    options: &Options,
    now: f64,
) -> Summary {
    let mut blocks = Vec::new();
    for section in options.sections() {
        match section {
            Section::Status => blocks.push(status(members)),
            Section::Members => {
                // A member with no title counts, but draws no empty bullet line.
                let titled: Vec<&str> = members
                    .iter()
                    .map(|m| m.title.as_str())
                    .filter(|t| !t.trim().is_empty())
                    .collect();
                let limit = usize::try_from(options.max_members.max(1)).unwrap_or(usize::MAX);
                let shown = titled.get(..titled.len().min(limit)).unwrap_or_default();
                let mut lines = vec![strings::count(kind, members.len())];
                lines.extend(shown.iter().map(|t| format!("\u{2022} {t}")));
                if titled.len() > shown.len() {
                    lines.push(strings::more(titled.len() - shown.len()));
                }
                blocks.push(Block { section, lines, tone: Tone::Secondary });
            }
            Section::Activity => {
                // `max(by:)` keeps the first of equal latest times.
                let mut latest: Option<(&Member, f64)> = None;
                for member in members {
                    let Some(at) = member.last_activity else { continue };
                    if latest.is_none_or(|(_, best)| best < at) {
                        latest = Some((member, at));
                    }
                }
                if let Some((member, at)) = latest {
                    blocks.push(Block {
                        section,
                        lines: vec![strings::latest(&member.title, &age(at, now))],
                        tone: Tone::Secondary,
                    });
                }
            }
            Section::Git => {
                let branches = unique(members.iter().filter_map(|m| m.branch.clone()));
                if !branches.is_empty() {
                    blocks.push(Block {
                        section,
                        lines: vec![strings::branches(&joined(&branches))],
                        tone: Tone::Secondary,
                    });
                }
            }
            Section::Ports => {
                let ports =
                    unique(members.iter().filter_map(|m| m.ports.as_deref()).flat_map(|p| {
                        p.split(',')
                            .filter(|s| !s.is_empty())
                            .map(|s| trim_whitespace(s).to_owned())
                    }));
                if !ports.is_empty() {
                    blocks.push(Block {
                        section,
                        lines: vec![strings::ports(&joined(&ports))],
                        tone: Tone::Secondary,
                    });
                }
            }
        }
    }
    let lines = std::iter::once(title.to_owned())
        .chain(blocks.iter().flat_map(|b| b.lines.iter().cloned()))
        .collect();
    Summary { title: title.to_owned(), blocks, lines }
}

/// "Working: 2 · Waiting: 1 · Unread: 3", or "All idle".
fn status(members: &[Member]) -> Block {
    let count = |activity| members.iter().filter(|m| m.activity == activity).count();
    let working = count(Activity::Working);
    let waiting = count(Activity::Waiting);
    let failed = count(Activity::Failed);
    let unread: i64 = members.iter().map(|m| m.unread.max(0)).sum();
    let mut parts = Vec::new();
    if working > 0 {
        parts.push(strings::working(working));
    }
    if waiting > 0 {
        parts.push(strings::waiting(waiting));
    }
    if failed > 0 {
        parts.push(strings::failed(failed));
    }
    if unread > 0 {
        parts.push(strings::unread(unread));
    }
    let tone = if failed > 0 {
        Tone::Danger
    } else if waiting > 0 {
        Tone::Attention
    } else if working > 0 {
        Tone::Working
    } else {
        Tone::Secondary
    };
    let line =
        if parts.is_empty() { strings::ALL_IDLE.to_owned() } else { parts.join(" \u{00B7} ") };
    Block { section: Section::Status, lines: vec![line], tone }
}

/// `joined(_:)`: the first four, then " +N more".
pub fn joined(values: &[String]) -> String {
    let shown = values.get(..values.len().min(MAX_LISTED)).unwrap_or_default().join(", ");
    if values.len() > MAX_LISTED {
        format!("{shown} {}", strings::more(values.len() - MAX_LISTED))
    } else {
        shown
    }
}

/// `unique(_:)`: non-empty values, each once, first seen first.
fn unique(values: impl Iterator<Item = String>) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    values.filter(|v| !v.is_empty() && seen.insert(v.clone())).collect()
}

/// `trimmingCharacters(in: .whitespaces)`: spaces and tabs, not line breaks.
fn trim_whitespace(s: &str) -> &str {
    let is_space = |c: char| {
        c == '\t'
            || (c.is_whitespace()
                && !matches!(
                    c,
                    '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}'
                ))
    };
    s.trim_matches(is_space)
}

/// `age(since:now:)`: "Just now" under a minute, else the largest of weeks, days, hours and
/// minutes, abbreviated ("2m", "5h", "3d", "1w"). The count is the whole number of that unit
/// (`DateComponentsFormatter` with `maximumUnitCount = 1`, read here as truncating).
pub fn age(since: f64, now: f64) -> String {
    let seconds = now - since;
    // `guard seconds >= 60`: NaN is not ≥ 60 either.
    if seconds.is_nan() || seconds < 60.0 {
        return strings::JUST_NOW.to_owned();
    }
    let units: [(f64, &str); 4] = [(604_800.0, "w"), (86_400.0, "d"), (3_600.0, "h"), (60.0, "m")];
    for (size, suffix) in units {
        if seconds >= size {
            let count = (seconds / size).floor();
            return format!("{count}{suffix}");
        }
    }
    strings::JUST_NOW.to_owned()
}
