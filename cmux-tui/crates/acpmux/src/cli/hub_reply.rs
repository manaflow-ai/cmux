//! The reply to a prompt that went through the mesh hub, for a caller that waits for it
//! (`acpmux run --machine HOST`, `acpmux send --wait HOST/NAME`).
//!
//! A chat only the hub reaches (no ssh peer, no tailnet: a lane VM's link to a bare-metal
//! host) takes its prompt as a mesh delivery (`server/mesh_send.rs`). The daemon answers
//! `session/prompt` with the delivery's receipt (`deliveryId: "mesh:…"`, `status: "queued"`) and
//! streams nothing, since no turn runs here. Before this, the caller read that receipt as a turn
//! that never ran and failed with `no_turn`, while the turn ran on the far machine and its reply
//! was never read: `acpmux run --machine HOST …` from a lane VM printed
//! "the daemon answered the prompt without running a turn" (2026-11-30 09:51Z) though
//! `acpmux info HOST/…` showed the turn completed one second later.
//!
//! Now the caller waits for that turn through the same hub reads `acpmux info` and `acpmux last`
//! take (`server/mesh_read.rs`): the far chat's `lastTurn` names the prompt id it ran
//! (`promptId`, the delivery's own), and once it does, the reply is that turn's, read from the
//! log by its turn id ([`super::output::turn_reply`]). Between two reads of the info the far
//! daemon holds a wait for the chat's next ready state (`server/mesh_read_wait.rs`), so the turn's
//! end is read one hub round trip after it ends; a far build that carries no wait, or no state
//! seq to wait past, falls back to a backoff ([`STEPS`]) until the caller's deadline. A hub failure that passes (`retryable`, a 503) is asked again; a delivery
//! the local outbox says failed ends the wait with its error.

use crate::client::Client;
use crate::rpc::method;
use anyhow::Result;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;

use super::output::{CollectResult, before_deadline, turn_reply};

/// The waits between two reads of the far chat's info: quick at first (a short turn ends in
/// a few seconds), then at most every 5 s for a long one.
pub(crate) const STEPS: [Duration; 4] = [
    Duration::from_millis(500),
    Duration::from_secs(1),
    Duration::from_secs(2),
    Duration::from_secs(5),
];

/// The most `no session` answers in a row taken as the hub not knowing the new chat yet.
const NOT_FOUND_PASSES: u32 = 3;

/// The prompt id of a mesh delivery's receipt that answered a prompt with no turn here, or
/// `None` for any other answer (a turn this daemon ran names its `turnId`).
pub(crate) fn mesh_prompt(result: &Value) -> Option<String> {
    if result.pointer("/_meta/acpmux/turnId").is_some() {
        return None;
    }
    let delivery = result.get("deliveryId").and_then(Value::as_str)?;
    let from_delivery = delivery.strip_prefix("mesh:")?;
    let prompt = result.get("promptId").and_then(Value::as_str).unwrap_or(from_delivery);
    (!prompt.is_empty()).then(|| prompt.to_owned())
}

/// The far turn that ran `prompt`, once it ended: its turn id and stop reason, from the chat's
/// `lastTurn` (a later turn there has replaced it only after this one ended, and the reply is
/// then still read by its own turn id from the log; a `lastTurn` of another prompt reads as
/// not ended yet).
pub(crate) fn ended_turn(info: &Value, prompt: &str) -> Option<(String, String)> {
    let last = info.get("lastTurn")?;
    if last.get("promptId").and_then(Value::as_str) != Some(prompt) {
        return None;
    }
    let turn = last.get("turnId").and_then(Value::as_str)?.to_owned();
    let stop = last
        .get("stopReason")
        .and_then(Value::as_str)
        .or_else(|| last.get("status").and_then(Value::as_str))
        .unwrap_or("end_turn")
        .to_owned();
    Some((turn, stop))
}

/// Why the far turn that ran `prompt` failed, once its `lastTurn` says it ended `failed`: a turn
/// refused before its agent started (`fail_unstarted_turn`: a -32000 start refusal, a sandbox
/// that refused the folder) or one that failed while it ran. Before this, `acpmux send --wait
/// HOST/NAME` read that end as a reply, printed nothing and exited 0; now the wait ends with the
/// error and a non-zero exit, as a failed turn here does.
pub(crate) fn far_turn_failure(info: &Value, prompt: &str) -> Option<String> {
    let last = info.get("lastTurn")?;
    if last.get("promptId").and_then(Value::as_str) != Some(prompt)
        || last.get("status").and_then(Value::as_str) != Some("failed")
    {
        return None;
    }
    let why = ["errorText", "error"]
        .iter()
        .find_map(|key| last.get(key).and_then(Value::as_str).map(str::trim))
        .filter(|why| !why.is_empty())
        .unwrap_or("no reason was recorded");
    Some(match last.get("code").and_then(Value::as_i64) {
        Some(code) => format!("{why} (code {code})"),
        None => why.to_owned(),
    })
}

/// The local outbox's failure of the delivery, if it failed for good (`send --status`).
pub(crate) fn delivery_failed(status: &Value) -> Option<String> {
    let failed = matches!(
        status.get("status").and_then(Value::as_str),
        Some("failed" | "refused" | "expired" | "dead")
    );
    if !failed {
        return None;
    }
    let why = match status.get("error") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Null) | None => "no reason given".to_owned(),
        Some(other) => other.to_string(),
    };
    Some(why)
}

/// Whether the daemon answered `not_found` (`-32002`): the hub does not know the chat (yet).
fn not_found_error(e: &anyhow::Error) -> bool {
    e.downcast_ref::<crate::client::DaemonError>().is_some_and(|d| d.0.code == -32002)
}

/// The wait before read `n` (0-based) of the far chat's info.
pub(crate) fn step(n: usize) -> Duration {
    // Past the table, the last (longest) wait repeats.
    STEPS.get(n).or(STEPS.last()).copied().unwrap_or(Duration::from_secs(5))
}

/// The least time between two reads of the far chat's info, so a wait that answers at once (a
/// far build that resolves it on a row it already had) never spins the reads.
const LEAST_GAP: Duration = Duration::from_millis(250);

/// The gap before the next info read: a wait for the far chat's next ready state past `seq`,
/// held there (`server/mesh_read_wait.rs`); with no seq, or a wait that failed, `pause`.
async fn settle(client: &Client, id: &str, seq: Option<u64>, pause: Duration) {
    let started = tokio::time::Instant::now();
    let waited = match seq {
        Some(seq) => client
            .request(
                method::MUX_WAIT,
                json!({
                    "sessions": [id],
                    "until": ["ready"],
                    "afterSeq": {id: seq},
                    "timeoutMs": crate::server::mesh_relay::read::hub_wait::SLICE.as_millis(),
                }),
            )
            .await
            .is_ok(),
        None => false,
    };
    let floor = if waited { LEAST_GAP } else { pause };
    tokio::time::sleep(floor.saturating_sub(started.elapsed())).await;
}

/// Waits for the far turn that runs `prompt` (delivered as `delivery`) and reads its reply.
pub(crate) async fn wait(
    client: &Arc<Client>,
    id: &str,
    result: &Value,
    prompt: &str,
    deadline: Option<tokio::time::Instant>,
) -> Result<CollectResult> {
    let delivery = result.get("deliveryId").and_then(Value::as_str).unwrap_or_default().to_owned();
    let mut not_found = 0u32;
    let mut n = 0usize;
    // The far chat's state seq at the last info read: the next wait is for a change past it.
    let mut seq: Option<u64> = None;
    let (turn, stop_reason) = loop {
        let pause = step(n);
        n += 1;
        before_deadline(deadline, id, async {
            settle(client, id, seq.take(), pause).await;
            Ok(())
        })
        .await?;
        if !delivery.is_empty()
            && let Ok(status) =
                client.request(method::MUX_SEND_STATUS, json!({"deliveryId": delivery})).await
            && let Some(why) = delivery_failed(&status)
        {
            return Err(crate::cli::errors::AppError::new(
                crate::cli::errors::Code::Runtime,
                "delivery_failed",
                format!("the prompt to {id} went through the mesh hub and failed: {why}"),
            )
            .with_session(id)
            .into());
        }
        let info = before_deadline(deadline, id, async {
            Ok(client.request(method::MUX_INFO, json!({"sessionId": id})).await)
        })
        .await?;
        match info {
            Ok(info) => {
                not_found = 0;
                seq = info.get("stateSeq").and_then(Value::as_u64);
                if let Some(why) = far_turn_failure(&info, prompt) {
                    return Err(crate::cli::errors::AppError::new(
                        crate::cli::errors::Code::Runtime,
                        "turn_failed",
                        format!("the turn on {id} failed: {why}"),
                    )
                    .with_session(id)
                    .into());
                }
                if let Some(ended) = ended_turn(&info, prompt) {
                    break ended;
                }
            }
            Err(e) => {
                let passes = crate::cli::errors::classify(&e).retryable
                    || (not_found_error(&e) && {
                        not_found += 1;
                        not_found <= NOT_FOUND_PASSES
                    });
                if !passes {
                    return Err(e);
                }
            }
        }
    };
    let reply = before_deadline(deadline, id, async {
        let mut tries = 0;
        loop {
            match turn_reply(client, id, &turn).await {
                Ok(reply) => return Ok(reply.unwrap_or_default()),
                Err(e) if tries < 3 && crate::cli::errors::classify(&e).retryable => {
                    tries += 1;
                    tokio::time::sleep(step(tries)).await;
                }
                Err(e) => return Err(e),
            }
        }
    })
    .await?;
    Ok(CollectResult { reply, stop_reason, permissions_asked: 0, permissions_denied: 0 })
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "hub_reply_tests.rs"]
mod tests;
