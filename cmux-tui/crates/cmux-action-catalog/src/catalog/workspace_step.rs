// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! Next / Previous Workspace, in the `WorkspaceActionCatalog` group (their own file: `workspace.rs` is at its
//! line budget).

use crate::model::*;
use crate::text::t;

const GROUP: &str = "WorkspaceActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    // Next / Previous Workspace: the workspaces in sidebar order (collapsed groups count as one stop and
    // show their first workspace), always wrapping and never landing on Home or another top item. No default
    // keys: people bind them on Settings > Shortcuts or in keybindings.json.
    Action {
        id: "workspace.next",
        group: GROUP,
        title: t("ActionCatalog", "action.workspace.next", "Next Workspace"),
        keywords: &["switch", "workspace", "next", "down", "cycle"],
        category: "workspace",
        symbol: "chevron.down.square",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("focusMove")), context_menu_exemption: Some("focusMove"), ..SurfacePlan::DEFAULT },
        targets: &["workspace"],
        cli_name: "workspace next-workspace",
        focuses: true,
        ..Action::DEFAULT
    },
    Action {
        id: "workspace.previous",
        group: GROUP,
        title: t("ActionCatalog", "action.workspace.previous", "Previous Workspace"),
        keywords: &["switch", "workspace", "previous", "up", "cycle"],
        category: "workspace",
        symbol: "chevron.up.square",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("focusMove")), context_menu_exemption: Some("focusMove"), ..SurfacePlan::DEFAULT },
        targets: &["workspace"],
        cli_name: "workspace previous-workspace",
        focuses: true,
        ..Action::DEFAULT
    },
];
