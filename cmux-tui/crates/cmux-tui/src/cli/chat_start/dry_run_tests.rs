use serde_json::json;

use super::super::super::GlobalArgs;
use super::super::super::cloud_cli_helpers::Machine;
use super::super::{Parsed, Route, Start, parse};
use super::{human, plan};

fn start(list: &[&str]) -> Start {
    let words: Vec<String> = list.iter().map(|word| (*word).to_owned()).collect();
    match parse(&words, None).unwrap() {
        Parsed::Run(start) => start,
        Parsed::Help => panic!("help"),
    }
}

#[test]
fn dry_run_is_parsed_and_off_by_default() {
    assert!(start(&["--dry-run", "hi"]).dry_run);
    assert!(!start(&["hi"]).dry_run);
}

#[test]
fn a_cloud_dry_run_names_the_machine_folder_harness_and_command() {
    let start = start(&[
        "--on",
        "cloud",
        "--harness",
        "codex",
        "--effort",
        "high",
        "--dry-run",
        "Run the tests",
    ]);
    let plan =
        plan(&GlobalArgs::default(), &start, &Route::Cloud(Machine::Target("m1".into()))).unwrap();
    assert_eq!(plan["dry_run"], true);
    assert_eq!(plan["started"], false);
    assert_eq!(plan["target"], "cloud");
    assert_eq!(plan["route"], "cloud");
    assert_eq!(plan["machine"], json!({"kind": "vm", "id": "m1"}));
    assert_eq!(plan["folder"], json!({"kind": "new_empty"}));
    assert_eq!(plan["harness"], "codex");
    assert_eq!(plan["effort"], "high");
    assert_eq!(plan["prompt"], json!({"text": "Run the tests"}));
    let command: Vec<&str> =
        plan["command"].as_array().unwrap().iter().filter_map(|w| w.as_str()).collect();
    assert_eq!(&command[..4], ["cloud", "start-chat", "--prompt", "Run the tests"]);
    assert!(command.windows(2).any(|w| w == ["--target", "machine:m1"]));
    let text = human(&plan);
    assert!(text.starts_with("cmux chat --dry-run: nothing started\n"), "{text}");
    assert!(text.contains("machine  your Cloud VM m1"), "{text}");
    assert!(text.contains("harness  codex"), "{text}");
    assert!(text.contains("runs     cmux cloud start-chat --prompt 'Run the tests'"), "{text}");
}

#[test]
fn a_cloud_dry_run_refuses_what_the_start_refuses() {
    // The same word builder as the start: a Cloud chat with no prompt starts nothing either way.
    let start = start(&["--on", "cloud", "--dry-run"]);
    let refused = plan(&GlobalArgs::default(), &start, &Route::Cloud(Machine::New)).unwrap_err();
    assert!(refused.0.contains("needs a first prompt"), "{}", refused.0);
}

#[test]
fn a_dry_run_here_with_repo_says_where_the_clone_goes_and_clones_nothing() {
    let dir = std::env::temp_dir().join(format!("cmux-dry-run-{}", std::process::id()));
    let cwd = dir.to_string_lossy().into_owned();
    let start =
        start(&["--repo", "manaflow-ai/cmux", "--cwd", &cwd, "--name", "x", "--dry-run", "pwd"]);
    let plan = plan(&GlobalArgs::default(), &start, &Route::Here).unwrap();
    assert_eq!(plan["route"], "here");
    assert_eq!(plan["target"], "auto");
    assert_eq!(plan["folder"]["kind"], "repo");
    assert_eq!(plan["folder"]["repo"], "manaflow-ai/cmux");
    assert_eq!(plan["folder"]["path"], cwd);
    assert_eq!(plan["folder"]["cloned_already"], false);
    assert_eq!(plan["name"], "x");
    let command: Vec<&str> =
        plan["command"].as_array().unwrap().iter().filter_map(|w| w.as_str()).collect();
    assert!(command.windows(2).any(|w| w == ["--cwd", cwd.as_str()]), "{command:?}");
    assert!(!dir.exists(), "a dry run made {cwd}");
}

#[test]
fn a_dry_run_leaves_a_stdin_prompt_unread() {
    let start = start(&["--on", "vm:new", "--dry-run", "--prompt", "-"]);
    let plan = plan(&GlobalArgs::default(), &start, &Route::Cloud(Machine::New)).unwrap();
    assert_eq!(plan["prompt"], json!({"from": "stdin"}));
    assert_eq!(plan["machine"], json!({"kind": "new_vm"}));
}

#[test]
fn a_peer_dry_run_refuses_wait_as_the_start_does() {
    let start = start(&["--on", "box", "--wait", "--dry-run", "hi"]);
    assert!(plan(&GlobalArgs::default(), &start, &Route::Peer("box".into())).is_err());
}
