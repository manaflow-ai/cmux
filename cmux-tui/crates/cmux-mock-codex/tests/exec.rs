//! `cmux-mock-codex exec`: acpmux's own completions (chat titles) get a made-up title from the
//! mock, in the file acpmux reads Codex's answer from, with no model behind it.

use std::io::Write;
use std::process::{Command, Stdio};

use cmux_mock_codex::content::TITLES;
use cmux_mock_codex::exec::{Exec, answer};

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn reads_acpmuxs_exec_command_line() {
    // acpmux's `codex exec` recipe (complete/recipes.rs) with a provider override after `exec`.
    let args = words(
        "--ephemeral -c model_provider=\"x\" --skip-git-repo-check --ignore-user-config \
         --ignore-rules --sandbox read-only -c default_tools_enabled=false -c tools={} \
         -c approval_policy=never -m gpt-x --output-last-message /run/last-message.txt -",
    );
    let exec = Exec::parse(&args);
    assert_eq!(
        exec.output_last_message.as_deref(),
        Some(std::path::Path::new("/run/last-message.txt"))
    );
    assert_eq!(exec.prompt, None, "`-`: the prompt is on stdin");
    let exec = Exec::parse(&words("--output-last-message=/f -m m Name this chat"));
    assert_eq!(exec.output_last_message.as_deref(), Some(std::path::Path::new("/f")));
    assert_eq!(exec.prompt.as_deref(), Some("Name"));
    assert_eq!(
        cmux_mock_codex::command(&words("-c a=b exec -")),
        cmux_mock_codex::Command::Exec(words("-"))
    );
}

#[test]
fn the_answer_is_a_made_up_title_the_same_for_the_same_prompt() {
    let a = answer("Title this chat: fix the retry test");
    assert!(TITLES.contains(&a));
    assert_eq!(a, answer("Title this chat: fix the retry test"));
}

#[test]
fn answers_on_stdout_and_in_the_last_message_file() {
    let dir = std::env::temp_dir().join(format!("cmux-mock-codex-exec-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("dir");
    let file = dir.join("last-message.txt");
    let mut child = Command::new(env!("CARGO_BIN_EXE_cmux-mock-codex"))
        .env("CMUX_MOCK_CODEX_SCRATCH", &dir)
        .args(["exec", "--ephemeral", "--sandbox", "read-only", "-c", "tools={}", "-m", "gpt-x"])
        .arg("--output-last-message")
        .arg(&file)
        .arg("-")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn the mock");
    let prompt = "Write a 2-5 word title for this chat.\n\nfix the flaky retry test";
    child.stdin.take().expect("stdin").write_all(prompt.as_bytes()).expect("prompt");
    let out = child.wait_with_output().expect("exit");
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let title = answer(prompt);
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), title);
    assert_eq!(std::fs::read_to_string(&file).expect("answer file").trim(), title);
    // Its log line: the program that answered (this mock), the title, the prompt's size only.
    let log = std::fs::read_to_string(cmux_mock_codex::exec::log_file(&dir)).expect("exec log");
    let line: serde_json::Value = serde_json::from_str(log.trim()).expect("one JSON line");
    let program = std::path::PathBuf::from(line["program"].as_str().unwrap_or_default());
    assert_eq!(
        program.canonicalize().ok(),
        std::path::Path::new(env!("CARGO_BIN_EXE_cmux-mock-codex")).canonicalize().ok()
    );
    assert_eq!(line["title"].as_str(), Some(title));
    assert_eq!(line["promptBytes"].as_u64(), Some(prompt.len() as u64));
    assert!(!log.contains("flaky retry test"), "the prompt is not logged");
    let _ = std::fs::remove_dir_all(&dir);
}
