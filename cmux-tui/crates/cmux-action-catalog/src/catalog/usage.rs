// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! Usage & Billing, in the `SettingsActionCatalog` group beside Manage Billing (its own file: settings.rs is
//! past the line budget).

use crate::model::*;
use crate::text::t;

const GROUP: &str = "SettingsActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    // One page for the plan (Upgrade, Manage Billing), model usage (the included models, credits, and the
    // agents on this Mac from the Chief Usage ledger) and Cloud's meters; the sidebar profile menu's Usage
    // row. Leo, 2026-12-07: "the bottom left menu the usage should be directing to the more encompassing
    // model usage/cloud billing maybe."
    Action {
        id: "usage.open",
        group: GROUP,
        title: t("ActionCatalog", "action.usage.open", "Usage & Billing"),
        keywords: &["usage", "billing", "plan", "upgrade", "cost", "spend", "tokens", "models", "credits", "cloud", "machine hours", "subscription", "limits"],
        category: "settings",
        symbol: "chart.bar",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("guiOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "action usage-open",
        ..Action::DEFAULT
    },
];
