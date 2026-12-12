// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `IPhoneUseActionCatalog` actions: the person's controls over agents using phones (iPhone
//! Use). Stop Agents Using Phones is a safety control, so every surface may run it; Forget an
//! iPhone Use Approval drops a phone's saved approval (Settings > iPhone Use), like
//! `computerUse.approval.forget` does for an app. Set Up iPhone Use opens the guide to the ways a
//! real iPhone can be driven and what each still needs.

use super::args;
use crate::model::*;
use crate::text::t;

const GROUP: &str = "IPhoneUseActionCatalog";

/// The phone id (`sim:<udid>` or `dev:<udid>`) whose saved approval to forget.
#[rustfmt::skip]
const PHONE: Argument = Argument { name: "phone", title: t("PhoneActions", "argument.phone.approval.phone", "Phone"), kind: ArgKind::String, required: true, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "phone.stopAgents",
        group: GROUP,
        title: t("PhoneActions", "action.phone.stopAgents", "Stop Agents Using Phones"),
        description: Some("Stop every agent using a phone (iPhone Use). With `device` (sim:<udid> or dev:<udid>), only agents using that phone; without it, every phone."),
        keywords: &["iphone use", "stop", "agent", "phone"],
        category: "agents",
        symbol: "stop.circle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone stop-agents",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.setupGuide",
        group: GROUP,
        title: t("PhoneActions", "action.phone.setupGuide", "Set Up iPhone Use…"),
        description: Some("Open the iPhone Use setup guide: the ways cmux can drive a real iPhone (Simulator, iPhone Mirroring, Bluetooth, Developer), what each still needs on the phone shown (`device`, dev:<udid>), and which one to use. The steps on the phone are the person's."),
        keywords: &["iphone use", "setup", "set up", "driver", "developer mode", "bluetooth", "mirroring", "phone"],
        category: "agents",
        symbol: "iphone.gen3",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone setup",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.approval.forget",
        group: GROUP,
        title: t("PhoneActions", "action.phone.approval.forget", "Forget an iPhone Use Approval"),
        description: Some("Forget a phone's saved iPhone Use approval, so agents ask again before using it. `phone` is the phone id (sim:<udid> or dev:<udid>)."),
        keywords: &["iphone use", "approval", "forget", "phone", "agent"],
        category: "agents",
        symbol: "xmark.circle",
        surfaces: KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[PHONE],
        cli_name: "phone forget-approval",
        ..Action::DEFAULT
    },
];
