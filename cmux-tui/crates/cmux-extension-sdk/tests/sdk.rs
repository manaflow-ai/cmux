use cmux_extension_sdk::{
    API_VERSION, EVENTS, Manifest, RUNTIME_VERSION, ReasoningMenu, Region, SDK_VERSION, SIGNALS,
    Severity, check_package, event, is_valid,
};
use serde_json::Value;
use std::path::PathBuf;

fn repo() -> PathBuf {
    // affected-reads: examples/extensions
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn json(path: PathBuf) -> Value {
    let text = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

#[test]
fn the_rust_table_is_the_runtimes_own_tables() {
    let host = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../cmux-app-host");
    let scopes = json(host.join("generated/scopes.json"));
    assert_eq!(scopes["apiVersion"], API_VERSION);
    let runtime = std::fs::read_to_string(host.join("js/src/index.ts")).expect("index.ts");
    assert!(runtime.contains(&format!("export const RUNTIME_VERSION = \"{RUNTIME_VERSION}\"")));
    let events = json(host.join("schema/v2/events.json"));
    let events = events["events"].as_object().expect("events");
    assert_eq!(
        events.keys().collect::<Vec<_>>(),
        EVENTS.iter().map(|e| e.name).collect::<Vec<_>>()
    );
    for e in EVENTS {
        assert_eq!(events[e.name]["reads"], e.reads, "{}", e.name);
        let scope = events[e.name].get("scope").unwrap_or(&scopes["ops"][e.reads]["scope"]);
        assert_eq!(scope, e.scope, "{}", e.name);
    }
    assert_eq!(event("workspace.changed").map(|e| e.scope), Some("workspace:read"));
    let signals = json(host.join("generated/signals.json"));
    let signals = signals["signals"].as_object().expect("signals");
    assert_eq!(
        signals.keys().collect::<Vec<_>>(),
        SIGNALS.iter().map(|s| s.name).collect::<Vec<_>>()
    );
}

#[test]
fn the_crate_and_the_typescript_package_carry_one_version() {
    let package = json(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("typescript/package.json"));
    assert_eq!(package["version"], SDK_VERSION);
    let index = std::fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("typescript/src/index.ts"),
    )
    .expect("index.ts");
    assert!(index.contains(&format!("export const SDK_VERSION = \"{SDK_VERSION}\"")));
}

#[test]
fn listening_asks_for_the_events_scope_once_and_refuses_an_unknown_stream() {
    let manifest = Manifest::new("local/x", "X", "0.1.0", "A test.")
        .listen("workspace.changed")
        .and_then(|m| m.listen("pane.changed"))
        .and_then(|m| m.listen("agent_chat.changed"))
        .expect("known streams");
    let scopes = manifest.to_json()["scopes"].clone();
    assert_eq!(
        scopes.as_object().expect("scopes").keys().collect::<Vec<_>>(),
        ["agent_chat:read", "workspace:read"]
    );
    let error =
        Manifest::new("local/x", "X", "0.1.0", "A test.").listen("workspace.chagned").unwrap_err();
    assert!(error.contains("workspace.changed"), "{error}");
    assert_eq!(event("agent.changed").map(|e| e.scope), Some("agent:read"));
    for stream in ["settings.changed", "theme.changed"] {
        assert_eq!(event(stream).map(|e| e.scope), Some("settings:read"), "{stream}");
    }
    // The Cloud's GitHub webhooks: heard with the GitHub read grant, not any integration's.
    assert_eq!(event("github.changed").map(|e| e.scope), Some("integration:github:read"));
}

/// The example extension's manifest, made with the builder: the places, scopes and activation
/// are the ones in examples/extensions/activity/cmux-app.json, and cmux's validator takes both.
#[test]
fn the_builder_makes_the_example_extensions_manifest() {
    let dir = repo().join("examples/extensions/activity");
    let example = json(dir.join("cmux-app.json"));
    let built =
        Manifest::new("local/activity", "Activity", "1.0.0", "Workspaces, agents and chats.")
            .section("renderSection", "Activity", "waveform.path.ecg", Region::Top)
            .pane("renderPane", "Activity feed", "list.bullet.rectangle")
            .listen("workspace.changed")
            .and_then(|m| m.listen("agent.changed"))
            .and_then(|m| m.listen("agent_chat.changed"))
            .expect("known streams")
            .scope("workspace:write", "Show a workspace when you click its row.");
    let issues = built.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let built = built.to_json();
    for key in ["id", "version", "engines", "runtime", "activation"] {
        assert_eq!(built[key], example[key], "{key}");
    }
    let names = |v: &Value| {
        v.as_object().map(|o| o.keys().cloned().collect::<Vec<_>>()).unwrap_or_default()
    };
    assert_eq!(names(&built["implements"]), names(&example["implements"]));
    assert_eq!(names(&built["scopes"]), names(&example["scopes"]));
    for place in ["cmux.section/1", "cmux.pane/1"] {
        assert_eq!(built["implements"][place]["export"], example["implements"][place]["export"]);
    }

    // dist/main.js is build output (`cmux ext dev` writes it): the only error an unbuilt checkout has.
    let report = check_package(&dir);
    let errors: Vec<_> = report
        .issues
        .iter()
        .filter(|i| i.severity == Severity::Error)
        .map(|i| (i.path.as_str(), i.code))
        .collect();
    assert!(
        errors.is_empty() || errors == [("/runtime/main", "path.missing")],
        "{:?}",
        report.issues
    );
}

/// The forkable workspace list (examples/extensions/workspace-list) draws the whole list
/// (`cmux.sidebar/1`) and the same list as a section; the builder makes its manifest and cmux's
/// validator takes it.
#[test]
fn the_builder_makes_a_workspace_list_that_replaces_the_built_in_one() {
    let dir = repo().join("examples/extensions/workspace-list");
    let example = json(dir.join("cmux-app.json"));
    let built = Manifest::new(
        "local/workspace-list",
        "Workspace list",
        "1.0.0",
        "The built-in workspace list.",
    )
    .sidebar("renderSidebar", "Workspaces", "sidebar.left")
    .section("renderSection", "Workspaces", "sidebar.left", Region::Middle)
    .listen("workspace.changed")
    .and_then(|m| m.listen("agent_chat.changed"))
    .expect("known streams")
    .scope("workspace:write", "Show a workspace when you click its row.");
    let issues = built.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let built = built.to_json();
    assert_eq!(built["implements"]["cmux.sidebar/1"]["export"], "renderSidebar");
    for key in ["id", "version", "engines", "runtime"] {
        assert_eq!(built[key], example[key], "{key}");
    }
    let mut interfaces =
        example["implements"].as_object().expect("implements").keys().collect::<Vec<_>>();
    interfaces.sort();
    assert_eq!(interfaces, ["cmux.section/1", "cmux.sidebar/1"]);
    // dist/main.js is build output: the only error an unbuilt checkout has.
    let report = check_package(&dir);
    let errors: Vec<_> = report
        .issues
        .iter()
        .filter(|i| i.severity == Severity::Error)
        .map(|i| (i.path.as_str(), i.code))
        .collect();
    assert!(
        errors.is_empty() || errors == [("/runtime/main", "path.missing")],
        "{:?}",
        report.issues
    );
}

/// A New Tab view (`cmux.newtab/1`, picked with `tabs.newTabApp`): the builder writes the
/// place, its activation and the scope a launcher's buttons need, and cmux's validator takes it.
#[test]
fn the_builder_makes_a_whole_new_tab_page_cmux_loads() {
    let manifest = Manifest::new("local/launcher", "Launcher", "0.1.0", "A calm New Tab page.")
        .new_tab("renderNewTab", "Launcher", "house")
        .scope(
            "actions:run",
            "Open a chat, a terminal or a browser tab when you click its button.",
        );
    let issues = manifest.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let json = manifest.to_json();
    assert_eq!(json["implements"]["cmux.newtab/1"]["export"], "renderNewTab");
    assert_eq!(json["activation"], serde_json::json!(["onInterface:cmux.newtab/1"]));
    let index = std::fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("typescript/src/index.ts"),
    )
    .expect("index.ts");
    assert!(
        index.contains("export function newTab("),
        "the TypeScript package names the place too"
    );
}

/// A widget (`cmux.widget/1`): the builder writes its sizes, refresh and places, cmux's validator
/// takes it, and a large-only widget offered to the sidebar (which holds small and medium) is
/// refused.
#[test]
fn the_builder_makes_a_widget_cmux_loads() {
    let manifest = Manifest::new("local/clock", "Clock", "0.1.0", "The time, at a glance.").widget(
        "renderClock",
        "Clock",
        "clock",
        &["small", "medium"],
        Some(60),
        &[],
    );
    let issues = manifest.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let json = manifest.to_json();
    let place = &json["implements"]["cmux.widget/1"];
    assert_eq!(place["export"], "renderClock");
    assert_eq!(place["options"]["sizes"], serde_json::json!(["small", "medium"]));
    assert_eq!(place["options"]["refresh"], serde_json::json!({ "everySeconds": 60 }));
    assert!(place["options"].get("places").is_none(), "no places means both");
    assert_eq!(json["activation"], serde_json::json!(["onInterface:cmux.widget/1"]));

    let wrong = Manifest::new("local/big", "Big", "0.1.0", "Large only.").widget(
        "renderBig",
        "Big",
        "square",
        &["large"],
        None,
        &["sidebar"],
    );
    assert!(wrong.to_json()["implements"]["cmux.widget/1"]["options"].get("refresh").is_none());
    assert!(!is_valid(&wrong.validate()), "the sidebar holds no large tile");
}

/// Composer places are data: the builder writes the slash commands and mention items into the
/// options cmux's validator checks, with no export and no activation, and the validator takes it.
#[test]
fn the_builder_adds_composer_commands_and_mentions_cmux_accepts() {
    let manifest = Manifest::new("local/standup", "Standup", "0.1.0", "Composer commands.")
        .slash_command("standup", "Ask for today's standup", "Write my standup notes.")
        .slash_command("review-pr", "Review a pull request", "Review pull request #")
        .mention("ticket", "ENG-1", "ENG-1 Login fails", Some("ENG-1"))
        .mention("ticket", "ENG-2", "ENG-2 Slow sidebar", None);
    let issues = manifest.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let json = manifest.to_json();
    let commands = &json["implements"]["cmux.composer.command/1"];
    assert_eq!(commands["options"]["commands"][1]["name"], "review-pr");
    assert_eq!(commands["options"]["commands"][0]["insert"], "Write my standup notes.");
    assert!(commands.get("export").is_none());
    let mentions = &json["implements"]["cmux.composer.mention/1"]["options"];
    assert_eq!(mentions["prefix"], "ticket");
    assert_eq!(mentions["items"].as_array().map(Vec::len), Some(2));
    assert!(json.get("activation").is_none(), "data places activate no script: {json}");

    // The same name twice is refused, as cmux refuses it.
    let twice = Manifest::new("local/standup", "Standup", "0.1.0", "Composer commands.")
        .slash_command("standup", "a", "a")
        .slash_command("standup", "b", "b");
    assert!(
        twice.validate().iter().any(|i| i.code == "interface.options.duplicate"),
        "{:?}",
        twice.validate()
    );
}

#[test]
fn model_picker_layouts_are_validated_without_activation() {
    for (layout, option) in
        [(ReasoningMenu::Column, "column"), (ReasoningMenu::Separate, "separate")]
    {
        let manifest = Manifest::new("local/model-picker", "Picker", "0.1.0", "Model picker.")
            .model_picker(layout);
        assert!(is_valid(&manifest.validate()), "{:?}", manifest.validate());
        let mut json = manifest.to_json();
        assert!(json.get("activation").is_none());
        let place = &mut json["implements"]["cmux.composer.model.picker/1"];
        assert!(place.get("export").is_none());
        assert_eq!(place["options"]["modelMenu"], "search");
        assert_eq!(place["options"]["reasoningMenu"], option);
        place["options"]["reasoningMenu"] = "other".into();
        assert!(!is_valid(&cmux_extension_sdk::validate(&json)));
    }
}

/// A chat widget (`cmux.chat.widget/1`): the builder writes the place, the tools it answers and
/// its activation, and cmux's validator takes it; a pattern that would answer every call is refused.
#[test]
fn the_builder_makes_a_chat_widget_cmux_loads() {
    let manifest =
        Manifest::new("local/pr-card", "PR card", "0.1.0", "A pull request, in the chat.")
            .chat_widget(
                "renderCard",
                "Pull request",
                "arrow.triangle.pull",
                &["mcp__github__*pull_request*"],
            )
            .scope("actions:run", "Open the pull request when you click it.");
    let issues = manifest.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let built = manifest.to_json();
    assert_eq!(built["implements"]["cmux.chat.widget/1"]["export"], "renderCard");
    assert_eq!(
        built["implements"]["cmux.chat.widget/1"]["options"]["tools"],
        serde_json::json!(["mcp__github__*pull_request*"])
    );
    assert_eq!(built["activation"], serde_json::json!(["onInterface:cmux.chat.widget/1"]));

    let every = Manifest::new("local/greedy", "Greedy", "0.1.0", "d").chat_widget(
        "renderCard",
        "All",
        "star",
        &["*"],
    );
    assert!(!is_valid(&every.validate()), "a widget may not answer every tool call");

    // The example widget (examples/extensions/pr-card) is the one cmux's validator takes; its
    // dist/main.js is build output, the only error an unbuilt checkout has.
    let dir = repo().join("examples/extensions/pr-card");
    let example = json(dir.join("cmux-app.json"));
    assert_eq!(example["implements"]["cmux.chat.widget/1"]["export"], "renderCard");
    let report = check_package(&dir);
    let errors: Vec<_> = report
        .issues
        .iter()
        .filter(|i| i.severity == Severity::Error)
        .map(|i| (i.path.as_str(), i.code))
        .collect();
    assert!(
        errors.is_empty() || errors == [("/runtime/main", "path.missing")],
        "{:?}",
        report.issues
    );

    let index = std::fs::read_to_string(
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("typescript/src/index.ts"),
    )
    .expect("index.ts");
    assert!(
        index.contains("export function chatWidget("),
        "the TypeScript package names the place too"
    );
}

/// `Manifest::composer_chip` writes `cmux.composer.chip/1` data cmux's validator takes, with no
/// export and no activation; a chip id twice is refused as cmux refuses it.
#[test]
fn the_builder_adds_composer_chips_cmux_accepts() {
    let manifest = Manifest::new("local/chips", "Chips", "0.1.0", "Composer chips.")
        .composer_chip("branch", "Branch", "Work on the current git branch.", None)
        .composer_chip("tests", "Tests", "Run the tests first.", Some("Ask for a test run"));
    let issues = manifest.validate();
    assert!(is_valid(&issues), "{issues:?}");
    let json = manifest.to_json();
    let chips = &json["implements"]["cmux.composer.chip/1"];
    assert_eq!(chips["options"]["chips"][1]["detail"], "Ask for a test run");
    assert_eq!(chips["options"]["chips"][0]["insert"], "Work on the current git branch.");
    assert!(chips.get("export").is_none());
    assert!(json.get("activation").is_none(), "data places activate no script: {json}");

    let twice = Manifest::new("local/chips", "Chips", "0.1.0", "Composer chips.")
        .composer_chip("branch", "A", "a", None)
        .composer_chip("branch", "B", "b", None);
    assert!(
        twice.validate().iter().any(|i| i.code == "interface.options.duplicate"),
        "{:?}",
        twice.validate()
    );
}

#[test]
fn motion_contract_is_exported() {
    use cmux_extension_sdk::motion;
    use serde_json::json;
    assert_eq!(motion::SCHEMA, "cmux.motion/1");
    let parsed = motion::Motion::parse(&json!({"spring": {"response": 0.3}})).expect("a spring");
    assert_eq!(parsed, motion::Motion::Spring { response: 0.3, damping_fraction: 1.0 });
    assert!(motion::normalize_prop("transition", &json!("zoom")).expect("owned").is_err());
}

#[test]
fn event_and_signal_lookups_match_linear_scan_for_all_entries_and_misses() {
    for ev in EVENTS {
        assert_eq!(event(ev.name), Some(ev));
        assert_eq!(event(&ev.name.to_uppercase()), None);
    }
    for sig in SIGNALS {
        assert_eq!(cmux_extension_sdk::signal(sig.name), Some(sig));
        assert_eq!(cmux_extension_sdk::signal(&sig.name.to_uppercase()), None);
    }
    for miss in ["", "workspace", "workspace.changed ", " workspace.changed", "no.such.item"] {
        assert_eq!(event(miss), None);
        assert_eq!(cmux_extension_sdk::signal(miss), None);
    }
}

#[test]
fn manifest_builder_validate_matches_to_json_and_deduplicates_activations() {
    let manifest = Manifest::new("local/parity", "Parity", "0.2.0", "Checks builder parity.")
        .section("renderSec", "Sec", "sparkles", Region::Top)
        .section("renderSec2", "Sec2", "sparkles", Region::Middle)
        .sidebar("renderSide", "Side", "sidebar.left")
        .pane("renderPane", "Pane", "rectangle")
        .new_tab("renderNew", "New", "plus")
        .widget(
            "renderWidget",
            "Widget",
            "square.grid.2x2",
            &["small", "medium"],
            Some(60),
            &["sidebar"],
        )
        .slash_command("one", "First", "first")
        .slash_command("two", "Second", "second")
        .composer_toolbar_button("act.a", None)
        .composer_toolbar_button("act.b", Some("B"))
        .composer_chip("c1", "Chip 1", "ins1", None)
        .composer_chip("c2", "Chip 2", "ins2", Some("Detail"))
        .mention("pr", "1", "PR 1", None)
        .mention("pr", "2", "PR 2", Some("#2"))
        .chat_widget("renderChat", "Chat", "bubble.left", &["mcp__gh__*"])
        .scope("actions:run", "Custom reason")
        .listen("workspace.changed")
        .unwrap()
        .listen("workspace.changed")
        .unwrap()
        .field("license", serde_json::json!("MIT"));

    let via_self = manifest.validate();
    let via_json = cmux_extension_sdk::validate(&manifest.to_json());
    assert_eq!(via_self, via_json);

    let json = manifest.to_json();
    let activations = json["activation"].as_array().unwrap();
    let sec_count =
        activations.iter().filter(|v| v.as_str() == Some("onInterface:cmux.section/1")).count();
    assert_eq!(sec_count, 1, "duplicate section call must not duplicate activation");
    assert_eq!(
        json["implements"]["cmux.composer.command/1"]["options"]["commands"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        json["implements"]["cmux.composer.toolbar/1"]["options"]["buttons"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert_eq!(
        json["implements"]["cmux.composer.chip/1"]["options"]["chips"].as_array().unwrap().len(),
        2
    );
    assert_eq!(
        json["implements"]["cmux.composer.mention/1"]["options"]["items"].as_array().unwrap().len(),
        2
    );
    assert_eq!(json["implements"]["cmux.composer.mention/1"]["options"]["prefix"], "pr");
    assert_eq!(json["license"], "MIT");
}
