//! The tool catalog: names, descriptions and JSON schemas. acpmux serves
//! this list itself, so an agent's `tools/list` works while the worker is
//! starting or restarting, and it is identical on every platform.

use serde_json::{Value, json};

use crate::policy::Access;

/// The MCP server name agents see.
pub const SERVER_NAME: &str = "cmux-computer-use";
/// Tool names are prefixed with this in the folded `cmux` server (`cu_click`).
pub const TOOL_PREFIX: &str = "cu";

/// The acting tools' optional argument that sets the agent cursor's tag
/// (`CallContext::tag`). The bridge takes it out of the arguments and keeps it
/// for the session's later calls.
pub const CURSOR_TAG_ARG: &str = "cursor_tag";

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

/// The acting tools whose pre-action guards `force` skips ([`crate::observe::guards`]).
pub const GUARDED: &[&str] = &["click", "type_text", "scroll", "set_value", "perform_action"];

/// `format`: how a look comes back.
fn format_arg() -> Value {
    json!({"type": "string", "enum": ["outline", "json"], "description": "outline (default): compact element lines. json: whole tree for scripts."})
}

/// `full`: the whole outline instead of the changes.
fn full_arg() -> Value {
    json!({"type": "boolean", "description": "true: whole tree, including offscreen elements; use for long lists/pages. Default: first look whole, then changes."})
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
                    json!({"type": "string", "enum": ["adaptive", "anthropic", "openai"], "description": "openai (default): immediate; late effects may need adaptive, wait_for or a screenshot. adaptive: up to ~120 ms then until change, max 1 s; only mode yielding confirmed/no_effect after settling. anthropic: 2 s (typing: 12 ms/key, no wait)."}),
                );
                props.insert(
                    "observe".into(),
                    json!({"type": "boolean", "description": "Default true: changed elements and screenshot if changed. false: skip state."}),
                );
                props.insert("full".into(), full_arg());
                props.insert("format".into(), format_arg());
            }
            if GUARDED.contains(&self.name) {
                props.insert(
                    "force".into(),
                    json!({"type": "boolean", "description": "Skip no-op guards (disabled, title bar, no text focus, offscreen); only when sure."}),
                );
            }
            props.insert(
                "machine".into(),
                json!({"type": "string", "description": "Another of your machines (name/id from list_machines); omit for local."}),
            );
            if self.acts() {
                props.insert(
                    CURSOR_TAG_ARG.into(),
                    json!({"type": "string", "description": "Visible cursor tag, <=60 characters; persists until changed; default workspace name."}),
                );
            }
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

fn obj(props: Value, required: &[&str]) -> Value {
    json!({"type": "object", "properties": props, "required": required, "additionalProperties": false})
}

fn delivery() -> Value {
    json!({"type": "string", "enum": ["background", "foreground"], "description": "background (default): preserves focus and pointer. foreground: raises window, system-wide input; only if background fails and person allowed it."})
}

fn window_id() -> Value {
    json!({"type": "string", "description": "Window id (list_windows/screenshot), title or app name; multiple matches refused."})
}

pub static TOOLS: &[Tool] = &[
    Tool {
        name: "status",
        access: Access::Discover,
        description: "Platform, display server, permissions, mode (fullAccess, approvedApps, askEveryTime, lookOnly, off), denied apps. Call when refused.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "list_machines",
        access: Access::Discover,
        description: "Your other signed-in machines with Computer Use enabled; use name/id as machine.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "list_apps",
        access: Access::Discover,
        description: "Running apps: id (bundle/executable/desktop id), name, pid, frontmost. denied: true apps cannot be used.",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "list_windows",
        access: Access::Discover,
        description: "Windows front to back: window_id, app_id, title, frame (points), on_screen, minimized. Filter by app_id.",
        schema: || obj(json!({"app_id": {"type": "string"}}), &[]),
    },
    Tool {
        name: "screenshot",
        access: Access::Observe,
        description: "Window (works when covered) or display (omit window_id). Click, scroll and drag coordinates use latest screenshot pixels. unchanged: true omits image; force retrieves it.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "display": {"type": "string", "description": "Display id; omit for main."},
                    "force": {"type": "boolean"}
                }),
                &[],
            )
        },
    },
    Tool {
        name: "get_ui_tree",
        access: Access::Observe,
        description: "Look when controls are unknown or outcome needs verification. [id] role \"name\" = value, flags (focus, disabled, checked, shortcuts, actions). Stable ids: prefer element_id for background actions. Later looks show deltas (+ added, ~ changed, - removed). Offscreen counts appear on containers; full: true finds offscreen rows with ids, use first for long lists. perform_action show_menu opens context menus. Click a menu bar menu id to list items without opening it; click item id to run.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "max_nodes": {"type": "integer", "minimum": 1, "maximum": 5000},
                    "full": full_arg(),
                    "format": format_arg(),
                    "frames": {"type": "boolean", "description": "Append frame @x,y wxh in screenshot pixels."},
                    "menus": {"type": "boolean", "description": "Include all menu bar items."}
                }),
                &["window_id"],
            )
        },
    },
    Tool {
        name: "click",
        access: Access::Act,
        description: "Click element_id or x,y (latest window/display screenshot pixels). Popup/menu button, right or control-click opens menu and lists item ids. menu_item selects and closes in one call; set_value also selects popup items. Menu bar menu id lists items without opening. Refused with guidance for disabled, title bar or offscreen targets.",
        schema: || {
            obj(
                json!({
                    "window_id": window_id(),
                    "element_id": {"type": "string"},
                    "x": {"type": "number"}, "y": {"type": "number"},
                    "button": {"type": "string", "enum": ["left", "right", "middle"]},
                    "count": {"type": "integer", "minimum": 1, "maximum": 3},
                    "modifiers": {"type": "array", "items": {"type": "string"}, "description": "shift, ctrl, alt/option, cmd/meta"},
                    "menu_item": {"type": "string", "description": "Select and close the opened menu in one call: title (case-insensitive or unique prefix) or path (\"Sort By > Name\")."},
                    "delivery": delivery()
                }),
                &[],
            )
        },
    },
    Tool {
        name: "move_pointer",
        access: Access::Act,
        description: "Hover over element_id or x,y (latest window/display screenshot pixels), without clicking. Shows tooltip/card/hover controls or menus. Background preserves focus, window order and person's pointer; some native tooltips may need foreground. Foreground raises app but preserves person's pointer; only if background shows nothing and person allowed it.",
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
        description: "Type into element_id (focus first via accessibility) or focused field. Refuses non-text controls, checkbox, slider or popup focus. Verify the new value; uncertain or unchanged alone does not prove failure.",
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
        description: "Press a key combo: \"Return\", \"cmd+s\", \"ctrl+shift+Tab\", \"F5\".",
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
        description: "Scroll over element_id or x,y (screenshot pixels), in lines: dy > 0 down, dx > 0 right.",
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
        description: "Drag between two points (window screenshot pixels).",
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
        description: "Set text, slider or checkbox directly. For popup/menu button: select title (case-insensitive or unique prefix) in one call; opens/closes menu if needed, missing item closes and lists options. macOS read-only sliders/steppers are stepped to number or percent (\"25%\").",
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
        description: "Accessibility action from tree: press, confirm, increment, decrement, expand, collapse, select, focus, show_menu. show_menu or popup press opens menu with items; set_value selects and closes in one call.",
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
        description: "Wait for slow work then return window delta (without window_id: display screenshot). ms default 2000, max 100000; or duration in seconds.",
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
        description: "Run 1–20 ordered steps on one window, one final state. Each acting step uses its tool name as action and arguments except window_id; perform_action uses perform for accessibility action. Each action keeps normal permission/guard checks and outcome. Steps capture immediately unless require: confirmed/not_no_effect or settle: adaptive; use wait_for for delayed effects. target {role,label,text} resolves at execution (label whole name, text name/value substring, case-insensitive); menu_item role searches menu bar. Ambiguous targets refused. wait_for checks element_id/target for appearance, disappearance or value_equals/value_contains, rereads on app events, timeout stops batch (default 10000ms, max 100000ms). Total waits <=120 s. require: confirmed stops unless read back; not_no_effect stops on no_effect; default stops on error. results: done (outcome, outcome_reason, read_back, changes), failed (code,message), not_run; stopped_at explains stop. Any malformed step prevents all execution. No loops/conditions. Example: [{\"action\":\"press_key\",\"keys\":\"cmd+s\"},{\"action\":\"wait_for\",\"target\":{\"role\":\"sheet\"}},{\"action\":\"set_value\",\"target\":{\"role\":\"text_field\",\"label\":\"Save As\"},\"value\":\"notes\",\"require\":\"confirmed\"},{\"action\":\"click\",\"target\":{\"role\":\"button\",\"label\":\"Save\"}}].",
        schema: || {
            let target = json!({
                "type": "object",
                "description": "Alternative to element_id; resolved at execution; zero or multiple matches refused.",
                "properties": {
                    "role": {"type": "string", "description": "As get_ui_tree shows it: button, text_field, sheet, ..."},
                    "label": {"type": "string", "description": "Whole name, any case."},
                    "text": {"type": "string", "description": "Name/value substring, any case."}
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
                                "action": {"type": "string", "enum": ["click", "type_text", "press_key", "scroll", "drag", "set_value", "perform_action", "wait", "wait_for"]},
                                "require": {"type": "string", "enum": ["confirmed", "not_no_effect", "no_error"], "description": "confirmed: stop unless read back. not_no_effect: stop on no_effect. no_error (default): stop on error."},
                                "target": target,
                                "element_id": {"type": "string"},
                                "perform": {"type": "string", "description": "perform_action's accessibility action (action names the step)."},
                                "until": {"type": "string", "enum": ["appears", "disappears"], "description": "wait_for: appears (default) or disappears."},
                                "value_equals": {"type": "string", "description": "wait_for: exact value."},
                                "value_contains": {"type": "string", "description": "wait_for: value substring."},
                                "timeout_ms": {"type": "number", "minimum": 0, "maximum": 100000, "description": "wait_for: timeout (default 10000); stops batch."},
                                "ms": {"type": "number", "minimum": 0, "maximum": 100000, "description": "wait: how long."}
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
        description: "Start app by bundle/executable/desktop id (macOS also name), in background where possible. Returns pid and windows (window_id,title,frame); cold starts may have none yet. Use returned window without listing. To show app to person, use allowed foreground action.",
        schema: || obj(json!({"app_id": {"type": "string"}}), &["app_id"]),
    },
    Tool {
        name: "request_permission",
        access: Access::Discover,
        description: "Ask person for missing OS accessibility/screen_capture permission; opens prompt or settings.",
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
                    "seconds": {"type": "number", "exclusiveMinimum": 0, "maximum": crate::record::MAX_SECONDS, "description": "How long to record (action record)."},
                    "max_seconds": {"type": "number", "exclusiveMinimum": 0, "maximum": crate::record::MAX_SECONDS, "description": "action start: the recording ends by itself after this long (default 300)."},
                    "display": {"type": "string", "description": "Display id; omit for main."},
                    "fps": {"type": "integer", "minimum": 1, "maximum": crate::record::MAX_FPS, "description": "Frames per second to aim for (default 10)."},
                    "max_edge": {"type": "integer", "minimum": crate::record::MIN_MAX_EDGE, "maximum": crate::record::MAX_MAX_EDGE, "description": "The picture's long edge in pixels at most (default 1920)."},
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

/// The instructions an agent gets with the server (MCP `instructions`).
pub const INSTRUCTIONS: &str = "cmux Computer Use is built in; machine reaches \
your other machines. Tool names here are short: call the listed tool ending in that name. Minimize \
model turns: window_id accepts a title or app name; use action results before another look. When \
the task names a window and its controls, prefer one batch with target {role, label}; look first \
if controls are unknown. Menu commands are in the tree's menu bar. confirmed means read back; \
no_effect means no observed effect after settling; uncertain or unchanged alone requires checking \
before retrying. Act in the background; foreground only when the person allowed it and needed \
for a system-wide shortcut or to show a window. If refused, follow its setup guidance or call \
status and tell the person the Settings > Computer Use option; never change it yourself.";

#[cfg(test)]
#[path = "tools_tests.rs"]
mod tests;
