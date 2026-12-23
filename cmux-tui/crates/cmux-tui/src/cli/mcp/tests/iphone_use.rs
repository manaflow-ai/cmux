//! cmux iPhone Use through the `cmux` server: the `ip_*` tools run the app's `phone.*` actions
//! over the app socket (here the fake app), return the screen as an image one pixel per point,
//! turn the app's failures into a short reason and a next step, replace the `app_phone_*` tools
//! they cover, script as `ip.*` in `cmux_exec`, and drive real iPhones only: never a simulator.

use super::*;

/// A `w` x `h` PNG of one gray, saved in `dir` as the app's screenshot file.
fn screenshot_file(dir: &std::path::Path, w: u32, h: u32) -> String {
    let path = dir.join("frame.png");
    let mut bytes = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut bytes, w, h);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&vec![128u8; (w * h * 3) as usize]).unwrap();
    }
    std::fs::write(&path, bytes).unwrap();
    path.to_string_lossy().into_owned()
}

fn png_size_of(block: &Value) -> (u32, u32) {
    use base64::Engine as _;
    let data =
        base64::engine::general_purpose::STANDARD.decode(block["data"].as_str().unwrap()).unwrap();
    let reader = png::Decoder::new(std::io::Cursor::new(data)).read_info().unwrap();
    (reader.info().width, reader.info().height)
}

fn images(result: &Value) -> Vec<Value> {
    result["content"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|block| block["type"] == "image")
        .cloned()
        .collect()
}

fn body(result: &Value) -> Value {
    serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap()
}

/// The app with a booted simulator (sim:A, listed first, the app's own default), a connected
/// iPhone (dev:B), a tree and a 2x screenshot of 750 x 1334 pixels.
fn phone_app(dir: &std::path::Path) -> Fake {
    phone_app_with(
        dir,
        json!([
            {"id": "sim:A", "name": "iPhone 16", "ready": true, "capabilities": ["touch", "keyboard"]},
            {"id": "dev:B", "name": "Aziz's iPhone", "ready": true, "capabilities": ["touch"]},
        ]),
    )
}

fn phone_app_with(dir: &std::path::Path, devices: Value) -> Fake {
    let path = screenshot_file(dir, 750, 1334);
    let tree = json!({"id": "root", "role": "Application", "label": "Settings",
        "frame": {"x": 0, "y": 0, "width": 375, "height": 667},
        "children": [{"id": "e1", "role": "Button", "label": "Wi-Fi", "value": "On",
                      "frame": {"x": 16, "y": 120.4, "width": 343, "height": 44}, "children": []}]});
    let mut answers = BTreeMap::new();
    let count = devices.as_array().map_or(0, Vec::len);
    answers.insert(
        "phone list".to_owned(),
        Ok(json!({"count": count, "devices": devices.to_string()})),
    );
    answers.insert("phone screenshot".to_owned(), Ok(json!({"path": path})));
    answers.insert("phone ui".to_owned(), Ok(json!({"elements": 2, "tree": tree.to_string()})));
    Fake { actions: fixture_actions(), action_answers: answers, ..Fake::default() }
}

/// The `action.run` requests other than the phone list the server reads to pick the phone.
fn acted(server: &Server<Fake>) -> Vec<(String, Value)> {
    runs(server).into_iter().filter(|(action, _)| action != "phone list").collect()
}

/// The `action.run` requests the app got, as (CLI name, args).
fn runs(server: &Server<Fake>) -> Vec<(String, Value)> {
    sent_of(server, "app")
        .into_iter()
        .filter(|sent| sent["method"] == "action.run")
        .map(|sent| {
            let params = &sent["params"];
            assert_eq!(params["origin"], "mcp", "{sent}");
            assert_eq!(params["cli"], true, "{sent}");
            (params["action"].as_str().unwrap().to_owned(), params["args"].clone())
        })
        .collect()
}

#[test]
fn the_ip_family_is_listed_and_replaces_the_app_phone_tools_it_covers() {
    let mut actions = fixture_actions();
    let rows = actions["actions"].as_array_mut().unwrap();
    for (id, cli_name) in [("phone.tap", "phone tap"), ("phone.appearance", "phone appearance")] {
        rows.push(json!({"id": id, "title": id, "cli_name": cli_name, "cli": true,
            "targets": [], "requires": [], "destructive": false, "arguments": [],
            "PLAN": {"cli": "offered", "mcp": "offered"}}));
    }
    let mut server = Server::new(Fake { actions: with_plan_key(actions), ..Fake::default() }, None);
    let tools = server.list();
    let names: Vec<&str> = tools.iter().filter_map(|tool| tool["name"].as_str()).collect();
    for name in [
        "ip_list_phones",
        "ip_status",
        "ip_screenshot",
        "ip_get_ui_tree",
        "ip_tap",
        "ip_double_tap",
        "ip_long_press",
        "ip_swipe",
        "ip_drag",
        "ip_type_text",
        "ip_press_key",
        "ip_press_button",
        "ip_open_url",
        "ip_launch_app",
        "ip_wait",
        "ip_batch",
    ] {
        assert!(names.contains(&name), "{name} missing: {names:?}");
    }
    assert!(!names.contains(&"ip_boot"), "a real iPhone is not booted");
    for tool in tools.iter().filter(|tool| tool["name"].as_str().unwrap().starts_with("ip_")) {
        let text = tool["description"].as_str().unwrap();
        assert!(
            text.contains("a real iPhone connected to this Mac (not a simulator; use Computer Use for simulators)"),
            "{text}"
        );
        assert!(!text.contains("sim:<udid>") && !text.contains("ip_boot"), "{text}");
    }
    assert!(!names.contains(&"app_phone_tap"), "ip_tap replaces app_phone_tap");
    assert!(names.contains(&"app_phone_appearance"), "uncovered phone actions stay");
    let tap = tools.iter().find(|tool| tool["name"] == "ip_tap").unwrap();
    let properties = tap["inputSchema"]["properties"].as_object().unwrap();
    for argument in ["x", "y", "element", "phone", "observe"] {
        assert!(properties.contains_key(argument), "ip_tap lacks {argument}");
    }
    assert_eq!(tap["inputSchema"]["additionalProperties"], false);
    assert!(tap["description"].as_str().unwrap().contains("Never type a password"));
    let list = tools.iter().find(|tool| tool["name"] == "ip_list_phones").unwrap();
    assert_eq!(list["annotations"]["readOnlyHint"], true);
    assert!(list["inputSchema"]["properties"].get("phone").is_none());
}

#[test]
fn a_tap_runs_phone_tap_and_returns_the_screen_one_pixel_per_point() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    let result = call(&mut server, "ip_tap", json!({"phone": "dev:B", "x": 100.5, "y": 200}));
    assert_eq!(result["isError"], false, "{result}");
    let runs = acted(&server);
    assert_eq!(runs[0].0, "phone tap");
    assert_eq!(runs[0].1, json!({"device": "dev:B", "x": "100.5", "y": "200"}));
    assert_eq!(runs[1].0, "phone screenshot", "the observe screenshot");
    assert_eq!(runs[1].1, json!({"device": "dev:B"}), "of the same iPhone");
    let shot = images(&result);
    assert_eq!(shot.len(), 1);
    assert_eq!(png_size_of(&shot[0]), (375, 667), "a 2x screen comes back in points");
    let answer = body(&result);
    assert_eq!(answer["ok"], true);
    assert_eq!(answer["screen"]["width"], 375);
    assert_eq!(answer["screen"]["pixels"]["width"], 750);
}

#[test]
fn a_screenshot_is_points_unless_full_and_the_apps_scale_wins() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    let points = call(&mut server, "ip_screenshot", json!({}));
    assert_eq!(png_size_of(&images(&points)[0]), (375, 667));
    let full = call(&mut server, "ip_screenshot", json!({"full": true}));
    assert_eq!(png_size_of(&images(&full)[0]), (750, 1334));
    // An app that says the scale is believed over the guess.
    let path = screenshot_file(dir.path(), 750, 1334);
    server
        .backend
        .action_answers
        .insert("phone screenshot".into(), Ok(json!({"path": path, "scale": 3.0})));
    let scaled = call(&mut server, "ip_screenshot", json!({}));
    assert_eq!(png_size_of(&images(&scaled)[0]), (250, 445));
}

#[test]
fn a_screenshot_the_server_cannot_read_still_answers_with_its_path() {
    let mut answers = BTreeMap::new();
    answers.insert("phone screenshot".to_owned(), Ok(json!({"path": "/nonexistent/frame.png"})));
    let mut server = Server::new(Fake { action_answers: answers, ..Fake::default() }, None);
    let result = call(&mut server, "ip_screenshot", json!({"phone": "dev:B"}));
    assert_eq!(result["isError"], false, "{result}");
    assert!(images(&result).is_empty());
    let answer = body(&result);
    assert_eq!(answer["path"], "/nonexistent/frame.png");
    assert!(answer["note"].as_str().unwrap().contains("saved on the Mac"));
}

#[test]
fn lists_and_trees_come_back_as_json_and_an_outline() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    let listed = call(&mut server, "ip_list_phones", json!({}));
    assert_eq!(
        listed["structuredContent"]["devices"],
        json!([{"id": "dev:B", "name": "Aziz's iPhone",
        "ready": true, "capabilities": ["touch"]}]),
        "real iPhones only: {listed}"
    );
    assert_eq!(listed["structuredContent"]["count"], 1);
    let outline = call(&mut server, "ip_get_ui_tree", json!({}));
    let text = outline["structuredContent"]["tree"].as_str().unwrap();
    assert!(text.contains("- [root] Application \"Settings\""), "{text}");
    assert!(text.contains("  - [e1] Button \"Wi-Fi\" = \"On\" (16,120 343x44)"), "{text}");
    let json = call(&mut server, "ip_get_ui_tree", json!({"format": "json"}));
    assert_eq!(json["structuredContent"]["tree"]["children"][0]["id"], "e1");
}

#[test]
fn every_acting_tool_sends_its_actions_arguments() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    let cases = [
        ("ip_double_tap", json!({"element": "e1"}), "phone double-tap", json!({"element": "e1"})),
        (
            "ip_long_press",
            json!({"x": 10, "y": 20, "seconds": 1.5}),
            "phone long-press",
            json!({"x": "10", "y": "20", "seconds": "1.5"}),
        ),
        (
            "ip_swipe",
            json!({"from_x": 200, "from_y": 600, "to_x": 200, "to_y": 100}),
            "phone swipe",
            json!({"fromX": "200", "fromY": "600", "toX": "200", "toY": "100"}),
        ),
        (
            "ip_drag",
            json!({"from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4, "hold": 0.6}),
            "phone drag",
            json!({"fromX": "1", "fromY": "2", "toX": "3", "toY": "4", "hold": "0.6"}),
        ),
        ("ip_type_text", json!({"text": "hello"}), "phone type", json!({"text": "hello"})),
        (
            "ip_press_key",
            json!({"key": "return", "modifiers": ["shift", "command"], "repeat": 2}),
            "phone key",
            json!({"key": "return", "modifiers": "shift,command", "repeat": 2}),
        ),
        ("ip_press_button", json!({"button": "home"}), "phone button", json!({"button": "home"})),
        (
            "ip_open_url",
            json!({"url": "https://cmux.com"}),
            "phone open-url",
            json!({"url": "https://cmux.com"}),
        ),
        (
            "ip_launch_app",
            json!({"bundle_id": "com.apple.Preferences"}),
            "phone launch",
            json!({"app": "com.apple.Preferences"}),
        ),
        ("ip_status", json!({"phone": "dev:B"}), "phone status", json!({"device": "dev:B"})),
        (
            "ip_status",
            json!({"phone": "Aziz's iPhone"}),
            "phone status",
            json!({"device": "dev:B"}),
        ),
    ];
    for (tool, mut arguments, action, args) in cases {
        if let Some(fields) = arguments.as_object_mut()
            && tool != "ip_status"
        {
            fields.insert("observe".into(), json!(false));
        }
        let before = acted(&server).len();
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], false, "{tool}: {result}");
        let sent = acted(&server);
        assert_eq!(sent.len(), before + 1, "{tool}: observe false takes no screenshot");
        // A call without phone runs on the only connected iPhone.
        let mut args = args;
        if args.get("device").is_none() {
            args["device"] = json!("dev:B");
        }
        assert_eq!(sent[before], (action.to_owned(), args), "{tool}");
    }
}

#[test]
fn bad_arguments_are_refused_before_the_app_hears_of_them() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    for (tool, arguments, words) in [
        ("ip_tap", json!({"x": 1}), "x and y, or element"),
        ("ip_tap", json!({"x": 1, "y": 2, "element": "e1"}), "one of the two"),
        ("ip_tap", json!({"x": -4, "y": 2}), "at least 0"),
        ("ip_swipe", json!({"from_x": 1, "from_y": 2, "to_x": 3}), "needs to_y"),
        ("ip_press_key", json!({"key": "return", "modifiers": ["hyper"]}), "hyper"),
        ("ip_press_key", json!({"key": "return", "repeat": 0}), "1 to 100"),
        ("ip_screenshot", json!({"zoom": 2}), "no argument \"zoom\""),
        ("ip_wait", json!({"ms": 999_999}), "0 to 10000"),
        ("ip_batch", json!({"steps": []}), "1 to 50 steps"),
    ] {
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], true, "{tool}");
        let message = result["structuredContent"]["error"]["message"].as_str().unwrap();
        assert!(message.contains(words), "{tool}: {message}");
        assert_eq!(result["structuredContent"]["state"], "not_run");
    }
    assert!(runs(&server).is_empty(), "nothing reached the app");
}

#[test]
fn app_failures_become_one_reason_and_a_next_step() {
    let wall = "PhoneError: devicectl failed\n{\n  NSUnderlyingError = \"CoreDeviceError 4000\";\n  ...\n}";
    for (error, code, words) in [
        (
            json!({"code": "invalid_argument", "message": "unknown phone dev:Z"}),
            "ip.unknown_phone",
            "ip_list_phones",
        ),
        (
            json!({"code": "not_found", "message": "no CLI action phone double-tap"}),
            "ip.app_too_old",
            "update cmux",
        ),
        (
            json!({"code": "invalid_argument", "message": "touch is unsupported on this phone (device)"}),
            "ip.unsupported",
            "ip_status",
        ),
        (
            json!({"code": "invalid_argument", "message": "the point is outside the phone's screen"}),
            "ip.outside_screen",
            "top-left",
        ),
        (
            json!({"code": "timeout", "message": "action.run did not finish within 199000 ms"}),
            "ip.timeout",
            "approval",
        ),
        (
            json!({"code": "app.unavailable", "message": "the app socket is closed"}),
            "ip.app_unreachable",
            "open cmux",
        ),
        (
            json!({"code": "iphone_use_off", "message": "iPhone Use is off on this Mac. The person can turn it on in Settings."}),
            "iphone_use_off",
            "Tell the person",
        ),
        (
            json!({"code": "invalid_argument", "message": wall}),
            "invalid_argument",
            "devicectl failed.",
        ),
    ] {
        let mut answers = BTreeMap::new();
        answers.insert("phone tap".to_owned(), Err(error.clone()));
        let mut server = Server::new(Fake { action_answers: answers, ..Fake::default() }, None);
        let result = call(&mut server, "ip_tap", json!({"phone": "dev:B", "element": "e1"}));
        assert_eq!(result["isError"], true);
        let got = &result["structuredContent"]["error"];
        assert_eq!(got["code"], code, "{error}: {got}");
        let message = got["message"].as_str().unwrap();
        assert!(message.contains(words), "{error}: {message}");
        assert!(!message.contains('\n') && !message.contains("NSUnderlyingError"), "{message}");
        assert!(message.len() < 300, "{message}");
        // An agent is told what to do next, never a bare "try again" (check-retry-prompts.py).
        let lower = message.to_lowercase();
        assert!(!lower.contains("try again") && !lower.contains("trying again"), "{message}");
        // The app's own words stay for logs and agents.
        assert_eq!(got["details"]["detail"], error["message"]);
    }
}

#[test]
fn a_batch_runs_its_steps_in_order_and_stops_at_the_first_failure() {
    let dir = tempfile::tempdir().unwrap();
    let mut fake = phone_app(dir.path());
    fake.action_answers.insert(
        "phone key".to_owned(),
        Err(
            json!({"code": "invalid_argument", "message": "keyboard is unsupported on this phone"}),
        ),
    );
    let mut server = Server::new(fake, None);
    let result = call(
        &mut server,
        "ip_batch",
        json!({"phone": "dev:B", "steps": [
            {"action": "tap", "element": "e1"},
            {"action": "wait", "ms": 1},
            {"action": "press_key", "key": "return"},
            {"action": "type_text", "text": "never"},
        ]}),
    );
    assert_eq!(result["isError"], false, "{result}");
    let answer = body(&result);
    let statuses: Vec<&str> = answer["results"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["status"].as_str().unwrap())
        .collect();
    assert_eq!(statuses, ["done", "done", "failed", "not_run"]);
    assert_eq!(answer["stopped_at"], 2);
    assert_eq!(answer["results"][2]["error"]["code"], "ip.unsupported");
    let sent: Vec<String> = acted(&server).into_iter().map(|(action, _)| action).collect();
    assert_eq!(sent, ["phone tap", "phone key", "phone screenshot"], "one screenshot, at the end");
    assert_eq!(acted(&server)[0].1["device"], "dev:B", "the batch's phone reaches each step");
    assert_eq!(images(&result).len(), 1);
}

/// One `cmux_exec` script finds an element in the tree, taps it, types and returns one
/// screenshot: acting calls skip their own screenshot in a script, and only the returned image
/// reaches the agent.
#[test]
fn one_script_drives_a_phone_and_returns_only_the_screenshot_it_asks_for() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = code_mode_server(phone_app(dir.path()));
    let script = r#"
        const phones = (await ip.list_phones({})).devices;
        const phone = phones[0].id;
        const t = await ip.get_ui_tree({phone});
        const wifi = ip.find(t, {role: "Button", label: /wi-fi/i});
        await ip.tap({phone, element: wifi.id});
        await ip.typeText({phone, text: "hi"});
        await ip.wait({phone, ms: 1});
        const shot = await ip.screenshot({phone});
        return {phone, center: ip.center(wifi), width: shot.width, shot};
    "#;
    let ran = call(&mut server, "cmux_exec", json!({"script": script}));
    assert_eq!(ran["isError"], false, "{ran}");
    let result = &ran["structuredContent"]["result"];
    assert_eq!(result["phone"], "dev:B", "ip.list_phones lists the real iPhone only");
    assert_eq!(result["center"], json!({"x": 187.5, "y": 142.4}));
    assert_eq!(result["width"], 375);
    let sent: Vec<String> = runs(&server).into_iter().map(|(action, _)| action).collect();
    assert_eq!(sent, ["phone list", "phone ui", "phone tap", "phone type", "phone screenshot"]);
    let shots = images(&ran);
    assert_eq!(shots.len(), 1, "only the returned screenshot: {ran}");
    assert_eq!(png_size_of(&shots[0]), (375, 667));
}

#[test]
fn docs_for_ip_answer_the_family_with_its_rules_and_guide() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = code_mode_server(phone_app(dir.path()));
    for query in ["ip", "iphone", "phone"] {
        let answer = call(&mut server, "cmux_docs", json!({"query": query}));
        let value = &answer["structuredContent"];
        let names: Vec<&str> =
            value["tools"].as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
        assert_eq!(names.first(), Some(&"ip_list_phones"), "{query}: {names:?}");
        assert_eq!(names.len(), 16, "{query}: {names:?}");
        assert!(value["rules"].as_str().unwrap().contains("Never type a password"));
        let tap =
            value["tools"].as_array().unwrap().iter().find(|t| t["name"] == "ip_tap").unwrap();
        assert!(
            !tap["description"].as_str().unwrap().contains("Never type a password"),
            "rules once"
        );
        let guide = value["guides"][0]["text"].as_str().unwrap();
        assert!(guide.contains("ip.tap({x: 215, y: 300})"), "{guide}");
        assert!(guide.contains("app_pane_new_phone"), "{guide}");
    }
    let listed =
        server.handle(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})).unwrap();
    let exec = &listed["result"]["tools"][0];
    let description = exec["description"].as_str().unwrap();
    assert!(description.contains("cmux iPhone Use"), "{description}");
    assert!(exec_families(exec).contains(&"ip".to_owned()));
}

/// Without phone a call runs on the only connected iPhone, never on the booted simulator the
/// app would default to (2026-12-11: an agent asked to "use iPhone Use" drove a simulator).
#[test]
fn a_call_without_phone_runs_on_the_connected_iphone_not_a_simulator() {
    let dir = tempfile::tempdir().unwrap();
    let mut fake = phone_app(dir.path());
    fake.action_answers.insert("phone status".into(), Ok(json!({"device": "sim:A"})));
    let mut server = Server::new(fake, None);
    for (tool, arguments) in [
        ("ip_tap", json!({"element": "e1"})),
        ("ip_screenshot", json!({})),
        ("ip_get_ui_tree", json!({})),
        ("ip_status", json!({})),
        ("ip_wait", json!({"ms": 0})),
        ("ip_batch", json!({"steps": [{"action": "tap", "x": 1, "y": 2}], "observe": false})),
    ] {
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], false, "{tool}: {result}");
    }
    let devices: Vec<Value> =
        acted(&server).into_iter().map(|(_, args)| args["device"].clone()).collect();
    assert!(!devices.is_empty());
    assert!(devices.iter().all(|device| device == "dev:B"), "{devices:?}");
}

/// With no real iPhone connected (one paired but away, a booted simulator) every ip_* call
/// refuses in one sentence naming Computer Use, and nothing runs on the simulator.
#[test]
fn with_no_iphone_connected_ip_tools_refuse_and_name_computer_use() {
    let dir = tempfile::tempdir().unwrap();
    let devices = json!([
        {"id": "sim:A", "name": "iPhone 16", "ready": true},
        {"id": "dev:B", "name": "Aziz's iPhone", "ready": false},
    ]);
    let mut server = Server::new(phone_app_with(dir.path(), devices), None);
    for (tool, arguments) in [
        ("ip_tap", json!({"element": "e1"})),
        ("ip_screenshot", json!({})),
        ("ip_status", json!({})),
        ("ip_wait", json!({"ms": 0})),
        ("ip_batch", json!({"steps": [{"action": "tap", "x": 1, "y": 2}]})),
    ] {
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], true, "{tool}: {result}");
        let error = &result["structuredContent"]["error"];
        assert_eq!(error["code"], "ip.no_iphone", "{tool}");
        assert_eq!(
            error["message"],
            "No iPhone is connected to this Mac; simulators are driven with Computer Use (cu_* tools)."
        );
        assert_eq!(result["structuredContent"]["state"], "not_run");
    }
    assert!(acted(&server).is_empty(), "nothing ran: {:?}", acted(&server));
    let listed = call(&mut server, "ip_list_phones", json!({}));
    assert_eq!(listed["structuredContent"]["count"], 0, "{listed}");
    assert_eq!(listed["structuredContent"]["devices"], json!([]));
    assert!(listed["structuredContent"]["note"].as_str().unwrap().contains("Computer Use"));
}

/// A simulator's id or name passed as phone is refused in one sentence naming Computer Use.
#[test]
fn a_simulator_passed_as_phone_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    for (tool, arguments, code) in [
        ("ip_tap", json!({"phone": "sim:A", "x": 1, "y": 2}), "ip.simulator"),
        ("ip_screenshot", json!({"phone": "iPhone 16"}), "ip.simulator"),
        ("ip_status", json!({"phone": "sim:Z"}), "ip.simulator"),
        ("ip_wait", json!({"phone": "sim:A"}), "ip.simulator"),
        (
            "ip_batch",
            json!({"phone": "sim:A", "steps": [{"action": "tap", "x": 1, "y": 2}]}),
            "ip.simulator",
        ),
        ("ip_tap", json!({"phone": "adb:Z", "x": 1, "y": 2}), "ip.not_iphone"),
    ] {
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], true, "{tool}: {result}");
        let error = &result["structuredContent"]["error"];
        assert_eq!(error["code"], code, "{tool}: {error}");
        let message = error["message"].as_str().unwrap();
        if code == "ip.simulator" {
            assert!(message.ends_with("is a simulator, not a real iPhone: drive simulators with Computer Use (cu_* tools)."), "{message}");
        }
        assert_eq!(result["structuredContent"]["state"], "not_run");
    }
    assert!(acted(&server).is_empty(), "nothing ran: {:?}", acted(&server));
}

/// Several connected iPhones and none named: the app's default when it is one of them (the one
/// it records), else the call asks which.
#[test]
fn several_iphones_and_none_named_asks_which() {
    let dir = tempfile::tempdir().unwrap();
    let devices = json!([
        {"id": "sim:A", "name": "iPhone 16", "ready": true},
        {"id": "dev:B", "name": "iPhone 16 Plus", "ready": true},
        {"id": "dev:D", "name": "iPhone Duo", "ready": true},
    ]);
    let mut fake = phone_app_with(dir.path(), devices);
    fake.action_answers.insert("phone status".into(), Ok(json!({"device": "sim:A"})));
    let mut server = Server::new(fake, None);
    let result = call(&mut server, "ip_tap", json!({"element": "e1"}));
    let error = &result["structuredContent"]["error"];
    assert_eq!(error["code"], "ip.which_iphone", "{result}");
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("iPhone 16 Plus (dev:B)") && message.contains("iPhone Duo (dev:D)"));
    assert!(!message.contains("sim:A"));
    server.backend.action_answers.insert("phone status".into(), Ok(json!({"device": "dev:D"})));
    let tapped = call(&mut server, "ip_tap", json!({"element": "e1", "observe": false}));
    assert_eq!(tapped["isError"], false, "{tapped}");
    let tap = acted(&server).into_iter().find(|(action, _)| action == "phone tap").unwrap();
    assert_eq!(tap.1["device"], "dev:D");
}

/// Bluetooth is the only driver iPhone Use offers (owner decision, 2026-12-11): no ip_* tool
/// lists a `driver` argument, and xctest or mirroring is not reachable through the server.
#[test]
fn no_ip_tool_offers_a_driver_argument() {
    let tools = iphone_tools::descriptors();
    assert!(!tools.is_empty());
    for tool in &tools {
        let name = tool["name"].as_str().unwrap();
        let properties = tool["inputSchema"]["properties"].as_object().unwrap();
        assert!(!properties.contains_key("driver"), "{name} offers driver");
        let text = tool.to_string();
        assert!(!text.contains("xctest") && !text.contains("mirroring"), "{name}: {text}");
    }
}

/// A caller that still passes `driver` may name bluetooth (nothing changes, nothing extra reaches
/// the app); any other driver is refused in one sentence before the app hears of it.
#[test]
fn a_driver_other_than_bluetooth_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let mut server = Server::new(phone_app(dir.path()), None);
    for (tool, arguments) in [
        ("ip_tap", json!({"element": "e1", "driver": "xctest"})),
        ("ip_screenshot", json!({"driver": "mirroring"})),
        ("ip_status", json!({"driver": "xctest"})),
        ("ip_list_phones", json!({"driver": "mirroring"})),
        ("ip_wait", json!({"ms": 0, "driver": "xctest"})),
        ("ip_batch", json!({"steps": [{"action": "tap", "x": 1, "y": 2}], "driver": "xctest"})),
    ] {
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], true, "{tool}: {result}");
        let message = result.to_string();
        assert!(message.contains(iphone_tools::DRIVER_REFUSED), "{tool}: {message}");
    }
    assert!(acted(&server).is_empty(), "nothing ran: {:?}", acted(&server));
    // A step naming another driver stops the batch there.
    let batch = call(
        &mut server,
        "ip_batch",
        json!({"steps": [{"action": "tap", "x": 1, "y": 2, "driver": "usb"}], "observe": false}),
    );
    let answer = body(&batch);
    assert_eq!(answer["ok"], false, "{answer}");
    assert_eq!(answer["stopped_at"], 0, "{answer}");
    assert!(answer.to_string().contains(iphone_tools::DRIVER_REFUSED), "{answer}");
    assert!(acted(&server).is_empty(), "nothing ran: {:?}", acted(&server));
    let tapped = call(
        &mut server,
        "ip_tap",
        json!({"element": "e1", "driver": "bluetooth", "observe": false}),
    );
    assert_eq!(tapped["isError"], false, "{tapped}");
    assert_eq!(
        acted(&server),
        vec![("phone tap".to_owned(), json!({"device": "dev:B", "element": "e1"}))]
    );
}

/// ip_status lists the Bluetooth driver alone, even from an app that still reports the others
/// and the old driver setting.
#[test]
fn status_reports_bluetooth_readiness_only() {
    let dir = tempfile::tempdir().unwrap();
    let mut fake = phone_app(dir.path());
    fake.action_answers.insert(
        "phone status".into(),
        Ok(json!({
            "device": "dev:B",
            "drivers": [
                {"driver": "xctest", "state": "ready"},
                {"driver": "bluetooth", "state": "needs_setup", "step": "Pair over Bluetooth"},
                {"driver": "mirroring", "state": "unavailable", "why": "off"},
            ],
            "driver": "xctest",
            "driver_setting": "auto",
        })),
    );
    let mut server = Server::new(fake, None);
    let result = call(&mut server, "ip_status", json!({"phone": "dev:B"}));
    assert_eq!(result["isError"], false, "{result}");
    let status = body(&result);
    assert_eq!(
        status["drivers"],
        json!([{"driver": "bluetooth", "state": "needs_setup", "step": "Pair over Bluetooth"}])
    );
    assert!(status.get("driver").is_none(), "{status}");
    assert!(status.get("driver_setting").is_none(), "{status}");
    assert!(!status.to_string().contains("xctest") && !status.to_string().contains("mirroring"));
}

/// ip_status reports the connection the phone uses (Cable or Bluetooth) and why, as the app says
/// it, and keeps the Cable driver among the drivers it lists.
#[test]
fn status_reports_the_connection_and_why() {
    let dir = tempfile::tempdir().unwrap();
    let mut fake = phone_app(dir.path());
    let connection = json!({
        "active": "bluetooth",
        "preference": "automatic",
        "reason": "cable_step",
        "step": "developerMode",
        "cable_ready": false,
        "message": "Bluetooth, because Developer Mode is off on the iPhone.",
        "cable_steps": [
            {"step": "xcode", "state": "done"},
            {"step": "trust", "state": "done"},
            {"step": "developerMode", "state": "current"},
            {"step": "developerTools", "state": "todo"},
        ],
    });
    fake.action_answers.insert(
        "phone status".into(),
        Ok(json!({
            "device": "dev:B",
            "drivers": [
                {"driver": "cable", "state": "needs_setup", "step": "Turn on Developer Mode"},
                {"driver": "bluetooth", "state": "ready"},
                {"driver": "xctest", "state": "ready"},
            ],
            "driver": "bluetooth",
            "connection": connection,
        })),
    );
    let mut server = Server::new(fake, None);
    let result = call(&mut server, "ip_status", json!({"phone": "dev:B"}));
    assert_eq!(result["isError"], false, "{result}");
    let status = body(&result);
    assert_eq!(status["connection"], connection);
    let drivers: Vec<&str> =
        status["drivers"].as_array().unwrap().iter().filter_map(|d| d["driver"].as_str()).collect();
    assert_eq!(drivers, ["cable", "bluetooth"]);
    assert_eq!(status["driver"], "bluetooth");
}
