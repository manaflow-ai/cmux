use super::super::command::cases::safe_operation_cases;
use super::{Way, leads, routed, way};
use crate::cli::Surface;

fn words(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

/// `command` with `--machine studio` before its words and after them.
fn both_places(command: &[&str]) -> [Vec<String>; 2] {
    let end = command.iter().position(|word| *word == "--").unwrap_or(command.len());
    let before = [&["--machine", "studio"], command].concat();
    let after = [&command[..end], &["--machine", "studio"], &command[end..]].concat();
    [words(&before), words(&after)]
}

fn way_of(args: &[String]) -> Way {
    let (_, command) = crate::cli::parse_globals(args).unwrap();
    way(args, &command, Surface::CmuxTui)
}

/// Each command of the daemon goes to the other machine, whole.
#[test]
fn every_daemon_command_goes_there() {
    let cases = safe_operation_cases();
    assert!(cases.len() > 100, "the command table is read");
    for (command, operation) in cases {
        for args in both_places(&command) {
            let (global, words) = crate::cli::parse_globals(&args).unwrap();
            // A flag before it took it for a value: refused, where it once ran here.
            let taken = super::taken_as_a_value(&words).is_some();
            assert_eq!(global.machine.is_none(), taken, "{operation}: {args:?}");
            assert!(taken || way_of(&args) == Way::There, "{operation}: {args:?}");
        }
    }
    for private in [
        vec!["raw", "command", "--request-json", r#"{"id":1,"cmd":"new-workspace"}"#],
        vec!["tab", "group", "g1", "unsave"],
        vec!["agent", "message", "term_1", "--", "hi"],
        vec!["terminal", "alpha", "send", "--text", "ls"],
        vec!["status", "set", "--state", "working"],
    ] {
        for args in both_places(&private) {
            assert_eq!(way_of(&args), Way::There, "{args:?}");
        }
    }
}

/// Every command of the CLI: the app's actions and each word it knows. None is let through but
/// the ones listed here, which take the machine as their own argument, so a new command that
/// forgets `--machine` is refused and one that wants it is added here.
#[test]
fn no_other_command_runs_here_with_a_machine() {
    let actions = crate::cli::app_action_help::catalog();
    let names: Vec<String> = actions.iter().filter_map(|action| action.cli_name.clone()).collect();
    assert!(names.len() > 500, "the action catalog is read: {}", names.len());
    let singles = crate::cli::PUBLIC_SCOPES
        .iter()
        .chain(crate::cli::CMUX_TUI_ONLY_SCOPES)
        .chain(crate::cli::REMOTE_COMMANDS)
        .chain(crate::cli::TOP_LEVEL_ENGINE_VERBS)
        .map(|word| (*word).to_owned())
        .chain(["search", "script", "chief", "run", "login", "apps", "video"].map(str::to_owned));
    let mut own = std::collections::BTreeSet::new();
    for command in names.into_iter().chain(singles) {
        let command: Vec<&str> = command.split(' ').collect();
        for (args, place) in both_places(&command).into_iter().zip(["before", "after"]) {
            if way_of(&args) == Way::Own {
                own.insert(format!("{place}: {}", command.join(" ")));
            }
        }
    }
    let listed = OWN.iter().map(|line| (*line).to_owned()).collect();
    assert_eq!(own, listed);
}

const OWN: &[&str] = &[
    "after: agent move",
    "after: cloud computer-control",
    "after: cloud move",
    "after: cloud move-to-machine",
    "after: file open",
    "after: remote open-terminal-here",
    "after: workspace new-on-machine",
    "before: agent move",
    "before: cloud move",
];

/// Commands with a target of their own that no catalog lists, and their verbs that have none.
#[test]
fn a_command_with_its_own_machine_keeps_it() {
    for own in [
        "computer-use status",
        "agent move alpha",
        "chat move",
        "move alpha",
        "vm logout",
        "cloud machine-auth",
        "vm move .",
    ] {
        for args in both_places(&own.split(' ').collect::<Vec<_>>()) {
            assert_eq!(way_of(&args), Way::Own, "{args:?}");
        }
    }
    for after in
        ["inference setup", "inference route", "automation create", "workspace new-on-machine"]
    {
        let [before, after] = both_places(&after.split(' ').collect::<Vec<_>>());
        assert_eq!(way_of(&after), Way::Own, "{after:?}");
        assert!(matches!(way_of(&before), Way::Refused { .. }), "{before:?}");
    }
    for here in ["computer-use mcp", "computer-use approvals list", "status run -- make"] {
        for args in both_places(&here.split(' ').collect::<Vec<_>>()) {
            assert!(matches!(way_of(&args), Way::Refused { .. }), "{args:?}");
        }
    }
}

/// main.rs runs its own scopes by their first word: a `--machine` before that word is seen first.
#[test]
fn a_machine_before_the_command_is_seen_before_any_scope() {
    for (args, expected) in [
        (vec!["--machine", "studio", "chats", "list"], true),
        (vec!["--json", "--machine=studio", "--session", "s", "link", "status"], true),
        (vec!["--machine", "current", "chats", "list"], false),
        (vec!["chats", "list", "--machine", "studio"], false),
        (vec!["--machine", "studio"], false),
        (vec!["--machine", "studio", "attach"], false),
        (vec!["--machine", "studio", "--headless"], false),
        (vec!["--session", "--machine", "list"], false),
    ] {
        assert_eq!(leads(&words(&args)), expected, "{args:?}");
    }
}

#[test]
fn the_daemon_there_is_named_by_its_socket_alone() {
    let sent = |args: &[&str]| routed(&words(args), std::path::Path::new("/r/there"));
    let expected = words(&["--socket", "/r/there", "--json", "tab", "list"]);
    assert_eq!(sent(&["--json", "--machine", "studio", "tab", "list"]), expected);
    assert_eq!(sent(&["--json", "tab", "list", "--machine=studio"]), expected);
    let payload = ["status", "run", "--", "x", "--machine", "studio"];
    assert_eq!(sent(&payload)[2..], words(&payload), "after `--` nothing is an option");
}

/// Every connect of the CLI asks the gate (`cmux_unix_socket::selected_machine`): a plain one
/// would reach this machine's daemon or app whatever `--machine` says.
#[test]
fn no_code_of_the_cli_connects_around_the_gate() {
    fn sources(dir: &std::path::Path, found: &mut Vec<std::path::PathBuf>) {
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                sources(&path, found);
            } else if path.extension().is_some_and(|ext| ext == "rs") {
                found.push(path);
            }
        }
    }
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../cmux-tui/src/cli");
    let mut files = Vec::new();
    sources(&root, &mut files);
    assert!(files.len() > 200, "the sources are read");
    let mut around = Vec::new();
    for file in files {
        let shown = file.strip_prefix(&root).unwrap().display().to_string();
        if shown.contains("test") || shown.contains("mock") {
            continue;
        }
        let text = std::fs::read_to_string(&file).unwrap();
        let code = text.split("\n#[cfg(test)]\nmod ").next().unwrap();
        let lines: Vec<&str> = code.lines().collect();
        for (at, line) in lines.iter().enumerate() {
            let plain = line.contains("UnixStream::connect(")
                || line.contains("cmux::Client::connect(")
                || line.contains("RawClient::connect(");
            let asked = lines[at.saturating_sub(5)..at]
                .iter()
                .any(|line| line.contains("selected_machine::check("));
            if plain && !asked {
                around.push(format!("{shown}:{}", at + 1));
            }
        }
    }
    assert!(around.is_empty(), "use selected_machine::connect: {around:?}");
}
