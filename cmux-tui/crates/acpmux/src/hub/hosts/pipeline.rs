//! Per-session pipelined log load and adoption after a daemon restart (`hosts.rs`,
//! `daemon/startup_work.rs`).
//!
//! Loading every hosted chat's log in one global barrier before adopting any host held every fast
//! chat behind the slowest giant or stale-restore-point chat (30-70 s on a loaded Mac). Instead,
//! each host record loads its own chat's log right before adopting that host, sorted
//! fastest-to-load first (already loaded, then smallest unread delta past `restore-point.json`,
//! non-forked before forked). Each adopted chat immediately calls `chat_adopted` so its prompts
//! and streams proceed without waiting for slower chats.

use super::super::full_access_bound::OffLatch;
use super::*;
use crate::agent_host;
use futures_util::StreamExt;
use std::path::{Path, PathBuf};

impl Hub {
    /// Adoption ordering key for `session_id`: already-loaded or unknown sessions first, then
    /// non-forked before forked, then fewest records unread past `restore-point.json`.
    pub(super) fn adoption_order_key(&self, session_id: &str) -> (u8, bool, u64) {
        let Some(session) = self.session_by_id(session_id) else {
            return (0, false, 0);
        };
        if self.session_log_loaded(&session) {
            return (0, false, 0);
        }
        let is_fork = session.read_meta(|m| m.fork_seq.is_some());
        let seq = session.seq.load(Ordering::Relaxed);
        let rp_seq = if is_fork { 0 } else { self.restore_point_seq(&session) };
        (1, is_fork, seq.saturating_sub(rp_seq))
    }

    /// Loads each hosted chat's own log and immediately adopts its host, up to 8 concurrently,
    /// fastest-to-load first. Returns session ids whose adoption hello timed out (for the one
    /// retry pass in `adopt_agent_hosts`).
    pub(super) async fn adopt_good_records(
        self: &Arc<Self>,
        dir: &Path,
        mut good: Vec<(PathBuf, agent_host::HostRecord)>,
        off: &OffLatch,
    ) -> Vec<String> {
        good.sort_by_cached_key(|(_, record)| self.adoption_order_key(&record.session_id));
        let missed = std::sync::Mutex::new(Vec::new());
        futures_util::stream::iter(good)
            .for_each_concurrent(8, |(_, record)| {
                let (dir, off, missed) = (dir, off, &missed);
                async move {
                    let session_id = record.session_id.clone();
                    if let Some(session) = self.session_by_id(&session_id) {
                        self.session_log(&session).await;
                    }
                    if super::super::adopt_retry::adoption_hello_scope(
                        self.adopt_record(dir, record, off),
                    )
                    .await
                    {
                        missed.lock().unwrap_or_else(|e| e.into_inner()).push(session_id);
                    }
                }
            })
            .await;
        missed.into_inner().unwrap_or_else(|e| e.into_inner())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use crate::config::{Config, StoreMode};
    use crate::store::{EventRecord, META_SCHEMA, SessionMeta};

    fn test_hub(root: &Path) -> Arc<Hub> {
        let mut cfg = Config::default();
        cfg.store.mode = StoreMode::Local;
        let store = crate::store::open(&cfg.store, root).unwrap();
        Hub::new_loading(cfg, store, Mailbox::memory())
    }

    fn install_chat(
        hub: &Arc<Hub>,
        id: &str,
        last_seq: u64,
        fork_seq: Option<u64>,
    ) -> Arc<Session> {
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "fake",
            "cwd": "/tmp",
            "status": "ready",
            "lastSeq": last_seq,
            "createdAt": 1,
            "updatedAt": 1
        }))
        .unwrap();
        meta.fork_seq = fork_seq;
        hub.store.save(&meta).unwrap();
        hub.install_stored_session(meta, true, false, true);
        hub.session_by_id(id).unwrap()
    }

    fn fake_record(session_id: &str) -> (PathBuf, agent_host::HostRecord) {
        let record = agent_host::HostRecord {
            record_version: agent_host::RECORD_VERSION,
            session_id: session_id.to_owned(),
            incarnation: format!("inc-{session_id}"),
            host_pid: u32::MAX,
            start_nonce: format!("nonce-{session_id}"),
            harness_pid: None,
            owner_token: "test-owner".to_owned(),
            caller_token: None,
            protocol_min: agent_host::PROTOCOL_MIN,
            protocol_max: agent_host::PROTOCOL_MAX,
            host_build: "test".to_owned(),
            socket: PathBuf::from("/nonexistent/host.sock"),
            claude_translator: false,
            host_level: 0,
            holder: None,
            local_chatgpt_expiry: None,
            local_kimi_expiry: None,
        };
        (PathBuf::from(format!("/nonexistent/{session_id}.json")), record)
    }

    #[test]
    fn adoption_order_puts_loaded_and_small_unread_before_large_and_forked() {
        let dir =
            std::env::temp_dir().join(format!("acpmux-pipeline-order-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let hub = test_hub(&dir);
        let loaded = install_chat(&hub, "loaded", 50_000, None);
        loaded.log_loaded.store(true, Ordering::SeqCst);

        let small = install_chat(&hub, "small", 100, None);
        let big_fresh = install_chat(&hub, "big-fresh", 200_000, None);
        // Save a valid restore point near the end of big-fresh so its unread delta is tiny (50).
        hub.store
            .append(
                &big_fresh.id,
                &EventRecord {
                    seq: 199_950,
                    at: 10,
                    dir: "mux".into(),
                    kind: "turn_result".into(),
                    msg: json!({"status": "completed"}),
                    host_seq: None,
                },
            )
            .unwrap();
        hub.save_restore_point(
            &big_fresh,
            super::super::restore_point::RestorePoint { seq: 199_950, ..Default::default() },
        );
        assert_eq!(hub.restore_point_seq(&big_fresh), 199_950);

        let big_stale = install_chat(&hub, "big-stale", 200_000, None);
        let forked = install_chat(&hub, "forked", 500, Some(100));

        let mut ids = vec![
            forked.id.clone(),
            big_stale.id.clone(),
            small.id.clone(),
            big_fresh.id.clone(),
            loaded.id.clone(),
        ];
        ids.sort_by_key(|id| hub.adoption_order_key(id));
        assert_eq!(ids, vec!["loaded", "big-fresh", "small", "big-stale", "forked"]);

        // The old format can have split a steer from its refusal. A session
        // that needs a full replay must not keep priority over short logs.
        let mut legacy = hub.read_restore_point(&big_fresh).unwrap();
        legacy.v = 1;
        hub.store.save_restore_point(&big_fresh.id, &serde_json::to_vec(&legacy).unwrap()).unwrap();
        assert!(hub.read_restore_point(&big_fresh).is_none());
        assert_eq!(hub.restore_point_seq(&big_fresh), 0);
        assert!(hub.adoption_order_key(&big_fresh.id) > hub.adoption_order_key(&small.id));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn fast_hosted_chat_loads_and_proceeds_while_slow_hosted_chat_is_held() {
        let dir = std::env::temp_dir().join(format!("acpmux-pipeline-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let hub = test_hub(&dir);
        let fast = install_chat(&hub, "fast-chat", 5, None);
        let slow = install_chat(&hub, "slow-chat", 50_000, None);

        // Hold slow-chat's `log_load` lock on a helper thread to simulate a giant log taking tens
        // of seconds without holding a MutexGuard across an await point.
        let (locked_tx, locked_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let slow_holder = slow.clone();
        let holder = std::thread::spawn(move || {
            let _held = slow_holder.log_load.lock().unwrap();
            let _ = locked_tx.send(());
            let _ = release_rx.recv();
        });
        locked_rx.recv().unwrap();
        let off = hub.off_latch();
        let hub_bg = hub.clone();
        let dir_bg = dir.clone();
        let task = tokio::spawn(async move {
            hub_bg
                .adopt_good_records(
                    &dir_bg,
                    vec![fake_record("slow-chat"), fake_record("fast-chat")],
                    &off,
                )
                .await;
        });

        // fast-chat must load its own log without waiting for slow-chat's log_load lock.
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while !fast.log_loaded.load(Ordering::SeqCst) {
            assert!(
                tokio::time::Instant::now() < deadline,
                "fast-chat log load was blocked behind slow-chat"
            );
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        assert!(!slow.log_loaded.load(Ordering::SeqCst));

        // Release slow-chat and confirm the pipelined pass finishes cleanly.
        let _ = release_tx.send(());
        holder.join().unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), task)
            .await
            .expect("pipeline finished after releasing slow-chat")
            .unwrap();
        assert!(slow.log_loaded.load(Ordering::SeqCst));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
