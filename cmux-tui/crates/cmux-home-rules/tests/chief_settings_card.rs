//! chief_settings card and profile ops: parity cases from the Swift tests and view code they replace
//! (HomeChiefSettingsPickTests, HomeChiefHarnessCheckTests, HomeChiefProfileViewTests, HomeChiefRenameTests,
//! `HomeChiefSettingsView+Engine/+Computer/+Primary`, `HomeChiefProfileView+Computer`).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chief_settings.{name}"), &request)
        .unwrap_or_else(|error| panic!("{name}: {error:?}"))
}

// MARK: engine picks

#[test]
fn the_harness_default_runs_keeps_the_model_and_effort() {
    let on_default = json!({ "model": "claude-opus-5-5", "effort": "high",
        "effective": { "harness": "claude", "model": "claude-opus-5-5", "effort": "high" } });
    let keeps =
        |value: Value, shown: &Value| op("keepsHarness", json!({ "value": value, "shown": shown }));
    assert_eq!(keeps(json!("claude"), &on_default), json!(true));
    assert_eq!(keeps(Value::Null, &on_default), json!(true));
    assert_eq!(keeps(json!("codex"), &on_default), json!(false));
    let mut on_claude = on_default;
    on_claude["harness"] = json!("claude");
    assert_eq!(keeps(json!("claude"), &on_claude), json!(true));
    assert_eq!(
        keeps(Value::Null, &on_claude),
        json!(false),
        "what Default runs is not known while one is chosen"
    );
    assert_eq!(keeps(json!("claude"), &Value::Null), json!(false));
}

#[test]
fn a_new_harness_starts_on_its_own_model_and_effort() {
    let shown = json!({ "harness": "claude", "model": "claude-opus-5-5", "effort": "high", "efforts": ["low", "high"] });
    let pick = op("harnessPick", json!({ "value": "codex", "shown": shown, "local": true }));
    assert_eq!(
        pick,
        json!({ "fields": { "harness": "codex", "model": null, "effort": null, "speed": null }, "check": "codex" })
    );
    assert_eq!(
        op("harnessPick", json!({ "value": "claude", "shown": shown, "local": true })),
        json!({ "fields": { "harness": "claude" } }),
        "the same harness writes only the harness"
    );
}

#[test]
fn only_an_official_engine_on_this_mac_is_checked() {
    let shown = json!({ "harness": "claude" });
    let check = |value: Value, local: bool| {
        op("harnessPick", json!({ "value": value, "shown": shown, "local": local }))
            .get("check")
            .cloned()
    };
    assert_eq!(check(json!("unii"), true), Some(json!("unii")));
    assert_eq!(check(json!("claude-cr"), true), None, "a route is on the Chief's own acpmux");
    assert_eq!(check(json!("codex"), false), None, "a paired server runs its own acpmux");
    assert_eq!(check(Value::Null, true), None, "Default is written at once");
}

fn claude_snapshot() -> Value {
    json!({
        "harness": "claude",
        "model": "claude-opus-5-5",
        "models": [
            { "id": "claude-opus-5-5", "name": "Claude Opus 5.5", "family": "Opus", "shortName": "Opus 5.5",
              "efforts": ["low", "medium", "high", "xhigh", "max"], "defaultEffort": "medium", "fast": true },
            { "id": "claude-opus-4-5", "name": "Claude Opus 4.5", "family": "Opus", "shortName": "Opus 4.5",
              "efforts": ["low", "medium", "high"], "defaultEffort": "medium" },
            { "id": "claude-haiku-4-5", "name": "Claude Haiku 4.5", "family": "Haiku", "shortName": "Haiku 4.5",
              "fast": false }
        ],
        "efforts": ["low", "medium", "high", "xhigh", "max"],
        "speeds": ["default", "fast"]
    })
}

#[test]
fn a_model_pick_clears_an_effort_or_fast_the_new_model_refuses() {
    let mut shown = claude_snapshot();
    shown["effort"] = json!("max");
    shown["speed"] = json!("fast");
    let pick =
        |value: Value, shown: &Value| op("modelPick", json!({ "value": value, "shown": shown }));
    assert_eq!(
        pick(json!("claude-opus-4-5"), &shown),
        json!({ "model": "claude-opus-4-5", "effort": null })
    );
    assert_eq!(
        pick(json!("claude-haiku-4-5"), &shown),
        json!({ "model": "claude-haiku-4-5", "speed": null }),
        "Haiku takes every listed effort but has no Fast"
    );
    assert_eq!(pick(json!("claude-opus-5-5"), &shown), json!({ "model": "claude-opus-5-5" }));
    let mut high = claude_snapshot();
    high["effort"] = json!("high");
    assert_eq!(pick(json!("claude-opus-4-5"), &high), json!({ "model": "claude-opus-4-5" }));
    let mut no_fast = shown.clone();
    no_fast["speeds"] = json!(["default"]);
    no_fast["effort"] = Value::Null;
    assert_eq!(
        pick(json!("claude-opus-5-5"), &no_fast),
        json!({ "model": "claude-opus-5-5", "speed": null }),
        "a brain that offers no Fast clears it"
    );
    assert_eq!(
        pick(Value::Null, &Value::Null),
        json!({ "model": null }),
        "no engine shown: only the model"
    );
}

// MARK: pickers

#[test]
fn a_picker_keeps_its_current_value_and_names_ids() {
    let values = json!([{ "value": "low", "title": "Low" }, { "value": "high", "title": "High" }]);
    assert_eq!(
        op("popupItems", json!({ "values": values, "current": "high" })),
        json!({ "items": [
            { "value": "low", "title": "Low", "toolTip": "low" },
            { "value": "high", "title": "High", "toolTip": "high" }
        ], "selected": 2, "selectedItem": 1 })
    );
    let kept =
        op("popupItems", json!({ "values": values, "current": "ultra", "currentTitle": "Ultra" }));
    assert_eq!(kept["items"][2], json!({ "value": "ultra", "title": "Ultra", "toolTip": "ultra" }));
    assert_eq!(kept["selected"], json!(3));
    let by_id = op("popupItems", json!({ "values": values, "current": "ultra" }));
    assert_eq!(
        by_id["items"][2],
        json!({ "value": "ultra", "title": "ultra" }),
        "a value titled by its id has no tooltip"
    );
    assert_eq!(op("popupItems", json!({ "values": values }))["selected"], json!(0));
    // selectedItem: the index in items alone (no Default row before them).
    assert_eq!(
        op("popupItems", json!({ "values": values, "current": "high" }))["selectedItem"],
        json!(1)
    );
    assert_eq!(
        op("popupItems", json!({ "values": values, "standing": "high" }))["selectedItem"],
        json!(1)
    );
    assert_eq!(
        op("popupItems", json!({ "values": values, "current": "low", "standing": "high" }))["selectedItem"],
        json!(0),
        "the current value wins over the standing one"
    );
    assert_eq!(
        op("popupItems", json!({ "values": values, "standing": "gone" }))["selectedItem"],
        json!(0)
    );
    assert_eq!(
        op("popupItems", json!({ "values": [{ "value": "fast", "title": "Fast" }] }))["selected"],
        json!(0)
    );
}

#[test]
fn the_model_popup_selects_the_model_in_its_own_section_not_recent() {
    let entries = json!([
        { "kind": "header", "title": "Recent" },
        { "kind": "model", "value": "opus", "title": "Opus" },
        { "kind": "header", "title": "Opus" },
        { "kind": "model", "value": "claude-opus-4-5", "title": "Opus 4.5" },
        { "kind": "model", "value": "opus", "title": "Opus" }
    ]);
    let selected =
        |current: Value| op("modelMenuSelected", json!({ "entries": entries, "current": current }));
    assert_eq!(selected(json!("opus")), json!(5));
    assert_eq!(selected(json!("claude-opus-4-5")), json!(4));
    assert_eq!(selected(json!("gone")), json!(0));
    assert_eq!(selected(Value::Null), json!(0));
    let localized = op(
        "modelMenuSelected",
        json!({ "entries": entries, "current": "opus", "strings": { "recentSection": "Récents" } }),
    );
    assert_eq!(localized, json!(2), "the localized Recent header is what marks the section");
}

#[test]
fn the_computer_picker_offers_this_mac_the_machines_and_new() {
    let machines = json!([{ "id": "vm_1", "title": "Dev" }, { "id": "vm_2", "title": "Dev" }]);
    let picker = |computer: Value| {
        op("computerItems", json!({ "computer": computer, "machines": machines }))
    };
    let mac = picker(Value::Null);
    assert_eq!(
        mac["items"],
        json!([
            { "kind": "item", "title": "This Mac", "new": false },
            { "kind": "item", "title": "Dev", "target": "machine:vm_1", "new": false },
            { "kind": "item", "title": "Dev", "target": "machine:vm_2", "new": false },
            { "kind": "separator" },
            { "kind": "item", "title": "New Cloud Computer…", "new": true }
        ])
    );
    assert_eq!(mac["selected"], json!(0));
    assert_eq!(mac["cloud"], json!(false));
    assert!(mac.get("attachedMachine").is_none());
    let second = picker(json!("machine:vm_2"));
    assert_eq!(second["selected"], json!(2), "two machines may share a name");
    assert_eq!(second["cloud"], json!(true));
    assert_eq!(second["attachedMachine"], json!("vm_2"));
    let gone = picker(json!("machine:vm_gone"));
    assert_eq!(
        gone["items"][3],
        json!({ "kind": "item", "title": "machine:vm_gone", "target": "machine:vm_gone", "new": false })
    );
    assert_eq!(gone["selected"], json!(3));
    let own = op(
        "computerItems",
        json!({ "computer": "chief:agent_1", "words": { "own": "Own", "thisMac": "Mac", "new": "New" } }),
    );
    assert_eq!(
        own["items"][1],
        json!({ "kind": "item", "title": "Own", "target": "chief:agent_1", "new": false })
    );
    assert_eq!(own["selected"], json!(1));
    assert!(own.get("attachedMachine").is_none(), "its own computer is no Cloud machine");
}

// MARK: name and primary

#[test]
fn a_name_renames_only_when_it_changed() {
    let commit = |text: &str, field: &str, shown: &str| {
        op("nameCommit", json!({ "text": text, "fieldName": field, "shownName": shown }))
    };
    assert_eq!(commit("  Ada  ", "Chief", "Chief"), json!({ "show": "Ada", "rename": "Ada" }));
    assert_eq!(
        commit("   ", "Chief", "Chief"),
        json!({ "show": "Chief" }),
        "a blank name keeps the old one"
    );
    assert_eq!(
        commit("Chief ", "Chief", "Ada"),
        json!({ "show": "Ada" }),
        "an untouched field shows the kept name"
    );
    assert_eq!(commit("Ada", "Chief", "Ada"), json!({ "show": "Ada" }), "the name it has already");
}

#[test]
fn only_a_chief_that_is_not_primary_can_be_made_primary() {
    assert_eq!(
        op("primaryRow", json!({})),
        json!({ "hidden": true, "on": false, "enabled": false })
    );
    assert_eq!(
        op("primaryRow", json!({ "primary": true })),
        json!({ "hidden": false, "on": true, "enabled": false })
    );
    assert_eq!(
        op("primaryRow", json!({ "primary": false })),
        json!({ "hidden": false, "on": false, "enabled": true })
    );
}

// MARK: profile Computer tab

fn gate(request: Value) -> Value {
    op("profileGate", request)
}

#[test]
fn the_gate_asks_for_the_plan_first() {
    assert_eq!(
        gate(json!({ "paid": false, "cloudChief": true, "hasComputer": true })),
        json!("paywall")
    );
    assert_eq!(
        gate(json!({ "paid": false, "cloudChief": false, "hasComputer": false })),
        json!("paywall")
    );
    assert_eq!(
        gate(json!({ "paid": true, "cloudChief": false, "hasComputer": false })),
        json!("needsCloudChief")
    );
    assert_eq!(
        gate(json!({ "paid": true, "cloudChief": true, "hasComputer": false })),
        json!("notSetUp")
    );
    assert_eq!(gate(json!({ "paid": true, "cloudChief": true, "hasComputer": true })), Value::Null);
}

#[test]
fn a_chief_of_this_mac_uses_its_machine_or_is_offered_one() {
    assert_eq!(gate(json!({ "paid": true, "hasComputer": true })), Value::Null);
    assert_eq!(gate(json!({ "paid": true, "machine": true, "setsUp": true })), json!("machine"));
    assert_eq!(gate(json!({ "paid": true, "setsUp": true })), json!("noComputer"));
    assert_eq!(
        gate(json!({ "planUnreadable": true, "paid": true, "cloudChief": true })),
        json!("planUnreadable")
    );
    assert_eq!(
        gate(
            json!({ "planUnreadable": true, "cloudChief": true, "hasComputer": true, "paid": true })
        ),
        Value::Null,
        "a computer on screen still shows"
    );
}

#[test]
fn each_gate_says_why_and_offers_its_one_action() {
    let note = |request: Value| op("gateNote", request);
    assert_eq!(
        note(json!({ "gate": "paywall", "popover": true, "computerTab": true })),
        json!({ "label": "paywall", "button": "upgrade", "buttonHidden": false, "moveHidden": true, "defaultButton": true })
    );
    assert_eq!(
        note(json!({ "gate": "paywall", "popover": true }))["defaultButton"],
        json!(false),
        "Details tab"
    );
    assert_eq!(note(json!({ "gate": "needsCloudChief" }))["label"], json!("needsCloudChief"));
    assert_eq!(
        note(json!({ "gate": "needsCloudChief", "popover": true }))["label"],
        json!("needsCloudOrMachine")
    );
    assert_eq!(
        note(json!({ "gate": "noComputer" })),
        json!({ "label": "provisionNote", "button": "provision", "buttonHidden": false, "moveHidden": false, "defaultButton": false })
    );
    assert_eq!(
        note(json!({ "gate": "noComputer", "provisionFailed": true }))["label"],
        json!("provisionFailed")
    );
    let asking = note(json!({ "gate": "noComputer", "provisionAsk": "asking" }));
    assert_eq!(
        (asking["label"].clone(), asking["buttonHidden"].clone(), asking["moveHidden"].clone()),
        (json!("provisioning"), json!(true), json!(true))
    );
    let unavailable = note(json!({ "gate": "noComputer", "provisionAsk": "unavailable" }));
    assert_eq!(
        (
            unavailable["label"].clone(),
            unavailable["buttonHidden"].clone(),
            unavailable["moveHidden"].clone()
        ),
        (json!("notOnServer"), json!(true), json!(true))
    );
    assert_eq!(
        note(json!({ "gate": "noComputer", "provisionAsk": "localLimit" }))["label"],
        json!("localLimit")
    );
    assert_eq!(
        note(json!({ "gate": "noComputer", "provisionAsk": "failed" }))["label"],
        json!("provisionFailed")
    );
    assert_eq!(
        note(json!({ "gate": "notSetUp", "offersSetUp": true }))["label"],
        json!("provisionNote")
    );
    assert_eq!(
        note(json!({ "gate": "notSetUp", "offersSetUp": true }))["moveHidden"],
        json!(true),
        "the move is a Chief of this Mac's"
    );
    assert_eq!(
        note(json!({ "gate": "notSetUp" })),
        json!({ "label": "notSetUp", "buttonHidden": true, "moveHidden": true, "defaultButton": false })
    );
    assert_eq!(
        note(json!({ "gate": "notSetUp", "provisioning": true }))["label"],
        json!("provisioning")
    );
    assert_eq!(note(json!({ "gate": "machine" }))["label"], json!("onMachine"));
    assert_eq!(
        note(json!({ "gate": "planUnreadable" })),
        json!({ "label": "planUnreadable", "button": "retryPlan", "buttonHidden": false, "moveHidden": true, "defaultButton": false })
    );
    assert_eq!(
        note(json!({})),
        json!({ "moveHidden": true, "defaultButton": false }),
        "no gate leaves the note"
    );
}

#[test]
fn the_screen_takes_input_only_while_the_person_drives_a_cloud_chiefs_own() {
    let driving = json!({ "hasControl": true, "barLine": true, "computerTab": true, "personDrives": true,
        "canSend": true, "open": true });
    assert_eq!(
        op("profileControl", driving.clone()),
        json!({ "barHidden": false, "takesInput": true })
    );
    let mut machine = driving.clone();
    machine["gate"] = json!("machine");
    assert_eq!(op("profileControl", machine), json!({ "barHidden": false, "takesInput": false }));
    let mut paywall = driving.clone();
    paywall["gate"] = json!("paywall");
    assert_eq!(op("profileControl", paywall), json!({ "barHidden": true, "takesInput": false }));
    for key in ["computerTab", "personDrives", "canSend", "open"] {
        let mut off = driving.clone();
        off[key] = json!(false);
        assert_eq!(op("profileControl", off)["takesInput"], json!(false), "{key}");
    }
    let mut giving_back = driving.clone();
    giving_back["givingBack"] = json!(true);
    assert_eq!(op("profileControl", giving_back)["takesInput"], json!(false));
    let mut no_line = driving;
    no_line["barLine"] = json!(false);
    assert_eq!(op("profileControl", no_line), json!({ "barHidden": true, "takesInput": true }));
    assert_eq!(op("profileControl", json!({})), json!({ "barHidden": true, "takesInput": false }));
}
