use std::collections::HashSet;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value, json};

use super::{
    Command, Goto, Step, Where, parse, parse_size, plan, routes_report, screen_holds,
    selected_terminal_pane, sidecar_path, table,
};

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn goto(route: &str) -> Goto {
    Goto {
        route: route.into(),
        variant: None,
        size: None,
        appearance: None,
        shot: None,
        dry_run: false,
        no_verify: false,
    }
}

fn screen(value: Value) -> Map<String, Value> {
    value.as_object().cloned().unwrap_or_default()
}

fn at(top: &str, selected: &str) -> Where {
    Where { top_page: top.into(), selected_page: selected.into() }
}

#[test]
fn parses_goto_with_every_option() {
    let parsed = parse(&args(&[
        "goto",
        "agent-chat",
        "--state",
        "worked-turn",
        "--size",
        "1280x800",
        "--appearance=dark",
        "--shot",
        "/tmp/a.png",
        "--json",
    ]))
    .unwrap();
    assert_eq!(
        parsed,
        Command::Goto(Goto {
            route: "agent-chat".into(),
            variant: Some("worked-turn".into()),
            size: Some((1280, 800)),
            appearance: Some("dark".into()),
            shot: Some(PathBuf::from("/tmp/a.png")),
            dry_run: false,
            no_verify: false,
        })
    );
    assert_eq!(parse(&args(&["routes", "--json"])).unwrap(), Command::Routes);
    assert_eq!(parse(&args(&["where"])).unwrap(), Command::Where);
    assert_eq!(parse(&args(&[])).unwrap(), Command::Help);
}

#[test]
fn refuses_bad_goto_input() {
    assert!(parse(&args(&["goto"])).is_err());
    assert!(parse(&args(&["goto", "a", "b"])).is_err());
    assert!(parse(&args(&["goto", "a", "--bogus"])).is_err());
    assert!(parse(&args(&["goto", "a", "--appearance", "purple"])).is_err());
    assert!(parse(&args(&["goto", "a", "--size"])).is_err());
    assert!(parse(&args(&["teleport"])).is_err());
    assert!(parse_size("10x10").is_err());
    assert!(parse_size("wide").is_err());
    assert_eq!(parse_size("1440,900").unwrap(), (1440, 900));
}

#[test]
fn table_is_well_formed() {
    let table = table();
    let routes = table["routes"].as_array().unwrap();
    // Leo's bar: the screens agents ship, reachable by name.
    assert!(routes.len() >= 10, "{} routes", routes.len());
    let mut ids = HashSet::new();
    let mut reachable = 0;
    for route in routes {
        let id = route["id"].as_str().unwrap();
        assert!(ids.insert(id.to_owned()), "duplicate route {id}");
        assert!(!id.contains(char::is_whitespace), "{id}");
        assert!(
            route["title"].as_str().is_some_and(|title| !title.is_empty()),
            "{id} has no title"
        );
        assert!(
            route["paths"].as_array().is_some_and(|paths| !paths.is_empty()),
            "{id} names no paths"
        );
        let variants = super::variant_names(route);
        if let Some(default) = route["default_variant"].as_str() {
            assert!(
                variants.iter().any(|name| name == default),
                "{id}: default {default} is not a variant"
            );
        }
        // Every variant plans, with at least one step that moves the app off its launch screen.
        let names = if variants.is_empty() { vec![String::new()] } else { variants };
        for name in names {
            let wanted = if name.is_empty() {
                id.to_owned()
            } else {
                format!("{id}/{}", name.replace("{n}", "3"))
            };
            let plan = plan(&table, &goto(&wanted))
                .unwrap_or_else(|error| panic!("{wanted}: {}", error.0));
            assert!(plan.steps.len() >= 2, "{wanted} has no step past the window size");
            for step in &plan.steps {
                match step {
                    Step::Cmux { words, .. } => {
                        assert!(!words.is_empty(), "{wanted}: empty cmux step");
                    }
                    Step::Rpc { method, .. } => {
                        assert!(!method.is_empty(), "{wanted}: rpc with no method");
                    }
                    Step::TerminalWorkspace { workspace, .. } => {
                        assert!(!workspace.name.is_empty(), "{wanted}: terminal with no name");
                    }
                }
            }
            reachable += 1;
        }
    }
    assert!(reachable >= 25, "{reachable} route/variant ids");
}

#[test]
fn terminal_routes_plan_public_workspace_steps() {
    let table = table();
    for (route, name, splits) in [
        ("terminal", "Shell", &[][..]),
        ("split", "Split", &["right"][..]),
        ("split/right", "Split", &["right"][..]),
        ("split/grid", "Split", &["right", "down"][..]),
    ] {
        let plan = plan(&table, &goto(route)).unwrap();
        let step = plan.steps.last().unwrap();
        assert!(!step.is_debug(), "{route}");
        assert_eq!(step.json()["terminal_workspace"], json!({ "name": name, "splits": splits }));
    }
}

#[test]
fn terminal_route_requires_the_created_workspace_and_terminal_panes() {
    let terminal = json!({
        "id": "pane_shell", "selected_tab": "tab_shell",
        "tabs": [{ "id": "tab_shell", "kind": "terminal", "terminal": "term_shell" }]
    });
    let mut topology = json!({
        "focus": { "workspace": "ws_shell", "pane": "pane_shell" },
        "workspaces": [{ "id": "ws_shell", "screens": [{ "panes": [terminal] }] }]
    });
    assert_eq!(selected_terminal_pane(&topology, "ws_shell", 1), Some("pane_shell"));
    assert_eq!(selected_terminal_pane(&topology, "ws_shell", 2), None);
    assert_eq!(selected_terminal_pane(&topology, "ws_other", 1), None);

    let pane =
        topology.pointer_mut("/workspaces/0/screens/0/panes/0").unwrap().as_object_mut().unwrap();
    pane.insert("selected_tab".into(), json!("tab_chat"));
    pane.get_mut("tabs")
        .unwrap()
        .as_array_mut()
        .unwrap()
        .push(json!({ "id": "tab_chat", "kind": "conversation" }));
    assert_eq!(selected_terminal_pane(&topology, "ws_shell", 1), None);
}

#[test]
fn only_chief_routes_may_land_on_chief_home() {
    let table = table();
    for route in table["routes"].as_array().unwrap() {
        let id = route["id"].as_str().unwrap();
        let plan = plan(&table, &goto(id)).unwrap();
        let home = at("home", "");
        assert_eq!(screen_holds(&plan.screen, &home), id == "chief", "{id} on Chief Home");
    }
}

#[test]
fn plans_size_appearance_and_variant_steps_in_order() {
    let mut wanted = goto("agent-chat/worked-turn");
    wanted.size = Some((1280, 800));
    wanted.appearance = Some("dark".into());
    let plan = plan(&table(), &wanted).unwrap();
    assert_eq!(plan.id, "agent-chat");
    assert_eq!(plan.variant.as_deref(), Some("worked-turn"));
    assert_eq!(
        plan.steps[0],
        Step::Rpc {
            method: "debug.window_frame".into(),
            params: json!({ "frame": [80, 80, 1280, 800] }),
            wait: 0.3
        }
    );
    assert!(matches!(&plan.steps[1], Step::Rpc { method, .. } if method == "debug.appearance"));
    assert!(
        matches!(&plan.steps[3], Step::Cmux { words, .. } if words[..2] == ["agent", "new-chat"])
    );
    assert!(
        matches!(plan.steps.last(), Some(Step::Rpc { params, .. }) if params["fixture"] == "worked-turn"),
        "{:?}",
        plan.steps.last()
    );
    // --state names the same variant as the slash form.
    let mut stated = goto("agent-chat");
    stated.variant = Some("worked-turn".into());
    assert_eq!(super::plan(&table(), &stated).unwrap().steps.len(), plan.steps.len() - 1);
}

#[test]
fn counted_variant_repeats_its_step() {
    let plan = plan(&table(), &goto("sidebar/sessions-12")).unwrap();
    let names: Vec<String> = plan
        .steps
        .iter()
        .filter_map(|step| match step {
            Step::Cmux { words, .. } => words.last().cloned(),
            Step::Rpc { .. } | Step::TerminalWorkspace { .. } => None,
        })
        .collect();
    assert_eq!(names.len(), 12);
    assert_eq!(names[0], "Session 1");
    assert_eq!(names[11], "Session 12");
    // The default variant of `sidebar` is its counted one at its default count.
    assert_eq!(super::plan(&table(), &goto("sidebar")).unwrap().steps.len(), 1 + 8);
    assert!(super::plan(&table(), &goto("sidebar/sessions-500")).is_err());
}

#[test]
fn unknown_routes_and_variants_name_the_choices() {
    let error = plan(&table(), &goto("nowhere")).unwrap_err().0;
    assert!(error.contains("agent-chat") && error.contains("settings"), "{error}");
    let error = plan(&table(), &goto("agent-chat/purple")).unwrap_err().0;
    assert!(error.contains("worked-turn"), "{error}");
    let mut clash = goto("agent-chat/long");
    clash.variant = Some("empty".into());
    assert!(plan(&table(), &clash).is_err());
}

#[test]
fn screen_rules() {
    // No expectation: anything but Chief Home.
    assert!(!screen_holds(&Map::new(), &at("home", "")));
    assert!(screen_holds(&Map::new(), &at("", "")));
    assert!(screen_holds(&screen(json!({ "top_page": "home" })), &at("home", "")));
    assert!(!screen_holds(&screen(json!({ "top_page": "home" })), &at("", "")));
    let settings = screen(json!({ "page": "settings" }));
    assert!(screen_holds(&settings, &at("page:cmux.settings", "")));
    assert!(screen_holds(&settings, &at("", "cmux.settings")));
    assert!(!screen_holds(&settings, &at("home", "")));
    assert!(!screen_holds(&screen(json!({ "not_top_page": "home" })), &at("home", "")));
    let state = json!({ "topPage": "home", "selectedPage": "", "sidebarWebViews": 2 });
    assert!(Where::from_state(&state).is_chief_home());
}

#[test]
fn palette_shoots_its_own_panel() {
    let plan = plan(&table(), &goto("palette")).unwrap();
    assert_eq!(plan.shot_method, "debug.palette.capture");
    assert_eq!(plan.shot_params, json!({ "path": "{path}" }));
    assert_eq!(
        super::plan(&table(), &goto("terminal")).unwrap().shot_method,
        "debug.window_snapshot"
    );
}

#[test]
fn report_and_sidecar() {
    let report = routes_report(&table());
    assert!(report["routes"].as_array().unwrap().iter().any(|route| route["id"] == "agent-chat"
        && route["variants"].as_array().unwrap().iter().any(|name| name == "worked-turn")));
    assert_eq!(sidecar_path(Path::new("/tmp/x.png")), PathBuf::from("/tmp/x.png.json"));
}

/// The route ids are the ones scripts/ci/ui_shot_check.py and tour.py's `goto` steps name; a route's
/// `paths` are repo paths, so a rename of a source folder shows up here rather than as a silent miss.
#[test]
fn route_paths_exist_in_the_checkout() {
    // affected-reads: Packages/macOS/CmuxNext webviews/src agent-chat ghostty-next
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    if !root.join("Packages/macOS/CmuxNext").is_dir() {
        return; // a sparse checkout with only cmux-tui
    }
    let table = table();
    for route in table["routes"].as_array().unwrap() {
        let id = route["id"].as_str().unwrap();
        let paths: Vec<&str> =
            route["paths"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        assert!(
            paths.iter().any(|path| root.join(path).exists()),
            "{id}: none of {paths:?} exists"
        );
    }
}
