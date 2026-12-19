use super::*;

/// In a script an acting ip_* call skips its screenshot unless it asks, a tree comes as JSON,
/// and every other tool is left as it is.
#[test]
fn script_calls_default_acting_ip_tools_to_no_observation_and_trees_to_json() {
    let defaulted = |name: &str, args: Value| {
        let mut args = args.as_object().cloned().unwrap_or_default();
        script_arguments(name, &mut args);
        Value::Object(args)
    };
    assert_eq!(
        defaulted("ip_tap", json!({"element": "e1"})),
        json!({"element": "e1", "observe": false})
    );
    assert_eq!(defaulted("ip_tap", json!({"observe": true})), json!({"observe": true}));
    assert_eq!(defaulted("ip_screenshot", json!({})), json!({}));
    assert_eq!(defaulted("ip_list_phones", json!({})), json!({}));
    assert_eq!(defaulted("ip_get_ui_tree", json!({})), json!({"format": "json"}));
    assert_eq!(defaulted("ip_get_ui_tree", json!({"format": "text"})), json!({"format": "text"}));
    assert_eq!(defaulted("cu_click", json!({})), json!({}));
}

/// `cmux.docs` answers the family only for its words, and only when the tools are listed.
#[test]
fn family_docs_answer_only_the_familys_words() {
    let tools = vec![
        json!({"name": "ip_tap", "description": format!("Tap.\n\n{RULES}")}),
        json!({"name": "cu_click", "description": "Click."}),
    ];
    let none = Map::new();
    assert!(family_docs(&tools, "tap", 10, &none).is_none());
    // Simulators are Computer Use's: "simulator" never answers with the ip_* tools.
    assert!(family_docs(&tools, "simulator", 10, &none).is_none());
    assert!(family_docs(&tools[1..], "ip", 10, &none).is_none());
    let answer = family_docs(&tools, "iphone", 10, &none).unwrap_or_default();
    assert_eq!(answer["tools"].as_array().map(Vec::len), Some(1));
    assert_eq!(answer["tools"][0]["description"], "Tap.");
    assert_eq!(answer["rules"], RULES);
}

/// A phone driven over Bluetooth reads no tree, but the rules, the script note and the guide sent
/// agents to `ip_get_ui_tree` first and to element ids (iphone-use-preview15, 2026-12-18): they now
/// work from screenshots and points, and open the phone tab so the person watches.
#[test]
fn the_guidance_works_from_screenshots_and_shows_the_phone_tab() {
    let guide: String = crate::cli::docs::guides(FAMILY).iter().map(|guide| guide.text).collect();
    for text in [RULES, NOTE, guide.as_str()] {
        assert!(!text.contains("prefer element ids"), "{text}");
        assert!(!text.contains("ip.tap({element"), "{text}");
        assert!(!text.contains("ip.get_ui_tree({})"), "{text}");
    }
    for text in [RULES, guide.as_str()] {
        assert!(text.contains("app_pane_new_phone"), "{text}");
        assert!(text.contains("over Bluetooth has no"), "{text}");
    }
}

/// The guidance sends agents to `app_pane_new_phone {device}`, but the action was New Simulator
/// Pane (`pane new-simulator`, `app_pane_new_simulator`) and took no phone, so an agent driving a
/// real iPhone told the person no pane for it existed (2026-12-18). The catalog's action makes
/// the tool the guidance names, and it takes the phone.
#[test]
fn the_phone_pane_the_guidance_names_is_the_catalogs_action() {
    let action = cmux_action_catalog::find("palette.newSimulatorPane").expect("New Phone Pane");
    assert_eq!(action.cli_name, "pane new-phone");
    assert_eq!(
        crate::cli::mcp::action_tools::tool_name(action.cli_name).as_deref(),
        Some("app_pane_new_phone")
    );
    let device = action.arguments.iter().find(|argument| argument.name == "device");
    assert!(device.is_some_and(|device| !device.required), "{:?}", action.arguments);
    assert_eq!(
        (action.title.key, action.title.en),
        ("action.palette.newPhonePane", "New Phone Pane")
    );
}
