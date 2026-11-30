//! A workspace's shape without its processes and the commands that build it,
//! ported from the app's `WorkspaceBlueprint` and `WorkspaceBlueprintBuilder`
//! (step A of the Swift-to-Rust move in RFD why-swift; the Swift stays until
//! the app-ffi re-pin, then goes). Pure: no I/O, no daemon.
//!
//! - [`Blueprint`]: screens, columns, the split tree and per pane its tabs. Its
//!   JSON is the Swift's synthesized `Codable` form, so a saved layout
//!   template reads the same on both sides.
//! - [`Blueprint::first_directory`] and [`Blueprint::without_browser_tabs`]:
//!   where a duplicate starts, and its shape when browser tabs are left out.
//! - [`capture_screen`] and [`capture`]: the blueprint of one screen as the
//!   store mirrors it (a stack becomes equal vertical splits).
//! - [`plan`]: the daemon commands, in order, that fill a new workspace with a
//!   blueprint; [`ratio_updates`]: the split ratios to set once it is built.
//!
//! The app runs the commands one at a time: each new pane is a slot, numbered
//! in the order the commands make them, and slot 0 is the workspace's first
//! pane (its one terminal was started in the first tab's directory).

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};

/// The environment key of the file of saved output a new shell prints once above its first prompt.
pub const REPLAY_KEY: &str = "CMUX_RESTORE_SCROLLBACK_FILE";
/// How far a built split's ratio may be from the blueprint's before it is set.
pub const RATIO_TOLERANCE: f64 = 0.001;

/// Where a split's second side goes (Swift `SplitDirection`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Direction {
    /// Side by side: `a` left, `b` right.
    #[default]
    Right,
    /// Stacked: `a` top, `b` bottom.
    Down,
}

/// A browser tab's engine (Swift `BrowserEngine`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Engine {
    #[default]
    Webkit,
    Cef,
}

/// One tab of a pane (Swift `WorkspaceBlueprint.Tab`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Tab {
    /// `replay`: a file of saved output the new shell prints once above its first prompt
    /// (`CMUX_RESTORE_SCROLLBACK_FILE`); only the classic import sets it.
    Terminal {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        replay: Option<String>,
    },
    /// `profile`: the tab's browser profile (none: `default`); a duplicate reopens the page in it.
    Browser {
        url: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        engine: Option<Engine>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        profile: Option<String>,
    },
}

impl Tab {
    /// A terminal in `cwd` with no replay file.
    pub fn terminal(cwd: Option<&str>) -> Self {
        Tab::Terminal {
            cwd: cwd.map(String::from),
            replay: None,
        }
    }

    /// A page with no recorded engine, in the default profile.
    pub fn browser(url: &str) -> Self {
        Tab::Browser {
            url: url.into(),
            engine: None,
            profile: None,
        }
    }

    pub fn is_terminal(&self) -> bool {
        matches!(self, Tab::Terminal { .. })
    }
}

/// The split tree (Swift `WorkspaceBlueprint.Node`); a pane's tabs are Swift's unlabeled `_0`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Node {
    Pane {
        #[serde(rename = "_0")]
        tabs: Vec<Tab>,
    },
    Split {
        direction: Direction,
        ratio: f64,
        a: Box<Node>,
        b: Box<Node>,
    },
}

impl Node {
    pub fn pane(tabs: Vec<Tab>) -> Self {
        Node::Pane { tabs }
    }

    pub fn split(direction: Direction, ratio: f64, a: Node, b: Node) -> Self {
        Node::Split {
            direction,
            ratio,
            a: Box::new(a),
            b: Box::new(b),
        }
    }

    /// Tabs in depth-first pane order.
    pub fn tabs(&self) -> Vec<&Tab> {
        let mut out = Vec::new();
        self.collect_tabs(&mut out);
        out
    }

    fn collect_tabs<'a>(&'a self, out: &mut Vec<&'a Tab>) {
        match self {
            Node::Pane { tabs } => out.extend(tabs),
            Node::Split { a, b, .. } => {
                a.collect_tabs(out);
                b.collect_tabs(out);
            }
        }
    }

    fn first_tab(&self) -> Option<&Tab> {
        match self {
            Node::Pane { tabs } => tabs.first(),
            Node::Split { a, b, .. } => a.first_tab().or_else(|| b.first_tab()),
        }
    }

    pub fn pane_count(&self) -> usize {
        match self {
            Node::Pane { .. } => 1,
            Node::Split { a, b, .. } => a.pane_count() + b.pane_count(),
        }
    }

    /// The node with only its terminals: a pane left with no tab goes and its split
    /// collapses into the sibling.
    fn keeping_terminals(&self) -> Option<Node> {
        match self {
            Node::Pane { tabs } => {
                let kept: Vec<Tab> = tabs.iter().filter(|tab| tab.is_terminal()).cloned().collect();
                (!kept.is_empty()).then(|| Node::pane(kept))
            }
            Node::Split {
                direction,
                ratio,
                a,
                b,
            } => joined(*direction, *ratio, a.keeping_terminals(), b.keeping_terminals()),
        }
    }
}

/// A split of two kept sides, or the one side kept.
fn joined(direction: Direction, ratio: f64, a: Option<Node>, b: Option<Node>) -> Option<Node> {
    match (a, b) {
        (Some(a), Some(b)) => Some(Node::split(direction, ratio, a, b)),
        (Some(one), None) | (None, Some(one)) => Some(one),
        (None, None) => None,
    }
}

/// One scrolling column (Swift `WorkspaceBlueprint.Column`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Column {
    /// Fraction of the viewport; none for a split screen's only column.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<f64>,
    pub root: Node,
}

/// An empty pane (a blueprint never keeps one; it only fills a struct's other fields).
impl Default for Node {
    fn default() -> Self {
        Node::pane(Vec::new())
    }
}

/// One screen (Swift `WorkspaceBlueprint.Screen`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Screen {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Scrolling columns left to right; one entry for a split screen.
    #[serde(default)]
    pub columns: Vec<Column>,
}

/// A workspace's shape without its processes (Swift `WorkspaceBlueprint`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Blueprint {
    #[serde(default)]
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default)]
    pub screens: Vec<Screen>,
}

impl Blueprint {
    /// The first terminal's directory: where the new workspace starts.
    pub fn first_directory(&self) -> Option<&str> {
        self.screens
            .iter()
            .flat_map(|screen| &screen.columns)
            .flat_map(|column| column.root.tabs())
            .find_map(|tab| match tab {
                Tab::Terminal { cwd: Some(cwd), .. } => Some(cwd.as_str()),
                _ => None,
            })
    }

    /// The same shape without browser tabs: a pane left with no tab goes away and its split
    /// collapses into the sibling. With nothing left, one terminal in `fallback_directory`.
    pub fn without_browser_tabs(&self, fallback_directory: Option<&str>) -> Blueprint {
        let mut screens: Vec<Screen> = self
            .screens
            .iter()
            .filter_map(|screen| {
                let columns: Vec<Column> = screen
                    .columns
                    .iter()
                    .filter_map(|column| {
                        column.root.keeping_terminals().map(|root| Column {
                            width: column.width,
                            root,
                        })
                    })
                    .collect();
                (!columns.is_empty()).then(|| Screen {
                    name: screen.name.clone(),
                    columns,
                })
            })
            .collect();
        if screens.is_empty() {
            screens.push(Screen {
                name: None,
                columns: vec![Column {
                    width: None,
                    root: Node::pane(vec![Tab::terminal(fallback_directory)]),
                }],
            });
        }
        Blueprint {
            screens,
            ..self.clone()
        }
    }
}

// MARK: - Capture

/// A daemon layout node as the store mirrors it (Swift `LayoutNode`); panes by handle.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "type")]
pub enum Layout {
    Leaf {
        pane: String,
    },
    Split {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        id: Option<String>,
        direction: Direction,
        ratio: f64,
        a: Box<Layout>,
        b: Box<Layout>,
    },
    /// Panes over each other in one slot.
    Stack {
        #[serde(default)]
        panes: Vec<String>,
    },
    /// A node type this client does not know.
    #[default]
    Unknown,
}

/// What kind of tab the store has (Swift `TabKind`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SourceKind {
    #[default]
    Pty,
    Browser,
    RemoteTerminal,
    Conversation,
    Other,
}

/// One tab as the store mirrors it.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SourceTab {
    pub kind: SourceKind,
    pub cwd: Option<String>,
    pub url: Option<String>,
    /// The raw engine name; an unknown one reads as not recorded.
    pub browser_engine: Option<String>,
    pub browser_profile_id: Option<String>,
}

impl SourceTab {
    /// The blueprint tab: a terminal in its folder, a page with its URL; a remote reference
    /// or a conversation is not re-created on duplicate.
    pub fn blueprint_tab(&self) -> Option<Tab> {
        match self.kind {
            SourceKind::Pty => Some(Tab::Terminal {
                cwd: self.cwd.clone(),
                replay: None,
            }),
            SourceKind::Browser => self.url.as_ref().map(|url| Tab::Browser {
                url: url.clone(),
                engine: self.browser_engine.as_deref().and_then(engine_named),
                profile: self.browser_profile_id.clone(),
            }),
            SourceKind::RemoteTerminal | SourceKind::Conversation | SourceKind::Other => None,
        }
    }
}

fn engine_named(raw: &str) -> Option<Engine> {
    match raw {
        "webkit" => Some(Engine::Webkit),
        "cef" => Some(Engine::Cef),
        _ => None,
    }
}

/// The node for `layout`, with each pane's tabs from `tabs`. A stack becomes equal vertical
/// splits; an unknown node or a pane without tabs is left out.
pub fn capture(layout: &Layout, tabs: &HashMap<String, Vec<Tab>>) -> Option<Node> {
    match layout {
        Layout::Leaf { pane } => tabs
            .get(pane)
            .filter(|found| !found.is_empty())
            .map(|found| Node::pane(found.clone())),
        Layout::Split {
            direction,
            ratio,
            a,
            b,
            ..
        } => joined(*direction, *ratio, capture(a, tabs), capture(b, tabs)),
        Layout::Stack { panes } => {
            let mut nodes: Vec<Node> = panes
                .iter()
                .filter_map(|pane| capture(&Layout::Leaf { pane: pane.clone() }, tabs))
                .collect();
            let mut node = nodes.pop()?;
            // Right-fold so every pane gets an equal share.
            for (offset, next) in nodes.into_iter().rev().enumerate() {
                node = Node::split(Direction::Down, 1.0 / (offset as f64 + 2.0), next, node);
            }
            Some(node)
        }
        Layout::Unknown => None,
    }
}

/// One scrolling column of a mirrored screen.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SourceColumn {
    pub width: Option<f64>,
    pub layout: Layout,
}

/// One screen as the store mirrors it.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct SourceScreen {
    pub name: Option<String>,
    /// The split screen's tree, read when it has no scrolling columns.
    pub layout: Layout,
    pub columns: Vec<SourceColumn>,
    /// Each pane's tabs, by pane handle.
    pub panes: HashMap<String, Vec<SourceTab>>,
}

/// The blueprint screen of `screen`; none when no pane of it has a tab a duplicate makes.
pub fn capture_screen(screen: &SourceScreen) -> Option<Screen> {
    let tabs: HashMap<String, Vec<Tab>> = screen
        .panes
        .iter()
        .map(|(pane, tabs)| {
            (
                pane.clone(),
                tabs.iter().filter_map(SourceTab::blueprint_tab).collect(),
            )
        })
        .collect();
    let columns: Vec<Column> = if screen.columns.is_empty() {
        capture(&screen.layout, &tabs)
            .map(|root| Column { width: None, root })
            .into_iter()
            .collect()
    } else {
        screen
            .columns
            .iter()
            .filter_map(|column| {
                capture(&column.layout, &tabs).map(|root| Column {
                    width: column.width,
                    root,
                })
            })
            .collect()
    };
    (!columns.is_empty()).then(|| Screen {
        name: screen.name.clone(),
        columns,
    })
}

// MARK: - Build plan

/// A new terminal's options (Swift `SpawnOptions` without the workspace, which the app adds).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Spawn {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    /// Replaces the daemon's default environment; only a terminal with a replay file has it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub env: Option<BTreeMap<String, String>>,
}

/// What the build knows besides the blueprint.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BuildFacts {
    /// Browser tabs need `frontend-browser-tabs-v1`; without it they are left out.
    pub browsers: bool,
    /// Engine for a page whose engine was not recorded.
    pub default_engine: Engine,
    /// The environment a terminal with a replay file starts with, plus that file.
    pub replay_environment: BTreeMap<String, String>,
}

/// One daemon command of a build; `pane` and `new_pane` are slots (slot 0: the first pane).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "op")]
pub enum Step {
    /// `new-screen`: its one pane (holding the new terminal) is `new_pane`.
    #[serde(rename_all = "camelCase")]
    NewScreen { new_pane: usize },
    /// `new-pane-right` of `pane`, `width` of the viewport.
    #[serde(rename_all = "camelCase")]
    NewColumn {
        pane: usize,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        width: Option<f64>,
        options: Spawn,
        new_pane: usize,
    },
    /// `split` of `pane` toward `direction`; `pane` stays its `a` side.
    #[serde(rename_all = "camelCase")]
    Split {
        pane: usize,
        direction: Direction,
        options: Spawn,
        new_pane: usize,
    },
    /// `new-tab`: a terminal in `pane`.
    NewTab { pane: usize, options: Spawn },
    /// `new-frontend-browser-tab` in `pane`.
    BrowserTab {
        pane: usize,
        url: String,
        engine: Engine,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        profile: Option<String>,
    },
    /// `close-tab` of the terminal `pane` was made with: its first tab is a page, now in.
    CloseInitial { pane: usize },
}

/// The `env` a new shell with replay file `file` starts with.
pub fn replaying(file: &str, environment: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut env = environment.clone();
    env.insert(REPLAY_KEY.into(), file.into());
    env
}

struct Planner<'a> {
    facts: &'a BuildFacts,
    steps: Vec<Step>,
    slots: usize,
}

impl Planner<'_> {
    fn next_slot(&mut self) -> usize {
        let slot = self.slots;
        self.slots += 1;
        slot
    }

    fn spawn(&self, cwd: &Option<String>, replay: &Option<String>) -> Spawn {
        Spawn {
            cwd: cwd.clone(),
            env: replay
                .as_deref()
                .map(|file| replaying(file, &self.facts.replay_environment)),
        }
    }

    /// New terminal options for a pane whose tabs are `node`'s first leaf.
    fn options(&self, node: &Node) -> Spawn {
        match node.first_tab() {
            Some(Tab::Terminal { cwd, replay }) => self.spawn(cwd, replay),
            _ => Spawn::default(),
        }
    }

    fn screen(&mut self, screen: &Screen, pane: usize) {
        let Some((first, rest)) = screen.columns.split_first() else {
            return;
        };
        self.fill(&first.root, pane);
        let mut previous = pane;
        for column in rest {
            let new_pane = self.next_slot();
            self.steps.push(Step::NewColumn {
                pane: previous,
                width: column.width,
                options: self.options(&column.root),
                new_pane,
            });
            self.fill(&column.root, new_pane);
            previous = new_pane;
        }
    }

    /// `pane` holds one new terminal started for `node`'s first tab.
    fn fill(&mut self, node: &Node, pane: usize) {
        match node {
            Node::Split {
                direction, a, b, ..
            } => {
                let new_pane = self.next_slot();
                self.steps.push(Step::Split {
                    pane,
                    direction: *direction,
                    options: self.options(b),
                    new_pane,
                });
                self.fill(a, pane);
                self.fill(b, new_pane);
            }
            Node::Pane { tabs } => {
                let mut close_initial = false;
                for (index, tab) in tabs.iter().enumerate() {
                    match tab {
                        // The pane's first terminal is the one it was made with.
                        Tab::Terminal { .. } if index == 0 => {}
                        Tab::Terminal { cwd, replay } => {
                            let options = self.spawn(cwd, replay);
                            self.steps.push(Step::NewTab { pane, options });
                        }
                        Tab::Browser { .. } if !self.facts.browsers => {}
                        Tab::Browser {
                            url,
                            engine,
                            profile,
                        } => {
                            self.steps.push(Step::BrowserTab {
                                pane,
                                url: url.clone(),
                                engine: engine.unwrap_or(self.facts.default_engine),
                                profile: profile.clone(),
                            });
                            close_initial |= index == 0;
                        }
                    }
                }
                // A pane that starts with a page: its placeholder terminal goes once the page
                // is in, so the pane never empties.
                if close_initial {
                    self.steps.push(Step::CloseInitial { pane });
                }
            }
        }
    }
}

/// The commands, in order, that fill a new workspace (slot 0 holds one terminal in the first
/// tab's directory) with `blueprint`: splits, scrolling columns, extra screens, terminal tabs
/// and browser tabs. The split ratios follow ([`ratio_updates`]).
pub fn plan(blueprint: &Blueprint, facts: &BuildFacts) -> Vec<Step> {
    let mut planner = Planner {
        facts,
        steps: Vec::new(),
        slots: 1,
    };
    let Some((first, rest)) = blueprint.screens.split_first() else {
        return Vec::new();
    };
    planner.screen(first, 0);
    for screen in rest {
        let new_pane = planner.next_slot();
        planner.steps.push(Step::NewScreen { new_pane });
        planner.screen(screen, new_pane);
    }
    planner.steps
}

/// One split ratio to set.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RatioUpdate {
    pub split: String,
    pub ratio: f64,
}

/// The ratios to set on the built workspace, whose screens' column layouts are `built`: both
/// trees walk together (the build keeps the original pane as `a` of every split, so the shapes
/// match); a split without a daemon id or already within [`RATIO_TOLERANCE`] is skipped.
pub fn ratio_updates(blueprint: &Blueprint, built: &[Vec<Layout>]) -> Vec<RatioUpdate> {
    let mut out = Vec::new();
    for (screen, layouts) in blueprint.screens.iter().zip(built) {
        for (column, layout) in screen.columns.iter().zip(layouts) {
            walk_ratios(&column.root, layout, &mut out);
        }
    }
    out
}

fn walk_ratios(node: &Node, layout: &Layout, out: &mut Vec<RatioUpdate>) {
    let (
        Node::Split { ratio, a, b, .. },
        Layout::Split {
            id,
            ratio: current,
            a: built_a,
            b: built_b,
            ..
        },
    ) = (node, layout)
    else {
        return;
    };
    if let Some(id) = id
        && (current - ratio).abs() > RATIO_TOLERANCE
    {
        out.push(RatioUpdate {
            split: id.clone(),
            ratio: *ratio,
        });
    }
    walk_ratios(a, built_a, out);
    walk_ratios(b, built_b, out);
}

#[cfg(test)]
#[path = "workspace_blueprint_tests.rs"]
mod tests;
