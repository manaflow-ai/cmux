use super::super::*;
use super::*;

/// Runs `script` with `home` as the home folder: what it printed.
fn run(home: &Path, script: &str, input: &str) -> String {
    use std::io::Write as _;
    let mut child = StdCommand::new("/bin/sh")
        .args(["-c", script])
        .current_dir(home)
        .env("HOME", home)
        .env_remove("GIT_CONFIG_GLOBAL")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success(), "{} {script}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap().trim().to_owned()
}

/// A hub move makes its checkout from the origin with the person's settings. Without the guard
/// they start the programs that the branch holds; with it, none.
#[test]
fn a_checkout_for_a_hub_move_starts_no_program_of_its_branch() {
    let base = tempfile::tempdir().unwrap();
    let home = base.path().canonicalize().unwrap();
    let mark = home.join("ran");
    let origin = home.join("origin");
    std::fs::create_dir_all(origin.join(".own")).unwrap();
    for name in ["post-checkout", "reference-transaction", "smudge"] {
        let text = format!("#!/bin/sh\necho {name} >>'{}'\ncat\n", mark.display());
        std::fs::write(origin.join(".own").join(name), text).unwrap();
    }
    std::fs::write(origin.join(".gitattributes"), "f filter=x\n").unwrap();
    std::fs::write(origin.join("f"), "one\n").unwrap();
    let commit = run(
        &home,
        "cd origin && chmod +x .own/* && git init -q -b topic && git add -A && \
         git -c user.name=t -c user.email=t@example.com commit -qm one && \
         git rev-parse HEAD",
        "",
    );
    std::fs::write(
        home.join(".gitconfig"),
        "[core]\n\thooksPath = .own\n[filter \"x\"]\n\tsmudge = sh .own/smudge || cat\n\
         [user]\n\tname = me\n",
    )
    .unwrap();
    let input = format!("amx-test/x\ntopic\nfile://{}\n\ntopic\n{commit}\n", origin.display());
    let listed = b"filter.x.smudge\nsh .own/smudge || cat\0";
    let made = run(&home, WORKTREE_SCRIPT, &input);
    let ran = std::fs::read_to_string(&mark).unwrap_or_default();
    assert!(ran.contains("post-checkout"), "the test shows it: {ran}");
    std::fs::remove_file(&mark).unwrap();
    std::fs::remove_dir_all(&made).unwrap();
    // As a hub move runs it, which names no commit; and with one.
    let script = guarded(&format!("{THEIRS}{WORKTREE_SCRIPT}"), listed);
    let branch = format!("amx-test/x\ntopic\nfile://{}\n\n", origin.display());
    for input in [branch, input] {
        let made = run(&home, &script, &input);
        assert_eq!(std::fs::read_to_string(&mark).ok(), None);
        assert_eq!(std::fs::read_to_string(Path::new(&made).join("f")).unwrap(), "one\n");
    }
    let filter = "git config filter.x.smudge";
    assert_eq!(run(&home, &guarded(filter, b""), ""), "sh .own/smudge || cat");
    assert_eq!(run(&home, &guarded(filter, listed), ""), "");
    // The person's other settings hold there.
    assert_eq!(run(&home, &guarded("git config user.name", b""), ""), "me");
    assert_eq!(run(&home, &alone("git config user.name || echo none"), ""), "none");
    // git puts this variable over the settings that we give, and a daemon's environment can have it.
    let given = "export GIT_CONFIG_PARAMETERS=\"'core.hooksPath=.own'\"\n";
    for script in [guarded("git config core.hooksPath", b""), alone("git config core.hooksPath")] {
        assert_eq!(run(&home, &format!("{given}{script}"), ""), "/dev/null");
    }
}

/// git 2.54 and later also start hooks that settings name, which `core.hooksPath` does not stop.
/// An older git cannot show it: then only the setting is looked at, and the test says so. With
/// `CMUX_TEST_NEEDS_SETTINGS_HOOKS` set it fails instead.
#[test]
fn a_checkout_for_a_hub_move_starts_no_hook_that_settings_name() {
    let base = tempfile::tempdir().unwrap();
    let home = base.path().canonicalize().unwrap();
    let mark = home.join("ran");
    let origin = home.join("origin");
    std::fs::create_dir_all(origin.join("own")).unwrap();
    std::fs::write(origin.join("own/hook"), format!("echo ran >>'{}'\n", mark.display())).unwrap();
    run(
        &home,
        "cd origin && git init -q -b topic && git add -A && \
         git -c user.name=t -c user.email=t@example.com commit -qm one",
        "",
    );
    let settings = "[include]\n\tpath = more\n[hook \"a.b\"]\n\tevent = post-checkout\n\tcommand = sh own/hook\n";
    std::fs::write(home.join(".gitconfig"), settings).unwrap();
    let more = "[hook \"x=y\"]\n\tevent = post-index-change\n\tcommand = sh own/hook\n";
    std::fs::write(home.join("more"), more).unwrap();
    let input = format!("amx-test/x\ntopic\nfile://{}\n\n", origin.display());
    let made = run(&home, WORKTREE_SCRIPT, &input);
    let shown = std::fs::remove_file(&mark).is_ok();
    std::fs::remove_dir_all(&made).unwrap();

    let list = LISTED.map(|word| format!("'{word}'")).join(" ");
    let listed = run(&home, &format!("git {list} || :"), "");
    for name in ["a.b", "x=y"] {
        let asked =
            guarded(&format!("git config --get 'hook.{name}.enabled' || :"), listed.as_bytes());
        assert_eq!(run(&home, &asked, ""), "false", "{name}");
    }
    run(&home, &guarded(&format!("{THEIRS}{WORKTREE_SCRIPT}"), listed.as_bytes()), &input);
    assert!(!mark.exists());
    if !shown {
        let old = "NOT PROVED: this git starts no hook that settings name";
        assert!(std::env::var_os("CMUX_TEST_NEEDS_SETTINGS_HOOKS").is_none(), "{old}");
        eprintln!("{old}");
    }
}

/// Only git's own "there is none" (exit 1) says that no setting names a program. A list that git
/// did not end makes no checkout.
#[test]
fn a_list_of_settings_that_git_did_not_end_is_no_list() {
    let base = tempfile::tempdir().unwrap();
    let ask = |does: &str| {
        let git = base.path().join("git");
        std::fs::write(&git, does).unwrap();
        // Read by the shell, so no other thread's child can hold a program that is still written.
        listing(StdCommand::new("/bin/sh").arg(&git))
    };
    assert_eq!(ask("printf 'filter.x.clean\\nsh x\\0'"), Some(b"filter.x.clean\nsh x\0".to_vec()));
    assert_eq!(ask("exit 1"), Some(Vec::new()));
    for does in
        ["kill -9 $$", "printf 'filter.x.clean\\n'; kill -9 $$", "exit 128", "echo x; exit 1"]
    {
        assert_eq!(ask(does), None, "{does}");
    }
    assert_eq!(listing(&mut StdCommand::new(base.path().join("no-git"))), None);
    let out = StdCommand::new("/bin/sh").args(["-c", UNLISTED]).output().unwrap();
    assert_eq!(out.status.code(), Some(7));
    assert!(String::from_utf8_lossy(&out.stderr).contains("no checkout was made"));
}

#[test]
fn a_filter_named_by_a_path_in_the_checkout_is_off() {
    for on in [
        "git-lfs smudge -- %f",
        "git-lfs filter-process",
        "jq --indent 1 .",
        "/opt/x/clean.sh %f",
        "~/bin/clean --to $HOME/x",
        "'/opt/x' clean",
    ] {
        assert!(!in_the_checkout(on), "{on}");
    }
    for off in ["tools/x", "./x %f", "sh tools/x", "python3 x.py", "x --with=../y", "'a/b'"] {
        assert!(in_the_checkout(off), "{off}");
    }
    let off = filters_off(b"filter.a.b.smudge\nx/y\0filter.lfs.smudge\ngit-lfs smudge -- %f\0");
    let keys: Vec<_> = off.iter().map(|(key, _)| key.as_str()).collect();
    assert_eq!(
        keys,
        ["filter.a.b.smudge", "filter.a.b.process", "filter.a.b.clean", "filter.a.b.required"]
    );
}

/// Another machine's words do not move the cursor, change a title or turn a line around.
#[test]
fn another_machines_words_are_shown_and_not_obeyed() {
    assert_eq!(shown("a\tb\nc \u{e9}"), "a\tb\nc \u{e9}");
    assert_eq!(
        shown("a\u{1b}]0;x\u{7}b\r\u{9b}2J\u{202e}c"),
        "a\\u{1b}]0;x\\u{7}b\\r\\u{9b}2J\\u{202e}c"
    );
}
