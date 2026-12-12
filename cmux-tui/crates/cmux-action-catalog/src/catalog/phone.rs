// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `PhoneActionCatalog` actions.

use super::args;
use crate::model::*;
use crate::text::t;

const GROUP: &str = "PhoneActionCatalog";

// iPhone Use (plans/cmux-next/iphone-use.md): the arguments the `ip_*` MCP tools pass.
#[rustfmt::skip]
const CASES_DRIVER: &[EnumCase] = &[EnumCase { value: "xctest", title: t("PhoneActions", "argument.phone.driver.xctest", "XCTest Runner") }, EnumCase { value: "bluetooth", title: t("PhoneActions", "argument.phone.driver.bluetooth", "Bluetooth") }, EnumCase { value: "mirroring", title: t("PhoneActions", "argument.phone.driver.mirroring", "iPhone Mirroring") }];
/// The real-phone driver to use (`IPhoneDeviceDriver`); default the first ready one. Simulators ignore it.
#[rustfmt::skip]
const DRIVER: Argument = Argument { name: "driver", title: t("PhoneActions", "argument.phone.driver", "Driver"), kind: ArgKind::Enumeration(CASES_DRIVER), required: false, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
/// An element id from `phone.ui`'s tree, instead of `x` and `y`: the action uses its center.
#[rustfmt::skip]
const ELEMENT: Argument = Argument { name: "element", title: t("PhoneActions", "argument.phone.element", "Element"), kind: ArgKind::String, required: false, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
#[rustfmt::skip]
const HOLD: Argument = Argument { name: "hold", title: t("PhoneActions", "argument.phone.hold", "Hold Seconds"), kind: ArgKind::String, required: false, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
#[rustfmt::skip]
const CASES_KEY: &[EnumCase] = &[EnumCase { value: "return", title: t("PhoneActions", "argument.phone.key.return", "Return") }, EnumCase { value: "delete", title: t("PhoneActions", "argument.phone.key.delete", "Delete") }, EnumCase { value: "escape", title: t("PhoneActions", "argument.phone.key.escape", "Escape") }, EnumCase { value: "tab", title: t("PhoneActions", "argument.phone.key.tab", "Tab") }, EnumCase { value: "space", title: t("PhoneActions", "argument.phone.key.space", "Space") }, EnumCase { value: "up", title: t("PhoneActions", "argument.phone.key.up", "Up Arrow") }, EnumCase { value: "down", title: t("PhoneActions", "argument.phone.key.down", "Down Arrow") }, EnumCase { value: "left", title: t("PhoneActions", "argument.phone.key.left", "Left Arrow") }, EnumCase { value: "right", title: t("PhoneActions", "argument.phone.key.right", "Right Arrow") }, EnumCase { value: "home", title: t("PhoneActions", "argument.phone.key.home", "Home") }, EnumCase { value: "end", title: t("PhoneActions", "argument.phone.key.end", "End") }];
#[rustfmt::skip]
const KEY: Argument = Argument { name: "key", title: t("PhoneActions", "argument.phone.key", "Key"), kind: ArgKind::Enumeration(CASES_KEY), required: true, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
/// Held while the key is pressed: `shift`, `control`, `option`, `command`, comma separated.
#[rustfmt::skip]
const MODIFIERS: Argument = Argument { name: "modifiers", title: t("PhoneActions", "argument.phone.modifiers", "Modifiers"), kind: ArgKind::String, required: false, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
#[rustfmt::skip]
const REPEAT: Argument = Argument { name: "repeat", title: t("PhoneActions", "argument.phone.repeat", "Repeat"), kind: ArgKind::Int(Some((1, 100))), required: false, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
/// The pending approval's id, from the prompt.
#[rustfmt::skip]
const REQUEST: Argument = Argument { name: "request", title: t("PhoneActions", "argument.phone.request", "Request"), kind: ArgKind::String, required: true, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };
#[rustfmt::skip]
const CASES_DECISION: &[EnumCase] = &[EnumCase { value: "once", title: t("PhoneActions", "argument.phone.decision.once", "Allow Once") }, EnumCase { value: "session", title: t("PhoneActions", "argument.phone.decision.session", "Allow for This Session") }, EnumCase { value: "always", title: t("PhoneActions", "argument.phone.decision.always", "Always Allow") }, EnumCase { value: "deny", title: t("PhoneActions", "argument.phone.decision.deny", "Deny") }];
#[rustfmt::skip]
const DECISION: Argument = Argument { name: "decision", title: t("PhoneActions", "argument.phone.decision", "Answer"), kind: ArgKind::Enumeration(CASES_DECISION), required: true, suggestions: None, is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "phone.show",
        group: GROUP,
        title: t("PhoneActions", "action.phone.show", "Open Phone"),
        keywords: &["phone", "iphone", "simulator", "ios", "open", "device", "mirror", "screen"],
        category: "browser",
        symbol: "iphone",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone open",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.boot",
        group: GROUP,
        title: t("PhoneActions", "action.phone.boot", "Boot Phone"),
        keywords: &["phone", "iphone", "simulator", "ios", "boot", "start"],
        category: "browser",
        symbol: "power",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone boot",
        // The run waits for `simctl bootstatus` (tens of seconds), not the 2 s control-plane deadline.
        waits_for_result: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.screenshot",
        group: GROUP,
        title: t("PhoneActions", "action.phone.screenshot", "Take Phone Screenshot"),
        keywords: &["phone", "iphone", "simulator", "ios", "screenshot", "capture", "png"],
        category: "browser",
        symbol: "camera",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional(), args::PATH_5.optional(), DRIVER],
        cli_name: "phone screenshot",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.recordStart",
        group: GROUP,
        title: t("PhoneActions", "action.phone.recordStart", "Record Phone"),
        keywords: &["phone", "iphone", "simulator", "ios", "record", "video", "feedback", "bug"],
        category: "browser",
        symbol: "record.circle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone record",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.recordStop",
        group: GROUP,
        title: t("PhoneActions", "action.phone.recordStop", "Stop Phone Recording"),
        keywords: &["phone", "iphone", "simulator", "ios", "record", "stop", "video"],
        category: "browser",
        symbol: "stop.circle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::NOTES.optional()],
        cli_name: "phone stop",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.sendFeedback",
        group: GROUP,
        title: t("PhoneActions", "action.phone.sendFeedback", "Send Phone Recording to Chief"),
        keywords: &["phone", "iphone", "simulator", "ios", "feedback", "bug", "report", "chief", "send", "clip"],
        category: "browser",
        symbol: "paperplane",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::NOTES.optional()],
        cli_name: "phone feedback",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.openURL",
        group: GROUP,
        title: t("PhoneActions", "action.phone.openURL", "Open URL on Phone…"),
        keywords: &["phone", "iphone", "simulator", "ios", "url", "link", "deep link", "open"],
        category: "browser",
        symbol: "link",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::URL_5, args::DEVICE_2.optional()],
        cli_name: "phone open-url",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.paste",
        group: GROUP,
        title: t("PhoneActions", "action.phone.paste", "Copy Text to Phone…"),
        keywords: &["phone", "iphone", "simulator", "ios", "paste", "clipboard", "text", "copy"],
        category: "browser",
        symbol: "doc.on.clipboard",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::TEXT_6, args::DEVICE_2.optional()],
        cli_name: "phone paste",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.list",
        group: GROUP,
        title: t("PhoneActions", "action.phone.list", "List Phones"),
        keywords: &["phone", "iphone", "simulator", "ios", "list", "devices", "android", "emulator"],
        category: "browser",
        symbol: "list.bullet",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        cli_name: "phone list",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.shutdown",
        group: GROUP,
        title: t("PhoneActions", "action.phone.shutdown", "Shut Down Phone"),
        keywords: &["phone", "iphone", "simulator", "ios", "shutdown", "stop", "off"],
        category: "browser",
        symbol: "power",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone shutdown",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.tap",
        group: GROUP,
        title: t("PhoneActions", "action.phone.tap", "Tap Phone Screen…"),
        keywords: &["phone", "iphone", "simulator", "ios", "tap", "touch", "click"],
        category: "browser",
        symbol: "hand.tap",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::X.optional(), args::Y.optional(), args::DEVICE_2.optional(), ELEMENT, DRIVER],
        cli_name: "phone tap",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.swipe",
        group: GROUP,
        title: t("PhoneActions", "action.phone.swipe", "Swipe on Phone…"),
        keywords: &["phone", "iphone", "simulator", "ios", "swipe", "scroll", "drag"],
        category: "browser",
        symbol: "hand.draw",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::FROM_X, args::FROM_Y, args::TO_X, args::TO_Y, args::SECONDS.optional(), args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone swipe",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.type",
        group: GROUP,
        title: t("PhoneActions", "action.phone.type", "Type on Phone…"),
        keywords: &["phone", "iphone", "simulator", "ios", "type", "text", "keyboard"],
        category: "browser",
        symbol: "keyboard",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::TEXT_6, args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone type",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.button",
        group: GROUP,
        title: t("PhoneActions", "action.phone.button", "Press Phone Button…"),
        keywords: &["phone", "iphone", "simulator", "ios", "button", "home", "lock", "volume", "back"],
        category: "browser",
        symbol: "button.programmable",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::BUTTON, args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone button",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.ui",
        group: GROUP,
        title: t("PhoneActions", "action.phone.ui", "Read Phone Screen Elements"),
        keywords: &["phone", "iphone", "simulator", "ios", "accessibility", "ui", "tree", "elements", "inspect"],
        category: "browser",
        symbol: "list.bullet.rectangle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone ui",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.appearance",
        group: GROUP,
        title: t("PhoneActions", "action.phone.appearance", "Set Phone Appearance…"),
        keywords: &["phone", "iphone", "simulator", "ios", "dark mode", "light mode", "appearance", "theme"],
        category: "browser",
        symbol: "circle.lefthalf.filled",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::APPEARANCE, args::DEVICE_2.optional()],
        cli_name: "phone appearance",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.location",
        group: GROUP,
        title: t("PhoneActions", "action.phone.location", "Set Phone Location…"),
        keywords: &["phone", "iphone", "simulator", "ios", "location", "gps", "geo"],
        category: "browser",
        symbol: "location",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::LATITUDE, args::LONGITUDE, args::DEVICE_2.optional()],
        cli_name: "phone location",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.locale",
        group: GROUP,
        title: t("PhoneActions", "action.phone.locale", "Set Phone Language…"),
        keywords: &["phone", "iphone", "simulator", "ios", "locale", "language", "region"],
        category: "browser",
        symbol: "globe",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::LOCALE, args::DEVICE_2.optional()],
        cli_name: "phone locale",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.install",
        group: GROUP,
        title: t("PhoneActions", "action.phone.install", "Install App on Phone…"),
        keywords: &["phone", "iphone", "simulator", "ios", "install", "app", "apk", "ipa"],
        category: "browser",
        symbol: "square.and.arrow.down",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::PATH_6, args::DEVICE_2.optional()],
        cli_name: "phone install",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.launch",
        group: GROUP,
        title: t("PhoneActions", "action.phone.launch", "Launch App on Phone…"),
        keywords: &["phone", "iphone", "simulator", "ios", "launch", "run", "app", "open"],
        category: "browser",
        symbol: "play",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::APP_3, args::DEVICE_2.optional()],
        cli_name: "phone launch",
        // An iPhone Use approval can hold the run until the person answers.
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.rotate",
        group: GROUP,
        title: t("PhoneActions", "action.phone.rotate", "Rotate Phone"),
        keywords: &["phone", "iphone", "simulator", "ios", "rotate", "landscape", "portrait", "orientation"],
        category: "browser",
        symbol: "rotate.right",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone rotate",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.logs",
        group: GROUP,
        title: t("PhoneActions", "action.phone.logs", "Show Phone Logs"),
        keywords: &["phone", "iphone", "simulator", "ios", "logs", "console", "logcat", "os_log"],
        category: "browser",
        symbol: "text.alignleft",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional()],
        cli_name: "phone logs",
        ..Action::DEFAULT
    },
    Action {
        id: "phone.doubleTap",
        group: GROUP,
        title: t("PhoneActions", "action.phone.doubleTap", "Double-Tap Phone Screen…"),
        description: Some("Double-tap the phone's screen at x, y (points) or at an element id from `phone ui`."),
        keywords: &["phone", "iphone", "simulator", "ios", "double tap", "tap", "zoom", "iphone use"],
        category: "browser",
        symbol: "hand.tap",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::X.optional(), args::Y.optional(), args::DEVICE_2.optional(), ELEMENT, DRIVER],
        cli_name: "phone double-tap",
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.longPress",
        group: GROUP,
        title: t("PhoneActions", "action.phone.longPress", "Long-Press Phone Screen…"),
        description: Some("Touch and hold the phone's screen at x, y (points) or at an element id from `phone ui`, for seconds (default 1)."),
        keywords: &["phone", "iphone", "simulator", "ios", "long press", "hold", "touch", "context menu", "iphone use"],
        category: "browser",
        symbol: "hand.point.up",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::X.optional(), args::Y.optional(), args::SECONDS.optional(), args::DEVICE_2.optional(), ELEMENT, DRIVER],
        cli_name: "phone long-press",
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.drag",
        group: GROUP,
        title: t("PhoneActions", "action.phone.drag", "Drag on Phone…"),
        description: Some("Touch the phone's screen at fromX, fromY, hold still for hold seconds (default 0), then move to toX, toY over seconds and let go. Points."),
        keywords: &["phone", "iphone", "simulator", "ios", "drag", "move", "reorder", "slider", "iphone use"],
        category: "browser",
        symbol: "hand.draw",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::FROM_X, args::FROM_Y, args::TO_X, args::TO_Y, args::SECONDS.optional(), HOLD, args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone drag",
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.key",
        group: GROUP,
        title: t("PhoneActions", "action.phone.key", "Press Key on Phone…"),
        description: Some("Press a key on the phone's keyboard (return, delete, escape, tab, space, arrows, home, end), with modifiers held (shift, control, option, command), repeat times."),
        keywords: &["phone", "iphone", "simulator", "ios", "key", "keyboard", "return", "enter", "delete", "arrow", "iphone use"],
        category: "browser",
        symbol: "keyboard",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[KEY, MODIFIERS, REPEAT, args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone key",
        waits_for_person: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.status",
        group: GROUP,
        title: t("PhoneActions", "action.phone.status", "Show Phone Status"),
        description: Some("One phone's state: booted or connected, screen size in points, the inputs it takes, its real-phone drivers and their readiness, and what iPhone Use allows for it."),
        keywords: &["phone", "iphone", "simulator", "ios", "status", "state", "driver", "screen size", "iphone use"],
        category: "browser",
        symbol: "info.circle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[args::DEVICE_2.optional(), DRIVER],
        cli_name: "phone status",
        waits_for_result: true,
        ..Action::DEFAULT
    },
    Action {
        id: "phone.approve",
        group: GROUP,
        title: t("PhoneActions", "action.phone.approve", "Answer iPhone Use Request…"),
        description: Some("Answer an agent's pending request to use a phone: once, for its session, always, or deny. The person's answer: agents never answer their own request."),
        keywords: &["phone", "iphone", "iphone use", "approve", "allow", "deny", "agent", "request"],
        category: "agents",
        symbol: "checkmark.shield",
        surfaces: PALETTE | KEYBOARD,
        // SECURITY: an approval grants an agent the phone, so it stays the person's: never an MCP tool,
        // and the app runs it only from the person's own input (`is_person_only`).
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noObject"), mcp_exemption: Some("credentials"), ..SurfacePlan::DEFAULT },
        arguments: &[REQUEST, DECISION],
        cli_name: "phone approve",
        is_person_only: true,
        ..Action::DEFAULT
    },
];
