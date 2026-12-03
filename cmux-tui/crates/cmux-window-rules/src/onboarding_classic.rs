//! The classic session import's per-workspace rules, moved out of the app's Swift
//! (`AppOnboardingServices+ClassicSessions`, `ClassicImportSummary`, the layout half of
//! `ClassicImportClient`; step A of the Swift-to-Rust move, the Swift stays until step B):
//! what one classic workspace leaves in classic, which of its tabs come over, the
//! workspace blueprint its split tree becomes, which tabs are renamed and which become
//! chats, an SSH workspace's destination, how one workspace's summary adds into the run's,
//! and the run's progress. Pure: the app connects the daemons, writes the replay files,
//! builds the workspace and opens the chats.
//!
//! The launch's migration (whether it runs, the probe, the answer and the plan reply) is the
//! `onboarding_first_run` module's.

use serde::{Deserialize, Serialize};

// MARK: - The daemon's classic session (`classic.sessions`, snake_case as the daemon sends it)

/// A Claude Code or Codex session classic recorded on a terminal.
#[derive(Clone, Debug, Default, PartialEq, Deserialize, Serialize)]
#[serde(default)]
pub struct Agent {
    pub harness: String,
    pub session_id: String,
    pub working_directory: Option<String>,
}

/// A terminal or browser tab.
#[derive(Clone, Debug, Default, PartialEq, Deserialize, Serialize)]
#[serde(default)]
pub struct Tab {
    pub working_directory: Option<String>,
    pub title: Option<String>,
    /// A browser tab's page; None for a terminal.
    pub url: Option<String>,
    pub agent: Option<Agent>,
    /// What the terminal prints once above its first prompt.
    pub scrollback: Option<String>,
}

/// A pane and its tabs.
#[derive(Clone, Debug, Default, PartialEq, Deserialize, Serialize)]
#[serde(default)]
pub struct Pane {
    pub tabs: Vec<Tab>,
    pub selected_tab: i64,
}

/// A split's direction as classic saved it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Orientation {
    Horizontal,
    Vertical,
}

/// A split of the classic tree.
#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
pub struct Split {
    pub orientation: Orientation,
    pub ratio: f64,
    pub first: Box<Layout>,
    pub second: Box<Layout>,
}

/// The classic split tree: `{"pane": {...}}` or `{"split": {orientation, ratio, first, second}}`.
#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Layout {
    Pane(Pane),
    Split(Split),
}

impl Layout {
    /// Swift `ClassicSessionLayout.keeping`: the tree with only the tabs `keep` accepts; a side
    /// left with none closes up. None when none is kept. A pane's selection follows its tab
    /// (the first kept tab equal to it), else the first.
    pub fn keeping(&self, keep: &dyn Fn(&Tab) -> bool) -> Option<Layout> {
        match self {
            Layout::Pane(pane) => {
                let tabs: Vec<Tab> = pane.tabs.iter().filter(|tab| keep(tab)).cloned().collect();
                if tabs.is_empty() {
                    return None;
                }
                let selected =
                    usize::try_from(pane.selected_tab).ok().and_then(|index| pane.tabs.get(index));
                let selected_tab = selected
                    .and_then(|selected| tabs.iter().position(|tab| tab == selected))
                    .and_then(|index| i64::try_from(index).ok())
                    .unwrap_or(0);
                Some(Layout::Pane(Pane { tabs, selected_tab }))
            }
            Layout::Split(split) => match (split.first.keeping(keep), split.second.keeping(keep)) {
                (Some(first), Some(second)) => Some(Layout::Split(Split {
                    orientation: split.orientation,
                    ratio: split.ratio,
                    first: Box::new(first),
                    second: Box::new(second),
                })),
                (first, second) => first.or(second),
            },
        }
    }

    /// Tabs in pane order, first side first.
    pub fn tabs(&self) -> Vec<&Tab> {
        let mut out = Vec::new();
        self.collect_tabs(&mut out);
        out
    }

    fn collect_tabs<'a>(&'a self, out: &mut Vec<&'a Tab>) {
        match self {
            Layout::Pane(pane) => out.extend(pane.tabs.iter()),
            Layout::Split(split) => {
                split.first.collect_tabs(out);
                split.second.collect_tabs(out);
            }
        }
    }
}

// MARK: - The workspace blueprint

/// Where a blueprint split's second side goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Direction {
    Right,
    Down,
}

/// One tab of the blueprint (Swift `WorkspaceBlueprint.Tab`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum BlueprintTab {
    /// `replay`: the app writes this tab's scrollback to a private replay file for its shell.
    Terminal {
        cwd: Option<String>,
        replay: bool,
    },
    Browser {
        url: String,
    },
}

/// The blueprint tree (Swift `WorkspaceBlueprint.Node`).
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Node {
    Pane { tabs: Vec<BlueprintTab> },
    Split { direction: Direction, ratio: f64, a: Box<Node>, b: Box<Node> },
}

/// Swift `blueprintNode(_:replays:)`: a browser tab keeps its page; a terminal opens in its
/// agent's folder, else its own. With `replays` (a local workspace) a terminal with
/// scrollback replays it, except an agent's: its chat has the session's own history.
/// Horizontal splits go right, vertical ones down.
pub fn blueprint_node(layout: &Layout, replays: bool) -> Node {
    match layout {
        Layout::Pane(pane) => Node::Pane {
            tabs: pane
                .tabs
                .iter()
                .map(|tab| match &tab.url {
                    Some(url) => BlueprintTab::Browser { url: url.clone() },
                    None => BlueprintTab::Terminal {
                        cwd: tab
                            .agent
                            .as_ref()
                            .and_then(|agent| agent.working_directory.clone())
                            .or_else(|| tab.working_directory.clone()),
                        replay: replays
                            && tab.agent.is_none()
                            && tab.scrollback.as_deref().is_some_and(|text| !text.is_empty()),
                    },
                })
                .collect(),
        },
        Layout::Split(split) => Node::Split {
            direction: match split.orientation {
                Orientation::Horizontal => Direction::Right,
                Orientation::Vertical => Direction::Down,
            },
            ratio: split.ratio,
            a: Box::new(blueprint_node(&split.first, replays)),
            b: Box::new(blueprint_node(&split.second, replays)),
        },
    }
}

// MARK: - One workspace's plan

/// What `workspace.importClassic` opened and what it left in classic (Swift `ClassicImportSummary`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Summary {
    pub opened: i64,
    pub settings_only: bool,
    /// Cloud VM workspaces: cmux-next cannot reach a classic VM.
    pub left_cloud_vms: bool,
    /// SSH workspaces whose host did not connect.
    pub left_ssh: bool,
    /// Scrollback of SSH terminals: their shells run on the host.
    pub left_ssh_scrollback: bool,
    /// Markdown and file preview tabs: nothing here shows them.
    pub left_tabs: bool,
    /// Classic workspaces an earlier run brought over that are still open here.
    pub already_here: i64,
}

impl Summary {
    /// Swift `merge`: adds what `other` (one workspace's import) opened and left. `settings_only`
    /// stays the run's own.
    pub fn merge(&mut self, other: &Summary) {
        self.opened = self.opened.saturating_add(other.opened);
        self.left_cloud_vms = self.left_cloud_vms || other.left_cloud_vms;
        self.left_ssh = self.left_ssh || other.left_ssh;
        self.left_ssh_scrollback = self.left_ssh_scrollback || other.left_ssh_scrollback;
        self.left_tabs = self.left_tabs || other.left_tabs;
        self.already_here = self.already_here.saturating_add(other.already_here);
    }
}

/// What the app knows of one classic workspace once its daemon answered.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceFacts {
    pub layout: Layout,
    /// It ran on an SSH host.
    #[serde(default)]
    pub remote: bool,
    /// It had panels that do not come over (markdown, file preview).
    #[serde(default)]
    pub left_out_panels: bool,
    /// Its daemon takes browser tabs (`frontendBrowserTabs`).
    #[serde(default)]
    pub browsers: bool,
}

/// What opening one classic workspace makes.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct OpenPlan {
    /// What it leaves in classic, to merge into the run's summary.
    pub left_tabs: bool,
    pub left_ssh_scrollback: bool,
    /// The tabs that come over; None: nothing does, and no workspace opens.
    pub layout: Option<Layout>,
    /// Its blueprint, when it opens.
    pub node: Option<Node>,
}

/// Swift `importClassicWorkspace` after the daemon connected (a Cloud VM workspace never gets
/// here: it stays in classic): pages come over only on a daemon with browser tabs, a
/// workspace with nothing that comes over does not open, an SSH terminal's scrollback stays
/// behind, and only a local workspace replays.
pub fn open_plan(facts: &WorkspaceFacts) -> OpenPlan {
    let browsers = facts.browsers;
    let layout = facts.layout.keeping(&|tab: &Tab| browsers || tab.url.is_none());
    let left_ssh_scrollback = facts.remote
        && layout
            .as_ref()
            .is_some_and(|layout| layout.tabs().iter().any(|tab| tab.scrollback.is_some()));
    let node = layout.as_ref().map(|layout| blueprint_node(layout, !facts.remote));
    OpenPlan { left_tabs: facts.left_out_panels, left_ssh_scrollback, layout, node }
}

// MARK: - After the workspace is built

/// A tab to name as classic did.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Rename {
    /// The tab's place among the workspace's tabs, pane order.
    pub index: usize,
    pub title: String,
    /// A page: renamed on the connection, and a failure is ignored (it keeps the page's title).
    pub page: bool,
}

/// Swift `restoreClassicTitles`: every placed tab with a title is named; `placed` is how many
/// tabs the built workspace has.
pub fn renames(layout: &Layout, placed: usize) -> Vec<Rename> {
    layout
        .tabs()
        .into_iter()
        .take(placed)
        .enumerate()
        .filter_map(|(index, tab)| {
            let title = tab.title.as_deref().filter(|title| !title.is_empty())?;
            Some(Rename { index, title: title.to_string(), page: tab.url.is_some() })
        })
        .collect()
}

/// An agent's terminal to replace with a chat resuming its session.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Chat {
    /// The terminal's place among the workspace's tabs, pane order.
    pub index: usize,
    pub harness: String,
    pub session_id: String,
    /// The agent's folder, else the tab's.
    pub cwd: Option<String>,
}

/// Swift `openClassicChats`' candidates: each placed tab with an agent. Only a local workspace
/// has any (adopted chats run in this Mac's acpmux); the app still checks that no tab resumes
/// the session already and that acpmux would adopt it.
pub fn chats(layout: &Layout, placed: usize, local: bool) -> Vec<Chat> {
    if !local {
        return Vec::new();
    }
    layout
        .tabs()
        .into_iter()
        .take(placed)
        .enumerate()
        .filter_map(|(index, tab)| {
            let agent = tab.agent.as_ref()?;
            Some(Chat {
                index,
                harness: agent.harness.clone(),
                session_id: agent.session_id.clone(),
                cwd: agent.working_directory.clone().or_else(|| tab.working_directory.clone()),
            })
        })
        .collect()
}

// MARK: - SSH and progress

/// Swift `ClassicSessionRemote.sshDestination`: `[user@]host[:port]`, an IPv6 host in brackets,
/// port 22 left out (`Remote::ssh_destination`).
pub fn ssh_destination(destination: &str, port: Option<i64>) -> String {
    let (user, host) = match destination.rsplit_once('@') {
        Some((user, host)) => (format!("{user}@"), host),
        None => (String::new(), destination),
    };
    let host = if host.contains(':') && !host.starts_with('[') {
        format!("[{host}]")
    } else {
        host.to_string()
    };
    match port {
        Some(port) if port != 22 => format!("{user}{host}:{port}"),
        _ => format!("{user}{host}"),
    }
}

/// Swift `ClassicMigrationRunState.handled`: the share of the plan's workspaces handled, 0...1.
pub fn progress(handled: usize, total: usize) -> f64 {
    handled as f64 / total.max(1) as f64
}

#[cfg(test)]
#[path = "onboarding_classic_tests.rs"]
mod tests;
