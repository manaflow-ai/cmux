//! The helper app rows (any-content panes): each `cmux helper` verb is one catalog request on the
//! app's control router, so the palette, MCP and the CLI send the same `remoteLayer.*` method with
//! the same params (cmux-tui's `catalog_request_matches_cli` compares each with its CLI verb).
//!
//! These pin what the rows promise: the method and params each sends, which ones the palette
//! offers, that the ones that wait on cmux's card (Open, Add, Set Sidebar Helper App, and Access
//! when it raises a level) get the person deadline, that none is person-only, destructive or kept
//! from MCP, and that every title is translated.
//!
//! The sidebar rows (`helper.sidebar.*`) let a helper app draw the left sidebar: Set waits on the
//! approval card as Open does, and Use Built-In Sidebar is the way back that asks nothing and is
//! in the View menu.

use cmux_action_catalog::request::list_source;
use cmux_action_catalog::{
    Action, ArgKind, Decision, LOCALES, ParamSource, RequestLane, find, strings,
};

/// Each row: id, CLI name, control method, and the params it sends (each from the argument of
/// the same name).
const ROWS: &[(&str, &str, &str, &[&str])] = &[
    (
        "helper.open",
        "helper open",
        "remoteLayer.open",
        &["path", "args", "socket", "pane", "focus"],
    ),
    ("helper.openNamed", "helper open-named", "remoteLayer.open", &["helper", "pane", "focus"]),
    ("helper.add", "helper add", "remoteLayer.helpers.add", &["path"]),
    ("helper.list", "helper list", "remoteLayer.helpers.list", &[]),
    ("helper.remove", "helper remove", "remoteLayer.helpers.remove", &["helper"]),
    ("helper.reload", "helper reload", "remoteLayer.helpers.reload", &["helper"]),
    ("helper.access", "helper access", "remoteLayer.helpers.access", &["helper", "access"]),
    ("helper.check", "helper check", "remoteLayer.helpers.check", &["path", "socket"]),
    ("helper.state", "helper state", "remoteLayer.state", &["tab"]),
    ("helper.tree", "helper tree", "remoteLayer.tree", &["tab"]),
    ("helper.restart", "helper restart", "remoteLayer.restart", &["tab"]),
    ("helper.quit", "helper quit", "remoteLayer.quit", &["tab"]),
    ("helper.sidebar.set", "helper sidebar set", "remoteLayer.sidebar.set", &["helper", "sample"]),
    ("helper.sidebar.clear", "helper sidebar clear", "remoteLayer.sidebar.clear", &[]),
    ("helper.sidebar.state", "helper sidebar state", "remoteLayer.sidebar.state", &[]),
];

/// The rows the palette lists: the ones a person can finish there (a path to type, an added
/// helper to pick). The rest need a tab's key, or answer data the palette cannot show (Reload
/// answers the tabs it restarted, Access the helper's level). The sidebar's two changes are
/// there; its state is data.
const IN_PALETTE: &[&str] = &[
    "helper.open",
    "helper.openNamed",
    "helper.add",
    "helper.remove",
    "helper.sidebar.set",
    "helper.sidebar.clear",
];

fn row(id: &str) -> &'static Action {
    find(id).unwrap_or_else(|| panic!("{id} is not a catalog action"))
}

fn argument(action: &Action, name: &str) -> cmux_action_catalog::Argument {
    *action
        .arguments
        .iter()
        .find(|a| a.name == name)
        .unwrap_or_else(|| panic!("{}: no argument {name}", action.id))
}

#[test]
fn each_row_sends_its_app_method_with_its_arguments() {
    for (id, cli_name, method, params) in ROWS {
        let action = row(id);
        assert_eq!(action.cli_name, *cli_name, "{id}");
        assert_eq!(action.surface_plan.cli, Some(Decision::Offered), "{id}: a `cmux` verb");
        let request = action.request.unwrap_or_else(|| panic!("{id}: a catalog request row"));
        assert_eq!(request.lane, RequestLane::App, "{id}: the app's control router");
        assert_eq!(request.operation, *method, "{id}");
        let sent: Vec<&str> = request.params.iter().map(|p| p.name).collect();
        assert_eq!(sent, *params, "{id}");
        for param in request.params {
            assert_eq!(param.source, ParamSource::Argument(param.name), "{id}.{}", param.name);
        }
        let declared: Vec<&str> = action.arguments.iter().map(|a| a.name).collect();
        assert_eq!(declared, *params, "{id}: every argument is sent, none is left over");
        assert!(action.targets.is_empty(), "{id}: no target the app would resolve to a daemon id");
    }
    let ids: Vec<&str> = cmux_action_catalog::actions()
        .filter(|a| a.group == "HelperActionCatalog")
        .map(|a| a.id)
        .collect();
    assert_eq!(ids, ROWS.iter().map(|(id, ..)| *id).collect::<Vec<_>>(), "the group's rows");
}

/// `helper tree` tells its caller where it answers: the app refuses it from outside cmux.
#[test]
fn tree_says_it_answers_only_inside_cmux() {
    let description = row("helper.tree").description.expect("a description");
    assert!(description.contains("only from inside cmux"), "{description}");
    assert!(description.contains("outside_cmux"), "{description}");
}

/// `helper open` tells its caller what a parked open is: the reply's `parked`, which the app sets
/// for a pane of a workspace no window shows, where a requested focus moves nothing.
#[test]
fn open_says_what_a_parked_tab_is() {
    let description = row("helper.open").description.expect("a description");
    assert!(description.contains("parked: true"), "{description}");
    assert!(description.contains("focus moves nothing"), "{description}");
}

/// The approval card is cmux's own and the person answers it there, so no row is person-only, and
/// every row reaches MCP. Nothing deletes a person's data: Remove narrows trust, Quit keeps the tab.
#[test]
fn every_row_reaches_mcp_and_none_is_person_only_or_destructive() {
    for (id, ..) in ROWS {
        let action = row(id);
        assert_eq!(action.surface_plan.mcp(), Some(Decision::Offered), "{id}");
        assert!(!action.is_person_only, "{id}");
        assert!(!action.is_destructive, "{id}");
        assert!(!action.focuses, "{id}: its purpose is not focus");
        assert!(!action.is_debug_only, "{id}");
        assert_eq!(action.category, "pane", "{id}");
        assert!(action.surface_plan.context_menu().is_some(), "{id}: a right-click decision");
        assert!(action.description.is_some_and(|d| !d.is_empty()), "{id}: MCP reads what it does");
    }
}

#[test]
fn the_palette_lists_the_rows_a_person_can_finish_there() {
    for (id, ..) in ROWS {
        let action = row(id);
        let listed = IN_PALETTE.contains(id);
        assert_eq!(action.is_palette_visible(), listed, "{id}");
        assert_eq!(action.surfaces & cmux_action_catalog::PALETTE != 0, listed, "{id}");
        if !listed {
            assert!(
                matches!(action.surface_plan.palette, Decision::Exempt(reason) if reason != "paletteInternal"),
                "{id}: hidden with a reason, and not palette-internal (it does not need the palette open)"
            );
        }
    }
    // Open asks for the path (an empty answer leaves it out); Add needs one.
    assert!(argument(row("helper.open"), "path").asked_in_palette);
    assert!(argument(row("helper.add"), "path").required);
    // Set Sidebar Helper App asks for the helper: `sample` (cmux's own) is not a question.
    let set = row("helper.sidebar.set");
    assert!(argument(set, "helper").asked_in_palette);
    assert!(!argument(set, "sample").asked_in_palette);
}

/// Use Built-In Sidebar is the way back from a sidebar helper, so it is where a person looks
/// when the sidebar is wrong: the View menu beside Toggle Left Sidebar, and the palette. It takes
/// nothing, waits for no one and has no default shortcut to collide with a helper's keys.
#[test]
fn the_built_in_sidebar_is_one_step_away() {
    let clear = row("helper.sidebar.clear");
    assert_eq!(clear.main_menu, Some("view"));
    assert_eq!(clear.main_menu, row("toggleSidebar").main_menu);
    assert_ne!(clear.surfaces & cmux_action_catalog::MENU, 0);
    assert!(clear.is_palette_visible());
    assert!(clear.arguments.is_empty());
    assert!(!clear.waits_for_person && !clear.waits_for_result);
    assert!(clear.default_shortcut.is_none());
    let says = clear.description.unwrap_or_default();
    assert!(says.contains("always works"), "{says}");
    // The other rows stay out of the menu bar.
    for (id, ..) in ROWS.iter().filter(|(id, ..)| *id != "helper.sidebar.clear") {
        assert_eq!(row(id).main_menu, None, "{id}");
        assert_eq!(row(id).surfaces & cmux_action_catalog::MENU, 0, "{id}");
    }
}

/// Open, Add and Set Sidebar Helper App wait for the person's answer on the approval card, and so
/// does Access when it raises a level, so `action.run` gives them the person deadline; the checks
/// that read a signature, an accessibility tree or restart a process get the waited-run one.
#[test]
fn waits_match_the_work() {
    let waits: Vec<&str> =
        ROWS.iter().map(|(id, ..)| *id).filter(|id| row(id).waits_for_person).collect();
    assert_eq!(
        waits,
        ["helper.open", "helper.openNamed", "helper.add", "helper.access", "helper.sidebar.set"],
        "the approval card"
    );
    for id in ["helper.check", "helper.tree", "helper.restart", "helper.reload"] {
        assert!(row(id).waits_for_result, "{id} outlasts the 2 s control-plane deadline");
    }
}

#[test]
fn arguments_have_their_kinds() {
    let open = row("helper.open");
    for name in ["path", "args", "socket", "pane", "focus"] {
        assert!(!argument(open, name).required, "helper.open.{name} is optional");
    }
    assert_eq!(argument(open, "pane").kind, ArgKind::Target("pane"));
    assert_eq!(argument(open, "focus").kind, ArgKind::Bool);
    // `args` is a list: several values, sent as an array (Swift's `ActionCatalogRequest.values`).
    let args = argument(open, "args").suggestions.expect("args takes several values");
    assert!(args.allows_multiple);
    let check = row("helper.check");
    assert!(!argument(check, "path").required && !argument(check, "socket").required);
    assert!(!argument(row("helper.state"), "tab").required, "state: every helper pane without one");
    for id in ["helper.tree", "helper.restart", "helper.quit"] {
        assert!(argument(row(id), "tab").required, "{id}");
    }
    // Set takes one of a helper and the sample, so the row requires neither.
    let set = row("helper.sidebar.set");
    assert!(!argument(set, "helper").required && !argument(set, "sample").required);
    assert_eq!(argument(set, "helper").kind, ArgKind::String);
    assert_eq!(argument(set, "sample").kind, ArgKind::Bool);
}

/// Access reads without a level and sets one of the three; no other word is a level. Its
/// description tells an agent what the CLI's usage tells a person: lowering asks nothing, raising
/// waits for the person's click, which the agent cannot make.
#[test]
fn access_takes_one_of_three_levels_and_says_who_grants_it() {
    let action = row("helper.access");
    let access = argument(action, "access");
    assert!(!access.required, "without a level the run reads it");
    let ArgKind::Enumeration(cases) = access.kind else { panic!("access is one of its levels") };
    assert_eq!(cases.iter().map(|c| c.value).collect::<Vec<_>>(), ["none", "see", "control"]);
    let description = action.description.expect("a description");
    for words in [
        "Lowering asks nothing and takes effect at once",
        "Raising shows the person cmux's card",
        "you cannot make for them",
        "CMUXHelperAccess",
        "not_stated",
        "declined",
        "timed_out",
    ] {
        assert!(description.contains(words), "{words:?}: {description}");
    }
}

/// Remove, Reload, Access and Set Sidebar Helper App pick an added helper from the app's own list,
/// by id, titled by name. Only Set may go without one (its `sample`); it also takes a typed path.
#[test]
fn the_helper_argument_lists_the_added_helpers() {
    for id in ["helper.remove", "helper.reload", "helper.access", "helper.sidebar.set"] {
        let helper = argument(row(id), "helper");
        assert_eq!(helper.required, id != "helper.sidebar.set", "{id}");
        let suggestions = helper.suggestions.expect("suggestions");
        assert!(!suggestions.allows_multiple, "{id}");
        let list = list_source(suggestions.source).expect("an op: list source");
        assert_eq!(list.lane, RequestLane::App);
        assert_eq!(list.operation, "remoteLayer.helpers.list");
        assert_eq!((list.items, list.value, list.title), (Some("helpers"), "id", "name"));
    }
}

#[test]
fn every_title_has_a_value_in_every_language() {
    let mut texts: Vec<cmux_action_catalog::Text> =
        ROWS.iter().map(|(id, ..)| row(id).title).collect();
    texts.push(argument(row("helper.remove"), "helper").title);
    texts.push(argument(row("helper.open"), "socket").title);
    let access = argument(row("helper.access"), "access");
    texts.push(access.title);
    if let ArgKind::Enumeration(cases) = access.kind {
        texts.extend(cases.iter().map(|case| case.title));
    }
    texts.push(argument(row("helper.sidebar.set"), "sample").title);
    for text in texts {
        assert_eq!(strings::lookup(text.table, text.key, 0), Some(text.en), "{} in en", text.key);
        for (index, locale) in LOCALES.iter().enumerate().skip(1) {
            let value = strings::lookup(text.table, text.key, index);
            assert!(
                value.is_some_and(|v| !v.trim().is_empty()),
                "{} has no value in {locale}",
                text.key
            );
        }
        let japanese = strings::locale_index("ja");
        assert_ne!(
            strings::lookup(text.table, text.key, japanese),
            Some(text.en),
            "{}: ja",
            text.key
        );
    }
}

/// Open Helper… (the palette's way to a helper with no path to type) lists the sample helper the
/// build carries and the added ones, by id, and sends that id to `remoteLayer.open` as `helper`
/// (`each_row_sends_its_app_method_with_its_arguments`), with the person deadline
/// (`waits_match_the_work`): a helper whose code changed still asks on the card.
#[test]
fn open_helper_lists_the_openable_helpers_and_opens_one_by_name() {
    let action = row("helper.openNamed");
    assert_eq!(action.title.en, "Open Helper…");
    let helper = argument(action, "helper");
    assert!(helper.required);
    let list =
        list_source(helper.suggestions.expect("suggestions").source).expect("an op: list source");
    assert_eq!(list.lane, RequestLane::App);
    assert_eq!(list.operation, "remoteLayer.helpers.openable");
    assert_eq!((list.items, list.value, list.title), (Some("helpers"), "id", "name"));
    for (index, locale) in LOCALES.iter().enumerate().skip(1) {
        let value = strings::lookup(action.title.table, action.title.key, index);
        assert!(
            value.is_some_and(|v| !v.trim().is_empty()),
            "{} has no value in {locale}",
            action.title.key
        );
    }
}
