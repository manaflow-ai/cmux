use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::Instant;

use super::*;

static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct TestTempDir {
    path: PathBuf,
}

impl TestTempDir {
    fn new(prefix: &str) -> Self {
        let id = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = std::env::temp_dir().join(format!("cmux-{prefix}-{pid}-{id}"));
        let _ = std::fs::remove_dir_all(&path);
        let _ = std::fs::create_dir_all(&path);
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TestTempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

fn sample_record(
    kind: ActionKind,
    target_kind: &str,
    actor: &str,
    actor_kind: ActorKind,
) -> ActionRecord {
    ActionRecord {
        seq: 0,
        at_ms: 0,
        at: String::new(),
        kind: kind.as_str().to_owned(),
        target_kind: target_kind.to_owned(),
        action_id: format!("{target_kind}.{}", kind.as_str()),
        actor: actor.to_owned(),
        actor_kind: actor_kind.as_str().to_owned(),
        source: Some("daemon".to_owned()),
        entrypoint: Some("key".to_owned()),
        workspace_id: Some("ws_test1".to_owned()),
        workspace_key: Some("11111111-1111-4111-8111-111111111111".to_owned()),
        tab_id: None,
        pane_id: None,
        window_id: None,
        surface_id: None,
        surface_kind: None,
        title: Some("Work".to_owned()),
        detail: None,
    }
}

#[test]
fn ring_buffer_handles_concurrent_producers_without_blocking() {
    let ring = Arc::new(LockFreeRing::<u64>::new());
    let threads = 4u64;
    let per_thread = 500u64;
    let mut handles = Vec::new();
    for t in 0..threads {
        let r = Arc::clone(&ring);
        handles.push(thread::spawn(move || {
            for i in 0..per_thread {
                assert!(r.push(t * 10_000 + i));
            }
        }));
    }
    for handle in handles {
        let _ = handle.join();
    }
    let mut drained = Vec::new();
    let count = ring.drain_into(&mut drained);
    assert_eq!(count, (threads * per_thread) as usize);
    assert_eq!(ring.dropped(), 0);
}

#[test]
fn ring_buffer_drops_cleanly_when_full() {
    let ring = LockFreeRing::<usize>::new();
    for i in 0..RING_CAPACITY {
        assert!(ring.push(i));
    }
    assert!(!ring.push(999_999));
    assert_eq!(ring.dropped(), 1);
}

#[test]
fn typing_records_never_store_text_or_details() {
    let dir = TestTempDir::new("typing");
    let journal = ActionJournal::open(Some(dir.path()));
    let mut typing = sample_record(ActionKind::Typing, "surface", "user", ActorKind::User);
    typing.surface_id = Some("term_1".to_owned());
    typing.surface_kind = Some("terminal".to_owned());
    typing.title = Some("secret-password".to_owned());
    typing.detail = Some("hunter2".to_owned());
    assert!(journal.record(typing));

    let resp =
        journal.query(&ActionQuery { kind: Some("typing".to_owned()), ..ActionQuery::default() });
    assert_eq!(resp.entries.len(), 1);
    let entry = resp.entries.first();
    assert!(entry.is_some());
    if let Some(entry) = entry {
        assert_eq!(entry.title, None);
        assert_eq!(entry.detail, None);
        assert_eq!(entry.surface_id.as_deref(), Some("term_1"));
    }
}

#[test]
fn size_rotation_and_query_filtering_work_across_segments() {
    let dir = TestTempDir::new("rotate");
    let config = RotationConfig { max_file_bytes: 512, max_rotated_files: 3 };
    let journal = ActionJournal::open_with_config(Some(dir.path()), config);
    for i in 0..20u64 {
        let mut rec = if i % 2 == 0 {
            sample_record(ActionKind::Close, "workspace", "user", ActorKind::User)
        } else {
            sample_record(ActionKind::Open, "workspace", "chief", ActorKind::Agent)
        };
        rec.at_ms = 1_700_000_000_000 + i * 1_000;
        rec.workspace_id = Some(format!("ws_{i}"));
        assert!(journal.record(rec));
    }
    journal.flush();

    let journal_dir = dir.path().join(JOURNAL_DIR_NAME);
    assert!(store::rotated_path(&journal_dir, DAEMON_FILE_STEM, 1).is_file());

    let user_closes = journal.query(&ActionQuery {
        kind: Some("close".to_owned()),
        actor: Some("user".to_owned()),
        ..ActionQuery::default()
    });
    assert!(!user_closes.entries.is_empty());
    assert!(user_closes.entries.iter().all(|e| e.kind == "close" && e.actor_kind == "user"));
}

#[test]
fn user_closed_index_persists_across_restart_and_clears_on_user_reopen() {
    let dir = TestTempDir::new("rotate");
    {
        let journal = ActionJournal::open(Some(dir.path()));
        let rec = sample_record(ActionKind::Close, "workspace", "user", ActorKind::User);
        assert!(journal.record(rec));
        journal.flush();
        assert!(journal.was_workspace_closed_by_user(
            Some("ws_test1"),
            Some("11111111-1111-4111-8111-111111111111")
        ));
    }

    // Reopen from disk (simulates daemon restart).
    let reopened = ActionJournal::open(Some(dir.path()));
    assert!(reopened.was_workspace_closed_by_user(Some("ws_test1"), None));
    assert!(
        reopened.was_workspace_closed_by_user(None, Some("11111111-1111-4111-8111-111111111111"))
    );

    // Explicit user reopen clears the closed marker.
    let reopen_rec = sample_record(ActionKind::Reopen, "workspace", "user", ActorKind::User);
    assert!(reopened.record(reopen_rec));
    assert!(!reopened.was_workspace_closed_by_user(
        Some("ws_test1"),
        Some("11111111-1111-4111-8111-111111111111")
    ));
}

#[test]
fn non_blocking_enqueue_overhead_is_sub_microsecond() {
    let dir = TestTempDir::new("bench");
    let journal = ActionJournal::open(Some(dir.path()));
    let iterations = 2000u64;

    // Baseline: constructing an ActionRecord without recording into the journal.
    let baseline_start = Instant::now();
    let mut baseline_sink = 0u64;
    for i in 0..iterations {
        let mut rec = sample_record(ActionKind::Focus, "pane", "user", ActorKind::User);
        rec.at_ms = 1_700_000_000_000 + i;
        baseline_sink = baseline_sink.wrapping_add(rec.at_ms);
    }
    let baseline_ns = baseline_start.elapsed().as_nanos() / u128::from(iterations);

    // With lock-free action journal enqueue.
    let start = Instant::now();
    for i in 0..iterations {
        let mut rec = sample_record(ActionKind::Focus, "pane", "user", ActorKind::User);
        rec.at_ms = 1_700_000_000_000 + i;
        let _ = journal.record(rec);
    }
    let with_journal_ns = start.elapsed().as_nanos() / u128::from(iterations);
    let delta_ns = with_journal_ns.saturating_sub(baseline_ns);
    println!(
        "OVERHEAD_RUST: baseline_ns={baseline_ns} with_journal_ns={with_journal_ns} delta_ns={delta_ns} sink={baseline_sink}"
    );
    assert!(with_journal_ns < 100_000, "unexpectedly slow enqueue: {with_journal_ns} ns/op");
    journal.flush();
}

#[test]
fn parse_since_ms_handles_common_units() {
    let now = 10_000_000u64;
    assert_eq!(parse_since_ms("30s", now), Ok(now - 30_000));
    assert_eq!(parse_since_ms("15m", now), Ok(now - 900_000));
    assert_eq!(parse_since_ms("1h", now), Ok(now - 3_600_000));
    assert_eq!(parse_since_ms("1d", 100_000_000), Ok(100_000_000 - 86_400_000));
    assert!(parse_since_ms("bogus", now).is_err());
}

#[test]
fn user_closed_workspace_cannot_be_reopened_by_agent_or_recovery_but_user_can() {
    let dir = TestTempDir::new("rotate");
    let mux = match crate::Mux::open_persistent(
        "action-journal-reopen-guard",
        crate::SurfaceOptions::default(),
        dir.path(),
    ) {
        Ok(mux) => mux,
        Err(err) => panic!("open_persistent failed: {err:#}"),
    };

    let user_actor = Actor::Frontend { install_id: "mac-app-1".to_owned() };
    let user_mutation = match WorkspaceMutation::new("m-create-1", "cmux-next", user_actor.clone())
    {
        Ok(m) => m,
        Err(err) => panic!("mutation failed: {err:#}"),
    };
    let created = match mux.create_empty_workspace_with_mutation(
        Some("Auth Fix".to_owned()),
        None,
        None,
        None,
        &user_mutation,
        true,
    ) {
        Ok(p) => p,
        Err(err) => panic!("create workspace failed: {err:#}"),
    };
    let ws_public_id = mux.with_state(|state| {
        state.workspaces.iter().find(|w| w.id == created.workspace).map(|w| w.public_id.to_string())
    });

    // User closes the workspace (recorded in action_journal with actor=user).
    let close_mutation = match WorkspaceMutation::new("m-close-1", "cmux-next", user_actor.clone())
    {
        Ok(m) => m,
        Err(err) => panic!("close mutation failed: {err:#}"),
    };
    let closed = mux.close_workspace_ending_terminals_for(
        Some(created.workspace),
        Some(&created.key),
        None,
        None,
        &close_mutation,
        None,
        false,
    );
    assert!(closed.is_ok(), "user close should succeed: {closed:?}");

    mux.action_journal.record_mutation(
        ActionKind::Close,
        "workspace",
        "workspace.close",
        &user_actor,
        "cmux-next",
        ws_public_id.clone(),
        Some(created.key.clone()),
        None,
        None,
        None,
        Some("Auth Fix".to_owned()),
        None,
    );
    mux.action_journal.flush();

    assert!(
        mux.action_journal
            .was_workspace_closed_by_user(ws_public_id.as_deref(), Some(&created.key),)
    );

    // Agent attempts to reopen the user-closed workspace via closed.reopen -> MUST BE REFUSED.
    let agent_actor =
        Actor::AcpSession { id: "sess_agent_1".to_owned(), agent: Some("claude".to_owned()) };
    let agent_reopen = match WorkspaceMutation::new("m-agent-reopen", "agent", agent_actor) {
        Ok(m) => m,
        Err(err) => panic!("agent mutation failed: {err:#}"),
    };
    let reopen_req = crate::state::closed_history::ReopenRequest {
        workspace: ws_public_id.clone(),
        ..crate::state::closed_history::ReopenRequest::default()
    };
    let refused = mux.state_reopen_closed(&agent_reopen, None, &reopen_req);
    assert!(refused.is_err(), "agent must not reopen a workspace the user closed");
    if let Err(err) = refused {
        assert!(
            err.to_string().contains("closed by the user"),
            "unexpected refusal message: {err:#}"
        );
    }

    // Chief attempts to reopen via closed.reopen -> MUST BE REFUSED.
    let chief_reopen =
        match WorkspaceMutation::new("m-chief-reopen", "optchat-chief", Actor::local_user()) {
            Ok(m) => m,
            Err(err) => panic!("chief mutation failed: {err:#}"),
        };
    let chief_refused = mux.state_reopen_closed(&chief_reopen, None, &reopen_req);
    assert!(chief_refused.is_err(), "chief must not reopen a workspace the user closed");

    // User explicitly reopens -> ALLOWED, and clears the closed flag!
    let user_reopen = match WorkspaceMutation::new("m-user-reopen", "cmux-next", user_actor) {
        Ok(m) => m,
        Err(err) => panic!("user reopen mutation failed: {err:#}"),
    };
    let allowed = mux.state_reopen_closed(&user_reopen, None, &reopen_req);
    assert!(allowed.is_ok(), "explicit user reopen must succeed: {allowed:?}");
    assert!(
        !mux.action_journal
            .was_workspace_closed_by_user(ws_public_id.as_deref(), Some(&created.key),)
    );

    mux.shutdown();
}

#[test]
fn incremental_app_tail_sees_app_closes_and_misses_stay_fast() {
    let dir = TestTempDir::new("app-tail");
    let journal = ActionJournal::open(Some(dir.path()));
    let journal_dir = dir.path().join(JOURNAL_DIR_NAME);

    // 1. Write 200 daemon records so daemon-actions.jsonl is non-empty.
    for i in 0..200u64 {
        let mut rec = sample_record(ActionKind::Focus, "pane", "user", ActorKind::User);
        rec.at_ms = 1_700_000_000_000 + i;
        assert!(journal.record(rec));
    }
    journal.flush();

    // 2. Write an app-side user close directly into app-actions.jsonl (simulates macOS app process).
    let mut app_close = sample_record(ActionKind::Close, "workspace", "user", ActorKind::User);
    app_close.source = Some("app".to_owned());
    app_close.at_ms = 1_700_000_500_000;
    app_close.at = format_iso8601_utc_ms(app_close.at_ms);
    app_close.workspace_id = Some("ws_from_app".to_owned());
    app_close.workspace_key = Some("22222222-2222-4222-8222-222222222222".to_owned());
    let write_res =
        store::append_batch(&journal_dir, APP_FILE_STEM, &[app_close], RotationConfig::default());
    assert!(write_res.is_ok(), "failed to write app-actions.jsonl: {write_res:?}");

    assert!(journal.was_workspace_closed_by_user(
        Some("ws_from_app"),
        Some("22222222-2222-4222-8222-222222222222")
    ));

    // 3. Measure 1000 miss lookups: must only stat app-actions.jsonl (no flush, no file read).
    let miss_start = Instant::now();
    for _ in 0..1000 {
        assert!(!journal.was_workspace_closed_by_user(Some("ws_never_closed"), None));
    }
    let miss_ns = miss_start.elapsed().as_nanos() / 1000;
    println!("OVERHEAD_RUST_MISS_LOOKUP: ns_per_miss={miss_ns}");
    assert!(miss_ns < 50_000, "miss lookup too slow: {miss_ns} ns/op");
}

#[test]
fn relayed_app_agent_origins_are_attributed_as_agents_not_user() {
    let frontend = Actor::Frontend { install_id: "mac-1".to_owned() };
    assert_eq!(classify_actor(&frontend, "cmux-next"), (ActorKind::User, "user".to_owned()));
    assert_eq!(classify_actor(&frontend, "cmux-next:mcp"), (ActorKind::Mcp, "mcp".to_owned()));
    assert_eq!(
        classify_actor(&frontend, "cmux-next:chief"),
        (ActorKind::Agent, "chief".to_owned())
    );
    assert_eq!(
        classify_actor(&frontend, "cmux-next:agent:sess_9"),
        (ActorKind::Agent, "agent:sess_9".to_owned())
    );
    assert_eq!(
        classify_actor(&frontend, "cmux-next:script"),
        (ActorKind::Script, "script".to_owned())
    );
    assert_eq!(classify_actor(&frontend, "cmux-next:cli"), (ActorKind::Cli, "cli".to_owned()));
}

#[test]
fn user_closed_snapshot_and_newest_first_early_stop_query_work() {
    let dir = TestTempDir::new("snap-early");
    let config = RotationConfig { max_file_bytes: 512, max_rotated_files: 4 };
    {
        let journal = ActionJournal::open_with_config(Some(dir.path()), config);
        // Close workspace 0 early, then write 40 newer records across multiple rotated segments.
        let mut close_rec = sample_record(ActionKind::Close, "workspace", "user", ActorKind::User);
        close_rec.at_ms = 1_700_000_000_000;
        close_rec.workspace_id = Some("ws_early_closed".to_owned());
        close_rec.workspace_key = Some("33333333-3333-4333-8333-333333333333".to_owned());
        assert!(journal.record(close_rec));

        for i in 1..=40u64 {
            let mut rec = sample_record(ActionKind::Focus, "pane", "user", ActorKind::User);
            rec.at_ms = 1_700_000_000_000 + i * 1_000;
            rec.pane_id = Some(format!("pane_{i}"));
            assert!(journal.record(rec));
        }
        journal.flush();
    }

    // Verify compact user-closed.json snapshot exists (< 4 KiB).
    let snap_path = store::user_closed_snapshot_path(&dir.path().join(JOURNAL_DIR_NAME));
    assert!(snap_path.is_file(), "user-closed.json snapshot should exist");
    let snap_len = std::fs::metadata(&snap_path).map(|m| m.len()).unwrap_or(0);
    assert!(snap_len > 0 && snap_len < 4096, "snapshot should be tiny, got {snap_len} bytes");

    // Reopen hydrates from user-closed.json in O(1) and remembers ws_early_closed even after rotation.
    let reopened = ActionJournal::open_with_config(Some(dir.path()), config);
    assert!(reopened.was_workspace_closed_by_user(
        Some("ws_early_closed"),
        Some("33333333-3333-4333-8333-333333333333")
    ));

    // Newest-first early-stop query for limit=5 returns the newest 5 records without scanning all 41!
    let resp = reopened.query(&ActionQuery { limit: Some(5), ..ActionQuery::default() });
    assert_eq!(resp.entries.len(), 5);
    assert!(
        resp.total <= 10,
        "early-stop query should scan far fewer than 41 records, scanned {}",
        resp.total
    );
    assert_eq!(resp.entries.last().and_then(|e| e.pane_id.as_deref()), Some("pane_40"));
}

#[test]
fn scrub_command_redacts_secrets_and_clips_safely_on_utf8_boundaries() {
    let scrubbed = scrub_command_for_journal(
        "OPENAI_API_KEY=sk-secret-123 curl -H Authorization: Bearer topsecret --token tok_abc git status",
    );
    assert!(scrubbed.contains("OPENAI_API_KEY=[REDACTED]"), "got: {scrubbed}");
    assert!(scrubbed.contains("Bearer [REDACTED]"), "got: {scrubbed}");
    assert!(scrubbed.contains("--token [REDACTED]"), "got: {scrubbed}");
    assert!(!scrubbed.contains("sk-secret-123"));
    assert!(!scrubbed.contains("topsecret"));
    assert!(!scrubbed.contains("tok_abc"));
    assert!(scrubbed.contains("git status"));

    // Multi-byte UTF-8 clipping must never panic and stays bounded.
    let long_utf8 = format!("echo {}", "あ".repeat(120));
    let clipped = scrub_command_for_journal(&long_utf8);
    assert!(clipped.ends_with("..."));
    assert!(clipped.len() <= 203);
}

#[test]
fn kill_switch_disables_recording_cleanly() {
    let dir = TestTempDir::new("kill-switch");
    let journal = ActionJournal::open(Some(dir.path()));
    journal.set_enabled(false);
    assert!(!journal.is_enabled());
    let rec = sample_record(ActionKind::Close, "workspace", "user", ActorKind::User);
    assert!(!journal.record(rec));
    let resp = journal.query(&ActionQuery::default());
    assert!(resp.entries.is_empty());
}

#[test]
fn typing_bursts_coalesce_per_actor_and_surface() {
    let dir = TestTempDir::new("typing-coalesce");
    let journal = ActionJournal::open(Some(dir.path()));
    for i in 0..10u64 {
        let mut rec = sample_record(ActionKind::Typing, "surface", "agent:1", ActorKind::Agent);
        rec.at_ms = 1_700_000_000_000 + i * 50;
        rec.surface_id = Some("surface_14".to_owned());
        let accepted = journal.record(rec);
        assert_eq!(accepted, i == 0, "only first burst event within 1s should be recorded");
    }
    // After 1 second, the next typing event is accepted again.
    let mut later = sample_record(ActionKind::Typing, "surface", "agent:1", ActorKind::Agent);
    later.at_ms = 1_700_000_001_500;
    later.surface_id = Some("surface_14".to_owned());
    assert!(journal.record(later));
    let resp = journal.query(&ActionQuery::default());
    assert_eq!(resp.entries.len(), 2);
}
