// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The browser's agent-control actions (RFD 0125 D7.5), in `BrowserActionCatalog`.

use crate::model::*;
use crate::text::t;

const GROUP: &str = "BrowserActionCatalog";

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    // RFD 0125 D7.5: the browser profile menu's Stop All, one click: every agent's control of every tab ends and its
    // live leases are revoked (cmux-browser-host LeaseOp::StopAll). The person's alone: an agent never runs it.
    Action {
        id: "browser.agents.stopAll",
        group: GROUP,
        title: t("ActionCatalog", "action.browser.agents.stopAll", "Stop All Agents"),
        keywords: &["agent", "agents", "stop", "browser", "control", "automation", "lease", "take back"],
        category: "browser",
        symbol: "stop.circle",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("guiOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        targets: &["pane"],
        cli_name: "action browser-agents-stop-all",
        is_person_only: true,
        ..Action::DEFAULT
    },
];
