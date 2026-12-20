//! The tool catalog: names, descriptions and JSON schemas. acpmux serves
//! this list itself, so an agent's `tools/list` works while the worker is
//! starting or restarting, and it is identical on every platform.

use serde_json::{Value, json};

use crate::policy::Access;

/// Reads a non-empty `app_id` argument, falling back to its `app` alias so callers passing
/// `{"app": "Calculator"}` work identically to `{"app_id": "Calculator"}`.
#[cfg(feature = "engine")]
pub(crate) fn app_id_arg(args: &Value) -> Option<&str> {
    args.get("app_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| args.get("app").and_then(Value::as_str).filter(|s| !s.is_empty()))
}

/// Like [`app_id_arg`], returning the `invalid_arguments` error expected by `launch_app`.
#[cfg(feature = "engine")]
pub(crate) fn need_app_id(args: &Value) -> Result<&str, crate::engine::ToolOutput> {
    app_id_arg(args)
        .ok_or_else(|| crate::engine::ToolOutput::error("invalid_arguments", "app_id is required"))
}

/// The MCP server name agents see.
pub const SERVER_NAME: &str = "cmux-computer-use";
/// Tool names are prefixed with this in the folded `cmux` server (`cu_click`).
pub const TOOL_PREFIX: &str = "cu";

/// The acting tools' optional argument that sets the agent cursor's tag
/// (`CallContext::tag`). The bridge takes it out of the arguments and keeps it
/// for the session's later calls.
pub const CURSOR_TAG_ARG: &str = "cursor_tag";
/// The acting calls' wait for a window another agent holds (`crate::leases`).
pub const WAIT_ARG: &str = "wait_ms";

/// An agent cursor tag fit to show the person: one line of at most
/// [`crate::engine::LABEL_MAX_CHARS`] characters, as `safe_label` makes a
/// label; None when nothing is left of it.
pub fn safe_tag(tag: &str) -> Option<String> {
    if tag.chars().all(|c| c.is_control() || c.is_whitespace()) {
        return None;
    }
    Some(crate::engine::safe_label(tag))
}

/// The acting tools whose result carries the window's state after acting.
pub const OBSERVES: &[&str] = &[
    "click",
    "move_pointer",
    "type_text",
    "press_key",
    "scroll",
    "drag",
    "set_value",
    "perform_action",
    "batch",
];

/// The acting tools whose pre-action guards `force` skips (`crate::observe::guards`).
pub const GUARDED: &[&str] = &["click", "type_text", "scroll", "set_value", "perform_action"];

/// `format`: how a look comes back.
fn format_arg() -> Value {
    json!({"type": "string", "enum": ["outline", "json"], "description": "outline (default): one line per element, [id] role \"name\" = value, flags. json: the tree as JSON, every look whole (for scripts)."})
}

/// `full`: the whole outline instead of the changes.
fn full_arg() -> Value {
    json!({"type": "boolean", "description": "After your first look at a window, a look shows only what changed since your last one; true shows the whole tree, elements scrolled out of view included (read a long list or page this way, not by scrolling)."})
}

/// One tool.
pub struct Tool {
    pub name: &'static str,
    pub access: Access,
    pub description: &'static str,
    schema: fn() -> Value,
}

impl Tool {
    /// The tool takes `delivery` (its schema lists it): it parses it and
    /// authorizes foreground delivery as such before it acts. Every other tool
    /// acts in the background whatever `delivery` an agent names on it.
    pub fn takes_delivery(&self) -> bool {
        (self.schema)().pointer("/properties/delivery").is_some()
    }

    pub fn schema(&self) -> Value {
        let mut schema = (self.schema)();
        if let Some(props) = schema.get_mut("properties").and_then(Value::as_object_mut) {
            if OBSERVES.contains(&self.name) {
                props.insert(
                    "settle".into(),
                    json!({"type": "string", "enum": ["adaptive", "anthropic", "openai"], "description": "How to wait before the state is captured. openai (default): capture at once, no wait; an effect that lands a moment later may not show yet, so ask for adaptive or follow with wait_for or a screenshot when you need to see it. adaptive: up to ~120 ms (less once the app signals a change), then until the window changes, at most 1 s; an app that signals nothing and shows nothing new returns after the first look; only with it is an outcome confirmed or no_effect. anthropic: a fixed 2 s (none after typing; typing goes 12 ms per key)."}),
                );
                props.insert(
                    "observe".into(),
                    json!({"type": "boolean", "description": "Default true: the result carries the window after acting (state: its screenshot once it changed, and its elements: what changed since your last look, or that nothing did). false: skip it."}),
                );
                props.insert("full".into(), full_arg());
                props.insert("format".into(), format_arg());
            }
            if GUARDED.contains(&self.name) {
                props.insert(
                    "force".into(),
                    json!({"type": "boolean", "description": "Skip the checks that refuse an action that would do nothing (disabled element, title bar, no text focus, element out of view). Only when you are sure."}),
                );
            }
            props.insert(
                "machine".into(),
                json!({"type": "string", "description": "Run on another of your machines (a name or id from list_machines). Omit for this machine."}),
            );
            if self.acts() && props.contains_key("window_id") {
                props.insert(
                    WAIT_ARG.into(),
                    json!({"type": "integer", "minimum": 0, "maximum": crate::limits::LEASE_MAX_WAIT.as_millis() as u64, "description": "When another agent holds the window (window_leased), wait up to this long for it instead of being refused at once; the call runs as soon as that agent's lease ends. Default 0: refused at once, naming the holder and when its lease expires."}),
                );
            }
            if self.acts() {
                props.insert(
                    CURSOR_TAG_ARG.into(),
                    json!({"type": "string", "description": "Optional: a short tag the person sees on your blue cursor (at most 60 characters), such as your task. It stays until you set another; by default the tag is your cmux workspace's name."}),
                );
            }
        }
        if self.name == "batch" {
            add_batch_action_properties(&mut schema);
        }
        schema
    }

    /// Whether `tools/list` names the tool on this host. `record` needs an
    /// H.264 encoder, which only the macOS desktop has (VideoToolbox): elsewhere
    /// (a Linux cmux Cloud machine) a call answers `unsupported`, so the tool
    /// is left out of the list, as the image check `cua-video-refused` requires
    /// of a machine with no screen video. A direct call still reaches it.
    pub fn listed(&self) -> bool {
        self.name != "record" || cfg!(target_os = "macos")
    }

    /// Whether the tool may change something (for retries and look-only).
    pub fn acts(&self) -> bool {
        self.access == Access::Act
    }
}

/// Advertise the standalone payloads accepted by the batch parser. Keep
/// window and machine identity scoped to the enclosing batch.
fn add_batch_action_properties(schema: &mut Value) {
    let settle = schema.pointer("/properties/settle").cloned();
    let Some(fields) =
        schema.pointer_mut("/properties/actions/items/properties").and_then(Value::as_object_mut)
    else {
        return;
    };
    for &name in crate::engine::BATCHABLE {
        let Some(tool) = find(name) else {
            continue;
        };
        let raw = (tool.schema)();
        if let Some(properties) = raw.get("properties").and_then(Value::as_object) {
            for (key, value) in properties {
                if matches!(key.as_str(), "window_id" | "action" | "full" | "format") {
                    continue;
                }
                fields.entry(key.clone()).or_insert_with(|| value.clone());
            }
        }
    }
    if let Some(settle) = settle {
        fields.insert("settle".into(), settle);
    }
}

fn obj(props: Value, required: &[&str]) -> Value {
    json!({"type": "object", "properties": props, "required": required, "additionalProperties": false})
}

fn delivery() -> Value {
    json!({"type": "string", "enum": ["background", "foreground"], "description": "background (default): never takes focus or moves your pointer. foreground: raises the window and uses system-wide input; only when background fails and the person allowed it."})
}

fn window_id() -> Value {
    json!({"type": "string", "description": "The window: its id from list_windows or a screenshot, or its title or app name (no list_windows needed; several matches are refused with the matches)."})
}

pub static TOOLS: &[Tool] = &[
    Tool {
        name: "status",
        access: Access::Discover,
        description: "cmux Computer Use on this machine: platform, display server, permissions, mode (fullAccess, approvedApps, askEveryTime, lookOnly, off) and denied apps. Call first when something is refused.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "list_machines",
        access: Access::Discover,
        description: "Your other machines running cmux that this agent can use (signed in as you, Computer Use on). Pass a name as `machine` to any tool.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "list_apps",
        access: Access::Discover,
        description: "Running apps: id (bundle id, executable or desktop id), name, pid, frontmost. Denied apps are listed with denied: true and cannot be used.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "list_windows",
        access: Access::Discover,
        description: "Top-level windows, front to back: window_id, app_id, title, frame (points), on_screen, minimized. Filter with app_id.",
        schema: || obj(json!({"app_id": {"type": "string"}}), &[]),
    },
    Tool {
        name: "screenshot",
        access: Access::Observe,
        description: "A screenshot of one window (window_id, works when covered) or of a display (no window_id). Coordinates you pass to click, scroll and drag are pixels of the latest screenshot of that window or display. Returns unchanged: true and no image when nothing changed since your last screenshot of it (pass force to get it anyway).",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "display": {"type": "string", "description": "A display id; omit for the main display."},
                    "force": {"type": "boolean"}
                }),
                &[],
            )
        },
    },
    Tool {
        name: "get_ui_tree",
        access: Access::Observe,
        description: "Only when you cannot name the control you need (an action's reply already shows what changed, so never call this to check one): the window's elements, one line each: [id] role \"name\" = value, then flags (focused, disabled, checked, a menu item's shortcut, extra actions). Ids stay the same for the same element across looks and actions; use them as element_id (best: works in the background). After your first look, a look shows only the changes since your last one (+ added, ~ changed with what it was, - removed), or says nothing changed. Elements scrolled out of view are counted on their container (out of view: 12 below). To read or find one (a row far down a long list or page), look with full: true instead of scrolling: it lists them all, with ids to act on; when the task names something to find in a long list, pass full: true on your first look, so one look finds it. Any element takes perform_action show_menu (its context menu). The menu bar lists its menus: click a menu's id to list its items (it stays closed), then click an item's id to run it.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "max_nodes": {"type": "integer", "minimum": 1, "maximum": 5000},
                    "full": full_arg(),
                    "format": format_arg(),
                    "frames": {"type": "boolean", "description": "End each line with its frame in screenshot pixels (@x,y wxh)."},
                    "menus": {"type": "boolean", "description": "List every menu bar menu's items too."}
                }),
                &["window_id"],
            )
        },
    },
    Tool {
        name: "click",
        access: Access::Act,
        description: "Click an element (element_id) or a point (x, y in screenshot pixels) in a window, in the background. With no window_id, x and y are pixels of your latest display screenshot. A click on a pop-up or menu button, or a right click or control-click, opens its menu and leaves it open: the result shows only that menu, its items with ids, and the next call clicks one. With menu_item, the menu opens, that item is pressed and the menu closes in this one call (a context menu too; use it when the menu would hide items or hold the person's keyboard). To choose a pop-up item in one call, set_value also works. A menu bar menu's id lists its items without opening it. Refused, with what to do instead, when the click would do nothing: a disabled element, a pixel on the title bar, an element scrolled out of view.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "element_id": {"type": "string"},
                    "x": {"type": "number"}, "y": {"type": "number"},
                    "button": {"type": "string", "enum": ["left", "right", "middle"]},
                    "count": {"type": "integer", "minimum": 1, "maximum": 3},
                    "modifiers": {"type": "array", "items": {"type": "string"}, "description": "shift, ctrl, alt/option, cmd/meta"},
                    "menu_item": {"type": "string", "description": "For a click that opens a menu (right click, control-click, a pop-up or menu button): the title of the item to choose (exact, any case, or a unique prefix), or a path for an item in a submenu (\"Sort By > Name\"); the menu opens, the item is pressed and the menu closes in one call."},
                    "delivery": delivery()
                }),
                &[],
            )
        },
    },
    Tool {
        name: "move_pointer",
        access: Access::Act,
        description: "Move the pointer onto an element (element_id) or a point (x, y in screenshot pixels) of a window and press nothing: a hover, to show a tooltip, a hover card, a row's hover controls or a menu that opens on hover. Targets exactly as click does (with no window_id, x and y are pixels of your latest display screenshot). The result shows the window after the move. background (default): the move is sent to the app only; nothing takes focus, no window is raised and the person's pointer stays where it is, so hover effects the app draws from its own mouse-moved events show (web pages, most custom views), while some native tooltips and hover highlights that follow the real pointer may not. foreground: raises the window and brings its app to the front, then sends the move to the app (the person's pointer still stays where it is); only when background shows nothing and the person allowed it.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "element_id": {"type": "string"},
                    "x": {"type": "number"}, "y": {"type": "number"},
                    "delivery": delivery()
                }),
                &[],
            )
        },
    },
    Tool {
        name: "type_text",
        access: Access::Act,
        description: "Type text into element_id (a text field, focused first through accessibility), or into the window's focused field. Refused when element_id is a control that takes no text, or when the focus is on a native checkbox, slider or pop-up that would take the keys as commands. Check the result: the field's new value shows as a change; no change means the text did not land.",
        schema: || {
            obj(
                json!({"window_id": window_id(), "text": {"type": "string"}, "element_id": {"type": "string"}, "delivery": delivery()}),
                &["window_id", "text"],
            )
        },
    },
    Tool {
        name: "press_key",
        access: Access::Act,
        description: "Press a key combo in a window: \"Return\", \"cmd+s\", \"ctrl+shift+Tab\", \"F5\".",
        schema: || {
            obj(
                json!({"window_id": window_id(), "keys": {"type": "string"}, "delivery": delivery()}),
                &["window_id", "keys"],
            )
        },
    },
    Tool {
        name: "scroll",
        access: Access::Act,
        description: "Scroll at a point (x, y in screenshot pixels) or over element_id. dy > 0 scrolls down, dx > 0 right, in lines.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(), "element_id": {"type": "string"},
                    "x": {"type": "number"}, "y": {"type": "number"},
                    "dx": {"type": "number"}, "dy": {"type": "number"}
                }),
                &["window_id"],
            )
        },
    },
    Tool {
        name: "drag",
        access: Access::Act,
        description: "Drag from one point to another in a window (screenshot pixels).",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "from_x": {"type": "number"}, "from_y": {"type": "number"},
                    "to_x": {"type": "number"}, "to_y": {"type": "number"},
                    "button": {"type": "string", "enum": ["left", "right", "middle"]},
                    "delivery": delivery()
                }),
                &["window_id", "from_x", "from_y", "to_x", "to_y"],
            )
        },
    },
    Tool {
        name: "set_value",
        access: Access::Act,
        description: "Set an element's value directly (text fields, sliders, checkboxes), with no typing. On a pop-up or menu button, the value is the title of the item to choose (exact, any case, or a unique prefix): it is picked without opening the menu when the pop-up lists its items while closed, else its menu opens, the item is pressed and the menu closes in this one call. An item that is not there closes the menu again and the error lists the items. On macOS a slider or stepper whose value is read-only (volume, brightness) is stepped to the value; give a number in its own range or a percentage such as \"25%\".",
        schema: || {
            obj(
                json!({"window_id": window_id(), "element_id": {"type": "string"}, "value": {"type": "string"}}),
                &["window_id", "element_id", "value"],
            )
        },
    },
    Tool {
        name: "perform_action",
        access: Access::Act,
        description: "Perform one of an element's accessibility actions (from get_ui_tree): press, confirm, increment, decrement, expand, collapse, select, focus. show_menu (a context menu) or press on a pop-up opens the menu and leaves it open with its items in the result; set_value with an item title picks and closes in one call.",
        schema: || {
            obj(
                json!({"window_id": window_id(), "element_id": {"type": "string"}, "action": {"type": "string"}}),
                &["window_id", "element_id", "action"],
            )
        },
    },
    Tool {
        name: "wait",
        access: Access::Observe,
        description: "Wait for slow work (a page load, a build, an animation), then return the window's state: what changed since your last look (or a display screenshot without window_id). ms defaults to 2000, at most 100000; duration in seconds also works.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "full": full_arg(),
                    "format": format_arg(),
                    "ms": {"type": "number", "minimum": 0, "maximum": 100000},
                    "duration": {"type": "number", "minimum": 0, "maximum": 100}
                }),
                &[],
            )
        },
    },
    Tool {
        name: "batch",
        access: Access::Act,
        description: "Run up to 20 steps on one window in order, in one call, and get one state at the end. A step is {\"action\": \"click\" | \"type_text\" | \"press_key\" | \"scroll\" | \"drag\" | \"set_value\" | \"perform_action\", ...that tool's arguments without window_id}, {\"action\": \"wait\", \"ms\": N}, or {\"action\": \"wait_for\", ...}. Use wait_for for element conditions; wait takes only ms or duration (seconds). Every acting step is checked and run like its own call (settings, deny list, guards, never the person's focus) and gets its own outcome. A step captures the window at once, with no wait; only a step with \"require\": \"confirmed\" or \"not_no_effect\" (or \"settle\": \"adaptive\") settles first, because confirmed and no_effect need a settle to read back and compare, so put a wait_for step after an action whose effect lands a moment later. Steps: \"require\": \"confirmed\" stops the batch unless that step's outcome is confirmed (read back); \"not_no_effect\" stops it when the step did nothing; by default only an error stops it. \"target\": {\"role\", \"label\", \"text\"} instead of element_id names an element by what it is (label: the whole name, any case; text: part of the name or value), found when the step runs, so a step can act on what an earlier step opened; a target with role \"menu_item\" is found in the app's menu bar too, so a menu command (File > Save) is one click step with no look first; two matches are refused (ambiguous_element), never guessed. wait_for waits until an element (element_id or target) appears (default), disappears (\"until\": \"disappears\"), or its value equals (\"value_equals\") or contains (\"value_contains\") a text, reading the window again on every change the app reports, for at most timeout_ms (default 10000, at most 100000); a timeout stops the batch. The waits of one batch add up to at most 120 s. The reply's results lists every step: done (outcome, outcome_reason, read_back, changes: what changed in the window during that step), failed (code, message), or not_run; stopped_at names the step that stopped the batch and why. Nothing is checked or run when any step is malformed. No loops or conditions: for those, call the tools one at a time. A perform_action step names its accessibility action as \"perform\" (\"action\" is the step's). Example: [{\"action\": \"press_key\", \"keys\": \"cmd+s\"}, {\"action\": \"wait_for\", \"target\": {\"role\": \"sheet\"}}, {\"action\": \"set_value\", \"target\": {\"role\": \"text_field\", \"label\": \"Save As\"}, \"value\": \"notes\", \"require\": \"confirmed\"}, {\"action\": \"click\", \"target\": {\"role\": \"button\", \"label\": \"Save\"}}].",
        schema: || {
            let target = json!({
                "type": "object",
                "description": "An element by what it is, instead of element_id: found when the step runs, refused when none or several match.",
                "properties": {
                    "role": {"type": "string", "description": "As get_ui_tree shows it: button, text_field, sheet, ..."},
                    "label": {"type": "string", "description": "The element's whole name, any case."},
                    "text": {"type": "string", "description": "Part of its name or value, any case."}
                },
                "additionalProperties": false
            });
            obj(
                json!({
                    "window_id": window_id(),
                    "actions": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 20,
                        "items": {
                            "type": "object",
                            "properties": {
                                "action": {"type": "string", "enum": crate::engine::BATCHABLE.iter().copied().chain(["wait_for"]).collect::<Vec<_>>()},
                                "require": {"type": "string", "enum": ["confirmed", "not_no_effect", "no_error"], "description": "Acting steps: when this step stops the batch. confirmed: unless its outcome is confirmed. not_no_effect: when its outcome is no_effect. no_error (default): only on an error."},
                                "target": target,
                                "element_id": {"type": "string"},
                                "perform": {"type": "string", "description": "perform_action: the accessibility action (press, confirm, ...), since action names the step."},
                                "until": {"type": "string", "enum": ["appears", "disappears"], "description": "wait_for: appears (default) or disappears."},
                                "value_equals": {"type": "string", "description": "wait_for: until the element's value is exactly this."},
                                "value_contains": {"type": "string", "description": "wait_for: until the element's value contains this."},
                                "timeout_ms": {"type": "number", "minimum": 0, "maximum": 100000, "description": "wait_for: the longest it waits (default 10000); a timeout stops the batch."},
                                "ms": {"type": "number", "minimum": 0, "maximum": 100000, "description": "wait: milliseconds (or duration in seconds)."},
                                "duration": {"type": "number", "minimum": 0, "maximum": 100, "description": "wait: seconds, instead of ms."}
                            },
                            "required": ["action"]
                        }
                    }
                }),
                &["window_id", "actions"],
            )
        },
    },
    Tool {
        name: "launch_app",
        access: Access::Act,
        description: "Start an app by id (bundle id, executable or desktop id; on macOS also its name, such as Notes) without bringing it to the front where the platform allows. Returns its pid and its windows (window_id, title, frame, as list_windows gives them), so act on one next without listing; the list is empty while a cold start's window has not mapped. When the task needs the app in front (shown to the person, frontmost) and the person allowed foreground input, act on one of its windows with delivery foreground, which raises it.",
        schema: || {
            obj(
                json!({
                    "app_id": {
                        "type": "string",
                        "description": "App identifier (bundle id, executable or desktop id; on macOS also its name, such as Calculator or Notes)."
                    }
                }),
                &["app_id"],
            )
        },
    },
    Tool {
        name: "request_permission",
        access: Access::Discover,
        description: "Ask the person for a missing OS permission (accessibility, screen_capture): shows the OS prompt or opens the right settings pane.",
        schema: || {
            obj(
                json!({"permission": {"type": "string", "enum": ["accessibility", "screen_capture"]}}),
                &["permission"],
            )
        },
    },
    Tool {
        name: "list_alerts",
        access: Access::Observe,
        description: "System alerts on screen that list_windows hides (macOS: iCloud and crash notices, \"can't be opened\", Gatekeeper, privacy asks, keychain and password panels, the out-of-memory panel): alert_id, owner, bundle_id, pid, title, text, buttons, class, and put_off (the buttons dismiss_alert would press, preferred first; empty when a person must answer). Read through accessibility only: no pixels, never a field's value. Refused with alerts_off unless the person turned on the computerUse.alerts setting (off by default; no Computer Use tool changes it).",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "dismiss_alert",
        access: Access::Act,
        description: "Put off one system alert from list_alerts by pressing one of its put_off buttons (Later, Not Now, OK, Cancel, Ignore, Don't Allow, Deny, Close, as its class allows) with an accessibility press: no pointer, no focus change. It never presses a button that allows, grants, opens Settings, reports, resets or submits, and never any button on a password panel: those are refused with alert_button_refused, and an alert with no put-off rule with alert_unknown (tell the person; do not try another tool). Refused with alerts_off unless the person turned on computerUse.alerts.",
        schema: || {
            obj(
                json!({
                    "alert_id": {"type": "string", "description": "The alert, from list_alerts."},
                    "button": {"type": "string", "description": "The button's title, one of the alert's put_off."}
                }),
                &["alert_id", "button"],
            )
        },
    },
    Tool {
        name: "list_displays",
        access: Access::Discover,
        description: "The displays: id (what screenshot's display takes), frame (points), scale (pixels per point), main, and builtin and virtual where the OS says. Main first.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "record",
        access: Access::Observe,
        description: "Record a display to an MP4 (H.264) video file on the machine. With seconds: records that long and returns when the file is complete. With action \"start\": returns at once with a recording_id and keeps recording, with no connection held, until action \"stop\" or max_seconds; action \"stop\" returns the finished file. The result has path, duration_ms, frames, bytes, width, height and why it ended. One recording runs at a time. Denied apps are left out of every frame as in a display screenshot, and a recording ends by itself when the screen locks or Computer Use is turned off. action \"read\" returns a finished file's bytes in pieces (data_base64, next_offset, eof) when the caller is on another machine.",
        schema: || {
            obj(
                json!({
                    "action": {"type": "string", "enum": ["record", "start", "stop", "read"], "description": "record (the default): record for seconds and return the file. start, stop: a recording that runs between two calls. read: bytes of a finished recording."},
                    "seconds": {"type": "number", "exclusiveMinimum": 0, "maximum": crate::limits::RECORD_MAX_SECONDS, "description": "How long to record (action record)."},
                    "max_seconds": {"type": "number", "exclusiveMinimum": 0, "maximum": crate::limits::RECORD_MAX_SECONDS, "description": "action start: the recording ends by itself after this long (default 300)."},
                    "display": {"type": "string", "description": "A display id; omit for the main display."},
                    "fps": {"type": "integer", "minimum": 1, "maximum": crate::limits::RECORD_MAX_FPS, "description": "Frames per second to aim for (default 10)."},
                    "max_edge": {"type": "integer", "minimum": crate::limits::RECORD_MIN_MAX_EDGE, "maximum": crate::limits::RECORD_MAX_MAX_EDGE, "description": "The picture's long edge in pixels at most (default 1920)."},
                    "recording_id": {"type": "string", "description": "stop: the recording to stop (default: this session's). read: the finished recording to read."},
                    "offset": {"type": "integer", "minimum": 0, "description": "read: where to read from (the last next_offset)."},
                }),
                &[],
            )
        },
    },
];

pub fn find(name: &str) -> Option<&'static Tool> {
    TOOLS.iter().find(|t| t.name == name)
}

/// The MCP `tools/list` result.
pub fn mcp_list() -> Value {
    let tools: Vec<Value> = TOOLS
        .iter()
        .filter(|t| t.listed())
        .map(|t| {
            json!({
                "name": t.name,
                "description": t.description,
                "inputSchema": t.schema(),
                "annotations": {
                    "readOnlyHint": !t.acts(),
                    "destructiveHint": false,
                    "openWorldHint": false
                }
            })
        })
        .collect();
    json!({ "tools": tools })
}

/// The instructions an agent gets with the server (MCP `instructions`): what the tools are and do,
/// not how to work (Leo, 2026-12-16: "i dont want to have embarassing useless prompts in our app").
pub const INSTRUCTIONS: &str = "cmux Computer Use is built in (nothing to install; `machine` reaches \
your other machines). Tool names here are short: call the listed tool ending in that name. A \
window_id can be a window title or app name. Each action returns what changed and a screenshot; \
\"No change\" means it did nothing. batch runs several steps in one call and names elements by \
target {role, label}; get_ui_tree lists them, with menu commands in its menu bar. Actions run in the \
background; delivery foreground needs the person's permission, which status shows. A refusal names \
the setup step or the Settings > Computer Use setting that allows it.";

#[cfg(test)]
#[path = "tools_tests.rs"]
mod tests;
