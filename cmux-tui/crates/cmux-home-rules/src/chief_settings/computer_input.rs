//! The Chief computer's input, routes and route replies, as Swift decided them:
//!
//! - the key a person presses on the Chief's screen as the computer's input (`HomeChiefComputerKeys.swift`);
//! - how queued inputs clamp and coalesce (`HomeChiefComputerInputQueue.swift`);
//! - the computer keys and their Worker paths (`HomeChiefComputerRoute.swift`, `ChiefComputerControlClient.swift`);
//! - one input as the input route's body and as a Cloud machine's shell
//!   (`ChiefComputerControlClient.inputBody`, `HomeChiefComputerRoute+MachineInput.swift`);
//! - the status route's reply, the lease in it, Freestyle's VM states and the plans that get a computer
//!   (`HomeChiefComputer.swift`, `ChiefComputerControlClient.statusSnapshot`);
//! - a Chief of this Mac's own verb as its act route's key and body (`ChiefComputerControlClient+Act.swift`).
//!
//! Swift keeps the queue's tasks, the transport, the image decode and every localized text.

use super::computer_lease::ControlState;
use crate::ops::{self, OpError};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use unicode_segmentation::UnicodeSegmentation;

/// `HomeChiefComputerInputQueue.maxScroll`: the most steps one scroll input moves.
pub const MAX_SCROLL: i64 = 30;

/// `HomeChiefComputerInput`: one input the person sends while they hold control, in the computer's
/// screen pixels. `button` is xdotool's number (1 left, 2 middle, 3 right).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Input {
    Click { x: i64, y: i64, button: i64, count: i64 },
    Move { x: i64, y: i64 },
    Drag { from_x: i64, from_y: i64, to_x: i64, to_y: i64 },
    Scroll { x: i64, y: i64, direction: String, amount: i64 },
    Type { text: String },
    Key { keys: String },
}

// MARK: Keys

/// One key press on the screen view (`NSEvent`): its virtual key code, what it typed with Shift applied
/// (`characters`), its character without modifiers but Shift (`bare`, `charactersIgnoringModifiers`), and
/// the modifiers held.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct KeyPress {
    pub key_code: u16,
    pub characters: Option<String>,
    pub bare: Option<String>,
    pub control: bool,
    pub command: bool,
    pub option: bool,
    pub shift: bool,
}

/// macOS virtual key codes of the keys that are names, not text.
fn named_key(code: u16) -> Option<&'static str> {
    Some(match code {
        36 | 76 => "Return",
        48 => "Tab",
        51 => "BackSpace",
        117 => "Delete",
        53 => "Escape",
        123 => "Left",
        124 => "Right",
        125 => "Down",
        126 => "Up",
        115 => "Home",
        119 => "End",
        116 => "Prior",
        121 => "Next",
        122 => "F1",
        120 => "F2",
        99 => "F3",
        118 => "F4",
        96 => "F5",
        97 => "F6",
        98 => "F7",
        100 => "F8",
        101 => "F9",
        109 => "F10",
        103 => "F11",
        111 => "F12",
        _ => return None,
    })
}

/// Punctuation keys by the character they type, as keysym names; Shift's characters too
/// (`charactersIgnoringModifiers` keeps Shift): ctrl+shift+question.
fn punctuation(character: &str) -> Option<&'static str> {
    Some(match character {
        "-" => "minus",
        "=" => "equal",
        "," => "comma",
        "." => "period",
        "/" => "slash",
        ";" => "semicolon",
        "'" => "apostrophe",
        "[" => "bracketleft",
        "]" => "bracketright",
        "\\" => "backslash",
        "`" => "grave",
        " " => "space",
        "!" => "exclam",
        "@" => "at",
        "#" => "numbersign",
        "$" => "dollar",
        "%" => "percent",
        "^" => "asciicircum",
        "&" => "ampersand",
        "*" => "asterisk",
        "(" => "parenleft",
        ")" => "parenright",
        "_" => "underscore",
        "+" => "plus",
        "{" => "braceleft",
        "}" => "braceright",
        "|" => "bar",
        ":" => "colon",
        "\"" => "quotedbl",
        "<" => "less",
        ">" => "greater",
        "?" => "question",
        "~" => "asciitilde",
        _ => return None,
    })
}

/// Foundation's `CharacterSet.controlCharacters`: the Cc and Cf categories.
fn is_control_scalar(c: char) -> bool {
    c.is_control()
        || matches!(
            u32::from(c),
            0xAD | 0x600..=0x605
                | 0x61C
                | 0x6DD
                | 0x70F
                | 0x890..=0x891
                | 0x8E2
                | 0x180E
                | 0x200B..=0x200F
                | 0x202A..=0x202E
                | 0x2060..=0x2064
                | 0x2066..=0x206F
                | 0xFEFF
                | 0xFFF9..=0xFFFB
                | 0x110BD
                | 0x110CD
                | 0x13430..=0x1343F
                | 0x1BCA0..=0x1BCA3
                | 0x1D173..=0x1D17A
                | 0xE0001
                | 0xE0020..=0xE007F
        )
}

fn key_name(character: &str) -> Option<String> {
    let mut chars = character.chars();
    if let (Some(c), None) = (chars.next(), chars.next())
        && c.is_ascii_alphanumeric()
    {
        return Some(c.to_string());
    }
    punctuation(character).map(str::to_owned)
}

/// The input for one key press; `None` for a key the computer has no name for (a bare modifier, a dead
/// key). Text the person types goes as `type`, any other key or a chord as an xdotool key name; the
/// computer runs Linux, so Command stands for Control there (Command-C copies, as on the Mac).
pub fn key_input(press: &KeyPress) -> Option<Input> {
    let control = press.control || press.command;
    let mut chord: Vec<String> = Vec::new();
    if control {
        chord.push("ctrl".into());
    }
    if press.option {
        chord.push("alt".into());
    }
    let named = named_key(press.key_code);
    // Text, Option-composed text too (`@` is Option-L on a German layout): without Command or Control a
    // key that is not a name types what it made.
    if !control && named.is_none() {
        let characters = press.characters.as_deref().filter(|text| !text.is_empty())?;
        if characters.chars().any(is_control_scalar) {
            return None;
        }
        return Some(Input::Type { text: characters.to_owned() });
    }
    if press.shift {
        chord.push("shift".into());
    }
    let key = match named {
        Some(name) => name.to_owned(),
        None => {
            let bare = press.bare.as_deref()?.to_lowercase();
            key_name(bare.graphemes(true).next()?)?
        }
    };
    chord.push(key);
    Some(Input::Key { keys: chord.join("+") })
}

// MARK: Queue

/// `input` clamped to what one input may carry (a scroll moves 1...30 steps).
pub fn clamped(input: Input) -> Input {
    match input {
        Input::Scroll { x, y, direction, amount } => {
            Input::Scroll { x, y, direction, amount: amount.clamp(1, MAX_SCROLL) }
        }
        other => other,
    }
}

/// `next` folded into `last` (the input waiting before it), or `None` when both must go: a scroll in the
/// same direction adds to the waiting scroll, consecutive typed text joins, and a double-click replaces
/// the single click it grew from.
pub fn coalesce(last: &Input, next: &Input) -> Option<Input> {
    match (last, next) {
        (
            Input::Scroll { direction: before, amount, .. },
            Input::Scroll { x, y, direction, amount: more },
        ) if before == direction => Some(Input::Scroll {
            x: *x,
            y: *y,
            direction: direction.clone(),
            amount: amount.saturating_add(*more).min(MAX_SCROLL),
        }),
        (Input::Type { text }, Input::Type { text: more }) => {
            Some(Input::Type { text: format!("{text}{more}") })
        }
        (
            Input::Click { x, y, button, count },
            Input::Click { x: next_x, y: next_y, button: next_button, count: next_count },
        ) if x == next_x
            && y == next_y
            && button == next_button
            && next_count > count
            && *next_count >= 2 =>
        {
            Some(Input::Click { x: *x, y: *y, button: *button, count: *next_count })
        }
        _ => None,
    }
}

// MARK: Routes

/// What the local route takes as a Chief id (backend LOCAL_CHIEF_ID): 1 to 64 of A-Z a-z 0-9 _ -.
pub fn is_local_id(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

/// The key of a Chief of this Mac's own computer: `local:<id>`; `None` for an id the route does not take.
pub fn local_key(id: &str) -> Option<String> {
    is_local_id(id).then(|| format!("local:{id}"))
}

/// A computer key's Worker path (`v1/chiefs/<agent>` or `v1/local-chiefs/<id>`); `None` for anything
/// else, which never reaches a path.
pub fn base(key: &str) -> Option<String> {
    if let Some(id) = key.strip_prefix("local:") {
        return is_local_id(id).then(|| format!("v1/local-chiefs/{id}"));
    }
    let agent = key.starts_with("agent_")
        && key.len() <= 64
        && key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
    agent.then(|| format!("v1/chiefs/{key}"))
}

/// The computer key whose status route `path` is (`v1/chiefs/<agent>/computer`,
/// `v1/local-chiefs/<id>/computer`), else `None`.
pub fn status_agent(path: &str) -> Option<String> {
    let parts: Vec<&str> = path.split('/').filter(|part| !part.is_empty()).collect();
    let [v1, kind, id, computer] = parts.as_slice() else { return None };
    if *v1 != "v1" || *computer != "computer" {
        return None;
    }
    let key = match *kind {
        "chiefs" => (*id).to_owned(),
        "local-chiefs" => format!("local:{id}"),
        _ => return None,
    };
    base(&key).map(|_| key)
}

/// A button number in xdotool's order (1 left, 2 middle, 3 right) as the routes name it.
fn button_name(button: i64) -> &'static str {
    match button {
        2 => "middle",
        3 => "right",
        _ => "left",
    }
}

/// One input as the input route takes it (`{op, x?, y?, to_x?, to_y?, button?, count?, text?, keys?,
/// direction?, amount?}`).
pub fn input_body(input: &Input) -> Value {
    match input {
        Input::Click { x, y, button, count } => {
            json!({"op": "click", "x": x, "y": y, "button": button_name(*button), "count": count})
        }
        Input::Move { x, y } => json!({"op": "move", "x": x, "y": y}),
        Input::Drag { from_x, from_y, to_x, to_y } => {
            json!({"op": "drag", "x": from_x, "y": from_y, "to_x": to_x, "to_y": to_y})
        }
        Input::Scroll { x, y, direction, amount } => {
            json!({"op": "scroll", "x": x, "y": y, "direction": direction, "amount": amount})
        }
        Input::Type { text } => json!({"op": "type", "text": text}),
        Input::Key { keys } => json!({"op": "key", "keys": keys}),
    }
}

// MARK: A Cloud machine's input

/// The steps of `cmux cloud computer` (cloud_tools.rs DESKTOP_PRELUDE and its helpers) every machine input
/// runs after: the desktop's environment, the driver started, the capture scope on desktop, and `cua`,
/// `cua_win`, `pointer_to`, `app_windows` and `chief_chrome`.
const MACHINE_DESKTOP_PRELUDE: &str = r##"export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH DISPLAY=:99 XAUTHORITY=/home/cmux/.cache/cmux-display/Xauthority-99 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/cmux-agent-a11y-99/bus; command -v cmux-cua >/dev/null 2>&1 || { echo 'this machine has no cmux-cua: it is too old for computer use' >&2; exit 127; }; cmux-cua status >/dev/null 2>&1 || sudo -n systemctl start cmux-agent-cua.service >/dev/null 2>&1 || { echo 'the computer-use driver did not start (systemctl status cmux-agent-cua.service)' >&2; exit 1; }; cua() { e=$(mktemp); out=$(cmux-cua call "$1" "$2" 2>"$e"); rc=$?; err=$(cat "$e"); rm -f "$e"; first=$(printf '%s\n' "$out" | sed -n '/[^[:space:]]/{p;q;}'); case "$first" in '{'*|'✅'*|'Agent cursor '*) ok=1 ;; *) ok= ;; esac; if [ "$rc" -ne 0 ] || [ -z "$ok" ] || printf '%s\n' "$out" | grep -Eq '^  "(code|error)"[[:space:]]*:|^[{][[:space:]]*"(code|error)"[[:space:]]*:'; then printf 'cmux-cua %s: %s %s\n' "$1" "$out" "$err" | tail -c 800 >&2; return 1; fi; printf '%s\n' "$out"; }; cua_scope=$(cmux-cua call get_config '{}' 2>/dev/null | sed -n 's/^[[:space:]]*"capture_scope":[[:space:]]*"\([a-z]*\)".*/\1/p'); if [ "$cua_scope" != desktop ]; then cua set_config '{"capture_scope":"desktop"}' >/dev/null || exit 1; fi; CUA_PICK='import json,os,sys
ws=[w for w in json.loads(os.environ["CUA_WINDOWS"]).get("windows",[]) if w.get("pid") and w.get("is_on_screen",True)]
ws.sort(key=lambda w:-w.get("z_index",0))
at=os.environ["CUA_AT"].split()
if at:
    px,py=float(at[0]),float(at[1])
    ws=[w for w in ws if w["x"]<=px<w["x"]+w["width"] and w["y"]<=py<w["y"]+w["height"]]
if not ws: sys.exit("no app window there on the desktop: open one with open_url, or take a screenshot")
w=ws[0]; a=json.loads(os.environ["CUA_ARGS"])
for k,o,n in (("x","x","width"),("from_x","x","width"),("to_x","x","width"),("y","y","height"),("from_y","y","height"),("to_y","y","height")):
    if k in a: a[k]=int(min(max(a[k]-w[o],0),w[n]-1))
a.update(pid=w["pid"],window_id=w["window_id"],delivery_mode="foreground")
print(json.dumps(a))'; cua_win() { j=$(cua list_windows '{"on_screen_only":true}') || return 1; a=$(CUA_WINDOWS="$j" CUA_AT="$1" CUA_ARGS="$3" python3 -c "$CUA_PICK") || return 1; cua "$2" "$a"; }; pointer_to() { out=$(agent-desktop --headed mouse-move --xy "$1,$2" 2>&1); printf '%s' "$out" | grep -q '"ok":true' || { printf 'agent-desktop mouse-move: %s\n' "$out" | tail -c 600 >&2; return 1; }; cua move_cursor "{\"x\":$1,\"y\":$2}"; }; app_windows() { cmux-cua call list_windows '{"on_screen_only":true}' 2>/dev/null | python3 -c 'import json,sys;print(sum(1 for w in json.load(sys.stdin).get("windows",[]) if w.get("pid")))' 2>/dev/null || echo 0; }; chief_chrome() { c=$(python3 -c 'import json;print(json.load(open("/etc/cmux/roles.json"))["roles"]["browser"]["env"]["CMUX_BROWSER_HOST_CHROMIUM"])' 2>/dev/null); [ -x "$c" ] || c=$(command -v google-chrome-stable || command -v google-chrome || command -v chromium); [ -n "$c" ] || { echo 'this machine has no Chrome' >&2; return 1; }; n0=$(app_windows); setsid -f "$c" --user-data-dir=/home/cmux/.cache/cmux-computer/chrome --no-first-run --no-default-browser-check --force-renderer-accessibility --window-position=0,0 --window-size=1280,800 --new-window "$1" >/dev/null 2>&1 </dev/null; end=$(($(date +%s) + 8)); while [ "$(date +%s)" -lt "$end" ]; do [ "$(app_windows)" -gt "$n0" ] && { echo '{"opened":true}'; return 0; }; sleep 0.25; done; echo 'Chrome showed no new window in 8 s' >&2; return 1; }; "##;

/// `args` as JSON with its keys sorted (the same command bytes as Rust's `desktop_step`).
fn sorted_json(args: BTreeMap<&str, Value>) -> String {
    serde_json::to_string(&args).unwrap_or_else(|_| "{}".to_owned())
}

/// `text` in single quotes for the shell.
fn quoted(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

fn on_window(at: &str, tool: &str, args: BTreeMap<&str, Value>) -> String {
    format!("cua_win {} {tool} {}", quoted(at), quoted(&sorted_json(args)))
}

/// Foundation's `CharacterSet.whitespaces`: spaces and tabs, not line breaks.
fn is_inline_space(c: char) -> bool {
    c.is_whitespace()
        && !matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// The shell that runs `input` on a Cloud machine through its exec while the person holds control;
/// `None` for an input with nothing to do there (a bare pointer move). The capture scope stays on desktop
/// afterwards: this runs beside the screen reads, and putting it back could change it under one of them.
pub fn machine_input_command(input: &Input) -> Option<String> {
    let step = match input {
        Input::Click { x, y, button, count } => {
            let args = BTreeMap::from([
                ("button", json!(button_name(*button))),
                ("x", json!(x)),
                ("y", json!(y)),
            ]);
            let one = format!("cua click {}", quoted(&sorted_json(args)));
            let times = usize::try_from((*count).clamp(1, 3)).unwrap_or(1);
            vec![one; times].join(" && ")
        }
        Input::Move { .. } => return None,
        Input::Drag { from_x, from_y, to_x, to_y } => on_window(
            &format!("{from_x} {from_y}"),
            "drag",
            BTreeMap::from([
                ("from_x", json!(from_x)),
                ("from_y", json!(from_y)),
                ("to_x", json!(to_x)),
                ("to_y", json!(to_y)),
            ]),
        ),
        Input::Scroll { x, y, direction, amount } => on_window(
            &format!("{x} {y}"),
            "scroll",
            BTreeMap::from([
                ("amount", json!((*amount).max(1))),
                ("by", json!("line")),
                ("direction", json!(direction)),
                ("x", json!(x)),
                ("y", json!(y)),
            ]),
        ),
        Input::Type { text } => on_window("", "type_text", BTreeMap::from([("text", json!(text))])),
        Input::Key { keys } => {
            let parts: Vec<String> = keys
                .split('+')
                .filter(|part| !part.is_empty())
                .map(|part| part.trim_matches(is_inline_space).to_lowercase())
                .collect();
            match parts.as_slice() {
                [one] => on_window("", "press_key", BTreeMap::from([("key", json!(one))])),
                _ => on_window("", "hotkey", BTreeMap::from([("keys", json!(parts))])),
            }
        }
    };
    Some(format!("{MACHINE_DESKTOP_PRELUDE}{step}"))
}

// MARK: Route replies

/// The computer now: its sandbox id and Freestyle state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Computer {
    pub id: String,
    pub state: String,
}

/// `HomeChiefComputer.Status`: the owner's answer of `GET v1/chiefs/<agent>/computer`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub used: bool,
    pub computer: Option<Computer>,
    pub acting: bool,
    pub entitled: Option<bool>,
    pub provisioning: bool,
    pub provision_error: Option<String>,
}

/// The `value` of a route reply `{ok: true, value: {…}}`; `None` for anything else.
fn ok_value(root: &Value) -> Option<&Map<String, Value>> {
    if root.get("ok").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    root.get("value").and_then(Value::as_object)
}

/// The status route's reply (`{ok, value: {used, computer: {id, state} | null, acting?, entitled?,
/// provisioning?, provision_error?}}`); `None` for anything else.
pub fn status(root: &Value) -> Option<Status> {
    let value = ok_value(root)?;
    let used = value.get("used").and_then(Value::as_bool)?;
    let computer = value.get("computer").and_then(Value::as_object);
    let computer = computer.and_then(|computer| {
        let id = computer.get("id").and_then(Value::as_str)?;
        let state = computer.get("state").and_then(Value::as_str).unwrap_or("unknown");
        Some(Computer { id: id.to_owned(), state: state.to_owned() })
    });
    Some(Status {
        used,
        computer,
        acting: value.get("acting").and_then(Value::as_bool).unwrap_or(false),
        entitled: value.get("entitled").and_then(Value::as_bool),
        provisioning: value.get("provisioning").and_then(Value::as_bool).unwrap_or(false),
        provision_error: value.get("provision_error").and_then(Value::as_str).map(str::to_owned),
    })
}

/// A route's `control` (`{holder, since_ms, reason?}`); `None` for an unknown holder or another shape.
/// An empty reason is no reason.
pub fn control_state(control: &Value) -> Option<ControlState> {
    let object = control.as_object()?;
    let holder =
        object.get("holder").cloned().and_then(|holder| serde_json::from_value(holder).ok())?;
    let since_ms = object
        .get("since_ms")
        .and_then(|since| since.as_i64().or_else(|| since.as_f64().map(f64_to_i64)))
        .unwrap_or(0);
    let reason = object
        .get("reason")
        .and_then(Value::as_str)
        .filter(|reason| !reason.is_empty())
        .map(str::to_owned);
    Some(ControlState { holder, since_ms, reason })
}

/// `NSNumber.int64Value` of a JSON double: truncated, saturating.
#[allow(
    clippy::cast_possible_truncation,
    reason = "a float-to-int `as` saturates and maps NaN to 0 in Rust; it cannot panic"
)]
fn f64_to_i64(value: f64) -> i64 {
    if value.is_nan() { 0 } else { value as i64 }
}

/// What the status route says about control.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Snapshot {
    pub control: Option<ControlState>,
    pub entitled: Option<bool>,
}

/// The status route's reply as the lease's snapshot; `None` for anything but `{ok: true, value}`.
pub fn snapshot(root: &Value) -> Option<Snapshot> {
    let value = ok_value(root)?;
    Some(Snapshot {
        control: value.get("control").and_then(control_state),
        entitled: value.get("entitled").and_then(Value::as_bool),
    })
}

/// Freestyle's VM states (`GET /v5/vms/ID`) as the section's: live, asleep, waking or unavailable.
pub fn vm_state(freestyle: &str) -> &'static str {
    match freestyle {
        "running" => "live",
        "paused" | "suspended" | "suspending" | "stopped" | "stopping" => "asleep",
        "starting" | "resuming" | "creating" | "booting" => "waking",
        _ => "unavailable",
    }
}

/// The plans whose owners get a Chief's own Cloud computer: every paid Cloud grant, classic and cmux
/// NEXT, the server's `COMPUTER_PLANS` (backend chief-brain-cc/sandbox-plan.ts) with its `stub_default`.
pub const COMPUTER_PLANS: &[&str] =
    &["go", "next_plus", "pro", "next_pro", "founders", "team", "max", "next_max", "stub_default"];

/// Whether plan `plan_id` allows a Chief's computer. An unknown plan (`None` or empty: the Mac has not
/// read one) leaves it to the server, whose `cloud.plan.required` refusal stays the real gate.
pub fn plan_allows(plan_id: Option<&str>) -> bool {
    match plan_id.map(str::to_lowercase) {
        None => true,
        Some(plan) if plan.is_empty() => true,
        Some(plan) => COMPUTER_PLANS.contains(&plan.as_str()),
    }
}

// MARK: A Chief of this Mac's own verbs

/// The ops the act route takes for the Chief's own verbs (backend ACT_OPS).
pub const ACT_OPS: &[&str] = &[
    "screenshot",
    "windows",
    "click",
    "move",
    "drag",
    "scroll",
    "type",
    "key",
    "open",
    "control",
    "request_human",
    "hand_back",
    "start",
];

/// Where one `cloud.chiefComputer` run goes: the computer's key and the act route's body.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ActPlan {
    pub key: String,
    pub body: Value,
}

/// `chief` (`chief:<id>` or a bare id) and `op` as the act route's key and body: `args` (a JSON object's
/// text; anything else is no args) with `op` over any `op` in it. `None` for a chief the local route does
/// not take or an op it does not run.
pub fn act_plan(chief: &str, op: &str, args: Option<&str>) -> Option<ActPlan> {
    let id = chief.strip_prefix("chief:").unwrap_or(chief);
    let key = local_key(id)?;
    if !ACT_OPS.contains(&op) {
        return None;
    }
    let mut body = args
        .and_then(|args| serde_json::from_str::<Value>(args).ok())
        .and_then(|value| match value {
            Value::Object(object) => Some(object),
            _ => None,
        })
        .unwrap_or_default();
    body.insert("op".into(), Value::String(op.to_owned()));
    Some(ActPlan { key, body: Value::Object(body) })
}

// MARK: Ops

/// This module's ops (`chief_settings.NAME`).
pub const OPS: &[&str] = &[
    "computerKeyInput",
    "computerInputClamp",
    "computerInputCoalesce",
    "computerInputBody",
    "computerMachineInput",
    "computerLocalKey",
    "computerRouteBase",
    "computerStatusAgent",
    "computerStatusBody",
    "computerSnapshotBody",
    "computerControlState",
    "computerVmState",
    "computerPlanAllows",
    "computerActPlan",
];

#[derive(Deserialize)]
struct InputRequest {
    input: Input,
}

#[derive(Deserialize)]
struct CoalesceRequest {
    last: Input,
    next: Input,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct TextRequest {
    id: String,
    key: String,
    path: String,
    freestyle: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct PlanRequest {
    plan_id: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct ActRequest {
    chief: String,
    op: String,
    args: Option<String>,
}

pub(super) fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "computerKeyInput" => {
            let press: KeyPress = ops::parse(request)?;
            ops::reply(&key_input(&press))
        }
        "computerInputClamp" => {
            let parsed: InputRequest = ops::parse(request)?;
            ops::reply(&clamped(parsed.input))
        }
        "computerInputCoalesce" => {
            let parsed: CoalesceRequest = ops::parse(request)?;
            ops::reply(&coalesce(&parsed.last, &parsed.next))
        }
        "computerInputBody" => {
            let parsed: InputRequest = ops::parse(request)?;
            Ok(input_body(&parsed.input))
        }
        "computerMachineInput" => {
            let parsed: InputRequest = ops::parse(request)?;
            ops::reply(&machine_input_command(&parsed.input))
        }
        "computerLocalKey" => {
            let parsed: TextRequest = ops::parse(request)?;
            ops::reply(&local_key(&parsed.id))
        }
        "computerRouteBase" => {
            let parsed: TextRequest = ops::parse(request)?;
            ops::reply(&base(&parsed.key))
        }
        "computerStatusAgent" => {
            let parsed: TextRequest = ops::parse(request)?;
            ops::reply(&status_agent(&parsed.path))
        }
        // The request is the route's reply itself.
        "computerStatusBody" => ops::reply(&status(request)),
        "computerSnapshotBody" => ops::reply(&snapshot(request)),
        "computerControlState" => ops::reply(&request.get("control").and_then(control_state)),
        "computerVmState" => {
            let parsed: TextRequest = ops::parse(request)?;
            ops::reply(&vm_state(&parsed.freestyle))
        }
        "computerPlanAllows" => {
            let parsed: PlanRequest = ops::parse(request)?;
            ops::reply(&plan_allows(parsed.plan_id.as_deref()))
        }
        "computerActPlan" => {
            let parsed: ActRequest = ops::parse(request)?;
            ops::reply(&act_plan(&parsed.chief, &parsed.op, parsed.args.as_deref()))
        }
        _ => Err(OpError::Unknown),
    }
}
