//! Pure selector target and path types (`ResourceTarget`, `ResourceSelectors`, `ResolvedResourcePath`).

use serde::{Deserialize, Serialize};

use crate::resource::{
    BrowserPublicId, MachinePublicId, PanePublicId, ScreenPublicId, SessionPublicId,
    TabPublicId, TerminalPublicId, WorkspacePublicId,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResourceTarget {
    Machine,
    Session,
    Workspace,
    Screen,
    Pane,
    Tab,
    Terminal,
    Browser,
}

impl ResourceTarget {
    pub fn depth(self) -> usize {
        match self {
            Self::Machine => 0,
            Self::Session => 1,
            Self::Workspace => 2,
            Self::Screen => 3,
            Self::Pane => 4,
            Self::Tab => 5,
            Self::Terminal | Self::Browser => 6,
        }
    }

    pub fn kind(self) -> &'static str {
        match self {
            Self::Machine => "machine",
            Self::Session => "session",
            Self::Workspace => "workspace",
            Self::Screen => "screen",
            Self::Pane => "pane",
            Self::Tab => "tab",
            Self::Terminal => "terminal",
            Self::Browser => "browser",
        }
    }
}

/// Flat selectors from one `cmux.protocol/2` request. Machine and session are
/// optional here because machine-list and machine-scoped operations have
/// shallower routing requirements. Structural session resources require both.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct ResourceSelectors {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub machine: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub workspace: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pane: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tab: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub browser: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub split: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stream: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notification: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frontend_projection: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pairing_request: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sidebar_view: Option<String>,
}

impl ResourceSelectors {
    pub fn at_depth(&self, target: ResourceTarget, depth: usize) -> Option<&str> {
        match depth {
            0 => self.machine.as_deref(),
            1 => self.session.as_deref(),
            2 => self.workspace.as_deref(),
            3 => self.screen.as_deref(),
            4 => self.pane.as_deref(),
            5 => self.tab.as_deref(),
            6 if target == ResourceTarget::Terminal => self.terminal.as_deref(),
            6 if target == ResourceTarget::Browser => self.browser.as_deref(),
            _ => None,
        }
    }

    pub fn unexpected_below(&self, target: ResourceTarget) -> Option<&'static str> {
        let fields = [
            ("machine", self.machine.is_some()),
            ("session", self.session.is_some()),
            ("workspace", self.workspace.is_some()),
            ("screen", self.screen.is_some()),
            ("pane", self.pane.is_some()),
            ("tab", self.tab.is_some()),
        ];
        fields
            .into_iter()
            .enumerate()
            .find_map(|(depth, (kind, present))| {
                (present && depth > target.depth()).then_some(kind)
            })
            .or_else(|| {
                (self.terminal.is_some() && target != ResourceTarget::Terminal)
                    .then_some("terminal")
            })
            .or_else(|| {
                (self.browser.is_some() && target != ResourceTarget::Browser).then_some("browser")
            })
            .or_else(|| self.client.is_some().then_some("client"))
            .or_else(|| self.split.is_some().then_some("split"))
            .or_else(|| self.stream.is_some().then_some("stream"))
            .or_else(|| self.notification.is_some().then_some("notification"))
            .or_else(|| self.agent.is_some().then_some("agent"))
            .or_else(|| self.frontend_projection.is_some().then_some("frontend_projection"))
            .or_else(|| self.pairing_request.is_some().then_some("pairing_request"))
            .or_else(|| self.sidebar_view.is_some().then_some("sidebar_view"))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResolvedResourcePath {
    pub machine: MachinePublicId,
    pub session: Option<SessionPublicId>,
    pub workspace: Option<WorkspacePublicId>,
    pub screen: Option<ScreenPublicId>,
    pub pane: Option<PanePublicId>,
    pub tab: Option<TabPublicId>,
    pub terminal: Option<TerminalPublicId>,
    pub browser: Option<BrowserPublicId>,
}

