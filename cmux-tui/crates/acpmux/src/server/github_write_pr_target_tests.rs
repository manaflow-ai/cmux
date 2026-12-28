use super::*;

fn argv(w: &[&str]) -> Vec<String> {
    w.iter().map(|s| (*s).to_owned()).collect()
}

fn run(args: &[&str], cwd: Option<&str>) -> Result<Target, RpcError> {
    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    rt.block_on(check(&argv(args), cwd))
}

fn reason(e: &RpcError) -> String {
    e.data.as_ref().map(|d| d["reason"].to_string()).unwrap_or_default()
}

const CMUX: &str = "manaflow-ai/cmux";

#[test]
fn words_reads_flags_as_cobra_does() {
    let w = words(
        &argv(&["pr", "create", "-Bmain", "--title=x", "-t", "--base", "--", "y"]),
        CREATE_VALUES,
    );
    let got: Vec<_> = w.iter().map(|w| (w.flag.as_deref(), w.value.as_str(), w.at)).collect();
    assert_eq!(
        got,
        vec![
            (None, "pr", 0),
            (None, "create", 1),
            (Some("-B"), "main", 2),
            (Some("--title"), "x", 3),
            (Some("-t"), "--base", 5),
            (None, "y", 7),
        ]
    );
}

#[test]
fn a_create_with_no_base_goes_to_next() {
    let t = run(&["pr", "create", "-R", CMUX, "-t", "T"], None).unwrap();
    assert_eq!(t.args, argv(&["pr", "create", "-R", CMUX, "-t", "T", "--base", NEXT_BASE]));
    // Before a `--`, never after it.
    let t = run(&["pr", "create", "-R", CMUX, "--", "x"], None).unwrap();
    assert_eq!(t.args, argv(&["pr", "create", "-R", CMUX, "--base", NEXT_BASE, "--", "x"]));
    // An edit that changes prose only keeps its base.
    let t = run(&["pr", "edit", "1", "-R", CMUX, "-b", "B"], None).unwrap();
    assert_eq!(t.args, argv(&["pr", "edit", "1", "-R", CMUX, "-b", "B"]));
}

#[test]
fn main_without_a_diff_needs_the_ack_which_is_taken_out() {
    let e = run(&["pr", "edit", "1", "-R", CMUX, "--base", "main"], None).unwrap_err();
    assert_eq!(reason(&e), "\"github.write.pr_target\"");
    assert!(e.message.contains("--base feat-cmux-next"), "{}", e.message);
    let t = run(&["pr", "edit", "1", "-R", CMUX, "--base", "main", ACK], None).unwrap();
    assert_eq!(t.args, argv(&["pr", "edit", "1", "-R", CMUX, "--base", "main"]));
    assert!(t.warning.is_some_and(|w| w.contains("no locally verifiable")));
    // A create with no checkout to read the diff in is judged the same.
    assert!(run(&["pr", "create", "-R", CMUX, "-B", "main"], None).is_err());
}

#[test]
fn the_ack_is_refused_where_it_means_nothing() {
    assert!(run(&["pr", "create", "-R", CMUX, ACK, ACK, "-B", "main"], None).is_err());
    assert!(run(&["pr", "create", "-R", "o/r", ACK], None).is_err());
    assert!(run(&["pr", "create", "-R", CMUX, "-B", "x", ACK], None).is_err());
    assert!(run(&["pr", "create", "-R", CMUX, ACK], None).is_err());
    // A title that reads as the ack is a title.
    let t = run(&["pr", "create", "-R", CMUX, "-t", ACK], None).unwrap();
    assert_eq!(t.args.last().map(String::as_str), Some(NEXT_BASE));
}

#[test]
fn other_repos_and_commands_pass_as_they_are() {
    for args in [
        &["pr", "create", "-R", "o/r", "-B", "main"][..],
        &["pr", "merge", "1", "-R", CMUX],
        &["issue", "create", "-R", CMUX, "-t", "x"],
        &["pr", "create", "-R", "github.com/o/r"],
    ] {
        let t = run(args, None).unwrap();
        assert_eq!(t.args, argv(args));
        assert!(t.warning.is_none());
    }
    // A cmux base other than main is fine.
    assert!(run(&["pr", "create", "-R", CMUX, "-B", "lane/x"], None).is_ok());
    // --repo with a host is cmux.
    assert!(
        run(&["pr", "create", "-R", "github.com/manaflow-ai/cmux", "-B", "main"], None).is_err()
    );
}

#[test]
fn a_create_into_main_reads_the_checkouts_diff() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let git = |a: &[&str]| {
        let ok = std::process::Command::new("git")
            .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
            .args(a)
            .current_dir(d)
            .output()
            .unwrap()
            .status
            .success();
        assert!(ok, "git {a:?}");
    };
    git(&["init", "-q", "-b", "main"]);
    git(&["remote", "add", "origin", "https://github.com/manaflow-ai/cmux.git"]);
    std::fs::write(d.join("README"), "x").unwrap();
    git(&["add", "."]);
    git(&["commit", "-q", "-m", "base"]);
    git(&["update-ref", "refs/remotes/origin/main", "HEAD"]);
    std::fs::create_dir_all(d.join("cmux-tui")).unwrap();
    std::fs::write(d.join("cmux-tui/a.rs"), "x").unwrap();
    git(&["add", "."]);
    git(&["commit", "-q", "-m", "next"]);
    let cwd = d.to_str();
    // The repo comes from origin; a NEXT-only diff into main needs the ack.
    assert!(run(&["pr", "create", "-B", "main"], cwd).is_err());
    assert!(run(&["pr", "create", "-B", "main", ACK], cwd).unwrap().warning.is_some());
    // No base: NEXT.
    assert_eq!(
        run(&["pr", "create"], cwd).unwrap().args,
        argv(&["pr", "create", "--base", NEXT_BASE])
    );
    // A diff that touches main's own files goes to main with no ack.
    std::fs::write(d.join("Sources.swift"), "x").unwrap();
    git(&["add", "."]);
    git(&["commit", "-q", "-m", "main too"]);
    let t = run(&["pr", "create", "-B", "main"], cwd).unwrap();
    assert!(t.warning.is_none());
}

/// The changed paths need `origin/main`. A partial clone that lacks its commit would fetch it, with
/// the programs that the checkout's settings name: nobody asked for that.
#[test]
fn a_partial_clone_fetches_nothing_for_the_changed_paths() {
    let temp = tempfile::tempdir().unwrap();
    let (marker, dir) = (temp.path().join("ran"), temp.path().join("repo"));
    std::fs::create_dir_all(&dir).unwrap();
    let git = |args: &[&str]| {
        let out =
            std::process::Command::new("git").arg("-C").arg(&dir).args(args).output().unwrap();
        assert!(out.status.success(), "git {args:?}");
    };
    git(&["init", "-q", "-b", "main"]);
    git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "a"]);
    std::fs::create_dir_all(dir.join(".git/refs/remotes/origin")).unwrap();
    std::fs::write(dir.join(".git/refs/remotes/origin/main"), format!("{}\n", "1".repeat(40)))
        .unwrap();
    let program = format!("touch '{}'; false", marker.display());
    for (key, value) in [
        ("core.repositoryformatversion", "1"),
        ("extensions.partialClone", "origin"),
        ("remote.origin.url", "ssh://example.invalid/r"),
        ("remote.origin.promisor", "true"),
        ("core.sshCommand", &program),
    ] {
        git(&["config", key, value]);
    }
    let words = ["pr", "create", "-R", CMUX, "-B", "main"];
    assert!(run(&words, dir.to_str()).is_err(), "nobody can say what it changes");
    assert!(!marker.exists(), "a program the checkout names ran");
}
