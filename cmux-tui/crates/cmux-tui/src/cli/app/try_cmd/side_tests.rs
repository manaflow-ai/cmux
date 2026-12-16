use std::cell::RefCell;
use std::fs;
use std::path::Path;
use std::time::Duration;

use serde_json::json;

use super::{Action, EndTarget, ProcessEnv, end_entry, expiration_reason, list_sides, parse};

struct FakeProcesses {
    procs: RefCell<Vec<(i32, String)>>,
    termed: RefCell<Vec<i32>>,
    killed: RefCell<Vec<i32>>,
}

impl FakeProcesses {
    fn new(procs: Vec<(i32, String)>) -> Self {
        Self {
            procs: RefCell::new(procs),
            termed: RefCell::new(Vec::new()),
            killed: RefCell::new(Vec::new()),
        }
    }
}

impl ProcessEnv for FakeProcesses {
    fn list_processes(&self) -> Vec<(i32, String)> {
        self.procs.borrow().clone()
    }

    fn is_alive(&self, pid: i32) -> bool {
        self.procs.borrow().iter().any(|(p, _)| *p == pid)
    }

    fn send_term(&self, pid: i32) {
        self.termed.borrow_mut().push(pid);
        self.procs.borrow_mut().retain(|(p, _)| *p != pid);
    }

    fn send_kill(&self, pid: i32) {
        self.killed.borrow_mut().push(pid);
        self.procs.borrow_mut().retain(|(p, _)| *p != pid);
    }

    fn sleep(&self, _dur: Duration) {}
}

fn make_side(root: &Path, name: &str, pid: i32, state: serde_json::Value) -> std::path::PathBuf {
    let dir = root.join(name);
    let app = dir.join(format!("cmux {name}.app"));
    fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
    fs::write(dir.join(".side-instance"), format!("app={}\n", app.display())).unwrap();
    fs::write(dir.join("pid"), format!("{pid}\n")).unwrap();
    fs::write(dir.join("state.json"), serde_json::to_vec(&state).unwrap()).unwrap();
    app
}

#[test]
fn parses_ls_and_end_subcommands() {
    let words = |s: &[&str]| s.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>();
    assert_eq!(parse(&words(&["ls"])).unwrap().unwrap(), Action::List);
    assert_eq!(parse(&words(&["list"])).unwrap().unwrap(), Action::List);
    assert_eq!(
        parse(&words(&["end", "try-lane-foo"])).unwrap().unwrap(),
        Action::End { target: EndTarget::Name("try-lane-foo".to_owned()), keep: false }
    );
    assert_eq!(
        parse(&words(&["end", "--expired"])).unwrap().unwrap(),
        Action::End { target: EndTarget::Expired, keep: false }
    );
    assert_eq!(
        parse(&words(&["end", "--all", "--keep"])).unwrap().unwrap(),
        Action::End { target: EndTarget::All, keep: true }
    );
    assert!(parse(&words(&["end"])).unwrap().is_err());
    assert!(parse(&words(&["end", "../escape"])).unwrap().is_err());
}

#[test]
fn expiration_detects_ended_lane_closed_pr_exited_owner_and_idle_bound() {
    let dir = tempfile::tempdir().unwrap();
    let live_repo = dir.path().join("live-lane");
    fs::create_dir_all(&live_repo).unwrap();
    let missing_repo = dir.path().join("gone-lane");
    let procs = FakeProcesses::new(vec![(4242, "/bin/zsh".to_owned())]);
    let open_pr = |_: u64| Some("OPEN".to_owned());
    let merged_pr = |_: u64| Some("MERGED".to_owned());

    // Active within idle bound: not expired.
    assert_eq!(
        expiration_reason(
            Some(&format!("dir:{}", live_repo.display())),
            Some(&live_repo),
            Some(4242),
            10_000,
            7_200,
            11_000,
            &procs,
            &open_pr,
        ),
        None
    );

    // Lane worktree deleted: expired immediately.
    let why = expiration_reason(
        Some(&format!("dir:{}", missing_repo.display())),
        Some(&missing_repo),
        Some(4242),
        10_000,
        7_200,
        10_010,
        &procs,
        &open_pr,
    )
    .unwrap();
    assert!(why.contains("lane checkout ended"), "{why}");

    // PR merged: expired immediately.
    let why = expiration_reason(
        Some("pr:72151"),
        Some(&live_repo),
        None,
        10_000,
        7_200,
        10_010,
        &procs,
        &merged_pr,
    )
    .unwrap();
    assert!(why.contains("PR #72151 is merged"), "{why}");

    // Owner process exited: expired.
    let why = expiration_reason(
        Some(&format!("dir:{}", live_repo.display())),
        Some(&live_repo),
        Some(9999),
        10_000,
        7_200,
        10_010,
        &procs,
        &open_pr,
    )
    .unwrap();
    assert!(why.contains("owner process 9999 exited"), "{why}");

    // Idle past 2h bound: expired.
    let why = expiration_reason(
        Some(&format!("dir:{}", live_repo.display())),
        Some(&live_repo),
        Some(4242),
        10_000,
        7_200,
        10_000 + 7_200,
        &procs,
        &open_pr,
    )
    .unwrap();
    assert!(why.contains("idle for 2h0m"), "{why}");
}

#[test]
fn ls_and_end_reap_expired_side_tries_and_their_helper_processes_without_touching_active_ones() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("cmux-side");
    let live_repo = dir.path().join("live-lane");
    fs::create_dir_all(&live_repo).unwrap();
    let gone_repo = dir.path().join("ended-lane");

    let active_app = make_side(
        &root,
        "try-lane-active-111111",
        1001,
        json!({
            "try_source": format!("dir:{}", live_repo.display()),
            "try_repo": live_repo.to_string_lossy(),
            "started_at": 1_000_000_000u64,
            "last_activity_at": 1_000_000_000u64,
            "idle_ttl_s": 7_200,
        }),
    );
    let stale_app = make_side(
        &root,
        "try-lane-stale-222222",
        2001,
        json!({
            "try_source": format!("dir:{}", gone_repo.display()),
            "try_repo": gone_repo.to_string_lossy(),
            "started_at": 1_000_000_000u64,
            "last_activity_at": 1_000_000_000u64,
            "idle_ttl_s": 7_200,
        }),
    );

    let procs = FakeProcesses::new(vec![
        (1001, format!("{}/Contents/MacOS/cmux", active_app.display())),
        (2001, format!("{}/Contents/MacOS/cmux", stale_app.display())),
        (2002, format!("{}/Contents/Resources/bin/cmux", stale_app.display())),
        (2003, format!("{}/Contents/Helpers/cmux-helper", stale_app.display())),
        (9001, "/Applications/cmux NIGHTLY.app/Contents/MacOS/cmux".to_owned()),
    ]);

    // Use a `now` close to file mtimes (just created) so only the missing-lane try is expired.
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let entries = list_sides(&root, now, 7_200, &procs, &|_| None);
    assert_eq!(entries.len(), 2);

    let active = entries.iter().find(|e| e.name == "try-lane-active-111111").unwrap();
    let stale = entries.iter().find(|e| e.name == "try-lane-stale-222222").unwrap();
    assert!(active.expired_reason.is_none());
    assert_eq!(active.pids, vec![1001]);
    assert!(stale.expired_reason.as_deref().unwrap().contains("lane checkout ended"));
    assert_eq!(stale.pids, vec![2001, 2002, 2003]);

    // Ending the expired try terminates all 3 of its processes and removes its folder,
    // leaving the active try and NIGHTLY completely untouched.
    let stopped = end_entry(stale, false, &procs).unwrap();
    assert_eq!(stopped, 3);
    assert!(!stale.dir.exists());
    assert!(active.dir.exists());
    assert!(procs.is_alive(1001));
    assert!(procs.is_alive(9001));
    assert!(!procs.is_alive(2001));
    assert!(!procs.is_alive(2002));
    assert!(!procs.is_alive(2003));

    // Ending with `keep: true` stops processes and removes `pid` while keeping the folder on disk.
    let stopped_active = end_entry(active, true, &procs).unwrap();
    assert_eq!(stopped_active, 1);
    assert!(!procs.is_alive(1001));
    assert!(active.dir.exists());
    assert!(!active.dir.join("pid").exists());
}

#[test]
fn inventory_distinguishes_presentable_app_processes_from_remaining_helpers() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("cmux-side");
    let live = make_side(&root, "try-live", 1001, json!({}));
    let helper_only = make_side(&root, "try-helper-only", 2001, json!({}));
    make_side(&root, "try-stopped", 3001, json!({}));
    let parked_only = make_side(&root, "try-parked-only", 4001, json!({}));
    fs::write(root.join("try-parked-only/park.pid"), "4002\n").unwrap();
    let procs = FakeProcesses::new(vec![
        (1001, format!("{}/Contents/MacOS/cmux", live.display())),
        (1002, format!("{}/Contents/Resources/bin/cmux", live.display())),
        (2002, format!("{}/Contents/Resources/bin/cmux", helper_only.display())),
        (4002, "/test/park-display.app/Contents/MacOS/park-display".to_owned()),
        (9001, "/Applications/cmux NIGHTLY.app/Contents/MacOS/cmux".to_owned()),
    ]);
    assert!(parked_only.is_dir());
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let entries = list_sides(&root, now, 7_200, &procs, &|_| None);
    let live = entries.iter().find(|e| e.name == "try-live").unwrap();
    assert_eq!(live.app_pid, Some(1001));
    assert_eq!(live.json(now)["app_pid"], json!(1001));
    assert_eq!(live.json(now)["app_running"], json!(true));
    assert!(live.running);
    for name in ["try-helper-only", "try-parked-only"] {
        let entry = entries.iter().find(|e| e.name == name).unwrap();
        assert!(entry.running, "helpers still need lifecycle cleanup");
        assert_eq!(entry.app_pid, None);
        assert_eq!(entry.json(now)["app_running"], json!(false));
        assert!(entry.json(now)["app_pid"].is_null());
    }
    let stopped = entries.iter().find(|e| e.name == "try-stopped").unwrap();
    assert!(!stopped.running);
    assert_eq!(stopped.app_pid, None);
}
