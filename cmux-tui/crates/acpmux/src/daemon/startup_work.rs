//! The startup work after the ready line (`run`): the store, the list order, the live chats'
//! logs and adoption, beside what an agent start needs, then the work that runs until shutdown.
//! Supervised as one task: a startup that panicked can never finish, so the daemon stops for a
//! restart.

#[cfg(debug_assertions)]
use super::test_panic_in;
use crate::config::home;
use crate::hub::Hub;
use std::sync::Arc;
#[cfg(debug_assertions)]
use std::time::Duration;

pub(super) async fn run(
    hub: Arc<Hub>,
    gauges: &'static crate::gauges::Gauges,
    place_migration: Option<u64>,
) {
    {
        let _phase = gauges.phase("wait for store");
        hub.wait_store().await;
    }
    // The list's kept order first, before any log is read (`list_order.rs`): a list page
    // or usage pass that comes before the logs are read waits for this sort alone, not
    // for adoption and every log as well. After the ready line, so start stays instant.
    {
        let _phase = gauges.phase("list order");
        let sorting = hub.clone();
        if let Err(e) = tokio::task::spawn_blocking(move || sorting.sort_list_order()).await {
            tracing::error!("sorting the list order failed: {e}");
        }
    }
    // Place modes: every chat older than them is pinned to this machine, once, so
    // nothing moves unasked (`hub/place_migrate.rs`). Beside the rest of the start, never
    // in front of it: one saved pin per chat, thousands of chats on a busy Mac. Until it
    // ends, a chat with no pin reads as pinned here. A later start finds the marker.
    if let Some(cutoff) = place_migration {
        let migrating = hub.clone();
        tokio::task::spawn_blocking(move || {
            migrating.migrate_place_modes(&home(), cutoff);
        });
    }
    #[cfg(debug_assertions)]
    test_panic_in("startup");
    // Debug builds only: `ACPMUX_TEST_DELAY_LOAD_LOGS_MS` holds the chat-log
    // load and adoption, as a large log store did, so integration tests can ask in
    // that window. Bounded; release builds have no seam.
    #[cfg(debug_assertions)]
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_DELAY_LOAD_LOGS_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        tokio::time::sleep(Duration::from_millis(ms.min(10_000))).await;
    }
    // Debug builds only: hold the live-log/adoption boundary for tests that prove a
    // request does not wait on global startup. Release builds have no seam.
    #[cfg(debug_assertions)]
    if std::env::var_os("ACPMUX_TEST_HOLD_STARTUP").is_some() {
        let held =
            tokio::task::spawn_blocking(|| crate::hub::test_hold("ACPMUX_TEST_HOLD_STARTUP"));
        let _ = held.await;
    }
    // What an agent start needs (login environment, catalog, launcher checks, vault)
    // runs beside the chats: a new chat waits for it alone, and a chat's own start for it
    // and its own adoption, never for every host's adoption (`hub/startup.rs`).
    let chats = async {
        // Agents that outlived the previous daemon come back first: their chats' logs
        // (tails, queues), then adoption. Every other chat's log is read in the background
        // after it, or first by a request for that chat (`hub/log_load.rs`).
        {
            let _adopted = crate::hub::AdoptionReady(&hub.adoption_ready);
            // Pipeline each hosted chat's log load right before its own adoption
            // (`hub/hosts/pipeline.rs`), fastest-to-load first, so a giant or stale chat never
            // holds fast chats behind a global log-load barrier.
            let _phase = gauges.phase("adopt agent hosts");
            hub.adopt_agent_hosts().await;
            // The rows' view of the hosts follows what the pass left (`hub/host_view.rs`).
            hub.hosts_adopted();
            drop(_phase);
            // Any hosted chat whose host exited before adoption read `hosts/` is loaded here;
            // chats already loaded during pipelined adoption are skipped in 0 ms.
            let _phase = gauges.phase("live chat logs");
            hub.load_live_logs_async().await;
            drop(_phase);
            let _phase = gauges.phase("settle unadopted");
            hub.settle_unadopted().await;
            // The turns the restart before this start cut, counted now that every agent
            // that outlived it is adopted (`update_turns.rs`).
            // Each chat it handed over gets its pause line where its turn paused, so an
            // update reads as one turn with a pause ("Updated cmux · 3 s").
            if let Some(last) = crate::update_turns::settle(
                &home(),
                crate::build_info::build(),
                &hub.update_turn_rows(),
            ) {
                hub.append_restart_pauses(&last);
            }
        }
        {
            let _phase = gauges.phase("recover workflows");
            hub.recover_workflows().await;
        }
        {
            let hub = hub.clone();
            hub.clone().scope.spawn_until_cancelled("restore-chat-logs", async move {
                {
                    let _phase = gauges.phase("all chat logs");
                    hub.load_logs_async().await;
                }
                if hub.shutting_down() {
                    return;
                }
                hub.finish_clone_boot(&home());
                // Once every log is read: a pass reads only chats whose log is loaded.
                let _worker = hub.retention_worker_for_daemon();
                // A chat's sealed segments go cold as they seal (`cold_segments.rs`).
                let _cold_segments = hub.cold_segments_worker();
                // A chat's pack seals a segment as its log grows (`pack_as_it_grows.rs`).
                let _packs = hub.pack_as_it_grows_worker();
                // A peer down past the cold bound keeps its rows on disk only
                // (`hub/peer_cold.rs`).
                let _cold_peers = hub.peer_cold_worker();
                // Archives inactive chats when set (`hub/inactive_archive.rs`).
                hub.inactive_archive_worker();
                // Archives and offloads done chats when set (`hub/session_lifecycle.rs`).
                hub.lifecycle_worker();
                // Every chat's held messages, once every log is read: a deadline wake the
                // restart lost is armed again, and what no turn can take expires back to
                // its sender (`hub/inbox_deadline.rs`).
                let _deadlines = hub.inbox_deadline_worker();
            });
        }
        // A chat a machine's Full-access setting moved out of its policy's mode goes back:
        // a revoke the previous daemon saved may not have reached it (`crate::pairing`).
        // A chat started before this runs in its policy's mode already (`hold_policy_mode`).
        let _phase = gauges.phase("hold policies");
        hub.hold_policies_again().await;
    };
    let (reloaded, ()) = tokio::join!(hub.prepare_spawns(), chats);
    {
        let _phase = gauges.phase("finish startup");
        hub.finish_startup_after_prepare(reloaded).await;
    }
    // A move to another machine the previous daemon left goes on, or says why it did not
    // happen and pauses its fresh Cloud machine (`server/place_set.rs`).
    crate::server::place_set::resume(&hub);
    // An agent the previous daemon left, started from a profile changed since or running
    // from a binary that an update moved, restarts on the profile and binary installed now,
    // between turns (`hub/profile_respawn.rs`, `hub/stale_host_respawn.rs`).
    hub.spawn_startup_respawns();
    // Until shutdown aborts this task, on every path (a signal too).
    hub.run_after_startup().await;
}
