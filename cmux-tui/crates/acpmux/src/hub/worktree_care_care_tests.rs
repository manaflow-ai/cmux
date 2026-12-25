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
    in_own_scratch_home(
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
    in_own_scratch_home(
        "care_the_daemons_own_pass_keeps_worktrees_made_by_hand_after_an_update",
        automatic_pass_on_the_files_of_2_0_0(),
    );
}

/// Runs `scenario` in a process of its own (the test `name` again) on a scratch `$HOME`, with
/// every family but the worktrees off (they would act on this machine's `/tmp`, images and
/// caches).
#[cfg(unix)]
fn in_own_scratch_home(name: &str, scenario: impl std::future::Future<Output = ()>) {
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

/// The daemon's own first pass (`care_if_due`) in a process of its own on a scratch `$HOME` with
/// `settings`: runs the test `name` again with `child` set to `expected`. Every family but `on` is
/// switched off (they would act on this machine's `/tmp`, images and caches).
#[cfg(unix)]
fn in_scratch_home(
    name: &str,
    child: &str,
    on: &[&str],
    (case, worktrees, own, expected): (&str, Value, Value, &str),
) {
    let root = std::env::temp_dir().join(format!("acpmux-care-own-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(root.join(".acpmux")).unwrap();
    let root = std::fs::canonicalize(root).unwrap();
    let mut families: serde_json::Map<String, Value> = cmux_worktree_care::caches::family_names()
        .into_iter()
        .filter(|name| !on.contains(name))
        .map(|name| (name.to_string(), json!(false)))
        .collect();
    families.extend(own.as_object().unwrap().clone());
    let settings = root.join("settings.json");
    let doc = json!({"worktrees": worktrees, "care": {"families": families}});
    std::fs::write(&settings, doc.to_string()).unwrap();
    let module = module_path!().split_once("::").unwrap().1;
    let name = format!("{module}::{name}");
    let out = std::process::Command::new(std::env::current_exe().unwrap())
        .args([name.as_str(), "--exact", "--nocapture", "--test-threads=1"])
        .env(child, expected)
        .env("HOME", &root)
        .env("ACPMUX_TEST_ACCOUNT_HOME", &root)
        .env("ACPMUX_HOME", root.join(".acpmux"))
        .env(crate::user_settings::CONFIG_OVERRIDE, &settings)
        .env_remove("CMUX_NEXT_CHIEF_ROOT")
        .env_remove("CLAUDE_CONFIG_DIR")
        .env_remove("CMUX_CARE_TRANSCRIPT_DAYS")
        .env_remove("CMUX_CARE_IMAGE_DAYS")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let _ = std::fs::remove_dir_all(&root);
    assert!(
        out.status.success() && stdout.contains("1 passed"),
        "{case}: {stdout}\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

/// Before anything runs: this home is the scratch one and no family but `on` may act.
#[cfg(unix)]
fn scratch_home_with_only(on: &[&str]) -> std::path::PathBuf {
    let home = dirs::home_dir().unwrap();
    assert!(home.starts_with(std::fs::canonicalize(std::env::temp_dir()).unwrap()), "{home:?}");
    let off = crate::care_machine::families_off();
    for name in cmux_worktree_care::caches::family_names() {
        assert!(on.contains(&name) || off.iter().any(|f| f == name), "{name} is on");
    }
    home
}

#[cfg(unix)]
async fn first_automatic_pass(home: &std::path::Path) -> Value {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &home.join("st")).unwrap());
    // A busy host holds the pass back: looked at again, as the worker's tick does.
    let mut report = Value::Null;
    for _ in 0..100 {
        hub.care_if_due("tick").await;
        report = hub.care_last_report().unwrap_or(Value::Null);
        if report["applied"] == json!(true) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert_eq!(report["applied"], json!(true), "no automatic pass ran: {report}");
    hub.shutdown_all().await;
    report
}

/// The settings a family of the person's own data is tried with: its switch is `key`.
#[cfg(unix)]
fn opt_in_cases(key: &str, families: [&str; 2]) -> Vec<(&'static str, Value, Value, &'static str)> {
    let [a, b] = families;
    vec![
        ("default", json!({}), json!({}), "stay"),
        ("caches-on", json!({"cleanBuildCaches": true}), json!({}), "stay"),
        ("off", json!({key: false}), json!({}), "stay"),
        ("on", json!({key: true}), json!({}), "go"),
        ("on-caches-off", json!({key: true, "cleanBuildCaches": false}), json!({}), "go"),
        ("families-on", json!({}), json!({a: true, b: true}), "go"),
    ]
}

/// Old Claude and Codex transcripts stay unless the person asked for them to go.
#[cfg(unix)]
#[test]
fn care_old_transcripts_stay_unless_turned_on() {
    use cmux_worktree_care::transcripts::FAMILIES;
    const CHILD: &str = "ACPMUX_CARE_TRANSCRIPTS_TEST";
    if let Ok(expected) = std::env::var(CHILD) {
        tokio::runtime::Runtime::new()
            .unwrap()
            .block_on(automatic_pass_over_transcripts(expected == "go"));
        return;
    }
    for case in opt_in_cases("cleanOldTranscripts", FAMILIES) {
        in_scratch_home("care_old_transcripts_stay_unless_turned_on", CHILD, &FAMILIES, case);
    }
}

#[cfg(unix)]
async fn automatic_pass_over_transcripts(go: bool) {
    use cmux_worktree_care::transcripts::FAMILIES;
    let home = scratch_home_with_only(&FAMILIES);

    let write = |rel: &str, days: u64| {
        let path = home.join(rel);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, format!("{{\"at\":\"{rel}\"}}\n").repeat(50)).unwrap();
        let then = std::time::SystemTime::now() - Duration::from_secs(days * 24 * 3600);
        std::fs::File::options().write(true).open(&path).unwrap().set_modified(then).unwrap();
        path
    };
    let claude = ".claude/projects/-w-app/aaaa.jsonl";
    let codex = ".codex/sessions/2026/01/02/rollout-bbbb.jsonl";
    let old = [write(claude, 200), write(codex, 200)];
    let recent = write(".claude/projects/-w-app/cccc.jsonl", 5);

    let report = first_automatic_pass(&home).await;
    for path in &old {
        assert_eq!(path.exists(), !go, "{}: {report}", path.display());
    }
    assert!(recent.exists(), "{report}");
    let archive = home.join(".cmux/worktree-archive/transcripts");
    let copies = [
        archive.join("claude-transcripts/-w-app/aaaa.jsonl.gz"),
        archive.join("codex-transcripts/2026/01/02/rollout-bbbb.jsonl.gz"),
    ];
    for copy in &copies {
        assert_eq!(copy.exists(), go, "{}: {report}", copy.display());
    }
}

/// A person's own unused Tart and Lume machines stay unless they asked for them to go.
#[cfg(unix)]
#[test]
fn care_unused_vms_stay_unless_turned_on() {
    use cmux_worktree_care::vm_images::MACHINES;
    const CHILD: &str = "ACPMUX_CARE_VMS_TEST";
    if let Ok(expected) = std::env::var(CHILD) {
        tokio::runtime::Runtime::new().unwrap().block_on(automatic_pass_over_vms(expected == "go"));
        return;
    }
    // care looks here before the scratch home's stand-ins: a real program does not know them.
    let real = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].iter().any(|dir| {
        ["tart", "lume"].iter().any(|program| std::path::Path::new(dir).join(program).exists())
    });
    for case in opt_in_cases("cleanUnusedVMs", MACHINES) {
        if real && case.3 == "go" {
            eprintln!("{}: skipped, this machine has Tart or Lume", case.0);
            continue;
        }
        in_scratch_home("care_unused_vms_stay_unless_turned_on", CHILD, &MACHINES, case);
    }
}

#[cfg(unix)]
async fn automatic_pass_over_vms(go: bool) {
    use std::os::unix::fs::PermissionsExt;
    let home = scratch_home_with_only(&cmux_worktree_care::vm_images::MACHINES);
    let then = std::time::SystemTime::now() - Duration::from_secs(200 * 24 * 3600);
    let machines = [home.join(".tart/vms/mine"), home.join(".lume/mine")];
    for machine in &machines {
        std::fs::create_dir_all(machine).unwrap();
        for file in ["config.json", "disk.img"] {
            std::fs::write(machine.join(file), "{}").unwrap();
            let file = std::fs::File::options().write(true).open(machine.join(file)).unwrap();
            file.set_modified(then).unwrap();
        }
        std::fs::File::open(machine).unwrap().set_modified(then).unwrap();
    }
    let bin = home.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    for (program, list, folder) in [("tart", "list", ".tart/vms"), ("lume", "ls", ".lume")] {
        let script = format!(
            "#!/bin/sh\ncase \"$1\" in\n{list}) echo '[{{\"name\":\"mine\",\"source\":\"local\",\"state\":\"stopped\"}}]';;\n\
             delete) rm -rf \"$HOME/{folder}/$2\";;\nesac\n"
        );
        let path = bin.join(program);
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let report = first_automatic_pass(&home).await;
    for (machine, family) in machines.iter().zip(cmux_worktree_care::vm_images::MACHINES) {
        assert_eq!(machine.exists(), !go, "{}: {report}", machine.display());
        let copies = std::fs::read_dir(home.join(".cmux/worktree-archive/vms").join(family))
            .map_or(0, |copies| copies.count());
        assert_eq!(copies, usize::from(go), "{family}: {report}");
    }
}

/// With no settings file, or one that cannot be read, nobody asked: the person's own
/// transcripts and machines are off, and no other family changes.
#[test]
fn care_own_data_is_off_without_a_readable_settings_file() {
    use crate::user_settings::Settings;
    for settings in [Settings::Missing, Settings::Unreadable("broken".into())] {
        assert_eq!(
            crate::care_machine::families_off_in(&settings),
            ["tart-vms", "lume-vms", "claude-transcripts", "codex-transcripts"]
        );
    }
    let hand = |worktrees: Value| {
        let doc =
            json!({"worktrees": worktrees, "care": {"families": {"claude-transcripts": true}}});
        crate::care_machine::families_off_in(&Settings::Parsed(doc))
    };
    assert_eq!(hand(json!({})), ["tart-vms", "lume-vms", "codex-transcripts"]);
    // As before: a family turned on by hand does nothing while the caches switch is off.
    assert_eq!(hand(json!({"cleanBuildCaches": false})).len(), 4);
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

/// A chat a paired device started with no folder: its folder went with the temp dir at a reboot
/// and every later turn was refused `session.folder_missing`. It is made again, empty; a folder
/// of any other name is not.
#[cfg(unix)]
#[tokio::test]
async fn a_device_chats_gone_scratch_folder_is_made_again_before_its_turn() {
    // SAFETY: geteuid takes no arguments and has no caller preconditions.
    let uid = unsafe { libc::geteuid() };
    let root = std::env::temp_dir()
        .join(format!("acpmux-peer-scratch-{uid}-{}", uuid::Uuid::now_v7().simple()));
    let other = std::env::temp_dir().join(format!("acpmux-gone-{}", uuid::Uuid::now_v7()));
    for (cwd, comes_back) in [(root.join("chat"), true), (other.clone(), false)] {
        let meta: crate::store::SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "gone", "name": "gone", "harness": "fake",
            "cwd": cwd, "status": "idle", "createdAt": 1, "updatedAt": 1, "remoteOrigin": true,
        }))
        .unwrap();
        assert!(meta.remote_origin);
        let store = crate::store::MemoryStore::default();
        crate::store::Store::save(&store, &meta).unwrap();
        let hub = Hub::new(crate::config::Config::default(), Box::new(store));
        let session = hub.make_session(meta);
        assert_eq!(hub.folder_ready(&session).await.is_ok(), comes_back, "{}", cwd.display());
        assert_eq!(cwd.is_dir(), comes_back, "{}", cwd.display());
    }
    std::fs::remove_dir_all(&root).unwrap();
}
