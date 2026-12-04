use super::super::{Parsed, Start, parse};
use super::{DECIDE, HEADER, render, settle};

fn start(list: &[&str]) -> Start {
    let words: Vec<String> = list.iter().map(|word| (*word).to_owned()).collect();
    match parse(&words, None).unwrap() {
        Parsed::Run(start) => start,
        Parsed::Help => panic!("help"),
    }
}

fn no_stdin() -> Result<String, String> {
    panic!("stdin read")
}

fn no_file(_: &str) -> Result<String, String> {
    panic!("file read")
}

#[test]
fn a_start_with_neither_keeps_its_prompt() {
    let mut chat = start(&["--on", "auto", "go"]);
    settle(&mut chat, no_file, no_stdin).unwrap();
    assert_eq!(chat.prompt.as_deref(), Some("go"));
}

#[test]
fn a_brief_is_the_first_prompt_with_a_typed_done_when() {
    let mut chat =
        start(&["--on", "auto", "--brief", "/tmp/b.md", "--done-merged", " cmux#1  merged "]);
    let read = |path: &str| {
        assert_eq!(path, "/tmp/b.md");
        Ok("Fix the start.\n\n".to_owned())
    };
    settle(&mut chat, read, no_stdin).unwrap();
    let prompt = chat.prompt.unwrap();
    assert!(prompt.starts_with("Fix the start.\n\n## Done when (schema brief/v1)\n"), "{prompt}");
    assert!(prompt.contains("\n- merged: cmux#1 merged\n"), "{prompt}");
    assert!(prompt.contains("\n- in_nightly: in the nightly app when"), "{prompt}");
    assert!(prompt.contains("\n- readback: the session that started this chat\n"), "{prompt}");
    assert!(prompt.ends_with(&format!("- decide: {DECIDE}\n")), "{prompt}");
}

#[test]
fn every_clause_is_its_flag() {
    let chat = start(&[
        "--done-merged",
        "a",
        "--done-in-nightly",
        "n/a: docs",
        "--done-readback=host/coord",
        "x",
    ]);
    let block = render(&chat.done);
    assert_eq!(
        block,
        format!(
            "{HEADER}\n- merged: a\n- in_nightly: n/a: docs\n- readback: host/coord\n- decide: {DECIDE}\n"
        )
    );
}

#[test]
fn done_flags_alone_type_the_prompt_given() {
    let mut chat = start(&["--done-readback", "me", "--prompt", "Do it."]);
    settle(&mut chat, no_file, no_stdin).unwrap();
    assert!(chat.prompt.unwrap().starts_with("Do it.\n\n## Done when (schema brief/v1)\n"));
}

#[test]
fn a_prompt_from_stdin_is_read_before_its_block() {
    let mut chat = start(&["--done-merged", "x", "-"]);
    settle(&mut chat, no_file, || Ok("From stdin.\n".to_owned())).unwrap();
    assert!(chat.prompt.unwrap().starts_with("From stdin.\n\n## Done when"));
}

#[test]
fn a_brief_with_its_own_block_keeps_it() {
    let mut chat = start(&["--brief", "b.md"]);
    let text = "Do it.\n\n## Done when (schema brief/v1)\n- merged: lw#7\n";
    settle(&mut chat, |_| Ok(text.to_owned()), no_stdin).unwrap();
    assert_eq!(chat.prompt.as_deref(), Some(text));
}

#[test]
fn refusals_start_nothing_and_say_why() {
    let refused = |list: &[&str], file: Result<String, String>| {
        let mut chat = start(list);
        settle(&mut chat, |_| file.clone(), no_stdin).unwrap_err().0
    };
    let ok = Ok("x".to_owned());
    assert!(refused(&["--brief", "b", "go"], ok.clone()).contains("not both"));
    assert!(
        refused(&["--brief", "b"], Err("no such file".into())).contains("--brief b: no such file")
    );
    assert!(refused(&["--brief", "b"], Ok(" \n".into())).contains("empty"));
    assert!(refused(&["--done-merged", "x"], ok.clone()).contains("give the work too"));
    let typed = Ok("Do.\n## Done when (schema brief/v1)\n- merged: y\n".to_owned());
    assert!(refused(&["--brief", "b", "--done-merged", "x"], typed).contains("drop --done-*"));
}

#[test]
fn bad_flags_are_usage_errors() {
    let words = |list: &[&str]| list.iter().map(|word| (*word).to_owned()).collect::<Vec<_>>();
    assert!(parse(&words(&["--brief", "a", "--brief", "b"]), None).is_err());
    assert!(parse(&words(&["--done-merged", "  "]), None).is_err());
    assert!(parse(&words(&["--done-merged"]), None).is_err());
}
