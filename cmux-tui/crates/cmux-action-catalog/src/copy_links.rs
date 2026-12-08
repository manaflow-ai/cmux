//! Copy Link rows named for what they copy (Leo, 2026-12-06: "FOR THE COPY LINKS WE SHOULD HAVE
//! THEM BE NAMED/FUNCTIONALITY LINKED CONTEXTUALLY I.E. PANE COPY PANE LINK WORKSPACE COPY
//! WORKSPACE LINK THAT KIND OF THING").
//!
//! Every right-click menu that offers a link to the object it opened on says which object: the
//! pane menu's row is Copy Pane Link and copies the pane's link, the workspace menu's is Copy
//! Workspace Link and copies the workspace's, and so on. No menu shows a bare "Copy Link" for an
//! object of its own, and no menu shows another object's row (the pane menu never offers Copy
//! Tab Link). A link found inside content (a web link in a message or a page) keeps the plain
//! Copy Link every browser uses: that row copies the link itself, not the object.
//!
//! [`COPY_LINKS`] is the one list; `tests/copy_links.rs` holds the catalog menus, the action
//! titles, the hand-built menus' strings (Swift and webview `.xcstrings`) and the link each row
//! writes against it.

use crate::deep_link::{CloudSessionKind, DeepLink, Target};

/// The object a Copy Link row's link opens.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum LinkObject {
    Workspace,
    Pane,
    Tab,
    /// An agent chat: its session link (`<scheme>://session/<id>`).
    Chat,
    /// A cloud machine: the machine's link (`cloud machine-link`), not a cmux:// object link.
    Machine,
    /// A team member's Cloud chat (`<scheme>://cloud/session/...`).
    CloudChat,
    /// A team member's Cloud workspace (`<scheme>://cloud/workspace/...`).
    CloudWorkspace,
    /// A Home message's permalink (the daemon's message link).
    Message,
    /// A pull request's web address.
    PullRequest,
}

impl LinkObject {
    /// The noun the row names: "Copy {noun} Link".
    pub fn noun(self) -> &'static str {
        match self {
            LinkObject::Workspace | LinkObject::CloudWorkspace => "Workspace",
            LinkObject::Pane => "Pane",
            LinkObject::Tab => "Tab",
            LinkObject::Chat | LinkObject::CloudChat => "Chat",
            LinkObject::Machine => "Machine",
            LinkObject::Message => "Message",
            LinkObject::PullRequest => "PR",
        }
    }

    /// The row's English title: "Copy Pane Link", "Copy Workspace Link", ...
    pub fn label(self) -> String {
        format!("Copy {} Link", self.noun())
    }

    /// The cmux:// link this object's row writes for the object `id` names, nil for an object
    /// whose link is not a cmux object link (a machine, a message, a pull request).
    pub fn deep_link(self, id: &str) -> Option<DeepLink> {
        let target = match self {
            LinkObject::Workspace => Target::Workspace(id.into()),
            LinkObject::Pane => Target::Pane(id.into()),
            LinkObject::Tab => Target::Tab(id.into()),
            LinkObject::Chat => Target::Session { id: id.into(), turn: None },
            LinkObject::CloudChat | LinkObject::CloudWorkspace => {
                let mut parts = id.splitn(3, '/');
                let (team, machine, session) = (parts.next()?, parts.next()?, parts.next()?);
                let kind = if self == LinkObject::CloudChat {
                    CloudSessionKind::Chat
                } else {
                    CloudSessionKind::Workspace
                };
                Target::CloudSession {
                    team: team.into(),
                    machine: machine.into(),
                    session: session.into(),
                    kind,
                }
            }
            LinkObject::Machine | LinkObject::Message | LinkObject::PullRequest => return None,
        };
        Some(DeepLink::new(target))
    }
}

/// Where a Copy Link row's title comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Source {
    /// A catalog action placed in the catalog menu `menu` (`context_menus::menus()`): its title.
    Action { menu: &'static str, action: &'static str },
    /// A row of a hand-built menu: the string `key` of the `.xcstrings` file at `file`
    /// (repo-relative). `sentence_case`: the menu writes its rows in sentence case ("Copy chat link").
    String { menu: &'static str, file: &'static str, key: &'static str, sentence_case: bool },
}

/// One menu's Copy Link row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CopyLink {
    pub object: LinkObject,
    pub source: Source,
}

impl CopyLink {
    /// The menu the row is in.
    pub fn menu(&self) -> &'static str {
        match self.source {
            Source::Action { menu, .. } | Source::String { menu, .. } => menu,
        }
    }

    /// The row's English title as the menu writes it.
    pub fn label(&self) -> String {
        let label = self.object.label();
        match self.source {
            Source::String { sentence_case: true, .. } => sentence_case(&label),
            _ => label,
        }
    }
}

/// "Copy Chat Link" as "Copy chat link" (an acronym such as PR keeps its case).
fn sentence_case(title: &str) -> String {
    title
        .split(' ')
        .enumerate()
        .map(|(i, word)| {
            let acronym = word.len() > 1 && word.chars().all(|c| c.is_ascii_uppercase());
            if i == 0 || acronym { word.to_owned() } else { word.to_lowercase() }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Every menu's Copy Link row, by the object it copies.
#[rustfmt::skip]
pub const COPY_LINKS: &[CopyLink] = &[
    // Catalog menus (ESSENTIALS and placements): the action's own title names its object.
    CopyLink { object: LinkObject::Workspace, source: Source::Action { menu: "workspaceRow", action: "palette.copyWorkspaceLink" } },
    CopyLink { object: LinkObject::Tab, source: Source::Action { menu: "tab", action: "palette.copySurfaceLink" } },
    CopyLink { object: LinkObject::Pane, source: Source::Action { menu: "pane", action: "palette.copyPaneLink" } },
    // The tab bar's empty area: the pane's own right-click, its target the pane.
    CopyLink { object: LinkObject::Pane, source: Source::Action { menu: "tabStrip", action: "palette.copyPaneLink" } },
    CopyLink { object: LinkObject::Machine, source: Source::Action { menu: "cloudMachine", action: "cloudCopyLink" } },
    // Hand-built menus.
    // The tab menu on an agent chat tab: Copy Tab Link copies the chat's link and says so
    // (PaneController+Intents.swift, `NSMenu.namingAgentChatLink`).
    CopyLink { object: LinkObject::Chat, source: Source::String {
        menu: "agentTab", file: "Packages/macOS/CmuxNext/Sources/CmuxNextActions/Localizable.xcstrings",
        key: "menu.tab.copyChatLink", sentence_case: false } },
    // The chat header's ⋯ › Copy (webviews header/copyRow.ts), the empty canvas's menu too.
    CopyLink { object: LinkObject::Chat, source: Source::String {
        menu: "agentChatHeader", file: "webviews/src/agent-session/acpmux/Localizable.xcstrings.d/chatMenu.copyLink.xcstrings",
        key: "chatMenu.copyLink", sentence_case: false } },
    // A pull request's row menu in the chat's Changes (session-info ChangesSection.tsx, native/changes.ts).
    CopyLink { object: LinkObject::PullRequest, source: Source::String {
        menu: "sessionInfoPullRequest", file: "webviews/src/agent-session/acpmux/Localizable.xcstrings.d/sessionInfo.changes.copyLink.xcstrings",
        key: "sessionInfo.changes.copyLink", sentence_case: false } },
    // The sidebar Team section's row menu (CloudTeamFeature+Menu.swift), by the row's kind.
    CopyLink { object: LinkObject::CloudChat, source: Source::String {
        menu: "cloudTeamRow", file: "Packages/macOS/CmuxNext/Sources/CmuxNextCloudUI/Resources/CloudTeam.xcstrings",
        key: "cloudTeam.copyChatLink", sentence_case: false } },
    CopyLink { object: LinkObject::CloudWorkspace, source: Source::String {
        menu: "cloudTeamRow", file: "Packages/macOS/CmuxNext/Sources/CmuxNextCloudUI/Resources/CloudTeam.xcstrings",
        key: "cloudTeam.copyWorkspaceLink", sentence_case: false } },
    // A Home message's menu (MessagesLabHome PaneMenu.swift).
    CopyLink { object: LinkObject::Message, source: Source::String {
        menu: "homeMessage", file: "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Resources/CmuxHome.xcstrings",
        key: "home.message.copyLink", sentence_case: false } },
];

/// The catalog action a catalog menu's Copy Link row runs, nil for a menu with none.
pub fn action_for_menu(menu: &str) -> Option<&'static str> {
    COPY_LINKS.iter().find_map(|row| match row.source {
        Source::Action { menu: m, action } if m == menu => Some(action),
        _ => None,
    })
}

/// Every catalog action that is a Copy Link row of some menu.
pub fn actions() -> impl Iterator<Item = &'static str> {
    COPY_LINKS.iter().filter_map(|row| match row.source {
        Source::Action { action, .. } => Some(action),
        Source::String { .. } => None,
    })
}

/// The rows of `menu`.
pub fn rows_for_menu(menu: &str) -> impl Iterator<Item = &'static CopyLink> + '_ {
    COPY_LINKS.iter().filter(move |row| row.menu() == menu)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sentence_case_keeps_the_first_word_and_acronyms() {
        assert_eq!(sentence_case("Copy Chat Link"), "Copy chat link");
        assert_eq!(sentence_case("Copy PR Link"), "Copy PR link");
    }

    #[test]
    fn labels_name_the_object() {
        assert_eq!(LinkObject::Pane.label(), "Copy Pane Link");
        assert_eq!(LinkObject::Workspace.label(), "Copy Workspace Link");
        assert_eq!(LinkObject::Tab.label(), "Copy Tab Link");
    }
}
