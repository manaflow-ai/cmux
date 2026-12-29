//! `acpmux machine load` (`host load`): thin daemon-query wrapper over `acpmux_placement::host_load`.

pub use acpmux_placement::host_load::*;

/// The sample: the `/proc` reads (blocking, about [`CPU_WINDOW`]) beside the daemon's answer.
pub async fn sample() -> Load {
    let reads = tokio::task::spawn_blocking(read_host);
    // The daemon's turn count file first (`turns_file.rs`): it needs no answer, and a pegged
    // machine's daemon answers too late (read-back 46217896376). With it, the daemon has only
    // `FILE_WAIT` for `heavy` and `memStall`.
    let file = crate::turns_file::read_fresh();
    let wait = if file.is_some() { FILE_WAIT } else { DAEMON_WAIT };
    let status = crate::timeout(wait, daemon_status()).await.ok().flatten();
    let mut load = reads.await.unwrap_or_default();
    load.at = crate::store::now_ms();
    let turns = file.or_else(|| status.as_ref().and_then(turns_of));
    load.local_turns = turns;
    load.busy = turns.map(|n| n > 0);
    load.heavy = status.as_ref().and_then(heavy_of);
    load.mem_stall = status.as_ref().and_then(mem_stall_of);
    load
}

/// The running daemon's status; none when there is no daemon (never starts one).
async fn daemon_status() -> Option<serde_json::Value> {
    let client = crate::client::Client::connect(&crate::config::socket_path()).await.ok()?;
    client.request(crate::rpc::method::MUX_STATUS, serde_json::json!({})).await.ok()
}
