//! Slice 2: collated `gh` reads (`collate/gh.rs`).

use super::*;

fn words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

fn api(args: &str) -> Intent {
    classify_gh(&words(args), Path::new("/"), "/bin/gh", "git", "id-a", false)
}

#[test]
fn a_plain_api_get_is_revalidated() {
    assert!(matches!(api("api repos/o/r/pulls/1"), Intent::GhRead { revalidate: true, .. }));
    assert!(matches!(api("api -X GET repos/o/r"), Intent::GhRead { revalidate: true, .. }));
    assert!(matches!(api("api --method=get repos/o/r"), Intent::GhRead { revalidate: true, .. }));
    assert!(matches!(
        api("api -H Accept:application/vnd.github.raw repos/o/r/contents/x"),
        Intent::GhRead { revalidate: true, .. }
    ));
}

#[test]
fn a_filtered_or_paged_api_get_is_shared_but_not_revalidated() {
    for a in [
        "api --jq .x repos/o/r",
        "api repos/o/r -q .x",
        "api --paginate repos/o/r/pulls",
        "api -i repos/o/r",
    ] {
        assert!(matches!(api(a), Intent::GhRead { revalidate: false, .. }), "{a}");
    }
    // The caller's own conditional request stays theirs.
    assert!(matches!(
        api("api -H If-None-Match:\"x\" repos/o/r"),
        Intent::GhRead { revalidate: false, .. }
    ));
}

#[test]
fn anything_that_writes_or_is_not_a_plain_read_runs_as_asked() {
    for a in [
        "api -X POST repos/o/r/issues",
        "api -XPATCH repos/o/r",
        "api repos/o/r/issues -f title=x",
        "api repos/o/r/issues -F n=1",
        "api --input body.json repos/o/r",
        "api graphql -f query=x",
        "api --verbose repos/o/r",
        "api",
        "api a b",
        "pr create --title x",
        "pr merge 1",
        "pr view 1 --web",
        "pr checks 1 --watch",
        "auth token",
        "",
    ] {
        assert_eq!(api(a), Intent::Pass, "{a}");
    }
}

#[test]
fn a_terminal_gets_ghs_own_output() {
    let i = classify_gh(&words("api repos/o/r"), Path::new("/"), "/bin/gh", "git", "id", true);
    assert_eq!(i, Intent::Pass);
}

#[test]
fn group_reads_are_shared_in_flight_only() {
    for a in [
        "pr view 12 --json state",
        "pr list -R o/r",
        "run view 9 --log",
        "issue view 3",
        "pr checks 4",
        "pr diff 5",
    ] {
        assert!(matches!(api(a), Intent::GhRead { revalidate: false, .. }), "{a}");
    }
}

#[test]
fn identity_gh_and_repository_are_in_the_key() {
    let key = |gh: &str, id: &str, cwd: &Path| match classify_gh(
        &words("api repos/o/r"),
        cwd,
        gh,
        "git",
        id,
        false,
    ) {
        Intent::GhRead { key, .. } => key,
        other => panic!("{other:?}"),
    };
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let k = key("/bin/gh", "id-a", a.path());
    assert_eq!(k, key("/bin/gh", "id-a", a.path()));
    assert_ne!(k, key("/bin/gh", "id-b", a.path()), "another identity");
    assert_ne!(k, key("/other/gh", "id-a", a.path()), "another gh");
    assert_ne!(k, key("/bin/gh", "id-a", b.path()), "another repository");
    assert!(!k.contains("token"), "the identity is a hash");
}

#[test]
fn an_included_response_splits_into_status_etag_and_body() {
    let out =
        b"HTTP/2.0 200 OK\nAccess-Control-Allow-Origin: *\r\nEtag: W/\"abc\"\r\n\r\n{\"a\":1}\n";
    let (status, etag, body) = split_included(out).unwrap();
    assert_eq!(status, 200);
    assert_eq!(etag.as_deref(), Some("W/\"abc\""));
    assert_eq!(body, b"{\"a\":1}\n");
    let (status, etag, body) = split_included(b"HTTP/2.0 304 Not Modified\r\n\r\n").unwrap();
    assert_eq!((status, etag, body), (304, None, &b""[..]));
    assert!(split_included(b"{\"a\":1}").is_none());
}

#[test]
fn truncated_included_responses_return_none_without_indexing() {
    for out in [
        &b""[..],
        &b"HTTP/"[..],
        &b"HTTP/2.0"[..],
        &b"HTTP/2.0 200 OK"[..],
        &b"HTTP/2.0 200 OK\nEtag: \"abc\"\n"[..],
    ] {
        assert!(split_included(out).is_none(), "{out:?}");
    }
}

#[test]
fn revalidating_args_go_right_after_api() {
    let a = revalidating_args(&words("api repos/o/r --jq .x"), Some("\"e\""));
    assert_eq!(a, vec!["api", "-i", "-H", "If-None-Match: \"e\"", "repos/o/r", "--jq", ".x"]);
    assert_eq!(revalidating_args(&words("api x"), None), vec!["api", "-i", "x"]);
}

#[cfg(unix)]
fn fake_gh(dir: &Path, sleep_s: &str) -> (PathBuf, PathBuf) {
    use std::os::unix::fs::PermissionsExt;
    let count = dir.join("count");
    let gh = dir.join("gh");
    let script = format!(
        "#!/bin/sh\n\
         echo x >> '{count}'\n\
         sleep {sleep_s}\n\
         inm=; inc=\n\
         for a in \"$@\"; do case $a in \"If-None-Match: \"*) inm=${{a#If-None-Match: }};; -i) inc=1;; esac; done\n\
         if [ -n \"$inc\" ]; then\n\
         \x20 if [ \"$inm\" = '\"v1\"' ]; then printf 'HTTP/2.0 304 Not Modified\\r\\nEtag: \"v1\"\\r\\n\\r\\n'; echo 'gh: HTTP 304' >&2; exit 1; fi\n\
         \x20 printf 'HTTP/2.0 200 OK\\r\\nEtag: \"v1\"\\r\\n\\r\\n'\n\
         fi\n\
         printf '{{\"n\":1}}'\n",
        count = count.display()
    );
    std::fs::write(&gh, script).unwrap();
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
    (gh, count)
}

#[cfg(unix)]
fn ledger(dir: &Path) -> Vec<Value> {
    std::fs::read_to_string(dir.join("ledger.jsonl"))
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

#[cfg(unix)]
#[test]
fn a_repeated_api_get_is_answered_by_a_304_with_the_kept_body() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path();
    let (gh, count) = fake_gh(d, "0");
    let gh = gh.to_string_lossy().into_owned();
    let path = std::env::var("PATH").unwrap_or_default();
    for _ in 0..3 {
        let exit = gh_read(d, &gh, &words("api repos/o/r"), d, &path, "key", true);
        assert_eq!(exit, 0, "a 304 is the kept answer's exit, not gh's");
    }
    assert_eq!(
        std::fs::read_to_string(&count).unwrap().lines().count(),
        3,
        "GitHub is asked each time"
    );
    let kept: Kept = serde_json::from_slice(
        &std::fs::read(d.join(format!("gh-{}.json", &crate::sha256::sha256_hex(b"key")[..32])))
            .unwrap(),
    )
    .unwrap();
    assert_eq!(kept.stdout, "{\"n\":1}", "the headers -i added are taken off");
    assert_eq!(kept.etag.as_deref(), Some("\"v1\""));
    let stats = stats_of(&ledger(d), 0);
    assert_eq!(stats["gh:api"]["requested"], 3);
    assert_eq!(stats["gh:api"]["revalidated"], 2, "{stats}");
}

#[cfg(unix)]
#[test]
fn ten_identical_gh_reads_in_flight_run_once() {
    let dir = tempfile::tempdir().unwrap();
    let d = dir.path().to_path_buf();
    let (gh, count) = fake_gh(&d, "0.4");
    let gh = gh.to_string_lossy().into_owned();
    let path = std::env::var("PATH").unwrap_or_default();
    let ready = std::sync::Arc::new(std::sync::Barrier::new(10));
    let handles: Vec<_> = (0..10)
        .map(|_| {
            let (d, gh, path, ready) = (d.clone(), gh.clone(), path.clone(), ready.clone());
            std::thread::spawn(move || {
                ready.wait();
                gh_read(&d, &gh, &words("pr view 1"), &d, &path, "k2", false)
            })
        })
        .collect();
    for h in handles {
        assert_eq!(h.join().unwrap(), 0);
    }
    // With no TTL, a caller that asks after the run began must run again (it may not get an
    // answer older than its call), so a thread the scheduler starts late can add one run.
    let runs = std::fs::read_to_string(&count).unwrap().lines().count();
    assert!(runs <= 2, "10 identical reads ran {runs} times");
    let stats = stats_of(&ledger(&d), 0);
    assert_eq!(stats["gh:read"]["requested"], 10);
    assert_eq!(stats["gh:read"]["executed"], runs as u64);
}

#[cfg(unix)]
#[test]
fn the_gh_shim_starts_acpmux_only_for_reads() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let shims = dir.path().join("shims");
    let bin_dir = dir.path().join("bin");
    std::fs::create_dir_all(&bin_dir).unwrap();
    let fake = |name: &str, body: &str| {
        let p = bin_dir.join(name);
        std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        p
    };
    let acpmux = fake("acpmux", "echo acpmux \"$@\"");
    fake("gh", "echo gh \"$@\"");
    install(&shims, &acpmux).unwrap();
    let run = |args: &[&str]| {
        let out = std::process::Command::new(shims.join("gh"))
            .args(args)
            .env("PATH", format!("{}:{}:/usr/bin:/bin", shims.display(), bin_dir.display()))
            .env_remove(DONE_ENV)
            .env_remove(KILL_ENV)
            .output()
            .unwrap();
        String::from_utf8(out.stdout).unwrap()
    };
    assert_eq!(run(&["api", "x"]), "acpmux run-vm --shim collate-gh -- api x\n");
    assert_eq!(run(&["pr", "view", "1"]), "acpmux run-vm --shim collate-gh -- pr view 1\n");
    assert_eq!(run(&["pr", "create"]), "gh pr create\n");
    assert_eq!(run(&["auth", "status"]), "gh auth status\n");
    assert_eq!(run(&[]), "gh\n");
}
