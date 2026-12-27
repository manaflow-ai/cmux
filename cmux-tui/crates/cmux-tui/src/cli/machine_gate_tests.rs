use super::super::command::cases::safe_operation_cases;
use super::{First, Way, first, only_reads, routed, way};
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
                assert_eq!(way_of(&spelled(&args)), Way::Own, "{args:?} as {:?}", spelled(&args));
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

/// `args` as the command that runs, after every rewrite of its spelling.
fn spelled(args: &[String]) -> Vec<String> {
    let args = crate::cli::aliases::of_devices(args).expect("no device spelling refuses it");
    crate::cli::aliases::of_cloud(&args).expect("no Cloud spelling loses its machine")
}

/// Commands with a target of their own that no catalog lists, and their verbs that have none.
#[test]
fn a_command_with_its_own_machine_keeps_it() {
    for own in [
        "computer-use status",
        "agent move alpha",
        "chat move",
        "move alpha",
        "vm logout",
        "machine logout --provider claude",
        "cloud machine-auth",
        "vm machine-auth",
        "vm move .",
    ] {
        for args in both_places(&own.split(' ').collect::<Vec<_>>()) {
            assert_eq!(way_of(&args), Way::Own, "{args:?}");
            assert_eq!(way_of(&spelled(&args)), Way::Own, "{args:?} as {:?}", spelled(&args));
        }
    }
    let after = words(&["vm", "computer-control", "--machine", "vm_1", "--action", "status"]);
    assert_eq!((way_of(&after), way_of(&spelled(&after))), (Way::Own, Way::Own));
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

/// main.rs runs its own scopes by their first word: a `--machine` anywhere is seen first.
#[test]
fn a_machine_is_seen_before_any_scope() {
    let several = |machines: &[&str]| First::Several(words(machines));
    for (args, expected) in [
        ("--machine studio chats list", First::Gate),
        ("--json --machine=studio --session s link status", First::Gate),
        ("ssh x --machine studio", First::Gate),
        ("ssh --tui x --machine=studio", First::Gate),
        ("-q device remove peer:x --machine studio", First::Gate),
        ("--verbose workspace create --machine studio", First::Gate),
        ("link status --machine studio", First::Gate),
        ("workspace create --machine studio --machine current", several(&["studio", "current"])),
        ("--machine current chats list", First::NotMeant),
        ("chats list --machine studio", First::NotMeant),
        ("carrier serve --machine vm_1", First::NotMeant),
        ("link start-chat pin --machine vm_1", First::NotMeant),
        ("run -- x --machine studio", First::NotMeant),
        ("__mode --machine studio", First::NotMeant),
        ("--machine-provider-command x y --machine studio", First::NotMeant),
        ("--machine studio", First::NotMeant),
        ("--machine studio attach", First::NotMeant),
        ("--machine studio --headless", First::NotMeant),
        // The session's name here: the gate reads it as the CLI does, and lets it through.
        ("--session --machine list", First::Gate),
    ] {
        assert_eq!(first(&words(&args.split(' ').collect::<Vec<_>>())), expected, "{args}");
    }
}

/// Nothing in main.rs runs a command before the gate, but what is no command of the CLI: a new
/// dispatcher goes below it.
#[test]
fn no_scope_of_main_runs_before_the_gate() {
    let main = include_str!("../main.rs");
    let run = main.split_once("\nfn run_main() {").expect("run_main").1;
    let (before, _) = run.split_once("machine_gate::run_first(").expect("the gate");
    let ends: Vec<&str> = before
        .lines()
        .zip(before.lines().skip(1))
        .filter(|(_, line)| line.contains("client_log::exit(") || line.contains("return"))
        .map(|(above, _)| above.trim())
        .collect();
    assert_eq!(
        ends,
        [
            "if let Some(code) = cli::refuse_in_help_reader() {",
            "if let Some(wrapper_args) = claude_wrapper::invocation(&args) {",
            "if let Some(wrapper_args) = codex_wrapper::invocation(&args) {",
            "if agent_session_context::invocation(&args) {",
            "if let Some(code) = private_mode::run(&raw_args) {",
        ]
    );
}

/// A name that cannot be checked is good enough only for a command known to read.
#[test]
fn a_command_counts_as_a_change_unless_it_is_known_to_read() {
    let reads =
        |line: &str| only_reads(&words(&line.split(' ').collect::<Vec<_>>()), Surface::CmuxTui);
    for line in [
        "workspace list",
        "session current events",
        "terminal list --agents",
        "status list",
        "raw operation workspace.list",
        "agent inbox",
    ] {
        assert!(reads(line), "{line}");
    }
    for line in [
        "workspace create --name x",
        "status set --state working",
        "terminal term_1 attach",
        "terminal alpha send --text ls",
        "agent message term_1 hi",
        "agent inbox --ack",
        "raw command --request-json {\"id\":1,\"cmd\":\"identify\"}",
        "raw operation no.such.operation",
        "no such command",
    ] {
        assert!(!reads(line), "{line}");
    }
    for (command, operation) in safe_operation_cases() {
        use cmux_tui_core::resource::{OperationClass, ResourceOperation};
        let operation: ResourceOperation =
            serde_json::from_value(serde_json::json!(operation)).unwrap();
        if operation.class() == OperationClass::Mutation {
            assert!(!only_reads(&words(&command), Surface::CmuxTui), "{command:?}");
        }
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

/// The code that connects by itself and never runs a command of the CLI's gate: servers,
/// supervisors and the scopes that [`first`] sends to their own parsers.
const OTHER_PROGRAMS: &[&str] = &[
    "agent_browser_provider.rs",
    "carrier/",
    "headless/",
    "link/",
    "machine_provider_transport.rs",
    "remote_cli.rs",
    "remote_cli/",
    "remote_runtime/",
    "scroll_probe.rs",
];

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
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../cmux-tui/src");
    let mut files = Vec::new();
    sources(&root, &mut files);
    assert!(files.len() > 400, "the sources are read");
    let mut around = Vec::new();
    for file in files {
        let shown = file.strip_prefix(&root).unwrap().display().to_string();
        let other = OTHER_PROGRAMS.iter().any(|path| shown.starts_with(path));
        if other || shown.contains("test") || shown.contains("mock") {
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
    // The shared connects ask it themselves.
    for (name, source) in [
        ("cmux-unix-socket", include_str!("../../../cmux-unix-socket/src/lib.rs")),
        ("platform", include_str!("../../../cmux-tui-platform/src/platform/transport.rs")),
        ("acpmux", include_str!("../../../acpmux/src/local_stream.rs")),
    ] {
        let connects = source.matches("UnixStream::connect(").count();
        let asks = source.matches("selected_machine::check(").count()
            + source.matches("selected_machine::connect(").count();
        assert!(asks > 0 && asks >= connects, "{name}: {connects} connects, {asks} asks");
    }
}
