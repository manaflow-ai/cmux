// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `ChromeStyleActionCatalog` actions.

use crate::model::*;
use crate::text::t;

const GROUP: &str = "ChromeStyleActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "appearance.chromeStyle.flat",
        group: GROUP,
        title: t("SettingsActions", "action.appearance.chromeStyle.flat", "Window Style: Flat"),
        keywords: &["window", "style", "chrome", "appearance", "look", "flat", "edge", "dividers", "minimal"],
        category: "settings",
        symbol: "rectangle",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("systemChange"), ..SurfacePlan::DEFAULT },
        cli_name: "settings window-style-flat",
        ..Action::DEFAULT
    },
    Action {
        id: "appearance.chromeStyle.shell",
        group: GROUP,
        title: t("SettingsActions", "action.appearance.chromeStyle.shell", "Window Style: Shell"),
        keywords: &["window", "style", "chrome", "appearance", "look", "shell", "card", "rounded", "frame", "floating", "tabs"],
        category: "settings",
        symbol: "rectangle.inset.filled",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("systemChange"), ..SurfacePlan::DEFAULT },
        cli_name: "settings window-style-shell",
        ..Action::DEFAULT
    },
    Action {
        id: "appearance.chromeStyle.connectedTabSheet",
        group: GROUP,
        title: t("SettingsActions", "action.appearance.chromeStyle.connectedTabSheet", "Window Style: Connected Tab Sheet"),
        keywords: &["window", "style", "chrome", "appearance", "look", "connected", "tab", "sheet", "folder", "card", "rounded", "fillets"],
        category: "settings",
        symbol: "rectangle.topthird.inset.filled",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("systemChange"), ..SurfacePlan::DEFAULT },
        cli_name: "settings window-style-connected-tab-sheet",
        ..Action::DEFAULT
    },
    Action {
        id: "appearance.chromeStyle.classic",
        group: GROUP,
        title: t("SettingsActions", "action.appearance.chromeStyle.classic", "Window Style: Classic"),
        keywords: &["window", "style", "chrome", "appearance", "look", "classic", "previous", "legacy", "tab bar", "sidebar", "dividers"],
        category: "settings",
        symbol: "macwindow",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("systemChange"), ..SurfacePlan::DEFAULT },
        cli_name: "settings window-style-classic",
        ..Action::DEFAULT
    },
];
