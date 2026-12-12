use cmuxd_kernel::{
    DurableKernelStore, EventLog, KernelCommand, KernelState, ManualClock, SeqIdGen,
    SnapshotEnvelope, read_journal_records, replay_from_snapshot, write_journal_record,
};
use cmuxd_proto::{AgentKind, EventRecord, EventSeq, SplitDirection, SplitPlacement, TabKind};
use std::io::{Cursor, Write};

#[test]
fn workspace_split_close_focus_undo_lifecycle() {
    let mut state = KernelState::new();
    let mut ids = SeqIdGen::new();
    let clock = ManualClock::new(1_000);
    let mut all_events = Vec::new();

    // 1. Create workspace
    let evs = state
        .apply(
            KernelCommand::CreateWorkspace {
                title: "core".into(),
                cwd: "/repo".into(),
            },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    state.check_invariants().unwrap();

    let ws_id = state.active_workspace.clone().unwrap();
    let pane1 = state.active_pane_id().unwrap();

    // 2. Split pane
    clock.advance(50);
    let evs = state
        .apply(
            KernelCommand::SplitPane {
                pane_id: pane1.clone(),
                direction: SplitDirection::Vertical,
                placement: SplitPlacement::After,
                ratio_bps: 5_000,
            },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    state.check_invariants().unwrap();
    let pane2 = state.active_pane_id().unwrap();
    assert_ne!(pane1, pane2);

    // 3. Create terminal + agent tabs in pane2
    let evs = state
        .apply(
            KernelCommand::CreateTab {
                pane_id: pane2.clone(),
                kind: TabKind::Terminal,
                title: "zsh".into(),
                terminal_id: None,
                agent_session_id: None,
            },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    let tab1 = state.panes[&pane2].active_tab.clone().unwrap();

    let evs = state
        .apply(
            KernelCommand::CreateTab {
                pane_id: pane2.clone(),
                kind: TabKind::Agent,
                title: "claude".into(),
                terminal_id: None,
                agent_session_id: None,
            },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    let tab2 = state.panes[&pane2].active_tab.clone().unwrap();
    assert_ne!(tab1, tab2);

    // 4. Close tab2 -> focus falls back to tab1; Undo reopens tab2!
    let evs = state
        .apply(
            KernelCommand::CloseTab {
                tab_id: tab2.clone(),
            },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    assert_eq!(state.panes[&pane2].active_tab, Some(tab1.clone()));
    assert_eq!(state.closed_tabs.len(), 1);

    let evs = state
        .apply(
            KernelCommand::UndoCloseTab { pane_id: None },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    assert_eq!(state.panes[&pane2].active_tab, Some(tab2.clone()));
    assert!(state.closed_tabs.is_empty());

    // 5. Close pane2 -> layout collapses back to pane1
    let evs = state
        .apply(
            KernelCommand::ClosePane { pane_id: pane2 },
            &mut ids,
            &clock,
        )
        .unwrap();
    all_events.extend(evs);
    assert_eq!(state.active_pane_id(), Some(pane1.clone()));
    state.check_invariants().unwrap();

    // 6. Full replay from zero produces byte-identical state
    let replayed = replay_from_snapshot(None, &all_events).unwrap();
    assert_eq!(replayed, state);

    // 7. Close last pane fails cleanly; closing workspace succeeds
    assert!(
        state
            .apply(
                KernelCommand::ClosePane { pane_id: pane1 },
                &mut ids,
                &clock
            )
            .is_err()
    );
    let _ = state
        .apply(
            KernelCommand::CloseWorkspace {
                workspace_id: ws_id,
            },
            &mut ids,
            &clock,
        )
        .unwrap();
    assert!(state.workspaces.is_empty());
    assert!(state.active_workspace.is_none());
    state.check_invariants().unwrap();
}

/// Deterministic Xorshift64 PRNG (zero external dep needed).
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn pick(&mut self, len: usize) -> usize {
        (self.next() as usize) % len
    }
}

#[test]
fn deterministic_simulation_600_commands_snapshot_and_journal_equivalence() {
    let mut state = KernelState::new();
    let mut ids = SeqIdGen::new();
    let clock = ManualClock::new(10_000);
    let mut rng = Rng(0xC0DE_5EED_2026_0001);

    let mut journal_bytes: Vec<u8> = Vec::new();
    let mut snapshot_mid: Option<SnapshotEnvelope> = None;
    let mut log = EventLog::new(128);
    let mut applied_count = 0usize;

    for step in 0..600usize {
        clock.advance(7);
        let cmd = generate_random_command(&state, &mut rng, step);
        if let Ok(records) = state.apply(cmd, &mut ids, &clock) {
            applied_count += 1;
            for rec in records {
                write_journal_record(&mut journal_bytes, &rec).unwrap();
                log.append(rec);
            }
            state
                .check_invariants()
                .unwrap_or_else(|e| panic!("invariant failed at step {step}: {e}"));
        }
        if step == 300 {
            snapshot_mid = Some(SnapshotEnvelope::capture(&state));
        }
    }

    assert!(
        applied_count >= 500,
        "expected >=500 valid transitions, got {applied_count}"
    );

    // Parse NDJSON journal back
    let decoded: Vec<EventRecord> = read_journal_records(Cursor::new(&journal_bytes)).unwrap();
    assert_eq!(decoded.last().unwrap().seq, state.head_seq);

    // 1. Replay from zero == live state
    let full_replay = replay_from_snapshot(None, &decoded).unwrap();
    assert_eq!(full_replay, state);
    full_replay.check_invariants().unwrap();

    // 2. Serialize/deserialize mid-run snapshot + replay journal tail == live state
    let snap_bytes = snapshot_mid.unwrap().to_json_bytes().unwrap();
    let snap_restored = SnapshotEnvelope::from_json_bytes(&snap_bytes).unwrap();
    let tail_replay = replay_from_snapshot(Some(snap_restored), &decoded).unwrap();
    assert_eq!(tail_replay, state);

    // 3. Bounded EventLog cursor replay + truncation signal
    let old_slice = log.events_after(EventSeq::ZERO);
    assert!(old_slice.truncated);
    assert_eq!(old_slice.events.len(), 128);

    let recent_cursor = EventSeq(state.head_seq.as_u64().saturating_sub(10));
    let recent = log.events_after(recent_cursor);
    assert!(!recent.truncated);
    assert_eq!(recent.events.len(), 10);
    assert_eq!(recent.events.first().unwrap().seq, recent_cursor.next());
    assert_eq!(recent.events.last().unwrap().seq, state.head_seq);
}

fn generate_random_command(state: &KernelState, rng: &mut Rng, step: usize) -> KernelCommand {
    if state.workspaces.is_empty() || rng.pick(12) == 0 {
        return KernelCommand::CreateWorkspace {
            title: format!("ws-{step}"),
            cwd: format!("/work/{step}"),
        };
    }

    let panes: Vec<_> = state.panes.keys().cloned().collect();
    let tabs: Vec<_> = state.tabs.keys().cloned().collect();
    let workspaces: Vec<_> = state.workspace_order.clone();

    match rng.pick(10) {
        0 => KernelCommand::SplitPane {
            pane_id: panes[rng.pick(panes.len())].clone(),
            direction: if rng.pick(2) == 0 {
                SplitDirection::Horizontal
            } else {
                SplitDirection::Vertical
            },
            placement: if rng.pick(2) == 0 {
                SplitPlacement::Before
            } else {
                SplitPlacement::After
            },
            ratio_bps: 3000 + (rng.pick(4000) as u16),
        },
        1 => KernelCommand::FocusPane {
            pane_id: panes[rng.pick(panes.len())].clone(),
        },
        2 => KernelCommand::ClosePane {
            pane_id: panes[rng.pick(panes.len())].clone(),
        },
        3 | 4 => KernelCommand::CreateTab {
            pane_id: panes[rng.pick(panes.len())].clone(),
            kind: if rng.pick(2) == 0 {
                TabKind::Terminal
            } else {
                TabKind::Agent
            },
            title: format!("tab-{step}"),
            terminal_id: None,
            agent_session_id: None,
        },
        5 if !tabs.is_empty() => KernelCommand::FocusTab {
            tab_id: tabs[rng.pick(tabs.len())].clone(),
        },
        6 if !tabs.is_empty() => KernelCommand::CloseTab {
            tab_id: tabs[rng.pick(tabs.len())].clone(),
        },
        7 if !state.closed_tabs.is_empty() => KernelCommand::UndoCloseTab { pane_id: None },
        8 => KernelCommand::RegisterAgent {
            session_id: None,
            kind: AgentKind::Mock,
            tab_id: tabs.first().cloned(),
            title: format!("agent-{step}"),
            cwd: "/work".into(),
        },
        9 if workspaces.len() > 2 => KernelCommand::CloseWorkspace {
            workspace_id: workspaces[rng.pick(workspaces.len())].clone(),
        },
        _ => KernelCommand::FocusWorkspace {
            workspace_id: workspaces[rng.pick(workspaces.len())].clone(),
        },
    }
}

#[test]
fn durable_kernel_store_compacts_and_recovers_from_torn_crash_tail() {
    let dir = std::env::temp_dir().join(format!(
        "cmuxd_kernel_durable_{}_{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_dir_all(&dir);

    let (mut store, mut state, _) = DurableKernelStore::open_with_threshold(&dir, 4).unwrap();
    let mut ids = SeqIdGen::new();
    let clock = ManualClock::new(5_000);

    // Emit 6 events -> triggers compaction after 4, leaving 2 events in journal tail
    let cmds = vec![
        KernelCommand::CreateWorkspace {
            title: "alpha".into(),
            cwd: "/alpha".into(),
        },
        KernelCommand::CreateWorkspace {
            title: "beta".into(),
            cwd: "/beta".into(),
        },
        KernelCommand::RenameWorkspace {
            workspace_id: cmuxd_proto::WorkspaceId::new("ws-1"),
            title: "alpha-renamed".into(),
        },
        KernelCommand::SplitPane {
            pane_id: cmuxd_proto::PaneId::new("pane-1"),
            direction: SplitDirection::Vertical,
            placement: SplitPlacement::After,
            ratio_bps: 5_000,
        },
        KernelCommand::CreateTab {
            pane_id: cmuxd_proto::PaneId::new("pane-1"),
            kind: TabKind::Terminal,
            title: "zsh".into(),
            terminal_id: None,
            agent_session_id: None,
        },
        KernelCommand::RenameTab {
            tab_id: cmuxd_proto::TabId::new("tab-1"),
            title: "zsh-main".into(),
        },
    ];
    for cmd in cmds {
        let recs = state.apply(cmd, &mut ids, &clock).unwrap();
        for rec in &recs {
            store.append(rec, &state).unwrap();
        }
    }
    assert!(dir.join("kernel.snapshot.json").is_file());
    assert_eq!(store.uncompacted_count(), 2);
    drop(store);

    // Simulate an abrupt SIGKILL leaving a torn partial JSON line at the end of the journal
    {
        let mut f = std::fs::OpenOptions::new()
            .append(true)
            .open(dir.join("kernel.journal.ndjson"))
            .unwrap();
        f.write_all(b"{\"seq\":999,\"ts_ms\":123,\"event\":{\"type\":\"workspace")
            .unwrap();
        f.flush().unwrap();
    }

    // Reopen must recover exact pre-crash state without failing or losing committed records
    let (_reopened, recovered, _) = DurableKernelStore::open_with_threshold(&dir, 4).unwrap();
    assert_eq!(recovered, state);
    assert_eq!(
        recovered.workspaces[&cmuxd_proto::WorkspaceId::new("ws-1")].title,
        "alpha-renamed"
    );
    assert_eq!(
        recovered.tabs[&cmuxd_proto::TabId::new("tab-1")].title,
        "zsh-main"
    );
    recovered.check_invariants().unwrap();

    let _ = std::fs::remove_dir_all(&dir);
}
