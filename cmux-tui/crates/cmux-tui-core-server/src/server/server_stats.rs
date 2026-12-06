//! `server-stats`: where the daemon spends its time.

use super::{MAX_SERVER_CONNECTIONS, Mux};
use cmux_tui_core::diagnostics::{SERVER_STATS_SCHEMA, ServerStatsSnapshot};

/// The optional section that reports resource projection spans.
const RESOURCE_PROJECTION: &str = "resource_projection";
/// The optional section that reports which thread commits durable writes.
const WRITE_PATH: &str = "write_path";
/// The optional section that reports the registry and state locks by site.
const LOCKS: &str = "locks";
/// The optional section that counts the session's queued agent hook events
/// and those `reset-state` dropped (`diagnostics::HookQueueSnapshot`).
const HOOK_QUEUE: &str = "hook_queue";
/// The optional section that reports the registry's disk use by file and by
/// journal kind (`diagnostics::DiskUsageSnapshot`).
const DISK: &str = "disk";
/// Adds the registry's journal checkpoints to `disk`
/// (`diagnostics::CheckpointDiskSnapshot`). A name of its own: an older SDK
/// that asks for `disk` gets exactly the shape it decodes.
const DISK_CHECKPOINTS: &str = "disk_checkpoints";
/// The optional section that counts the requests by command name and by client kind
/// (`diagnostics::CommandStatsSnapshot`).
const COMMANDS: &str = "commands";
/// The optional section that lists the clients that follow the journal live
/// and whether they keep the rows left out at rest
/// (`mux::JournalFollowersSnapshot`).
const JOURNAL_FOLLOWERS: &str = "journal_followers";

/// Read every counter; sections outside `include` stay absent so older SDK
/// decoders, which refuse unknown result fields, keep working.
pub(super) fn server_stats(mux: &Mux, include: Option<&[String]>) -> ServerStatsSnapshot {
    let wants = |section: &str| include.is_some_and(|names| names.iter().any(|n| n == section));
    ServerStatsSnapshot {
        schema: SERVER_STATS_SCHEMA,
        uptime_ms: u64::try_from(mux.uptime().as_millis()).unwrap_or(u64::MAX),
        registry_lock: mux.registry_lock_stats(),
        journal_writer: mux.journal_writer_stats(),
        connections: mux.connection_stats().snapshot(MAX_SERVER_CONNECTIONS as u64),
        resource_projection: wants(RESOURCE_PROJECTION).then(|| mux.resource_projection_stats()),
        write_path: wants(WRITE_PATH).then(|| mux.write_path_stats()),
        locks: wants(LOCKS).then(|| mux.lock_detail_stats()),
        hook_queue: wants(HOOK_QUEUE)
            .then(|| {
                mux.connection_stats().socket().map(cmux_tui_core::diagnostics::HookQueueSnapshot::beside)
            })
            .flatten(),
        disk: wants(DISK).then(|| mux.disk_usage_stats(wants(DISK_CHECKPOINTS))).flatten(),
        commands: wants(COMMANDS).then(|| mux.connection_stats().commands().snapshot()),
        journal_followers: wants(JOURNAL_FOLLOWERS).then(|| mux.journal_followers_stats()),
    }
}

#[cfg(test)]
#[path = "server_stats_tests.rs"]
mod tests;
