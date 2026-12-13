//! cmux iPhone Use: the `ip_*` tools (plans/cmux-next/iphone-use.md). Agents see and drive
//! iPhones and simulators the way Computer Use's `cu_*` tools drive Mac apps. Each tool runs one
//! of the app's `phone.*` actions over the app socket (`action.run`, the CLI's contract with
//! `origin: "mcp"`), so the app's PhoneService, its drivers and its iPhone Use policy
//! (`iphoneUse.mode`, approvals) decide; nothing here touches a phone itself.
//!
//! An acting tool returns the screen after it settles (`observe`, on by default; scripts turn it
//! off, `code_mode::iphone_use`), as an MCP image scaled so one image pixel is one point, the
//! space taps use. Failures come back as one short reason and the next step, with the app's own
//! words kept in `details` for logs.

use std::time::Duration;

use cmux_json::JsonSet as _;
use serde_json::{Map, Value, json};

use super::super::app::{ActionName, PERSON_RUN_TIMEOUT, WAITING_RUN_TIMEOUT, action_run_params};
use super::transport::{CallFailure, FailureKind};
use super::{Backend, Server, envelope, tool_error};

/// The family's prefix: `ip_tap`, `ip.tap` in a script, `cmux.docs("ip")`.
pub(super) const FAMILY: &str = "ip";

pub(super) const LIST_PHONES: &str = "ip_list_phones";
pub(super) const STATUS: &str = "ip_status";
pub(super) const SCREENSHOT: &str = "ip_screenshot";
pub(super) const GET_UI_TREE: &str = "ip_get_ui_tree";
pub(super) const TAP: &str = "ip_tap";
pub(super) const DOUBLE_TAP: &str = "ip_double_tap";
pub(super) const LONG_PRESS: &str = "ip_long_press";
pub(super) const SWIPE: &str = "ip_swipe";
pub(super) const DRAG: &str = "ip_drag";
pub(super) const TYPE_TEXT: &str = "ip_type_text";
pub(super) const PRESS_KEY: &str = "ip_press_key";
pub(super) const PRESS_BUTTON: &str = "ip_press_button";
pub(super) const OPEN_URL: &str = "ip_open_url";
pub(super) const LAUNCH_APP: &str = "ip_launch_app";
pub(super) const BOOT: &str = "ip_boot";
pub(super) const WAIT: &str = "ip_wait";
pub(super) const BATCH: &str = "ip_batch";

/// The tools whose result carries the screen after acting (`observe`).
pub(super) const OBSERVES: &[&str] = &[
    TAP,
    DOUBLE_TAP,
    LONG_PRESS,
    SWIPE,
    DRAG,
    TYPE_TEXT,
    PRESS_KEY,
    PRESS_BUTTON,
    OPEN_URL,
    LAUNCH_APP,
    BOOT,
    WAIT,
    BATCH,
];

/// The app's phone actions an `ip_*` tool runs: MCP lists the tool, not `app_phone_*` too
/// (`action_tools::from_list`), so an agent sees one way to tap. The rest of the phone actions
/// (appearance, location, install, record, ...) stay `app_phone_*` tools.
pub(super) const COVERED_ACTIONS: &[(&str, &str)] = &[
    ("phone.list", LIST_PHONES),
    ("phone.status", STATUS),
    ("phone.screenshot", SCREENSHOT),
    ("phone.ui", GET_UI_TREE),
    ("phone.tap", TAP),
    ("phone.doubleTap", DOUBLE_TAP),
    ("phone.longPress", LONG_PRESS),
    ("phone.swipe", SWIPE),
    ("phone.drag", DRAG),
    ("phone.type", TYPE_TEXT),
    ("phone.key", PRESS_KEY),
    ("phone.button", PRESS_BUTTON),
    ("phone.openURL", OPEN_URL),
    ("phone.launch", LAUNCH_APP),
    ("phone.boot", BOOT),
];

/// The `ip_*` tool that runs the app action `id`, when one does.
pub(super) fn covering_tool(id: &str) -> Option<&'static str> {
    COVERED_ACTIONS.iter().find(|(action, _)| *action == id).map(|(_, tool)| *tool)
}

/// Whether `name` is one of the `ip_*` tools.
pub(super) fn is_tool(name: &str) -> bool {
    TOOLS.iter().any(|tool| tool.name == name)
}

/// How long the screen gets to settle before an acting tool's `observe` screenshot: a tap's
/// highlight and most UIKit transitions end within it.
const SETTLE: Duration = Duration::from_millis(250);
/// `ip_wait`'s default and longest wait.
const DEFAULT_WAIT_MS: u64 = 500;
const MAX_WAIT_MS: u64 = 10_000;
/// The most steps one `ip_batch` runs.
const MAX_BATCH_STEPS: usize = 50;
/// The most characters of the app's own failure text kept in an error's details.
const MAX_DETAIL: usize = 2000;

/// What a tool does with the phone, for its annotations.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Reads,
    Acts,
}

/// One `ip_*` tool.
pub(super) struct IpTool {
    pub name: &'static str,
    title: &'static str,
    description: &'static str,
    /// The app action's CLI name (`phone tap`); `None` for a tool made of others (wait, batch).
    action: Option<&'static str>,
    kind: Kind,
    /// The tool's own arguments (JSON schema properties) and which are required; `phone` and
    /// `driver` (and `observe` for an acting tool) are added to every one.
    properties: fn() -> Value,
    required: &'static [&'static str],
}

fn number(description: &str) -> Value {
    json!({"type": "number", "minimum": 0, "description": description})
}

fn point_properties() -> Value {
    json!({
        "x": number("Points from the screen's left edge, as in ip_screenshot's image."),
        "y": number("Points from the screen's top edge."),
        "element": {
            "type": "string",
            "minLength": 1,
            "description": "An element id from ip_get_ui_tree, instead of x and y: the action uses its center. Prefer it: it survives layout changes.",
        },
    })
}

fn none() -> Value {
    json!({})
}

pub(super) static TOOLS: &[IpTool] = &[
    IpTool {
        name: LIST_PHONES,
        title: "List phones",
        description: "The iPhones, simulators and Android phones this Mac sees: id (sim:<udid>, dev:<udid>), name, model, OS, whether it is ready, and the inputs it takes (touch, keyboard, buttons, ui). Start here; pass an id as phone to the other ip_* tools.",
        action: Some("phone list"),
        kind: Kind::Reads,
        properties: none,
        required: &[],
    },
    IpTool {
        name: STATUS,
        title: "Phone status",
        description: "One phone: booted or connected, screen size in points, the inputs it takes, its real-phone drivers (xctest, bluetooth, mirroring) and whether each is ready, and what iPhone Use allows an agent to do with it now (allow, ask, deny and why).",
        action: Some("phone status"),
        kind: Kind::Reads,
        properties: none,
        required: &[],
    },
    IpTool {
        name: SCREENSHOT,
        title: "Screenshot a phone",
        description: "The phone's screen as an image, scaled so one image pixel is one point (the coordinates ip_tap takes); full: true keeps every pixel.",
        action: Some("phone screenshot"),
        kind: Kind::Reads,
        properties: || json!({"full": {"type": "boolean", "description": "Every pixel instead of one per point (2-3x larger)."}}),
        required: &[],
    },
    IpTool {
        name: GET_UI_TREE,
        title: "Read a phone's screen elements",
        description: "The front app's accessibility tree: each element's id, role, label, value and frame in points. Act on an element by its id (element) rather than by pixels when you can. format: outline (default, one line per element) or json.",
        action: Some("phone ui"),
        kind: Kind::Reads,
        properties: || json!({"format": {"type": "string", "enum": ["outline", "json"], "description": "outline (default) or json."}}),
        required: &[],
    },
    IpTool {
        name: TAP,
        title: "Tap a phone's screen",
        description: "Tap at x, y (points) or at an element from ip_get_ui_tree.",
        action: Some("phone tap"),
        kind: Kind::Acts,
        properties: point_properties,
        required: &[],
    },
    IpTool {
        name: DOUBLE_TAP,
        title: "Double-tap a phone's screen",
        description: "Double-tap at x, y (points) or at an element: zoom a map or photo, select a word.",
        action: Some("phone double-tap"),
        kind: Kind::Acts,
        properties: point_properties,
        required: &[],
    },
    IpTool {
        name: LONG_PRESS,
        title: "Long-press a phone's screen",
        description: "Touch and hold at x, y (points) or at an element for seconds (default 1): context menus, Home Screen editing, text selection.",
        action: Some("phone long-press"),
        kind: Kind::Acts,
        properties: || {
            let mut properties = point_properties();
            properties.set("seconds", number("How long to hold, 0.5 to 30 (default 1)."));
            properties
        },
        required: &[],
    },
    IpTool {
        name: SWIPE,
        title: "Swipe on a phone",
        description: "Swipe from from_x, from_y to to_x, to_y (points) over seconds (default 0.3): scroll, page, dismiss. A fast short swipe flicks; a slower one scrolls exactly.",
        action: Some("phone swipe"),
        kind: Kind::Acts,
        properties: || {
            json!({
                "from_x": number("Start, points from the left."),
                "from_y": number("Start, points from the top."),
                "to_x": number("End, points from the left."),
                "to_y": number("End, points from the top."),
                "seconds": number("How long the swipe takes (default 0.3)."),
            })
        },
        required: &["from_x", "from_y", "to_x", "to_y"],
    },
    IpTool {
        name: DRAG,
        title: "Drag on a phone",
        description: "Touch at from_x, from_y, hold still for hold seconds (0.6 lifts an icon or a list row), then move to to_x, to_y over seconds and let go: reorder, move a slider, drag and drop.",
        action: Some("phone drag"),
        kind: Kind::Acts,
        properties: || {
            json!({
                "from_x": number("Start, points from the left."),
                "from_y": number("Start, points from the top."),
                "to_x": number("End, points from the left."),
                "to_y": number("End, points from the top."),
                "seconds": number("How long the move takes (default 0.3)."),
                "hold": number("Seconds to hold still before moving (default 0)."),
            })
        },
        required: &["from_x", "from_y", "to_x", "to_y"],
    },
    IpTool {
        name: TYPE_TEXT,
        title: "Type on a phone",
        description: "Type text into the focused field (tap the field first). Never type a password or a code the person did not give you for this.",
        action: Some("phone type"),
        kind: Kind::Acts,
        properties: || json!({"text": {"type": "string", "minLength": 1, "description": "The text."}}),
        required: &["text"],
    },
    IpTool {
        name: PRESS_KEY,
        title: "Press a key on a phone",
        description: "Press a key on the phone's keyboard: return, delete, escape, tab, space, up, down, left, right, home, end; with modifiers held (shift, control, option, command) and repeat times.",
        action: Some("phone key"),
        kind: Kind::Acts,
        properties: || {
            json!({
                "key": {"type": "string", "enum": ["return", "delete", "escape", "tab", "space", "up", "down", "left", "right", "home", "end"]},
                "modifiers": {"type": "array", "items": {"type": "string", "enum": ["shift", "control", "option", "command"]}},
                "repeat": {"type": "integer", "minimum": 1, "maximum": 100, "description": "Presses (default 1)."},
            })
        },
        required: &["key"],
    },
    IpTool {
        name: PRESS_BUTTON,
        title: "Press a phone's button",
        description: "Press a hardware button: home (go to the Home Screen), lock, volume-up, volume-down, siri, app-switch.",
        action: Some("phone button"),
        kind: Kind::Acts,
        properties: || json!({"button": {"type": "string", "enum": ["home", "lock", "volume-up", "volume-down", "siri", "app-switch"]}}),
        required: &["button"],
    },
    IpTool {
        name: OPEN_URL,
        title: "Open a URL on a phone",
        description: "Open a URL or deep link (https://..., an app's own scheme) on the phone.",
        action: Some("phone open-url"),
        kind: Kind::Acts,
        properties: || json!({"url": {"type": "string", "minLength": 1, "description": "A URL with a scheme."}}),
        required: &["url"],
    },
    IpTool {
        name: LAUNCH_APP,
        title: "Launch an app on a phone",
        description: "Launch an installed app by its bundle id (com.apple.Preferences is Settings, com.apple.mobilesafari Safari, com.apple.mobilenotes Notes).",
        action: Some("phone launch"),
        kind: Kind::Acts,
        properties: || json!({"bundle_id": {"type": "string", "minLength": 1, "description": "The app's bundle id."}}),
        required: &["bundle_id"],
    },
    IpTool {
        name: BOOT,
        title: "Boot a simulator",
        description: "Boot a simulator (phone: its sim: id from ip_list_phones) and wait until it is ready. Real phones are not booted.",
        action: Some("phone boot"),
        kind: Kind::Acts,
        properties: none,
        required: &[],
    },
    IpTool {
        name: WAIT,
        title: "Wait for a phone's screen",
        description: "Wait ms milliseconds (default 500, at most 10000) for an animation or a load, then look (observe). Scripts have no timers: use this.",
        action: None,
        kind: Kind::Reads,
        properties: || json!({"ms": {"type": "integer", "minimum": 0, "maximum": MAX_WAIT_MS}}),
        required: &[],
    },
    IpTool {
        name: BATCH,
        title: "Run several phone steps",
        description: "Run steps in order on one phone, each {action: tap|double_tap|long_press|swipe|drag|type_text|press_key|press_button|open_url|launch_app|wait, ...its arguments}, stopping at the first that fails; one screenshot after the last (observe). The reply lists every step (done, failed or not_run) and stopped_at.",
        action: None,
        kind: Kind::Acts,
        properties: || {
            json!({
                "steps": {
                    "type": "array",
                    "minItems": 1,
                    "maxItems": MAX_BATCH_STEPS,
                    "items": {"type": "object", "required": ["action"], "properties": {"action": {"type": "string"}}},
                },
            })
        },
        required: &["steps"],
    },
];

/// The rules every `ip_*` description carries once (`cmux.docs("ip")` has them as the family's).
pub(super) const RULES: &str = "cmux iPhone Use: see and drive the iPhones and simulators this \
    Mac sees, without taking the person's focus. Loop: ip_list_phones, then ip_screenshot or \
    ip_get_ui_tree, act (prefer element ids from the tree), and check the screen after. \
    Coordinates are points from the screen's top-left, as in ip_screenshot's image. Never type a \
    password or a one-time code, and stop before sending a message, paying, buying, deleting or \
    changing an account or security setting that the person did not ask for: say what is left. \
    A refused call (iphone_use_off, phone_never_allowed, approval_denied) is final: tell the \
    person which setting in Settings > Computer Use > iPhone Use would allow it.";

impl IpTool {
    pub(super) fn descriptor_json(&self) -> Value {
        let mut fields = match (self.properties)() {
            Value::Object(fields) => fields,
            _ => Map::new(),
        };
        if self.name != LIST_PHONES {
            fields.insert(
                "phone".into(),
                json!({
                    "type": "string",
                    "minLength": 1,
                    "description": "The phone's id from ip_list_phones (sim:<udid>, dev:<udid>) or its name. Default: the phone this workspace shows, else the booted one.",
                }),
            );
        }
        if (self.action.is_some() && !matches!(self.name, LIST_PHONES | BOOT)) || self.name == BATCH
        {
            fields.insert(
                "driver".into(),
                json!({
                    "type": "string",
                    "enum": ["xctest", "bluetooth", "mirroring"],
                    "description": "Real phones only: the driver to use. Default: the first ready one (ip_status lists them).",
                }),
            );
        }
        if OBSERVES.contains(&self.name) {
            fields.insert(
                "observe".into(),
                json!({
                    "type": "boolean",
                    "description": "Return the screen after acting (default true; false in a cmux_exec script).",
                }),
            );
        }
        json!({
            "name": self.name,
            "title": self.title,
            "description": format!("{} {RULES}", self.description),
            "inputSchema": {
                "type": "object",
                "properties": fields,
                "required": self.required,
                "additionalProperties": false,
            },
            "annotations": {
                "title": self.title,
                "readOnlyHint": self.kind == Kind::Reads,
                "destructiveHint": false,
                "idempotentHint": self.kind == Kind::Reads,
                "openWorldHint": false,
            },
        })
    }
}

pub(super) fn descriptors() -> Vec<Value> {
    TOOLS.iter().map(IpTool::descriptor_json).collect()
}

pub(super) fn find(name: &str) -> Option<&'static IpTool> {
    TOOLS.iter().find(|tool| tool.name == name)
}

/// A refusal before anything ran: a bad argument.
fn usage(message: impl Into<String>) -> Value {
    tool_error(envelope(super::v2_tools::invalid(message), "not_run", None))
}

/// `value` as the number text the phone actions read (they take points as strings, so a point
/// may have a fraction).
fn number_text(name: &str, value: &Value) -> Result<String, String> {
    let number = value.as_f64().filter(|n| n.is_finite() && *n >= 0.0);
    let number = number.ok_or_else(|| format!("{name} must be a number of at least 0"))?;
    Ok(format_number(number))
}

fn format_number(number: f64) -> String {
    if number.fract() == 0.0 && number.abs() < 1e15 {
        format!("{}", number as i64)
    } else {
        format!("{number}")
    }
}

fn text(arguments: &Map<String, Value>, name: &str) -> Result<Option<String>, String> {
    match arguments.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) if !text.is_empty() => Ok(Some(text.clone())),
        Some(_) => Err(format!("{name} must be a non-empty string")),
    }
}

/// The action's arguments for a tool call (the catalog's names: `device`, `fromX`, `app`), or why
/// the call is wrong.
fn action_args(
    tool: &IpTool,
    arguments: &Map<String, Value>,
) -> Result<Map<String, Value>, String> {
    let mut args = Map::new();
    let known = (tool.properties)();
    for (name, value) in arguments {
        match name.as_str() {
            "phone" => {
                let phone = text(arguments, "phone")?;
                if let Some(phone) = phone {
                    args.insert("device".into(), json!(phone));
                }
            }
            "driver" if tool.action.is_some() && !matches!(tool.name, LIST_PHONES | BOOT) => {
                let driver = text(arguments, "driver")?;
                match driver.as_deref() {
                    None => {}
                    Some(driver @ ("xctest" | "bluetooth" | "mirroring")) => {
                        args.insert("driver".into(), json!(driver));
                    }
                    Some(other) => {
                        return Err(format!(
                            "driver {other:?} is not one of xctest, bluetooth, mirroring"
                        ));
                    }
                }
            }
            "observe" if OBSERVES.contains(&tool.name) => {
                if !value.is_boolean() {
                    return Err("observe must be true or false".into());
                }
            }
            "x" | "y" | "seconds" | "hold" => {
                args.insert(name.clone(), json!(number_text(name, value)?));
            }
            "from_x" | "from_y" | "to_x" | "to_y" => {
                let wire = match name.as_str() {
                    "from_x" => "fromX",
                    "from_y" => "fromY",
                    "to_x" => "toX",
                    _ => "toY",
                };
                args.insert(wire.into(), json!(number_text(name, value)?));
            }
            "element" | "text" | "url" | "button" | "key" => {
                let value = text(arguments, name)?.unwrap_or_default();
                args.insert(name.clone(), json!(value));
            }
            "bundle_id" => {
                args.insert("app".into(), json!(text(arguments, name)?.unwrap_or_default()));
            }
            "modifiers" => {
                let words = match value {
                    Value::Array(items) => items
                        .iter()
                        .map(|item| item.as_str().map(str::to_owned))
                        .collect::<Option<Vec<_>>>(),
                    Value::String(text) => Some(vec![text.clone()]),
                    _ => None,
                };
                let words =
                    words.ok_or("modifiers must be a list of shift, control, option, command")?;
                for word in words.iter().flat_map(|w| w.split([',', '+', ' '])) {
                    if !word.trim().is_empty()
                        && !matches!(word.trim(), "shift" | "control" | "option" | "command")
                    {
                        return Err(format!(
                            "modifier {word:?} is not one of shift, control, option, command"
                        ));
                    }
                }
                args.insert("modifiers".into(), json!(words.join(",")));
            }
            "repeat" => {
                let repeat = value.as_u64().filter(|n| (1..=100).contains(n));
                let repeat = repeat.ok_or("repeat must be a whole number from 1 to 100")?;
                args.insert("repeat".into(), json!(repeat));
            }
            "full" | "format" if known.get(name).is_some() => {}
            _ => return Err(format!("{} has no argument {name:?}", tool.name)),
        }
    }
    if matches!(tool.name, TAP | DOUBLE_TAP | LONG_PRESS) {
        let point = args.contains_key("x") && args.contains_key("y");
        let element = args.contains_key("element");
        if point == element {
            return Err(format!(
                "{} takes x and y, or element (an id from ip_get_ui_tree): one of the two",
                tool.name
            ));
        }
    }
    for required in tool.required {
        if !arguments.contains_key(*required) {
            return Err(format!("{} needs {required}", tool.name));
        }
    }
    Ok(args)
}

/// The app's error, as one short reason and the next step for the agent: no stderr walls or
/// CoreDevice dictionaries. The app's own words stay in `details.detail`, cut to [`MAX_DETAIL`].
pub(super) fn phone_failure(tool: &str, failure: CallFailure) -> Value {
    let code = failure.error["code"].as_str().unwrap_or("phone.failed").to_owned();
    let raw = failure.error.get("message").and_then(Value::as_str).unwrap_or_default().to_owned();
    let lower = raw.to_ascii_lowercase();
    let state = if failure.kind == FailureKind::Rejected && code != "timeout" {
        "rejected"
    } else {
        failure.kind.state()
    };
    let (code, message) = match () {
        () if matches!(code.as_str(), "iphone_use_off" | "phone_never_allowed" | "approval_denied")
            || lower.contains("iphone use is off") =>
        {
            let message = if raw.is_empty() { "iPhone Use refused this call." } else { raw.as_str() };
            (code.clone(), first_sentence(message, "Tell the person; do not retry."))
        }
        () if code == "not_found"
            || code == "action.not_found"
            || lower.contains("no such action")
            || lower.contains("unknown action")
            || lower.contains("no cli action") =>
        {
            (
                "ip.app_too_old".into(),
                format!(
                    "This cmux app has no {tool} yet. Ask the person to update cmux; ip_list_phones and ip_screenshot may still work."
                ),
            )
        }
        () if code.starts_with("transport.") || code.starts_with("app.transport") || code == "app.unavailable" => (
            "ip.app_unreachable".into(),
            "cmux is not answering. Ask the person to open cmux, then try again.".into(),
        ),
        () if code == "timeout" || code == "app.timeout" || lower.contains("did not finish") => (
            "ip.timeout".into(),
            "The phone did not answer in time (a slow phone, or an approval the person has not answered). Call ip_status before trying again.".into(),
        ),
        () if lower.contains("unknown phone") || lower.contains("unknown device") || lower.contains("no phone") => (
            "ip.unknown_phone".into(),
            "No phone has that id or name. Call ip_list_phones and pass one of its ids as phone.".into(),
        ),
        () if lower.contains("outside") => (
            "ip.outside_screen".into(),
            "That point is outside the screen. Use points from the top-left of ip_screenshot's image.".into(),
        ),
        () if lower.contains("element") && (lower.contains("not found") || lower.contains("no element")) => (
            "ip.element_not_found".into(),
            "No element has that id now (the screen changed). Read ip_get_ui_tree again and use a current id.".into(),
        ),
        () if lower.contains("unsupported") || lower.contains("cannot") || lower.contains("not supported") || lower.contains("does not support") => (
            "ip.unsupported".into(),
            "This phone cannot do that with what it has now. ip_status lists the inputs it takes and which drivers are ready.".into(),
        ),
        () if lower.contains("not booted") || lower.contains("shutdown") || lower.contains("not ready") => (
            "ip.not_ready".into(),
            "The phone is not ready. Boot a simulator with ip_boot; for a real iPhone, ask the person to unlock and connect it.".into(),
        ),
        () => (code.clone(), first_sentence(&raw, "Call ip_status to see what the phone takes.")),
    };
    let mut error = json!({"code": code, "message": message, "retryable": false, "details": {}});
    if !raw.is_empty() {
        let detail: String = raw.chars().take(MAX_DETAIL).collect();
        error.set("details", json!({"detail": detail}));
    }
    tool_error(envelope(error, state, failure.idempotency_key.as_deref()))
}

/// The first sentence (or line) of `text`, at most 200 characters, then `next`.
fn first_sentence(text: &str, next: &str) -> String {
    let line = text.lines().map(str::trim).find(|line| !line.is_empty()).unwrap_or("");
    let sentence = line.split_inclusive(". ").next().unwrap_or(line).trim_end();
    let mut short: String = sentence.chars().take(200).collect();
    if short.is_empty() {
        short = "The phone refused the call.".into();
    }
    if !short.ends_with('.') {
        short.push('.');
    }
    format!("{short} {next}")
}

/// The answer's fields (`action.run`'s `result`).
fn result_of(value: Value) -> Value {
    match value {
        Value::Object(mut fields) => match fields.remove("result") {
            Some(result) if result.is_object() => result,
            _ => Value::Object(fields),
        },
        other => other,
    }
}

/// A field the app sends as JSON text (`devices`, `tree`), as JSON.
fn parsed(result: &mut Value, field: &str) {
    if let Some(text) = result.get(field).and_then(Value::as_str)
        && let Ok(value) = serde_json::from_str::<Value>(text)
    {
        result.set(field, value);
    }
}

/// Points per image pixel of a phone screenshot `w` x `h` pixels: the app's `scale` when it
/// says, else the iPhone's (2x below 900 px on the short side, 3x up to 1400, iPads 2x).
fn screen_scale(result: &Value, w: u32, h: u32) -> f64 {
    if let Some(scale) = result.get("scale").and_then(Value::as_f64).filter(|s| *s >= 1.0) {
        return scale;
    }
    let short = w.min(h);
    if short > 900 && short <= 1400 { 3.0 } else { 2.0 }
}

/// A text block and an image block, with no structured content: `cmux_exec` moves the image to
/// a placeholder (code_mode `script_answer`), as it does a Computer Use screenshot.
fn with_image(value: &Value, image: Option<Value>) -> Value {
    let mut content = vec![json!({"type": "text", "text": value.to_string()})];
    content.extend(image);
    json!({"content": content, "isError": false})
}

/// The screenshot file the app saved, as an MCP image (PNG): one pixel per point unless `full`.
/// `None` and a note when it cannot be read here (a server on another machine than the app).
fn image_of(result: &mut Value, full: bool) -> Option<Value> {
    use base64::Engine as _;
    let path = result.get("path").and_then(Value::as_str)?.to_owned();
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(_) => {
            result.set("note", json!("the screenshot is saved on the Mac running cmux at path"));
            return None;
        }
    };
    let (w, h) = png_size(&bytes).unwrap_or((0, 0));
    let (data, out_w, out_h) = if full || w == 0 {
        (bytes, w, h)
    } else {
        let scale = screen_scale(result, w, h);
        let edge = (f64::from(w.max(h)) / scale).round() as u32;
        match acpmux::model_copies::downscale_unmarked(std::io::Cursor::new(&bytes), edge.max(1)) {
            Some((scaled, out_w, out_h)) => (scaled, out_w, out_h),
            None => (bytes, w, h),
        }
    };
    if out_w > 0 {
        result.set("width", json!(out_w));
        result.set("height", json!(out_h));
        result.set("pixels", json!({"width": w, "height": h}));
    }
    Some(json!({
        "type": "image",
        "data": base64::engine::general_purpose::STANDARD.encode(&data),
        "mimeType": "image/png",
    }))
}

fn png_size(bytes: &[u8]) -> Option<(u32, u32)> {
    let reader = png::Decoder::new(std::io::Cursor::new(bytes)).read_info().ok()?;
    Some((reader.info().width, reader.info().height))
}

/// The tree as one line per element: `- [id] Role "label" = value (x,y wxh)`, indented by depth.
fn outline(tree: &Value) -> String {
    fn walk(element: &Value, depth: usize, out: &mut String, lines: &mut usize) {
        if *lines >= 2000 || depth > 64 {
            return;
        }
        *lines += 1;
        let field = |name: &str| element.get(name).and_then(Value::as_str).unwrap_or_default();
        out.push_str(&"  ".repeat(depth));
        out.push_str("- ");
        let id = element.get("id").map(|id| match id {
            Value::String(id) => id.clone(),
            other => other.to_string(),
        });
        if let Some(id) = id.filter(|id| !id.is_empty()) {
            out.push_str(&format!("[{id}] "));
        }
        out.push_str(field("role"));
        if !field("label").is_empty() {
            out.push_str(&format!(" {:?}", field("label")));
        }
        if !field("identifier").is_empty() {
            out.push_str(&format!(" #{}", field("identifier")));
        }
        if !field("value").is_empty() {
            out.push_str(&format!(" = {:?}", field("value")));
        }
        let frame = &element["frame"];
        if let (Some(x), Some(y), Some(w), Some(h)) = (
            frame["x"].as_f64(),
            frame["y"].as_f64(),
            frame["width"].as_f64(),
            frame["height"].as_f64(),
        ) {
            out.push_str(&format!(
                " ({},{} {}x{})",
                format_number(x.round()),
                format_number(y.round()),
                format_number(w.round()),
                format_number(h.round())
            ));
        }
        out.push('\n');
        for child in element["children"].as_array().into_iter().flatten() {
            walk(child, depth + 1, out, lines);
        }
    }
    let mut out = String::new();
    let mut lines = 0;
    walk(tree, 0, &mut out, &mut lines);
    out
}

impl<B: Backend> Server<B> {
    /// Runs an `ip_*` tool; `None` for any other name.
    pub(super) fn call_iphone(&self, name: &str, arguments: &Map<String, Value>) -> Option<Value> {
        let tool = find(name)?;
        Some(match tool.name {
            WAIT => self.ip_wait(arguments),
            BATCH => self.ip_batch(arguments),
            _ => self.ip_action(tool, arguments),
        })
    }

    /// One `phone.*` action run: `Ok(result fields)` or the tool error.
    fn ip_run(&self, tool: &IpTool, args: Map<String, Value>) -> Result<Value, Value> {
        let Some(cli_name) = tool.action else {
            return Err(usage(format!("{} runs no app action", tool.name)));
        };
        let mut params = action_run_params(cli_name, ActionName::Cli, "mcp");
        if !args.is_empty() {
            params.insert("args".into(), Value::Object(args));
        }
        // An acting or seeing call can wait on the person's iPhone Use approval.
        let timeout =
            if tool.name == LIST_PHONES { WAITING_RUN_TIMEOUT } else { PERSON_RUN_TIMEOUT };
        let mutation = tool.kind == Kind::Acts;
        self.backend
            .app("action.run", Value::Object(params), timeout, None, mutation)
            .map(result_of)
            .map_err(|failure| phone_failure(tool.name, failure))
    }

    /// The phone's screen now, as an image, or a note why not.
    fn ip_look(
        &self,
        phone: Option<&Value>,
        driver: Option<&Value>,
        full: bool,
    ) -> (Value, Option<Value>) {
        let mut args = Map::new();
        if let Some(phone) = phone.and_then(Value::as_str) {
            args.insert("device".into(), json!(phone));
        }
        if let Some(driver) = driver.and_then(Value::as_str) {
            args.insert("driver".into(), json!(driver));
        }
        let Some(screenshot) = find(SCREENSHOT) else { return (Value::Null, None) };
        match self.ip_run(screenshot, args) {
            Ok(mut result) => {
                let image = image_of(&mut result, full);
                (result, image)
            }
            Err(error) => {
                let message = error.pointer("/structuredContent/error/message").cloned();
                (json!({"screenshot_failed": message}), None)
            }
        }
    }

    fn ip_action(&self, tool: &IpTool, arguments: &Map<String, Value>) -> Value {
        let args = match action_args(tool, arguments) {
            Ok(args) => args,
            Err(message) => return usage(message),
        };
        let mut result = match self.ip_run(tool, args) {
            Ok(result) => result,
            Err(error) => return error,
        };
        match tool.name {
            LIST_PHONES => {
                parsed(&mut result, "devices");
                super::success(result, false)
            }
            STATUS => super::success(result, false),
            SCREENSHOT => {
                let full = arguments.get("full").and_then(Value::as_bool).unwrap_or(false);
                let image = image_of(&mut result, full);
                with_image(&result, image)
            }
            GET_UI_TREE => {
                parsed(&mut result, "tree");
                let format = arguments.get("format").and_then(Value::as_str).unwrap_or("outline");
                if format == "outline" && result["tree"].is_object() {
                    let text = outline(&result["tree"]);
                    result.set("tree", json!(text));
                    result.set("format", json!("outline"));
                }
                super::success(result, false)
            }
            _ => {
                let observe = arguments.get("observe").and_then(Value::as_bool).unwrap_or(true);
                let mut answer = json!({"ok": true, "action": tool.name});
                if let Some(fields) = result.as_object().filter(|fields| !fields.is_empty()) {
                    answer.set("result", Value::Object(fields.clone()));
                }
                if !observe {
                    return with_image(&answer, None);
                }
                std::thread::sleep(SETTLE);
                let (screen, image) =
                    self.ip_look(arguments.get("phone"), arguments.get("driver"), false);
                answer.set("screen", screen);
                with_image(&answer, image)
            }
        }
    }

    fn ip_wait(&self, arguments: &Map<String, Value>) -> Value {
        if let Some(name) =
            arguments.keys().find(|name| !matches!(name.as_str(), "ms" | "phone" | "observe"))
        {
            return usage(format!("{WAIT} has no argument {name:?}"));
        }
        let ms = match arguments.get("ms") {
            None => DEFAULT_WAIT_MS,
            Some(value) => match value.as_u64().filter(|ms| *ms <= MAX_WAIT_MS) {
                Some(ms) => ms,
                None => return usage(format!("ms must be a whole number from 0 to {MAX_WAIT_MS}")),
            },
        };
        std::thread::sleep(Duration::from_millis(ms));
        let mut answer = json!({"ok": true, "waited_ms": ms});
        if arguments.get("observe").and_then(Value::as_bool).unwrap_or(true) {
            let (screen, image) = self.ip_look(arguments.get("phone"), None, false);
            answer.set("screen", screen);
            return with_image(&answer, image);
        }
        with_image(&answer, None)
    }

    fn ip_batch(&self, arguments: &Map<String, Value>) -> Value {
        if let Some(name) = arguments
            .keys()
            .find(|name| !matches!(name.as_str(), "steps" | "phone" | "driver" | "observe"))
        {
            return usage(format!("{BATCH} has no argument {name:?}"));
        }
        let Some(steps) = arguments.get("steps").and_then(Value::as_array) else {
            return usage(format!("{BATCH} needs steps, a list of {{action, ...}}"));
        };
        if steps.is_empty() || steps.len() > MAX_BATCH_STEPS {
            return usage(format!("{BATCH} takes 1 to {MAX_BATCH_STEPS} steps"));
        }
        let mut results = Vec::with_capacity(steps.len());
        let mut stopped_at = Value::Null;
        for (index, step) in steps.iter().enumerate() {
            if !stopped_at.is_null() {
                results.push(json!({"step": index, "status": "not_run"}));
                continue;
            }
            let outcome = self.ip_batch_step(step, arguments);
            match outcome {
                Ok(value) => {
                    results.push(json!({"step": index, "status": "done", "result": value}))
                }
                Err(error) => {
                    results.push(json!({"step": index, "status": "failed", "error": error}));
                    stopped_at = json!(index);
                }
            }
        }
        let mut answer =
            json!({"ok": stopped_at.is_null(), "results": results, "stopped_at": stopped_at});
        if arguments.get("observe").and_then(Value::as_bool).unwrap_or(true) {
            std::thread::sleep(SETTLE);
            let (screen, image) =
                self.ip_look(arguments.get("phone"), arguments.get("driver"), false);
            answer.set("screen", screen);
            return with_image(&answer, image);
        }
        with_image(&answer, None)
    }

    /// One batch step: its tool run without its own screenshot.
    fn ip_batch_step(&self, step: &Value, batch: &Map<String, Value>) -> Result<Value, Value> {
        let mut fields = step
            .as_object()
            .cloned()
            .ok_or_else(|| json!({"message": "a step is an object {action, ...}"}))?;
        let action = fields.remove("action").and_then(|a| a.as_str().map(str::to_owned));
        let action = action.ok_or_else(|| json!({"message": "a step needs action"}))?;
        let name = format!("{FAMILY}_{}", action.trim_start_matches("ip_"));
        let tool = find(&name)
            .filter(|tool| tool.kind == Kind::Acts || tool.name == WAIT)
            .filter(|tool| tool.name != BATCH && tool.name != BOOT)
            .ok_or_else(|| json!({"message": format!("{action} is not a batch step")}))?;
        for shared in ["phone", "driver"] {
            if let Some(value) = batch.get(shared)
                && !fields.contains_key(shared)
                && (shared == "phone" || tool.name != WAIT)
            {
                fields.insert(shared.into(), value.clone());
            }
        }
        fields.insert("observe".into(), json!(false));
        let result =
            if tool.name == WAIT { self.ip_wait(&fields) } else { self.ip_action(tool, &fields) };
        if result["isError"] == true {
            return Err(result
                .pointer("/structuredContent/error")
                .cloned()
                .unwrap_or_else(|| json!({"message": "the step failed"})));
        }
        let text = result.pointer("/content/0/text").and_then(Value::as_str).unwrap_or("{}");
        Ok(serde_json::from_str(text).unwrap_or(Value::Null))
    }
}
