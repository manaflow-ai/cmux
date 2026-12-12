// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `SidebarCardSimulationActionCatalog` actions: Command Palette debug actions for simulating
//! sidebar update and notice cards without debug-socket RPC calls.

use crate::model::*;
use crate::text::t;

const GROUP: &str = "SidebarCardSimulationActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "debug.simulateUpdatedCard",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.simulateUpdatedCard", "Simulate Updated to Nightly Card"),
        keywords: &["sidebar", "updated", "nightly", "whats new", "card", "simulate", "update", "debug"],
        category: "settings",
        symbol: "sparkles",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-simulate-updated-card",
        is_debug_only: true,
        ..Action::DEFAULT
    },
    Action {
        id: "debug.simulateStagedUpdateCard",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.simulateStagedUpdateCard", "Simulate Staged Update Card"),
        keywords: &["sidebar", "staged", "restart", "update", "ready", "card", "simulate", "debug"],
        category: "settings",
        symbol: "arrow.down.circle",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-simulate-staged-update-card",
        is_debug_only: true,
        ..Action::DEFAULT
    },
    Action {
        id: "debug.simulateUpdateAvailableCard",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.simulateUpdateAvailableCard", "Simulate Update Available Card"),
        keywords: &["sidebar", "available", "update", "notice", "card", "simulate", "debug"],
        category: "settings",
        symbol: "arrow.down.circle",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-simulate-update-available-card",
        is_debug_only: true,
        ..Action::DEFAULT
    },
    Action {
        id: "debug.simulateGettingNewestCard",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.simulateGettingNewestCard", "Simulate Getting Newest Build Card"),
        keywords: &["sidebar", "newest", "pulled", "update", "card", "simulate", "debug"],
        category: "settings",
        symbol: "arrow.clockwise",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-simulate-getting-newest-card",
        is_debug_only: true,
        ..Action::DEFAULT
    },
    Action {
        id: "debug.simulateTipCard",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.simulateTipCard", "Simulate Tip Card"),
        keywords: &["sidebar", "tip", "did you know", "card", "simulate", "debug"],
        category: "settings",
        symbol: "lightbulb",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-simulate-tip-card",
        is_debug_only: true,
        ..Action::DEFAULT
    },
    Action {
        id: "debug.simulateStarCard",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.simulateStarCard", "Simulate GitHub Star Card"),
        keywords: &["sidebar", "star", "github", "card", "simulate", "debug"],
        category: "settings",
        symbol: "star",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-simulate-star-card",
        is_debug_only: true,
        ..Action::DEFAULT
    },
    Action {
        id: "debug.clearSimulatedSidebarCards",
        group: GROUP,
        title: t("ActionCatalog", "action.debug.clearSimulatedSidebarCards", "Clear Simulated Sidebar Cards"),
        keywords: &["sidebar", "clear", "reset", "dismiss", "unstage", "card", "simulate", "debug"],
        category: "settings",
        symbol: "xmark.circle",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("devOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action debug-clear-simulated-sidebar-cards",
        is_debug_only: true,
        ..Action::DEFAULT
    },
];
