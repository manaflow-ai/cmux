//! cmux iPhone Use through the `cmux` server: the `ip_*` tools run the app's `phone.*` actions
//! over the app socket (here the fake app), return the screen as an image one pixel per point,
//! turn the app's failures into a short reason and a next step, replace the `app_phone_*` tools
//! they cover, and script as `ip.*` in `cmux_exec`.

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

/// The app with a phone list, a tree and a 2x screenshot of 750 x 1334 pixels.
fn phone_app(dir: &std::path::Path) -> Fake {
    let path = screenshot_file(dir, 750, 1334);
    let devices = json!([{"id": "sim:A", "name": "iPhone 16", "ready": true,
                          "capabilities": ["touch", "keyboard"]}]);
    let tree = json!({"id": "root", "role": "Application", "label": "Settings",
        "frame": {"x": 0, "y": 0, "width": 375, "height": 667},
        "children": [{"id": "e1", "role": "Button", "label": "Wi-Fi", "value": "On",
                      "frame": {"x": 16, "y": 120.4, "width": 343, "height": 44}, "children": []}]});
    let mut answers = BTreeMap::new();
    answers
        .insert("phone list".to_owned(), Ok(json!({"count": 1, "devices": devices.to_string()})));
    answers.insert("phone screenshot".to_owned(), Ok(json!({"path": path, "device": "sim:A"})));
    answers.insert(
        "phone ui".to_owned(),
        Ok(json!({"device": "sim:A", "elements": 2, "tree": tree.to_string()})),
    );
    Fake { actions: fixture_actions(), action_answers: answers, ..Fake::default() }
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
        "ip_boot",
        "ip_wait",
        "ip_batch",
    ] {
        assert!(names.contains(&name), "{name} missing: {names:?}");
    }
    assert!(!names.contains(&"app_phone_tap"), "ip_tap replaces app_phone_tap");
    assert!(names.contains(&"app_phone_appearance"), "uncovered phone actions stay");
    let tap = tools.iter().find(|tool| tool["name"] == "ip_tap").unwrap();
    let properties = tap["inputSchema"]["properties"].as_object().unwrap();
    for argument in ["x", "y", "element", "phone", "driver", "observe"] {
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
    let result = call(
        &mut server,
        "ip_tap",
        json!({"phone": "sim:A", "x": 100.5, "y": 200, "driver": "bluetooth"}),
    );
    assert_eq!(result["isError"], false, "{result}");
    let runs = runs(&server);
    assert_eq!(runs[0].0, "phone tap");
    assert_eq!(
        runs[0].1,
        json!({"device": "sim:A", "x": "100.5", "y": "200", "driver": "bluetooth"})
    );
    assert_eq!(runs[1].0, "phone screenshot", "the observe screenshot");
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
    let result = call(&mut server, "ip_screenshot", json!({}));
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
    assert_eq!(listed["structuredContent"]["devices"][0]["id"], "sim:A", "{listed}");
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
        ("ip_boot", json!({"phone": "sim:A"}), "phone boot", json!({"device": "sim:A"})),
        ("ip_status", json!({"phone": "dev:B"}), "phone status", json!({"device": "dev:B"})),
    ];
    for (tool, mut arguments, action, args) in cases {
        if let Some(fields) = arguments.as_object_mut()
            && tool != "ip_status"
        {
            fields.insert("observe".into(), json!(false));
        }
        let before = runs(&server).len();
        let result = call(&mut server, tool, arguments);
        assert_eq!(result["isError"], false, "{tool}: {result}");
        let sent = runs(&server);
        assert_eq!(sent.len(), before + 1, "{tool}: observe false takes no screenshot");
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
        ("ip_tap", json!({"element": "e1", "driver": "usb"}), "bluetooth only"),
        ("ip_tap", json!({"element": "e1", "driver": "xctest"}), "bluetooth only"),
        ("ip_tap", json!({"element": "e1", "driver": "mirroring"}), "bluetooth only"),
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
        let result = call(&mut server, "ip_tap", json!({"element": "e1"}));
        assert_eq!(result["isError"], true);
        let got = &result["structuredContent"]["error"];
        assert_eq!(got["code"], code, "{error}: {got}");
        let message = got["message"].as_str().unwrap();
        assert!(message.contains(words), "{error}: {message}");
        assert!(!message.contains('\n') && !message.contains("NSUnderlyingError"), "{message}");
        assert!(message.len() < 300, "{message}");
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
        json!({"phone": "sim:A", "steps": [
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
    let sent: Vec<String> = runs(&server).into_iter().map(|(action, _)| action).collect();
    assert_eq!(sent, ["phone tap", "phone key", "phone screenshot"], "one screenshot, at the end");
    assert_eq!(runs(&server)[0].1["device"], "sim:A", "the batch's phone reaches each step");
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
    assert_eq!(result["phone"], "sim:A");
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
    for query in ["ip", "iphone", "simulator"] {
        let answer = call(&mut server, "cmux_docs", json!({"query": query}));
        let value = &answer["structuredContent"];
        let names: Vec<&str> =
            value["tools"].as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
        assert_eq!(names.first(), Some(&"ip_list_phones"), "{query}: {names:?}");
        assert_eq!(names.len(), 17, "{query}: {names:?}");
        assert!(value["rules"].as_str().unwrap().contains("Never type a password"));
        let tap =
            value["tools"].as_array().unwrap().iter().find(|t| t["name"] == "ip_tap").unwrap();
        assert!(
            !tap["description"].as_str().unwrap().contains("Never type a password"),
            "rules once"
        );
        let guide = value["guides"][0]["text"].as_str().unwrap();
        assert!(guide.contains("ip.find(tree") || guide.contains("ip.find(t"), "{guide}");
    }
    let listed =
        server.handle(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})).unwrap();
    let exec = &listed["result"]["tools"][0];
    let description = exec["description"].as_str().unwrap();
    assert!(description.contains("cmux iPhone Use"), "{description}");
    assert!(exec_families(exec).contains(&"ip".to_owned()));
}
