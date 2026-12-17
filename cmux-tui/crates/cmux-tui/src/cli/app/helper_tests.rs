//! `cmux helper …` sends each verb as its one `remoteLayer.*` method (the catalog request row's
//! own, `catalog_request_matches_cli`), with paths made absolute, the focus left alone unless
//! asked, and a wait as long as the work: the approval card's verbs wait for the app's answer.

use std::path::PathBuf;
use std::time::Duration;

use serde_json::{Value, json};

use super::super::{
    AppCommand, PERSON_RUN_TIMEOUT, READ_TIMEOUT, WAITING_RUN_TIMEOUT, parse, waiting_run_timeout,
};

fn args(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn sent(words: &[&str]) -> (&'static str, Value, Option<Duration>) {
    match parse(&args(words)) {
        Ok(Some(AppCommand::Call { method, params, timeout, pick: None })) => {
            (method, params, timeout)
        }
        other => panic!("{words:?}: expected one app call, got {other:?}"),
    }
}

fn refused(words: &[&str]) -> String {
    match parse(&args(words)) {
        Err(error) => error.0,
        other => panic!("{words:?}: expected a usage error, got {other:?}"),
    }
}

fn cwd_joined(path: &str) -> String {
    std::env::current_dir().expect("cwd").join(path).to_string_lossy().into_owned()
}

#[test]
fn each_verb_sends_its_method_and_params() {
    let cases: &[(&[&str], &str, Value, Option<Duration>)] = &[
        (
            &["helper", "open", "/Applications/Helper.app"],
            "remoteLayer.open",
            json!({ "path": "/Applications/Helper.app", "focus": false }),
            None,
        ),
        (
            &["helper", "open", "--socket", "/tmp/helper.sock", "--pane", "pane_1", "--focus"],
            "remoteLayer.open",
            json!({ "socket": "/tmp/helper.sock", "pane": "pane_1", "focus": true }),
            None,
        ),
        (
            &["helper", "add", "--path", "/Applications/Helper.app"],
            "remoteLayer.helpers.add",
            json!({ "path": "/Applications/Helper.app" }),
            None,
        ),
        (&["helper", "list"], "remoteLayer.helpers.list", json!({}), Some(READ_TIMEOUT)),
        (
            &["helper", "remove", "Helper"],
            "remoteLayer.helpers.remove",
            json!({ "helper": "Helper" }),
            Some(READ_TIMEOUT),
        ),
        (
            &["helper", "reload", "--helper", "hlp_1"],
            "remoteLayer.helpers.reload",
            json!({ "helper": "hlp_1" }),
            Some(WAITING_RUN_TIMEOUT),
        ),
        (
            &["helper", "check", "/Applications/Helper.app"],
            "remoteLayer.helpers.check",
            json!({ "path": "/Applications/Helper.app" }),
            Some(WAITING_RUN_TIMEOUT),
        ),
        (
            &["helper", "check", "--socket=/tmp/helper.sock"],
            "remoteLayer.helpers.check",
            json!({ "socket": "/tmp/helper.sock" }),
            Some(WAITING_RUN_TIMEOUT),
        ),
        (&["helper", "state"], "remoteLayer.state", json!({}), Some(READ_TIMEOUT)),
        (
            &["helper", "state", "--tab", "rl_1"],
            "remoteLayer.state",
            json!({ "tab": "rl_1" }),
            Some(READ_TIMEOUT),
        ),
        (
            &["helper", "tree", "rl_1"],
            "remoteLayer.tree",
            json!({ "tab": "rl_1" }),
            Some(WAITING_RUN_TIMEOUT),
        ),
        (
            &["helper", "restart", "--tab", "rl_1"],
            "remoteLayer.restart",
            json!({ "tab": "rl_1" }),
            Some(WAITING_RUN_TIMEOUT),
        ),
        (
            &["helper", "quit", "rl_1"],
            "remoteLayer.quit",
            json!({ "tab": "rl_1" }),
            Some(READ_TIMEOUT),
        ),
    ];
    for (words, method, params, timeout) in cases {
        assert_eq!(sent(words), (*method, params.clone(), *timeout), "{words:?}");
    }
}

/// `shot` is `remoteLayer.shot` for one tab, saved as a screenshot is: the CLI writes the PNG the
/// app sends inline (to `--out`, `-` for stdout, else a temporary file), with the waited-run time
/// (the helper's picture, then cmux's encoding of it).
#[test]
fn shot_asks_for_the_tabs_picture_and_saves_it() {
    let shot = |words: &[&str]| match parse(&args(words)) {
        Ok(Some(AppCommand::HelperShot { params, out })) => (params, out),
        other => panic!("{words:?}: expected a helper shot, got {other:?}"),
    };
    assert_eq!(shot(&["helper", "shot", "rl_1"]), (json!({ "tab": "rl_1" }), None));
    assert_eq!(
        shot(&["helper", "shot", "--tab", "rl_1", "--out", "pane.png"]),
        (json!({ "tab": "rl_1" }), Some("pane.png".to_owned()))
    );
    assert_eq!(shot(&["helper", "shot", "rl_1", "--out=-"]).1.as_deref(), Some("-"));
    for words in [&["helper", "shot"][..], &["helper", "shot", "rl_1", "--out", ""][..]] {
        let error = refused(words);
        assert!(error.contains("cmux helper shot <tab> [--out <file>]"), "{words:?}: {error}");
        assert_eq!(error.lines().count(), 1, "{words:?}: {error}");
    }
    assert!(refused(&["helper", "shot", "rl_1", "--tab", "rl_2"]).contains("helper shot"));
}

/// The app runs elsewhere, so a path of the caller's working directory goes absolute; a helper
/// named by id or name goes as typed, and so does a path the shell left as `~/…`.
#[test]
fn paths_are_made_absolute() {
    let (_, params, _) = sent(&["helper", "open", "build/Helper.app"]);
    assert_eq!(params["path"], cwd_joined("build/Helper.app"));
    let (_, params, _) = sent(&["helper", "open", "--socket", "helper.sock"]);
    assert_eq!(params["socket"], cwd_joined("helper.sock"));
    let (_, params, _) = sent(&["helper", "add", "./Helper.app"]);
    assert_eq!(params["path"], cwd_joined("Helper.app"));
    let (_, params, _) = sent(&["helper", "check", "--path", "Helper"]);
    assert_eq!(params["path"], cwd_joined("Helper"));
    let (_, params, _) = sent(&["helper", "remove", "build/Helper.app"]);
    assert_eq!(params["helper"], cwd_joined("build/Helper.app"));
    let (_, params, _) = sent(&["helper", "reload", "My Helper"]);
    assert_eq!(params["helper"], "My Helper");
    let (_, params, _) = sent(&["helper", "add", "~/Helper.app"]);
    assert_eq!(params["path"], "~/Helper.app");
}

/// `--args` (repeatable) and the words after `--` are the helper's arguments, in that order, sent
/// as one list; an option after `--` is the helper's, not cmux's.
#[test]
fn open_sends_the_helpers_arguments_as_a_list() {
    let (_, params, _) = sent(&[
        "helper", "open", "/h", "--args", "one", "--args", "--two", "--", "--theme", "auto",
        "--focus",
    ]);
    assert_eq!(params["args"], json!(["one", "--two", "--theme", "auto", "--focus"]));
    assert_eq!(params["focus"], false, "--focus after -- is the helper's");
    let (_, params, _) = sent(&["helper", "open", "/h", "--"]);
    assert!(params.get("args").is_none(), "{params}");
}

/// Opening a helper is not a focus action: the new tab takes the focus only when asked.
#[test]
fn open_moves_the_focus_only_when_asked() {
    assert_eq!(sent(&["helper", "open", "/h"]).1["focus"], false);
    assert_eq!(sent(&["helper", "open", "/h", "--no-focus"]).1["focus"], false);
    assert_eq!(sent(&["helper", "open", "/h", "--focus"]).1["focus"], true);
    assert!(refused(&["helper", "open", "/h", "--focus", "--no-focus"]).contains("--no-focus"));
}

#[test]
fn open_and_check_take_one_of_a_path_and_a_socket() {
    for verb in ["open", "check"] {
        let none = refused(&["helper", verb]);
        assert!(none.contains("one of <path> and --socket"), "{verb}: {none}");
        let both = refused(&["helper", verb, "/h", "--socket", "/s"]);
        assert!(both.contains("one of <path> and --socket"), "{verb}: {both}");
        let twice = refused(&["helper", verb, "/h", "--path", "/i"]);
        assert!(twice.contains(&format!("cmux helper {verb} ")), "{verb}: {twice}");
        assert!(refused(&["helper", verb, "--socket", ""]).contains("one of"), "{verb}");
    }
}

#[test]
fn a_missing_helper_or_tab_is_a_usage_error() {
    for (words, usage) in [
        (&["helper", "add"][..], "cmux helper add <path>"),
        (&["helper", "remove"][..], "cmux helper remove <helper>"),
        (&["helper", "reload", "--helper", ""][..], "cmux helper reload <helper>"),
        (&["helper", "tree"][..], "cmux helper tree <tab>"),
        (&["helper", "restart"][..], "cmux helper restart <tab>"),
        (&["helper", "quit"][..], "cmux helper quit <tab>"),
        (&["helper", "shot"][..], "cmux helper shot <tab>"),
    ] {
        let error = refused(words);
        assert!(error.starts_with("usage: "), "{words:?}: {error}");
        assert!(error.contains(usage), "{words:?}: {error}");
        assert_eq!(error.lines().count(), 1, "{words:?}: only its own verb's line\n{error}");
    }
    assert!(refused(&["helper", "list", "extra"]).contains("extra"));
    assert!(refused(&["helper", "state", "rl_1", "--tab", "rl_2"]).contains("helper state"));
}

/// `helper sidebar` lets a helper app draw the left sidebar: `set` names it (an added helper's id
/// or name as typed, a path made absolute) or takes `--sample`, `clear` switches back to cmux's
/// own, and `state` (or no verb) reads which is set. Only `set` can wait on the approval card.
#[test]
fn sidebar_sends_its_method_and_params() {
    let cases: &[(&[&str], &str, Value, Option<Duration>)] = &[
        (
            &["helper", "sidebar", "set", "hlp_1"],
            "remoteLayer.sidebar.set",
            json!({ "helper": "hlp_1" }),
            None,
        ),
        (
            &["helper", "sidebar", "set", "--helper", "My Helper"],
            "remoteLayer.sidebar.set",
            json!({ "helper": "My Helper" }),
            None,
        ),
        (
            &["helper", "sidebar", "set", "/Applications/Helper.app"],
            "remoteLayer.sidebar.set",
            json!({ "helper": "/Applications/Helper.app" }),
            None,
        ),
        (
            &["helper", "sidebar", "set", "--sample"],
            "remoteLayer.sidebar.set",
            json!({ "sample": true }),
            None,
        ),
        (
            &["helper", "sidebar", "clear"],
            "remoteLayer.sidebar.clear",
            json!({}),
            Some(READ_TIMEOUT),
        ),
        (
            &["helper", "sidebar", "state"],
            "remoteLayer.sidebar.state",
            json!({}),
            Some(READ_TIMEOUT),
        ),
        (&["helper", "sidebar"], "remoteLayer.sidebar.state", json!({}), Some(READ_TIMEOUT)),
    ];
    for (words, method, params, timeout) in cases {
        assert_eq!(sent(words), (*method, params.clone(), *timeout), "{words:?}");
    }
    let (_, params, _) = sent(&["helper", "sidebar", "set", "build/Helper.app"]);
    assert_eq!(params["helper"], cwd_joined("build/Helper.app"));
    let (_, params, _) = sent(&["helper", "sidebar", "set", "~/Helper.app"]);
    assert_eq!(params["helper"], "~/Helper.app");
}

#[test]
fn sidebar_set_takes_one_of_a_helper_and_the_sample() {
    for words in [
        &["helper", "sidebar", "set"][..],
        &["helper", "sidebar", "set", "hlp_1", "--sample"][..],
        &["helper", "sidebar", "set", "--helper", "hlp_1", "--sample"][..],
    ] {
        let error = refused(words);
        assert!(error.contains("one of <helper> and --sample"), "{words:?}: {error}");
    }
    for words in [
        &["helper", "sidebar", "set", "hlp_1", "--helper", "hlp_2"][..],
        &["helper", "sidebar", "set", "--helper", ""][..],
    ] {
        let error = refused(words);
        assert!(error.starts_with("usage: "), "{words:?}: {error}");
        assert!(
            error.contains("cmux helper sidebar set <helper> | --sample"),
            "{words:?}: {error}"
        );
        assert_eq!(error.lines().count(), 1, "{words:?}: only its own verb's line\n{error}");
    }
}

/// A word that is no sidebar verb gets the three sidebar lines, never an app action run; `clear`
/// and `state` take nothing.
#[test]
fn another_sidebar_word_is_a_usage_error() {
    for words in [&["helper", "sidebar", "frobnicate"][..], &["helper", "sidebar", "--sample"][..]]
    {
        let error = refused(words);
        assert!(error.starts_with("usage: cmux helper sidebar set "), "{words:?}: {error}");
        assert!(error.contains("cmux helper sidebar clear"), "{words:?}: {error}");
        assert!(error.contains("cmux helper sidebar state"), "{words:?}: {error}");
        assert_eq!(error.lines().count(), 3, "{words:?}: {error}");
    }
    assert!(refused(&["helper", "sidebar", "clear", "extra"]).contains("extra"));
    assert!(refused(&["helper", "sidebar", "state", "extra"]).contains("extra"));
}

/// `sidebar set` and `sidebar clear` say which sidebar is drawn now, and how to get back.
#[test]
fn a_sidebar_change_says_who_draws_the_sidebar() {
    let set = json!({"sidebar": "/Applications/Helper.app", "name": "Helper"});
    let line = super::human_line("remoteLayer.sidebar.set", &set).expect("a line");
    assert!(line.starts_with("Helper draws the sidebar (/Applications/Helper.app)."), "{line}");
    assert!(line.contains("cmux helper sidebar clear"), "{line}");
    let line = super::human_line("remoteLayer.sidebar.clear", &json!({"sidebar": null}));
    assert_eq!(line.as_deref(), Some("cmux draws the sidebar.\n"));
    // State prints as it came: it also carries what each window shows.
    assert_eq!(super::human_line("remoteLayer.sidebar.state", &set), None);
    assert_eq!(super::human_line("remoteLayer.sidebar.state", &json!({"sidebar": null})), None);
}

/// Another `helper` word is not this file's: it takes the generic `<noun> <verb>` route, which
/// runs the app action of that CLI name (and says so when there is none).
#[test]
fn another_helper_word_runs_the_app_action_of_that_name() {
    let (method, params, _) = sent(&["helper", "frobnicate", "--x", "1"]);
    assert_eq!(method, "action.run");
    assert_eq!(params["action"], "helper frobnicate");
}

/// Open and Add wait for the person's answer on the approval card: the CLI waits for the app's
/// answer with no deadline of its own (the card ends itself), and `cmux mcp`'s `action.run` of the
/// two rows gets the person deadline, as every row the catalog marks `waits_for_person` does.
#[test]
fn the_approval_verbs_wait_for_the_person() {
    let rows: Vec<_> = cmux_action_catalog::actions()
        .filter(|action| action.group == "HelperActionCatalog" && action.waits_for_person)
        .collect();
    assert_eq!(
        rows.iter().map(|action| action.id).collect::<Vec<_>>(),
        ["helper.open", "helper.add", "helper.sidebar.set"]
    );
    for action in rows {
        assert_eq!(waiting_run_timeout(action.id), PERSON_RUN_TIMEOUT, "{}", action.id);
        assert_eq!(waiting_run_timeout(action.cli_name), PERSON_RUN_TIMEOUT, "{}", action.id);
    }
    assert_eq!(sent(&["helper", "open", "/h"]).2, None);
    assert_eq!(sent(&["helper", "add", "/h"]).2, None);
    assert_eq!(sent(&["helper", "sidebar", "set", "/h"]).2, None);
    assert_eq!(waiting_run_timeout("helper sidebar clear"), WAITING_RUN_TIMEOUT);
    assert_eq!(waiting_run_timeout("helper list"), WAITING_RUN_TIMEOUT);
}

/// `--socket` after `helper open|check` is the helper's socket, so the global option (which names
/// cmux's own socket) leaves it in the command; before `helper`, or after another verb, it is still
/// the global one.
#[test]
fn a_helper_socket_is_not_the_global_socket() {
    let globals = |words: &[&str]| {
        super::super::super::parse_globals(&args(words)).unwrap_or_else(|_| panic!("{words:?}"))
    };
    for words in [
        &["helper", "open", "--socket", "/tmp/helper.sock", "--json"][..],
        &["helper", "check", "--socket=/tmp/helper.sock", "--json"][..],
    ] {
        let (global, command) = globals(words);
        assert_eq!(global.socket, None, "{words:?}");
        assert_eq!(global.output, super::super::OutputMode::Json, "{words:?}");
        assert_eq!(command, args(&words[..words.len() - 1]), "{words:?}");
    }
    let (global, command) =
        globals(&["--socket", "/tmp/cmux.sock", "helper", "open", "--socket", "/tmp/helper.sock"]);
    assert_eq!(global.socket, Some(PathBuf::from("/tmp/cmux.sock")));
    assert_eq!(command, args(&["helper", "open", "--socket", "/tmp/helper.sock"]));
    let (global, command) = globals(&["helper", "list", "--socket", "/tmp/cmux.sock"]);
    assert_eq!(global.socket, Some(PathBuf::from("/tmp/cmux.sock")));
    assert_eq!(command, args(&["helper", "list"]));
}

#[test]
fn helper_has_its_help() {
    let help = crate::cli::extra_help::text(&args(&["helper", "--help"])).expect("helper help");
    for verb in super::VERBS {
        assert!(help.contains(&format!("cmux helper {verb}")), "{verb}\n{help}");
    }
    for verb in ["set <helper> | --sample", "clear", "state"] {
        assert!(help.contains(&format!("cmux helper sidebar {verb}")), "{verb}\n{help}");
    }
    assert!(help.contains("`sidebar clear` always"), "{help}");
}

/// The help says where `tree` and `shot` answer: the app refuses both from outside cmux.
#[test]
fn the_help_says_tree_and_shot_answer_only_inside_cmux() {
    let help = crate::cli::extra_help::text(&args(&["helper", "--help"])).expect("helper help");
    assert!(help.contains("answers `tree` and `shot` only from inside cmux"), "{help}");
}

/// `helper list` with nothing added says so instead of printing nothing.
#[test]
fn an_empty_list_says_no_helper_is_added() {
    let line =
        super::human_line("remoteLayer.helpers.list", &json!({"helpers": []})).expect("a line");
    assert!(line.starts_with("No helpers added."), "{line}");
    let listed = json!({"helpers": [{"name": "viewer"}]});
    assert_eq!(super::human_line("remoteLayer.helpers.list", &listed), None);
    assert_eq!(super::human_line("remoteLayer.state", &json!({"helpers": []})), None);
}
