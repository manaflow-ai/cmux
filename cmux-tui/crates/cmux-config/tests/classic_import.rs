//! A consented import must pass the actual settings writer. A test double
//! that accepts whole sections hides an overlap refusal on an empty install.
use cmux_config::{
    Domains, Edit, EditKind, FileRead, ManagedPreferences, Op, Origin, Schema, State, Target,
    TeamPolicyLayer, WriteMeta, app_ops, apply, jsonc,
};
use serde_json::{Value, json};

fn import(next: &Value, classic: &Value, preference: Value) -> Value {
    let request = json!({
        "file": next, "classic": classic, "terminal_points": 15, "chrome_points": 13,
        "magnification": preference,
    });
    let plan = app_ops::call("import.classic_config", &request).expect("import plan");
    let edits: Vec<_> = plan["writes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| Edit {
            target: Target::Path(serde_json::from_value(item["path"].clone()).unwrap()),
            kind: EditKind::SetUnset(item["value"].clone()),
        })
        .collect();
    if edits.is_empty() {
        return next.clone();
    }
    let state = State::new(
        Schema::embedded(),
        FileRead::Text(next.to_string()),
        ManagedPreferences::default(),
        TeamPolicyLayer::default(),
        Domains::default(),
        1,
    );
    let meta = WriteMeta { origin: Origin::App, ..WriteMeta::default() };
    let result = apply(&state, Op::Edit { edits, meta }).expect("settings.edit");
    result.write.map(|text| jsonc::parse(&text).unwrap()).unwrap_or_else(|| next.clone())
}

#[test]
fn classic_import_into_empty_and_partially_configured_installs() {
    let classic = json!({
        "app":{"globalFontMagnification":120, "newWorkspacePlacement":"end"},
        "shortcuts":{"bindings":{"toggleSidebar":"cmd+ctrl+opt+e","tabGroup.create":null}},
        "appearance":{"theme":"light:Solarized Light,dark:Solarized Dark"}
    });
    let first = import(&json!({}), &classic, json!(150));
    assert_eq!(first["appearance"]["theme"], classic["appearance"]["theme"]);
    assert_eq!(first["shortcuts"], classic["shortcuts"]);
    assert_eq!(first["terminal"]["fontSize"], 18);
    assert_eq!(first["appearance"]["metrics"]["chromeFontSize"], 16);
    assert_eq!(first["workspaces"]["newPlacement"], "bottom");
    assert_eq!(import(&first, &classic, json!(150)), first);

    let own = json!({
        "appearance":{"theme":"Catppuccin Mocha"},
        "shortcuts":{"toggleSidebar":"cmd+ctrl+i","bindings":{"unrelated":"cmd+k"}},
        "terminal":{"fontSize":17}
    });
    let merged = import(&own, &classic, Value::Null);
    assert_eq!(merged["appearance"]["theme"], own["appearance"]["theme"]);
    assert_eq!(merged["terminal"], own["terminal"]);
    assert_eq!(
        merged["shortcuts"]["bindings"],
        json!({"unrelated":"cmd+k","tabGroup.create":null})
    );
    assert_eq!(merged["appearance"]["metrics"]["chromeFontSize"], 16);
}

#[test]
fn classic_import_uses_preference_and_respects_supported_sizes() {
    for percent in [json!(100), json!(0), json!(210), json!("bad"), Value::Null] {
        assert_eq!(import(&json!({}), &json!({}), percent), json!({}));
    }
    for (percent, terminal, chrome) in [(50, 7.5, 10), (150, 22.5, 20), (200, 30.0, 20)] {
        let result = import(&json!({}), &json!({}), json!(percent));
        assert_eq!(result["terminal"]["fontSize"].as_f64(), Some(terminal));
        assert_eq!(result["appearance"]["metrics"]["chromeFontSize"], chrome);
    }
}
