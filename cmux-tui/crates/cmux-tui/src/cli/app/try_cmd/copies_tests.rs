use super::*;

fn copy(name: &str, running: bool) -> SideCopy {
    SideCopy {
        name: name.into(),
        app: PathBuf::from(format!("/side/{name}/cmux.app")),
        running,
        age_s: Some(300),
    }
}

#[test]
fn copies_list_reads_markers_and_skips_half_made_ones() {
    let root = tempfile::tempdir().unwrap();
    let write = |name: &str, marker: &str| {
        let dir = root.path().join(name);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(".side-instance"), marker).unwrap();
    };
    write("pr-71655", "app=/side/pr-71655/cmux PR #71655.app\nbundle=b\nsocket=/s\n");
    write("sha-dfacd06e6751", "app=/side/sha/cmux.app\n");
    write("half", "app=/side/half/cmux.app\nstate=making\n");
    std::fs::create_dir_all(root.path().join("not-a-copy")).unwrap();
    // A pid that is not the copy's own executable never reads as running.
    std::fs::write(root.path().join("pr-71655/pid"), std::process::id().to_string()).unwrap();
    let copies = list(root.path());
    let names: Vec<&str> = copies.iter().map(|copy| copy.name.as_str()).collect();
    assert_eq!(names, ["pr-71655", "sha-dfacd06e6751"]);
    assert_eq!(copies[0].app, PathBuf::from("/side/pr-71655/cmux PR #71655.app"));
    assert!(!copies[0].running);
    assert!(copies[0].age_s.is_some_and(|age| age < 600));
    assert!(list(&root.path().join("missing")).is_empty());
}

#[test]
fn copies_describe_names_what_each_copy_holds() {
    let messages = super::super::messages();
    assert_eq!(describe("pr-71655"), messages.copy_what_pr.replace("{pr}", "71655"));
    assert_eq!(
        describe("sha-dfacd06e6751"),
        messages.copy_what_commit.replace("{commit}", "dfacd06e6751")
    );
    assert_eq!(describe("try-cmux-abc123"), messages.copy_what_tree);
    assert_eq!(describe("launch-demo"), messages.copy_what_other);
}

#[test]
fn copies_select_takes_a_number_a_name_all_or_the_only_one() {
    let two = [copy("pr-1", true), copy("sha-abc", false)];
    let names = |picked: Result<Vec<&SideCopy>, String>| {
        picked.map(|picked| picked.iter().map(|copy| copy.name.clone()).collect::<Vec<_>>())
    };
    assert_eq!(names(select(&two, Some("1"))), Ok(vec!["pr-1".to_owned()]));
    assert_eq!(names(select(&two, Some("#1"))), Ok(vec!["pr-1".to_owned()]));
    assert_eq!(names(select(&two, Some("sha-abc"))), Ok(vec!["sha-abc".to_owned()]));
    assert_eq!(names(select(&two, Some("all"))).map(|all| all.len()), Ok(2));
    // Two copies and none named: which one is the person's to say.
    assert!(select(&two, None).unwrap_err().contains("pr-1, sha-abc"));
    assert!(select(&two, Some("9")).unwrap_err().contains("9"));
    let one = [copy("pr-7", false)];
    assert_eq!(names(select(&one, None)), Ok(vec!["pr-7".to_owned()]));
    assert!(select(&[], Some("all")).is_err());
}

#[test]
fn copies_list_text_says_what_each_is_and_the_next_commands() {
    let text = list_text(&[copy("pr-71655", true), copy("sha-abc", false)]);
    assert!(text.contains("PR #71655"), "{text}");
    assert!(text.contains("cmux try open 71655"), "{text}");
    assert!(text.contains("cmux try stop 71655"), "{text}");
    let messages = super::super::messages();
    assert!(
        text.contains(messages.copy_state_running) && text.contains(messages.copy_state_stopped)
    );
    let empty = list_text(&[]);
    assert!(empty.contains("cmux try 12345") && empty.contains("/try 12345"), "{empty}");
    let json = json_of(&[copy("pr-1", true)]);
    assert_eq!(json["copies"][0]["name"], "pr-1");
    assert_eq!(json["copies"][0]["running"], true);
}

#[test]
fn copies_age_reads_in_minutes_hours_days() {
    assert_eq!(age_words(10), "1 min");
    assert_eq!(age_words(600), "10 min");
    assert_eq!(age_words(3 * 3600), "3 h");
    assert_eq!(age_words(2 * 86_400), "2 d");
}

/// Leo, 2026-12-01, on "No build of dfacd06e6751 ... `cmux app try` never builds here": a change that
/// needs a real build is requested on CI with the person's gh login (reload-build, release and publish:
/// cmux-tui/<sha>/mac-app.json), and the printed gh line stays only as the last fallback.
#[test]
fn copies_build_request_is_one_reload_build_dispatch_for_the_commit() {
    let commit = "dfacd06e6751aaaabbbbccccddddeeeeffff0000";
    let argv = build_request_argv(commit);
    assert_eq!(&argv[..3], ["workflow", "run", "reload-build.yml"]);
    let joined = argv.join(" ");
    for part in [
        "-R manaflow-ai/cmux",
        "--ref feat-cmux-next",
        "-f tag=try-dfacd06e6751",
        &format!("-f ref={commit}"),
        "-f release=true",
        "-f publish=true",
    ] {
        assert!(joined.contains(part), "{joined} lacks {part}");
    }
    assert!(build_request_line(commit).starts_with("gh workflow run reload-build.yml "));
}

#[test]
fn copies_managed_checkout_lives_in_the_caches_folder() {
    assert_eq!(
        managed_dir(Path::new("/Users/p")),
        PathBuf::from("/Users/p/Library/Caches/cmux-next/app-try/repo")
    );
    assert_eq!(
        side_root(Some(Path::new("/Users/p")))
            .filter(|_| std::env::var_os("CMUX_SIDE_ROOT").is_none()),
        std::env::var_os("CMUX_SIDE_ROOT")
            .is_none()
            .then(|| PathBuf::from("/Users/p/Library/Application Support/cmux-side"))
    );
}

mod moved_from_try_cmd {
    use std::path::Path;

    use serde_json::json;

    use super::super::super::{Command, Plan, copy, parse, resolve::Spec};
    use super::super::share_line;

    const COMMIT: &str = "0123456789abcdef0123456789abcdef01234567";

    fn words(list: &[&str]) -> Vec<String> {
        list.iter().map(|word| (*word).to_owned()).collect()
    }

    /// Leo, 2026-12-01: "this could all probably made more ergonomic". `cmux try` alone lists the copies;
    /// `stop`, `open` and `--share` take a PR number, a copy's name or `all`.
    #[test]
    fn app_try_parse_reads_list_stop_open_and_share() {
        assert_eq!(parse(&[]).unwrap(), Command::List);
        assert_eq!(parse(&words(&["list"])).unwrap(), Command::List);
        assert_eq!(parse(&words(&["stop"])).unwrap(), Command::Stop { which: None });
        assert_eq!(
            parse(&words(&["stop", "71655"])).unwrap(),
            Command::Stop { which: Some("71655".into()) }
        );
        assert_eq!(
            parse(&words(&["stop", "all"])).unwrap(),
            Command::Stop { which: Some("all".into()) }
        );
        assert_eq!(
            parse(&words(&["open", "pr-7"])).unwrap(),
            Command::Open { which: Some("pr-7".into()) }
        );
        assert_eq!(
            parse(&words(&["71655", "--share"])).unwrap(),
            Command::Share { target: "71655".into() }
        );
        assert_eq!(
            parse(&words(&["--share", "https://github.com/manaflow-ai/cmux/pull/71655"])).unwrap(),
            Command::Share { target: "https://github.com/manaflow-ai/cmux/pull/71655".into() }
        );
        assert!(parse(&words(&["--share"])).is_err());
        assert!(parse(&words(&["a..b", "--share"])).is_err());
        // The other forms are as they were.
        assert_eq!(parse(&words(&["undo"])).unwrap(), Command::Undo { dry_run: false });
        assert_eq!(parse(&words(&["status"])).unwrap(), Command::Status);
    }

    #[test]
    fn app_try_share_line_needs_no_checkout_on_the_other_side() {
        assert_eq!(share_line("#71655").as_deref(), Some("cmux try 71655"));
        assert_eq!(
            share_line("https://github.com/manaflow-ai/cmux/pull/71655").as_deref(),
            Some("cmux try 71655")
        );
        assert_eq!(share_line(COMMIT).as_deref(), Some(format!("cmux try {COMMIT}").as_str()));
        assert_eq!(share_line("lane/x").as_deref(), Some("cmux try lane/x"));
        assert_eq!(share_line("a..b"), None);
    }

    /// Leo's second report, 2026-12-01: a full sha with no live build answered "No build of dfacd06e6751
    /// this app can take ... never builds here". A branch or commit with no build goes into a copy, as a PR does.
    #[test]
    fn app_try_a_commit_or_branch_with_no_build_goes_into_a_copy() {
        let none = Plan::None { why: vec!["no live build".into()] };
        assert_eq!(
            super::super::super::commit_copy(&Spec::Commit(COMMIT.into()), &none, COMMIT)
                .as_deref(),
            Some(COMMIT)
        );
        assert_eq!(
            super::super::super::commit_copy(&Spec::Branch("lane/x".into()), &none, COMMIT)
                .as_deref(),
            Some(COMMIT)
        );
        // A PR keeps its own copy (pr-N); a plan with a build takes the build.
        assert_eq!(super::super::super::commit_copy(&Spec::Pull(5), &none, COMMIT), None);
        assert_eq!(
            super::super::super::commit_copy(
                &Spec::Commit(COMMIT.into()),
                &Plan::Have { build: json!({}) },
                COMMIT
            ),
            None
        );
        let job = copy::Job::commit(COMMIT, Path::new("/cache/repo"));
        assert_eq!(job.side, format!("sha-{}", &COMMIT[..12]));
        assert_eq!(job.source, std::ffi::OsString::from(format!("sha:{COMMIT}")));
    }
}
