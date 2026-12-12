//! iPhone Use through the JSON door the app asks (`PhoneRules.ask`): the new
//! gestures and keys, real-phone capabilities with a driver, the policy
//! decision and the approval answers.
use serde_json::{Value, json};

fn ask(request: Value) -> Value {
    let reply = cmux_phone_core::respond(request.to_string().as_bytes()).expect("request decodes");
    serde_json::from_slice(&reply).expect("reply is JSON")
}

fn check(input: Value, id: &str, capabilities: u64) -> Value {
    ask(json!({"op": "input_check", "input": input, "id": id, "capabilities": capabilities}))
}

const TOUCH: u64 = 1 << 6;
const KEYBOARD: u64 = 1 << 7;

#[test]
fn new_input_kinds_name_themselves_and_need_touch_or_keyboard() {
    let cases = [
        (json!({"kind": "double_tap", "x": 10, "y": 20}), "double-tap", TOUCH),
        (json!({"kind": "long_press", "x": 10, "y": 20, "seconds": 1.5}), "long-press", TOUCH),
        (
            json!({"kind": "drag", "from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4, "seconds": 0.5, "hold": 0.6}),
            "drag",
            TOUCH,
        ),
        (
            json!({"kind": "key", "key": "return", "modifiers": ["command"], "repeat": 2}),
            "key",
            KEYBOARD,
        ),
    ];
    for (input, kind, needs) in cases {
        let allowed = check(input.clone(), "sim:A", needs);
        assert_eq!(allowed["kind"], kind, "{input}");
        assert_eq!(allowed["needs"], needs, "{input}");
        assert_eq!(allowed["allowed"], true, "{input}");
        let refused = check(input.clone(), "dev:B", 0);
        assert_eq!(refused["allowed"], false, "{input}");
        assert_eq!(refused["what"], kind, "{input}");
    }
    // A drag's hold and a key's modifiers and repeat are optional on the wire.
    assert_eq!(
        check(
            json!({"kind": "drag", "from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4, "seconds": 0.5}),
            "sim:A",
            TOUCH
        )["allowed"],
        true
    );
    assert_eq!(check(json!({"kind": "key", "key": "up"}), "sim:A", KEYBOARD)["allowed"], true);
}

#[test]
fn a_recording_logs_the_new_inputs() {
    let event = |input: Value| {
        ask(json!({"op": "recording_event", "at": 1.0, "input": input}))["event"].clone()
    };
    assert_eq!(
        event(json!({"kind": "double_tap", "x": 5, "y": 6}))["point"],
        json!({"x": 5.0, "y": 6.0})
    );
    let press = event(json!({"kind": "long_press", "x": 5, "y": 6, "seconds": 2}));
    assert_eq!(press["kind"], "long-press");
    assert_eq!(press["detail"], "2.0s");
    let drag = event(
        json!({"kind": "drag", "from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4, "seconds": 0.5}),
    );
    assert_eq!(drag["to"], json!({"x": 3.0, "y": 4.0}));
    let key = event(
        json!({"kind": "key", "key": "return", "modifiers": ["shift", "command"], "repeat": 3}),
    );
    assert_eq!(key["detail"], "shift+command+return x3");
}

#[test]
fn a_double_tap_is_two_taps_inside_the_double_tap_window() {
    let reply = ask(json!({"op": "double_tap", "screen": [400, 800], "point": [100, 200]}));
    let touches = reply["touches"].as_array().unwrap();
    let phases: Vec<&str> = touches.iter().map(|t| t["phase"].as_str().unwrap()).collect();
    assert_eq!(phases, ["began", "ended", "began", "ended"]);
    let offsets: Vec<i64> = touches.iter().map(|t| t["offset_micros"].as_i64().unwrap()).collect();
    assert_eq!(offsets, [0, 50_000, 170_000, 220_000]);
    assert!(touches.iter().all(|t| t["x"] == 0.25 && t["y"] == 0.25));
    assert_eq!(
        ask(json!({"op": "double_tap", "screen": [400, 800], "point": [401, 1]})),
        json!({"error": "outside_screen"})
    );
}

#[test]
fn a_long_press_holds_still_for_its_seconds() {
    let ended = |seconds: Value| {
        let reply = ask(
            json!({"op": "long_press", "screen": [400, 800], "point": [200, 400], "seconds": seconds}),
        );
        let touches = reply["touches"].as_array().unwrap().clone();
        assert_eq!(touches.len(), 2);
        assert_eq!(touches[0]["x"], touches[1]["x"]);
        touches[1]["offset_micros"].as_i64().unwrap()
    };
    assert_eq!(ended(json!(2.0)), 2_000_000);
    // No seconds (or nonsense) is the default second; too short is UIKit's minimum.
    assert_eq!(ended(json!(0)), 1_000_000);
    assert_eq!(ended(json!(0.1)), 500_000);
    assert_eq!(ended(json!(500)), 30_000_000);
}

#[test]
fn a_drag_holds_before_it_moves() {
    let reply = ask(
        json!({"op": "drag", "screen": [400, 800], "from": [200, 700], "to": [200, 100], "seconds": 0.2, "hold": 0.6}),
    );
    let touches = reply["touches"].as_array().unwrap();
    assert_eq!(touches[0], json!({"phase": "began", "x": 0.5, "y": 0.875, "offset_micros": 0}));
    assert_eq!(
        touches[1],
        json!({"phase": "moved", "x": 0.5, "y": 0.875, "offset_micros": 600_000})
    );
    assert_eq!(
        touches.last().unwrap(),
        &json!({"phase": "ended", "x": 0.5, "y": 0.125, "offset_micros": 800_000})
    );
    let offsets: Vec<i64> = touches.iter().map(|t| t["offset_micros"].as_i64().unwrap()).collect();
    assert!(offsets.windows(2).all(|pair| pair[0] < pair[1]));
    // Without a hold it is a swipe.
    let swipe = ask(
        json!({"op": "swipe", "screen": [400, 800], "from": [200, 700], "to": [200, 100], "seconds": 0.2}),
    );
    let drag = ask(
        json!({"op": "drag", "screen": [400, 800], "from": [200, 700], "to": [200, 100], "seconds": 0.2}),
    );
    assert_eq!(swipe, drag);
}

#[test]
fn named_keys_become_hid_usages_with_modifiers() {
    let reply =
        ask(json!({"op": "key_usages", "key": "Enter", "modifiers": "cmd, shift", "repeat": 2}));
    assert_eq!(reply["usages"], json!({"key": 0x28, "modifiers": [0xE1, 0xE3], "repeat": 2}));
    assert_eq!(
        ask(json!({"op": "key_usages", "key": "up"}))["usages"],
        json!({"key": 0x52, "modifiers": [], "repeat": 1})
    );
    assert_eq!(
        ask(json!({"op": "key_usages", "key": "delete", "repeat": 5000}))["usages"]["repeat"],
        100
    );
    assert_eq!(
        ask(json!({"op": "key_usages", "key": "f13"})),
        json!({"error": "unknown_key", "what": "f13"})
    );
    assert_eq!(
        ask(json!({"op": "key_usages", "key": "tab", "modifiers": "hyper"})),
        json!({"error": "unknown_modifier", "what": "hyper"})
    );
}

#[test]
fn android_sends_the_new_gestures_and_keys() {
    let calls = |input: Value| {
        ask(json!({"op": "android_input_calls", "input": input, "emulator": true, "scale": 2.0}))
    };
    let double = calls(json!({"kind": "double_tap", "x": 10, "y": 20}));
    assert_eq!(double["calls"].as_array().unwrap().len(), 2);
    assert_eq!(double["calls"][0]["args"], json!(["shell", "input", "tap", "20", "40"]));
    let press = calls(json!({"kind": "long_press", "x": 10, "y": 20, "seconds": 1.5}));
    assert_eq!(
        press["calls"][0]["args"],
        json!(["shell", "input", "swipe", "20", "40", "20", "40", "1500"])
    );
    let drag = calls(
        json!({"kind": "drag", "from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4, "seconds": 0.5, "hold": 0.5}),
    );
    assert_eq!(
        drag["calls"][0]["args"],
        json!(["shell", "input", "draganddrop", "2", "4", "6", "8", "1000"])
    );
    let key = calls(json!({"kind": "key", "key": "down", "repeat": 3}));
    assert_eq!(
        key["calls"][0]["args"],
        json!([
            "shell",
            "input",
            "keyevent",
            "KEYCODE_DPAD_DOWN",
            "KEYCODE_DPAD_DOWN",
            "KEYCODE_DPAD_DOWN"
        ])
    );
    assert_eq!(
        calls(json!({"kind": "key", "key": "return", "modifiers": ["command"]})),
        json!({"error": "unsupported", "what": "key"})
    );
}

#[test]
fn a_real_phone_with_a_ready_driver_takes_touches_keys_buttons_and_has_a_tree() {
    let names = |device_driver: bool| {
        let reply =
            ask(json!({"op": "capabilities", "mode": "dev", "device_driver": device_driver}));
        reply["names"]
            .as_array()
            .unwrap()
            .iter()
            .map(|n| n.as_str().unwrap().to_owned())
            .collect::<Vec<_>>()
    };
    let without = names(false);
    let with = names(true);
    for name in ["touch", "keyboard", "buttons", "ui"] {
        assert!(!without.iter().any(|n| n == name), "{name} without a driver: {without:?}");
        assert!(with.iter().any(|n| n == name), "{name} with a driver: {with:?}");
    }
    // The flag says nothing for a simulator.
    assert_eq!(
        ask(
            json!({"op": "capabilities", "mode": "sim", "live_input": true, "device_driver": true})
        ),
        ask(json!({"op": "capabilities", "mode": "sim", "live_input": true}))
    );
}

fn decide(mode: &str, phone: &str, access: &str, saved: Value, session: Value) -> Value {
    ask(json!({"op": "iphone_use_decide", "mode": mode, "phone": phone, "access": access,
               "saved": saved, "session": session}))
}

#[test]
fn approved_phones_lets_simulators_go_and_asks_for_a_real_phone() {
    let none = json!({});
    assert_eq!(
        decide("approvedPhones", "sim:A", "act", none.clone(), json!([]))["decision"],
        "allow"
    );
    assert_eq!(
        decide("approvedPhones", "avd:Pixel", "act", none.clone(), json!([]))["decision"],
        "allow"
    );
    let real = decide("approvedPhones", "dev:B", "look", none.clone(), json!([]));
    assert_eq!(real["decision"], "ask");
    assert_eq!(real["remember"], true);
    assert_eq!(
        decide("approvedPhones", "dev:B", "act", json!({"always": ["dev:b"]}), json!([]))["decision"],
        "allow"
    );
    assert_eq!(
        decide("approvedPhones", "dev:B", "act", none, json!(["dev:B"]))["decision"],
        "allow"
    );
    // No mode given is the default, approved phones.
    let default = ask(json!({"op": "iphone_use_decide", "phone": "dev:B", "access": "act"}));
    assert_eq!(default["decision"], "ask");
    assert_eq!(default["mode"], "approvedPhones");
}

#[test]
fn ask_every_time_asks_once_per_session_even_for_simulators() {
    let sim = decide("askEveryTime", "sim:A", "act", json!({}), json!([]));
    assert_eq!(sim["decision"], "ask");
    assert_eq!(sim["remember"], false);
    assert_eq!(
        decide("askEveryTime", "sim:A", "act", json!({}), json!(["sim:A"]))["decision"],
        "allow"
    );
}

#[test]
fn off_and_never_refuse_with_a_next_step_but_listing_still_works() {
    let off = decide("off", "sim:A", "look", json!({}), json!([]));
    assert_eq!(off["decision"], "deny");
    assert_eq!(off["reason"], "iphone_use_off");
    assert!(off["message"].as_str().unwrap().contains("Settings > Computer Use > iPhone Use"));
    assert_eq!(decide("off", "sim:A", "discover", json!({}), json!([]))["decision"], "allow");
    let never = decide("fullAccess", "dev:B", "act", json!({"never": ["dev:B"]}), json!(["dev:B"]));
    assert_eq!(never["reason"], "phone_never_allowed");
    assert_eq!(decide("fullAccess", "dev:B", "act", json!({}), json!([]))["decision"], "allow");
    assert_eq!(
        decide("fullAccess", "nonsense", "act", json!({}), json!([]))["reason"],
        "unknown_phone"
    );
}

#[test]
fn answers_allow_remember_or_refuse() {
    let answer = |decision: &str, remember: bool, saved: Value| {
        ask(json!({"op": "iphone_use_answer", "phone": "dev:B", "decision": decision,
                   "remember": remember, "saved": saved}))
    };
    let once = answer("once", true, json!({}));
    assert_eq!((once["allowed"].clone(), once["session"].clone()), (json!(true), json!(false)));
    assert_eq!(answer("session", true, json!({}))["session"], true);
    let always = answer("always", true, json!({"never": ["dev:B"]}));
    assert_eq!(always["saved"], json!({"always": ["dev:B"], "never": []}));
    // Ask every time offers no remembering: an Always counts for the session only.
    let unremembered = answer("always", false, json!({}));
    assert_eq!(unremembered["saved"], json!({"always": [], "never": []}));
    assert_eq!(unremembered["session"], true);
    assert_eq!(answer("deny", true, json!({}))["allowed"], false);
    assert_eq!(answer("never", true, json!({}))["saved"]["never"], json!(["dev:B"]));
    assert_eq!(answer("maybe", true, json!({}))["error"], "unreadable");
    let forgot = ask(
        json!({"op": "iphone_use_forget", "phone": "dev:b", "saved": {"always": ["dev:B"], "never": ["sim:A"]}}),
    );
    assert_eq!(forgot["saved"], json!({"always": [], "never": ["sim:A"]}));
}

fn driver_order(driver: Option<&str>, setting: Option<&str>) -> Value {
    let mut request = json!({"op": "iphone_use_driver_order"});
    if let Some(driver) = driver {
        request["driver"] = json!(driver);
    }
    if let Some(setting) = setting {
        request["setting"] = json!(setting);
    }
    ask(request)
}

#[test]
fn bluetooth_is_the_default_driver() {
    for setting in [None, Some("bluetooth"), Some("not-a-driver")] {
        let plan = driver_order(None, setting);
        assert_eq!(plan["order"], json!(["bluetooth"]), "{setting:?}");
        assert_eq!(plan["pinned"], true);
        assert_eq!(plan["source"], "setting");
    }
}

#[test]
fn auto_tries_bluetooth_then_xctest_then_mirroring() {
    let plan = driver_order(None, Some("auto"));
    assert_eq!(plan["order"], json!(["bluetooth", "xctest", "mirroring"]));
    assert_eq!(plan["pinned"], false);
    assert_eq!(plan["source"], "auto");
}

#[test]
fn the_driver_setting_pins_one_driver() {
    for name in ["xctest", "bluetooth", "mirroring"] {
        let plan = driver_order(None, Some(name));
        assert_eq!(plan["order"], json!([name]));
        assert_eq!(plan["pinned"], true);
        assert_eq!(plan["source"], "setting");
    }
}

#[test]
fn an_agents_named_driver_wins_over_the_setting() {
    let plan = driver_order(Some("Mirroring"), Some("xctest"));
    assert_eq!(plan["order"], json!(["mirroring"]));
    assert_eq!(plan["pinned"], true);
    assert_eq!(plan["source"], "named");
    // An empty name is no name.
    assert_eq!(driver_order(Some(" "), Some("xctest"))["order"], json!(["xctest"]));
    assert_eq!(driver_order(Some("usb"), None)["error"], "unknown_driver");
}

#[test]
fn driver_setting_values_round_trip() {
    use cmux_phone_core::iphone_use::DriverSetting;
    for setting in DriverSetting::ALL {
        assert_eq!(DriverSetting::parse(setting.as_str()), Some(setting));
    }
    assert_eq!(DriverSetting::default(), DriverSetting::Bluetooth);
}
