// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `IPhoneUseActionCatalog` actions: the person's controls over agents using phones (iPhone
//! Use). Stop Agents Using Phones is a safety control, so every surface may run it; Forget an
//! iPhone Use Approval drops a phone's saved approval (Settings > iPhone Use), like
//! `computerUse.approval.forget` does for an app. Allow cmux to Use Bluetooth asks for the one Bluetooth
//! permission iPhone Use needs; Allow Camera for the iPhone's Live Screen asks for the helper's Camera
//! grant (or opens its list once turned off), only from the person's own press.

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
        id: "phone.allowBluetooth",
        group: GROUP,
        title: t("PhoneActions", "action.phone.allowBluetooth", "Allow cmux to Use Bluetooth"),
        description: Some("Ask macOS, once, to let cmux use Bluetooth, which iPhone Use needs to drive a real iPhone as a keyboard and pointer. Settings > iPhone Use shows the next step."),
        keywords: &["iphone use", "setup", "set up", "pair", "bluetooth", "permission", "phone"],
        category: "agents",
        symbol: "iphone.gen3",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "phone allow-bluetooth",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.allowCamera",
        group: GROUP,
        title: t("PhoneActions", "action.phone.allowCamera", "Allow Camera for the iPhone’s Live Screen"),
        description: Some("The person's own step: ask macOS, once, to let cmux's helper use the Camera, which shows a plugged-in iPhone's screen live. When Camera was already turned off, opens System Settings > Privacy & Security > Camera instead. Never offered to agents or the CLI."),
        keywords: &["iphone use", "setup", "set up", "camera", "live", "screen", "permission", "phone"],
        category: "agents",
        symbol: "camera",
        surfaces: PALETTE,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("guiOnly")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "phone allow-camera",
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
