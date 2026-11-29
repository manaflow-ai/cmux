use super::*;

fn args(interrupt: bool, after_turn: bool, dry_run: bool) -> MoveArgs {
    MoveArgs {
        sessions: vec![],
        host: "vm-b".into(),
        all_idle: false,
        interrupt,
        after_turn,
        turn_timeout: std::time::Duration::from_secs(60),
        leave_dirty: false,
        carry_changes: false,
        cwd: None,
        dry_run,
        resume_there: false,
        from: None,
        slow_ok: false,
        from_snapshot: false,
        as_harness: None,
        send_env: Vec::new(),
    }
}

/// Leo: "any chat moves Mac↔Cloud and back in one action, keeping its live state". A hub move
/// of a chat mid-turn takes the turn along, as an ssh move does, instead of refusing it.
#[test]
fn a_hub_move_takes_a_running_turn_along() {
    let running = json!({"status": "running", "turn": {"id": "t1"}});
    assert_eq!(plan::refusal(&running, hub_running_ok(&args(false, false, false))), None);
    assert_eq!(plan::refusal(&running, hub_running_ok(&args(true, false, false))), None);
    assert_eq!(plan::refusal(&running, hub_running_ok(&args(false, true, false))), None);
    // A dry run only reports the running turn, as over ssh.
    assert!(plan::refusal(&running, hub_running_ok(&args(false, false, true))).is_some());
}

#[test]
fn a_hub_move_says_whether_it_carried_the_running_turn() {
    let timing = |carried| Timing {
        started: std::time::Instant::now(),
        begin_ms: 10,
        begun_ms: 20,
        sent_ms: 30,
        answer_ms: 50,
        carried,
        waits: if carried {
            vec![]
        } else {
            vec!["tool_in_flight", "tool_in_flight", "compacting"]
        },
        target: json!({"via": "circuit"}),
    };
    let carried = timing(true).value(80);
    assert_eq!(carried["carriedRunningTurn"], true);
    assert_eq!(carried["beginWaits"], 0);
    assert!(carried.get("beginWaitAnswers").is_none());
    let waited = timing(false).value(80);
    assert_eq!(waited["beginWaits"], 3);
    assert_eq!(waited["beginWaitAnswers"], json!({"tool_in_flight": 2, "compacting": 1}));
    assert_eq!(carried["freezeMs"], 70);
    assert_eq!(carried["via"], "circuit");
    assert_eq!(timing(false).value(80)["carriedRunningTurn"], false);
}

#[test]
fn a_hub_move_asks_about_the_recorded_env_and_keeps_what_its_target_lacks() {
    let info = json!({"manifestEnv": {"names": ["OPENAI_API_KEY"], "preset": "fast"}});
    assert_eq!(env_ask(&info), Some(json!({"names": ["OPENAI_API_KEY"], "preset": "fast"})));
    // Nothing recorded, or the manifest off on the source: nothing asked.
    assert_eq!(env_ask(&json!({})), None);
    assert_eq!(env_ask(&json!({"manifestEnv": {"names": []}})), None);
    // The row a move_out answers carries the names to the asking machine; an older one
    // without them still reads.
    let mut row = Row::new("s1", "vm-b", false);
    row.env_lacking = vec!["GITHUB_TOKEN".into()];
    let sent = serde_json::to_value(&row).unwrap();
    assert_eq!(sent["envLacking"], json!(["GITHUB_TOKEN"]));
    let back: Row = serde_json::from_value(sent).unwrap();
    assert_eq!(back.into_outcome().env_lacking, ["GITHUB_TOKEN"]);
    let old = serde_json::to_value(Row::new("s1", "vm-b", false)).unwrap();
    assert!(old.get("envLacking").is_none());
    assert!(serde_json::from_value::<Row>(old).unwrap().env_lacking.is_empty());
}

#[test]
fn a_hub_move_names_its_folder_as_the_target_can_make_it() {
    let home = Path::new("/home/me");
    let plain = Folder::Plain { cwd: "/home/me/notes/a".into() };
    assert_eq!(folder_value(&plain, home, false).unwrap(), json!({"home": "notes/a"}));
    assert_eq!(folder_value(&plain, home, true).unwrap(), json!({"cwd": "/home/me/notes/a"}));
    let outside = Folder::Plain { cwd: "/srv/x".into() };
    assert!(folder_value(&outside, home, false).is_err());
    let tree = Folder::Worktree {
        repo: "o/n".into(),
        url: "https://github.com/o/n.git".into(),
        branch: "lane/x".into(),
        subdir: "sub".into(),
        dirty: false,
        snapshot: false,
    };
    assert_eq!(
        folder_value(&tree, home, false).unwrap(),
        json!({"repo": "o/n", "url": "https://github.com/o/n.git", "branch": "lane/x", "subdir": "sub"})
    );
}

#[test]
fn a_hub_move_receipt_names_each_prep_step_and_the_whole_move() {
    let prep = PrepClock::start();
    let mut timings = json!({"freezeMs": 807});
    prep.finish(&mut timings, [120, 150, 1900], true);
    assert_eq!(timings["prepSteps"], json!({"resolve": 120, "checkout": 30, "precopy": 1750}));
    assert_eq!(timings["prepMs"], json!(1900));
    assert_eq!(timings["staged"], json!(true));
    assert_eq!(timings["freezeMs"], json!(807));
    assert!(timings["totalMs"].as_u64().is_some());
}
