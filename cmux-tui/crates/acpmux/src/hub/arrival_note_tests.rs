use super::*;

fn record(seq: u64, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: 0, dir: "mux".into(), kind: kind.into(), msg, host_seq: None }
}

fn mac() -> Device {
    Device {
        name: "Leo's MacBook Pro".into(),
        place: crate::device_facts::DEVICE.into(),
        os: Some("macOS 26.1".into()),
        arch: "aarch64".into(),
        tools: vec!["git".into(), "swift".into(), "bun".into()],
    }
}

fn cloud() -> Device {
    Device {
        name: "cmux-vm-7".into(),
        place: crate::device_facts::CLOUD.into(),
        os: Some("Ubuntu 24.04.4 LTS".into()),
        arch: "x86_64".into(),
        tools: vec!["git".into(), "bun".into()],
    }
}

fn facts() -> MachineFacts {
    MachineFacts {
        place: Place::Cloud,
        os: Some("Ubuntu 24.04.4 LTS".into()),
        arch: Some("x86_64".into()),
        cpu_model: Some("AMD EPYC 7B13".into()),
        vcpus: 4,
        ram_bytes: Some(16_000_000_000),
        disk_free_bytes: Some(57_000_000_000),
        disk_total_bytes: Some(64_000_000_000),
        gpus: Some(Vec::new()),
        tools: vec!["git".into(), "bun".into()],
    }
}

/// The newest arrival not told yet, with the device its own move's `transfer_out` named; an
/// aborted move's `transfer_out` is not taken for it, and a told arrival is not owed.
#[test]
fn the_owed_arrival_is_the_newest_untold_one_with_its_own_source() {
    assert_eq!(untold(&[]), None, "a chat that never moved owes nothing");
    let log = vec![
        record(3, "transfer_out", json!({"transferId": "t-aborted", "device": cloud()})),
        record(5, "transfer_out", json!({"transferId": "t1", "device": mac()})),
        record(6, "transferred_in", json!({"transferId": "t1"})),
    ];
    let owed = untold(&log).unwrap();
    assert_eq!(owed.transfer_id, "t1");
    assert_eq!(owed.from, Some(mac()));
    let mut told = log.clone();
    told.push(record(9, NOTED, json!({"transferId": "t1"})));
    assert_eq!(untold(&told), None, "told once");
    // Back the other way: a newer arrival after the told one is owed again.
    told.push(record(12, "transfer_out", json!({"transferId": "t2", "device": cloud()})));
    told.push(record(13, "transferred_in", json!({"transferId": "t2"})));
    assert_eq!(untold(&told).unwrap().from, Some(cloud()));
    // A source older than the note wrote no device: still owed, from "another machine".
    let old = vec![
        record(1, "transfer_out", json!({"transferId": "t3"})),
        record(2, "transferred_in", json!({"transferId": "t3"})),
    ];
    assert_eq!(untold(&old).unwrap().from, None);
}

/// "Where are we" and "what specs is your machine" are answered from the note at once: the
/// device it left by name, this Cloud machine's system, CPU, RAM and disk, the folder and
/// branch, what stayed behind (tools the Mac had that are not here) and how to move back.
#[test]
fn the_note_says_where_it_runs_where_it_came_from_and_what_stayed() {
    let arrival = Arrival { transfer_id: "t1".into(), from: Some(mac()) };
    let folder = Folder { path: "/home/cmux/work/app".into(), branch: Some("feat-x".into()) };
    let text = text(&arrival, &cloud(), &facts(), &folder);
    assert!(
        text.starts_with("This chat just moved here from Leo's MacBook Pro (macOS 26.1, aarch64). It is the same conversation"),
        "{text}"
    );
    assert!(
        text.contains("You now run on a cmux Cloud machine: Ubuntu 24.04.4 LTS, x86_64, 4 vCPU (AMD EPYC 7B13), 16 GB RAM, 57 GB disk free of 64 GB, no GPU."),
        "{text}"
    );
    assert!(text.contains("Working folder: /home/cmux/work/app (branch feat-x)."), "{text}");
    assert!(text.contains("Did not: anything else on Leo's MacBook Pro"), "{text}");
    assert!(text.contains("tools it had that are not here: swift."), "{text}");
    assert!(text.contains("`cmux chat move --on local`"), "{text}");
    assert!(text.len() < 1200, "short: it costs context once per arrival ({} bytes)", text.len());

    // On the way back: on the person's device, from Cloud, and the move back goes to Cloud.
    let back = Arrival { transfer_id: "t2".into(), from: Some(cloud()) };
    let home = MachineFacts { place: Place::Local, ..facts() };
    let text =
        super::text(&back, &mac(), &home, &Folder { path: "/Users/leo/app".into(), branch: None });
    assert!(
        text.starts_with("This chat just moved here from Cloud (Ubuntu 24.04.4 LTS, x86_64)."),
        "{text}"
    );
    assert!(
        text.contains("You now run on Leo's MacBook Pro (the person's own device, not Cloud)"),
        "{text}"
    );
    assert!(text.contains("Working folder: /Users/leo/app.\n"), "{text}");
    assert!(text.contains("`cmux chat move --on cloud`"), "{text}");
    assert!(!text.contains("tools it had"), "{text}");

    let unknown = Arrival { transfer_id: "t3".into(), from: None };
    let text = super::text(&unknown, &cloud(), &facts(), &folder);
    assert!(text.starts_with("This chat just moved here from another machine."), "{text}");
}

/// The branch is read from the repository's HEAD, a linked worktree's `.git` file followed.
#[test]
fn the_branch_is_read_from_head_without_git() {
    let root = tempfile::tempdir().unwrap();
    let repo = root.path().join("repo");
    std::fs::create_dir_all(repo.join(".git")).unwrap();
    std::fs::create_dir_all(repo.join("src/deep")).unwrap();
    std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
    assert_eq!(branch_of(&repo.join("src/deep")).as_deref(), Some("main"));
    let linked = root.path().join("linked");
    let admin = repo.join(".git/worktrees/linked");
    std::fs::create_dir_all(&admin).unwrap();
    std::fs::create_dir_all(&linked).unwrap();
    std::fs::write(admin.join("HEAD"), "ref: refs/heads/feat-x\n").unwrap();
    std::fs::write(linked.join(".git"), format!("gitdir: {}\n", admin.display())).unwrap();
    assert_eq!(branch_of(&linked).as_deref(), Some("feat-x"));
    std::fs::write(admin.join("HEAD"), "0123456789abcdef\n").unwrap();
    assert_eq!(branch_of(&linked), None, "a detached HEAD names no branch");
}

#[test]
fn the_kill_switch_reads_as_the_others_do() {
    assert!(on(None) && on(Some("1")));
    assert!(!on(Some("0")) && !on(Some(" off ")) && !on(Some("no")) && !on(Some("false")));
}
