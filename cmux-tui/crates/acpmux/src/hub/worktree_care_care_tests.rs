use super::*;

#[test]
fn care_passes_come_sooner_as_the_disk_fills() {
    use cmux_worktree_care::budget::spacing_ms;
    assert!(spacing_ms(0.5) > spacing_ms(0.75));
    assert!(spacing_ms(0.75) > spacing_ms(0.85));
    assert!(spacing_ms(0.85) > spacing_ms(0.95));
    assert_eq!(spacing_ms(0.95), 3 * 60_000);
}

#[test]
fn care_one_pass_at_a_time_and_the_flag_clears_on_unwind() {
    let flag = AtomicBool::new(false);
    let held = Running::claim(&flag).expect("free");
    assert!(Running::claim(&flag).is_none());
    drop(held);
    let caught = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _held = Running::claim(&flag).expect("free again");
        panic!("a pass panics");
    }));
    assert!(caught.is_err());
    assert!(Running::claim(&flag).is_some(), "the panic cleared it");
}

/// hq#13316: the journal had only the pass's total for 14 removed
/// checkouts. Each removal is its own line, from the report as
/// `care_run` serializes it; what stays, is trimmed or failed to go
/// has none.
#[test]
fn care_each_removed_worktree_is_one_log_line_with_its_reason_idle_age_and_archive() {
    use cmux_worktree_care::pass::{Item, Outcome, Report};
    use cmux_worktree_care::{Action, Pressure, Verdict};
    let item = |path: &str, action, reason: &str, outcome| Item {
        path: path.into(),
        repository: "/m/cmux.git".into(),
        branch: None,
        verdict: Verdict { action, reason: reason.into(), idle_ms: Some(25 * 60 * MINUTE_MS) },
        facts: None,
        bytes: None,
        outcome,
    };
    let done = |archive: &str| {
        Some(Outcome { ok: true, freed: 1_359_519_744, archive: Some(archive.into()), error: None })
    };
    let report = Report {
        disk: None,
        pressure: Pressure::High,
        applied: true,
        items: vec![
            item(
                "/c/lane--a",
                Action::Reclaim,
                "everything pushed; idle 25 h",
                done("1794973645972-lane--a"),
            ),
            item("/c/lane--b", Action::Keep, "owner session loop is open", None),
            item("/c/lane--c", Action::Trim, "idle 25 h", done("unused")),
            item(
                "/c/lane--d",
                Action::Archive,
                "1 unpushed commits; idle 25 h",
                Some(Outcome {
                    ok: false,
                    freed: 0,
                    archive: None,
                    error: Some("it changed since the scan".into()),
                }),
            ),
        ],
        freed: 1_359_519_744,
        reclaimable: 0,
        errors: Vec::new(),
        expired: Vec::new(),
    };
    assert_eq!(
        removals(&serde_json::to_value(&report).unwrap()),
        vec![
            "worktree removed: /c/lane--a (reclaim: everything pushed; idle 25 h); idle 25 h; \
                 archive 1794973645972-lane--a; freed 1359519744 bytes"
                .to_string()
        ]
    );
}

/// cmux#85944: the daemon marks the pass its worker starts as automatic, so that pass keeps a
/// finished worktree made by hand and takes the one cmux made; Clean up now would take both.
#[cfg(unix)]
#[test]
fn care_the_daemons_own_pass_keeps_a_worktree_made_by_hand() {
    in_scratch_home(
        "care_the_daemons_own_pass_keeps_a_worktree_made_by_hand",
        automatic_pass_in_scratch_home(),
    );
}

/// cmux#85944 across an update: 2.0.0's own passes took every finished worktree, whoever made
/// it, and left their archives, last report, memos and unfinished stamp in the store. A daemon
/// that starts on those files keeps the worktrees put back, and the ones made since.
#[cfg(unix)]
#[test]
fn care_the_daemons_own_pass_keeps_worktrees_made_by_hand_after_an_update() {
    in_scratch_home(
        "care_the_daemons_own_pass_keeps_worktrees_made_by_hand_after_an_update",
        automatic_pass_on_the_files_of_2_0_0(),
    );
}

/// Runs `scenario` in a process of its own (the test `name` again) on a scratch `$HOME`, with
/// every family but the worktrees off (they would act on this machine's `/tmp`, images and
/// caches).
#[cfg(unix)]
fn in_scratch_home(name: &str, scenario: impl std::future::Future<Output = ()>) {
    const CHILD: &str = "ACPMUX_CARE_AUTOMATIC_TEST";
    if std::env::var_os(CHILD).is_some() {
        tokio::runtime::Runtime::new().unwrap().block_on(scenario);
        return;
    }
    let root = std::env::temp_dir().join(format!("acpmux-care-auto-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(root.join(".acpmux")).unwrap();
    let root = std::fs::canonicalize(root).unwrap();
    let families: serde_json::Map<String, Value> = cmux_worktree_care::caches::family_names()
        .into_iter()
        .map(|name| (name.to_string(), json!(false)))
        .collect();
    let settings = root.join("settings.json");
    std::fs::write(&settings, json!({"care": {"families": families}}).to_string()).unwrap();
    let module = module_path!().split_once("::").unwrap().1;
    let name = format!("{module}::{name}");
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args([name.as_str(), "--exact", "--nocapture", "--test-threads=1"])
        .env(CHILD, "1")
        .env("HOME", &root)
        .env("ACPMUX_TEST_ACCOUNT_HOME", &root)
        .env("ACPMUX_HOME", root.join(".acpmux"))
        .env(crate::user_settings::CONFIG_OVERRIDE, &settings)
        .env_remove("CMUX_NEXT_CHIEF_ROOT")
        .env_remove("CLAUDE_CONFIG_DIR")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let _ = std::fs::remove_dir_all(&root);
    assert!(
        out.status.success() && stdout.contains("1 passed"),
        "{stdout}\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

/// The scratch home, checked before anything runs: it is not the account's, and no family but
/// the worktrees may act.
#[cfg(unix)]
fn scratch_home() -> PathBuf {
    let home = dirs::home_dir().unwrap();
    assert!(home.starts_with(std::fs::canonicalize(std::env::temp_dir()).unwrap()), "{home:?}");
    let off = crate::care_machine::families_off();
    for name in cmux_worktree_care::caches::family_names() {
        assert!(off.iter().any(|f| f == name), "{name} is on");
    }
    home
}

/// How old everything in a scratch repository is made to look.
#[cfg(unix)]
const MONTH: Duration = Duration::from_secs(30 * 24 * 3600);

/// git in `dir`, a month ago.
#[cfg(unix)]
fn git_a_month_ago(dir: &std::path::Path, args: &[&str]) {
    let date = format!("@{} +0000", now_ms() / 1000 - MONTH.as_secs());
    let out = std::process::Command::new("git")
        .args(["-c", "maintenance.auto=false", "-c", "gc.auto=0", "-c", "user.name=t"])
        .args(["-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
        .args(args)
        .current_dir(dir)
        .env("GIT_COMMITTER_DATE", &date)
        .env("GIT_AUTHOR_DATE", &date)
        .output()
        .unwrap();
    assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
}

/// Every file under `roots`, last written a month ago.
#[cfg(unix)]
fn age_a_month(roots: &[&PathBuf]) {
    let then = std::time::SystemTime::now() - MONTH;
    let mut stack: Vec<PathBuf> = roots.iter().map(|p| p.to_path_buf()).collect();
    while let Some(path) = stack.pop() {
        if path.is_dir() {
            stack.extend(std::fs::read_dir(&path).unwrap().map(|e| e.unwrap().path()));
        }
        std::fs::File::open(&path).unwrap().set_modified(then).unwrap();
    }
}

#[cfg(unix)]
fn care_hub(home: &std::path::Path) -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, &home.join("st")).unwrap())
}

/// The verdict a pass's report has for the worktree at `path`.
#[cfg(unix)]
fn action(report: &Value, path: &std::path::Path) -> String {
    let items = report["items"].as_array().unwrap();
    let item = items.iter().find(|i| i["path"] == json!(path)).expect("listed");
    item["verdict"]["action"].as_str().unwrap().to_owned()
}

/// The report of the worker's own pass. A busy host holds it back: looked at again, as the
/// worker's tick does.
#[cfg(unix)]
async fn automatic_pass(hub: &Arc<Hub>, last: &Value) -> Value {
    for _ in 0..100 {
        hub.care_if_due("tick").await;
        let report = hub.care_last_report().unwrap();
        if report["applied"] == json!(true) && report != *last {
            return report;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("no automatic pass ran: {:?}", hub.care_last_report());
}

#[cfg(unix)]
async fn automatic_pass_in_scratch_home() {
    let home = scratch_home();
    let app = home.join("Projects/app");
    std::fs::create_dir_all(&app).unwrap();
    let git = |args: &[&str]| git_a_month_ago(&app, args);
    git(&["init", "-q", "-b", "main"]);
    git(&["commit", "-q", "--allow-empty", "-m", "one"]);
    let by_hand = home.join("Projects/app-wt");
    let by_cmux = home.join(".cmux/worktrees/app/lane");
    git(&["worktree", "add", "-q", "-b", "topic", by_hand.to_str().unwrap()]);
    git(&["worktree", "add", "-q", "-b", "cmux/lane", by_cmux.to_str().unwrap()]);
    age_a_month(&[&app, &by_hand, &by_cmux]);

    let hub = care_hub(&home);
    let asked = hub.care_pass(false, Vec::new()).await.unwrap();
    assert_ne!(action(&asked, &by_hand), "keep", "{asked}");
    assert_ne!(action(&asked, &by_cmux), "keep", "{asked}");

    let report = automatic_pass(&hub, &asked).await;
    assert_eq!(action(&report, &by_hand), "keep", "{report}");
    assert_ne!(action(&report, &by_cmux), "keep", "{report}");
    assert!(by_hand.join(".git").exists(), "{report}");
    assert!(!by_cmux.exists(), "{report}");
    hub.shutdown_all().await;
}

/// The pass of 2.0.0 is a pass over every worktree, which only a person's Clean up now is
/// today; the store's files have the same form in both.
#[cfg(unix)]
async fn automatic_pass_on_the_files_of_2_0_0() {
    let home = scratch_home();
    let app = home.join("Projects/app");
    std::fs::create_dir_all(&app).unwrap();
    let git = |args: &[&str]| git_a_month_ago(&app, args);
    git(&["init", "-q", "-b", "main"]);
    std::fs::write(app.join("README.md"), "app\n").unwrap();
    git(&["add", "README.md"]);
    git(&["commit", "-q", "-m", "one"]);
    let add = |path: PathBuf, branch: &str| {
        git(&["worktree", "add", "-q", "-b", branch, path.to_str().unwrap()]);
        path
    };
    let put_back = add(home.join("Projects/app-wt"), "topic");
    let claudes = add(app.join(".claude/worktrees/fix"), "worktree-fix");
    let unpushed = add(home.join("Projects/app-wip"), "wip");
    git_a_month_ago(&unpushed, &["commit", "-q", "--allow-empty", "-m", "only here"]);
    let made_again = add(home.join("Projects/app-again"), "again");
    // One made in cmux's folder, so the pass after the update is seen to act.
    let by_cmux = home.join(".cmux/worktrees/app/lane");
    let theirs = [&put_back, &claudes, &unpushed, &made_again];
    age_a_month(&[&app, &put_back, &unpushed, &made_again]);

    let hub = care_hub(&home);
    let old = hub.care_pass(true, Vec::new()).await.unwrap();
    for path in theirs {
        assert!(!path.exists(), "2.0.0 took {}: {old}", path.display());
    }
    for path in [&put_back, &claudes, &unpushed] {
        hub.care_restore(path.to_str().unwrap().into(), None).await.unwrap();
    }
    git(&["worktree", "add", "-q", made_again.to_str().unwrap(), "again"]);
    add(by_cmux.clone(), "cmux/lane");
    age_a_month(&[&app, &put_back, &unpushed, &made_again, &by_cmux]);
    // The daemon was ended in a pass, as the report in the issue has it.
    let store = home.join(".cmux/worktree-archive");
    let started = now_ms() - 24 * 3600 * 1000;
    let stamp = json!({"startedMs": started, "finishedMs": null, "freed": null});
    std::fs::write(store.join(".pass-stamp"), stamp.to_string()).unwrap();
    // The updated daemon is a new process: only the files say when a pass last ran.
    CARE.last_started_ms.store(0, Ordering::Relaxed);
    for left in [".care-last-pass", ".pass-stamp"] {
        assert!(store.join(left).is_file(), "no {left}");
    }

    let report = automatic_pass(&hub, &old).await;
    for path in theirs {
        assert_eq!(action(&report, path), "keep", "{}: {report}", path.display());
        assert!(path.join(".git").exists(), "{} was removed: {report}", path.display());
    }
    assert!(!by_cmux.exists(), "the pass acted on nothing: {report}");
    hub.shutdown_all().await;
}

/// #54378: a care pass that panicked ended the daemon's one cleanup worker for good. The
/// supervised worker starts again and takes a next wake (a second armed panic holds it there,
/// so the test runs no real pass over this machine's worktrees).
#[tokio::test]
async fn a_care_pass_that_panics_starts_the_worker_again() {
    let root = std::env::temp_dir().join(format!("acpmux-care-{}", uuid::Uuid::now_v7()));
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    crate::supervise::arm_panic("worktree care", "startup");
    crate::supervise::arm_panic("worktree care", "startup");
    let worker = hub.care_worker();
    // Each pass counts once per arming. The wake and its reason are process-wide, so a test
    // running beside this one may take the wake or change its reason: it is sent again until
    // the pass after the panic counts.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    let mut again = false;
    while !again && std::time::Instant::now() < deadline {
        again = crate::supervise::passed(
            "worktree care",
            "startup",
            4,
            std::time::Duration::from_millis(200),
        )
        .await;
        if !again {
            *CARE.why.lock().unwrap_or_else(|e| e.into_inner()) = "startup";
            CARE.wake.notify_one();
        }
    }
    worker.abort();
    assert!(again, "the worker never ran again after its pass panicked");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
