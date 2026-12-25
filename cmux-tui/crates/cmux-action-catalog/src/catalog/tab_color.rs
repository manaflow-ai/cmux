// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `TabColorActionCatalog` actions: a tab's own color (`tab-color-v1`), drawn as the same glass tint
//! as a colored screen or workspace row (Lawrence 2026-12-05: "we need same glass tint for individual
//! tabs + screens, same code as workspaces tint"). The menu is the screen color menu's shape.

use super::args;
use crate::model::*;
use crate::text::t;

const GROUP: &str = "TabColorActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "tab.setColor",
        group: GROUP,
        title: t("Localizable", "action.tab.setColor", "Set Tab Color…"),
        keywords: &["tab", "color"],
        category: "tab",
        symbol: "paintpalette",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menus: &[Placement::at("tab", "identity", 209).style("submenu").folder("options").label(t("Localizable", "argument.color", "Color"))], ..SurfacePlan::DEFAULT },
        arguments: &[args::COLOR],
        targets: &["tab"],
        cli_name: "tab set-color",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.clearColor",
        group: GROUP,
        title: t("Localizable", "action.tab.clearColor", "Remove Tab Color"),
        keywords: &["tab", "color", "reset"],
        category: "tab",
        symbol: "circle.slash",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menus: &[Placement::at("tab", "identity", 9).parent("tab.setColor").label(t("Localizable", "menu.object.removeColor", "Remove Color"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab clear-color",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.grey",
        group: GROUP,
        title: t("Localizable", "action.tab.color.grey", "Tab Color: Grey"),
        keywords: &["tab", "color", "grey"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 0).parent("tab.setColor").label(t("Localizable", "argument.value.grey", "Grey"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-grey",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.blue",
        group: GROUP,
        title: t("Localizable", "action.tab.color.blue", "Tab Color: Blue"),
        keywords: &["tab", "color", "blue"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 1).parent("tab.setColor").label(t("Localizable", "argument.value.blue", "Blue"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-blue",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.red",
        group: GROUP,
        title: t("Localizable", "action.tab.color.red", "Tab Color: Red"),
        keywords: &["tab", "color", "red"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 2).parent("tab.setColor").label(t("Localizable", "argument.value.red", "Red"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-red",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.yellow",
        group: GROUP,
        title: t("Localizable", "action.tab.color.yellow", "Tab Color: Yellow"),
        keywords: &["tab", "color", "yellow"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 3).parent("tab.setColor").label(t("Localizable", "argument.value.yellow", "Yellow"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-yellow",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.green",
        group: GROUP,
        title: t("Localizable", "action.tab.color.green", "Tab Color: Green"),
        keywords: &["tab", "color", "green"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 4).parent("tab.setColor").label(t("Localizable", "argument.value.green", "Green"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-green",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.pink",
        group: GROUP,
        title: t("Localizable", "action.tab.color.pink", "Tab Color: Pink"),
        keywords: &["tab", "color", "pink"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 5).parent("tab.setColor").label(t("Localizable", "argument.value.pink", "Pink"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-pink",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.purple",
        group: GROUP,
        title: t("Localizable", "action.tab.color.purple", "Tab Color: Purple"),
        keywords: &["tab", "color", "purple"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 6).parent("tab.setColor").label(t("Localizable", "argument.value.purple", "Purple"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-purple",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.cyan",
        group: GROUP,
        title: t("Localizable", "action.tab.color.cyan", "Tab Color: Cyan"),
        keywords: &["tab", "color", "cyan"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 7).parent("tab.setColor").label(t("Localizable", "argument.value.cyan", "Cyan"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-cyan",
        ..Action::DEFAULT
    },
    Action {
        id: "tab.color.orange",
        group: GROUP,
        title: t("Localizable", "action.tab.color.orange", "Tab Color: Orange"),
        keywords: &["tab", "color", "orange"],
        category: "tab",
        symbol: "circle.fill",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menus: &[Placement::at("tab", "identity", 8).parent("tab.setColor").label(t("Localizable", "argument.value.orange", "Orange"))], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "tab color-orange",
        ..Action::DEFAULT
    },
];
