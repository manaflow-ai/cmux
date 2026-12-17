//! A kept delivery the team hub answers `404 mesh.unknown_recipient` for, while the send relay
//! (`sendRelay`, `cli/send_relay.rs`: on a lane VM, the `lane-gh` broker) lists its target live,
//! is handed to that relay by the outbox itself, instead of waiting out its attempts and
//! bouncing to its sender.
//!
//! Before (2026-11-29 09:20-09:27Z): sends to a coordinator session on another lane VM
//! by name, by display name and by session id were queued (the hub was reachable, so `acpmux
//! send` queued them rather than relay them, `cli/run/standard.rs` `hub_send_first`), the hub
//! answered 404 on every attempt, and all three bounced, while `acpmux ls` listed the session as
//! working from the relay's listing and `lane-gh send` through the broker delivered. 52 other
//! dead letters on that host carried the same 404.
//!
//! - Only a target only the hub routes (no session here, no peer row) whose hub answer was
//!   `mesh.unknown_recipient`, and only when the relay's listing (its kept copy, the one `ls`
//!   serves, or a fresh read) has one row for it. A typo the relay does not list still waits
//!   and fails as before.
//! - Text only, as every relayed send: a message with another block (a file, an image) is never
//!   sent without it, and goes on waiting for the hub.
//! - Once at most: `Delivery::broker_maybe` is saved before the relay runs. A relay that exits 0
//!   delivered it; one that exits non-zero or cannot start sent nothing (the mark is cleared and
//!   the hub's path goes on); one that ran past its deadline may have delivered it, so it fails
//!   with that said (its dead letter keeps the whole text), never sent another way. A restart
//!   that finds the mark does the same.

use super::outbox::Next;
use crate::hub::Hub;
use crate::hub::outbox::Delivery;
use crate::send_relay::{self, Lookup, RelayMetadata};
use serde_json::{Value, json};
use std::sync::Arc;

/// How long the relay's listing may take when its kept copy has no row for the target.
// timeout: a relay listing read only when the kept listing has no row for the target; past it the target counts as not listed.
const LIST_DEADLINE: std::time::Duration = std::time::Duration::from_secs(5);
/// How long the relay's send may take: `lane-gh send` answers in well under a second when the
/// broker is up.
const SEND_DEADLINE: std::time::Duration = std::time::Duration::from_secs(45);

/// What handing a delivery to the relay did.
#[derive(Debug)]
pub(super) enum Broker {
    /// The relay took it: the delivery's accepted value.
    Taken(Value),
    /// Not tried, or tried and nothing was sent: the hub's path goes on. The text says why, for
    /// the delivery's reason (empty when it was not tried at all).
    NotSent(String),
    /// It may have reached the target: fail it with this reason, never send it again.
    Maybe(String),
}

/// The message's text when it is text alone.
fn text_only(d: &Delivery) -> Option<String> {
    let blocks = d.request.get("prompt")?.as_array()?;
    let texts: Option<Vec<&str>> = blocks
        .iter()
        .map(|b| {
            (b.get("type").and_then(Value::as_str) == Some("text"))
                .then(|| b.get("text").and_then(Value::as_str))
                .flatten()
        })
        .collect();
    let text = texts?.join("\n");
    (!text.is_empty()).then_some(text)
}

/// The kept relay listing beside the outbox's file (`ls_far.rs` `CACHE_FILE`, the acpmux home),
/// else the acpmux home's.
fn cache_path(hub: &Hub) -> std::path::PathBuf {
    hub.outbox
        .dead_letters_path()
        .map_or_else(crate::ls_far::cache_file, |p| p.with_file_name(crate::ls_far::CACHE_FILE))
}

/// Whether the relay lists `target`: its kept listing first, else a read within
/// [`LIST_DEADLINE`]. A listing that fails is not a listing.
async fn listed(relay: &send_relay::SendRelay, cache: std::path::PathBuf, target: &str) -> bool {
    let (relay, target) = (relay.clone(), target.to_owned());
    let source = relay.ls_argv.as_deref().and_then(<[String]>::first).map_or_else(
        || send_relay::VIA.to_owned(),
        |p| {
            std::path::Path::new(p)
                .file_name()
                .map_or(p.clone(), |n| n.to_string_lossy().into_owned())
        },
    );
    let found = tokio::task::spawn_blocking(move || {
        send_relay::lookup(&target, &cache, &source, crate::store::now_ms(), || {
            send_relay::relay_ls(&relay, Some(tokio::time::Instant::now() + LIST_DEADLINE))
        })
    })
    .await;
    matches!(found, Ok(Lookup::Listed(_)))
}

/// The name the relay sends it as: the sending session's name here, else its id.
fn sender(hub: &Hub, d: &Delivery) -> Option<String> {
    let id = d.caller.as_deref()?;
    let named = hub.session_get(id).map(|s| s.meta().name).filter(|n| !n.trim().is_empty());
    Some(named.unwrap_or_else(|| id.to_owned()))
}

/// A delivery with `broker_maybe` saved before this launch: the relay may have taken it.
pub(super) fn handed_before(d: &Delivery) -> Option<String> {
    d.broker_maybe.then(|| {
        "handed to the send relay before, which did not answer in time; it may have delivered \
         it, so it is not sent again"
            .to_owned()
    })
}

/// `d`, which the hub just answered `mesh.unknown_recipient` for: handed to the send relay when
/// it lists the target (module docs).
pub(super) async fn hand_over(hub: &Arc<Hub>, d: &Delivery) -> Broker {
    let not_tried = || Broker::NotSent(String::new());
    let Some(relay) = hub.config.read().await.send_relay.clone() else { return not_tried() };
    if relay.ls_argv.is_none() || relay.argv.first().is_none_or(|p| p.trim().is_empty()) {
        return not_tried();
    }
    let Some(text) = text_only(d) else { return not_tried() };
    if !listed(&relay, cache_path(hub), &d.target).await {
        return not_tried();
    }
    // Saved before it goes: a crash mid-send leaves it marked as maybe delivered.
    if !hub.outbox.update_saved(&d.id, |x| x.broker_maybe = true) {
        return Broker::NotSent("the outbox could not be saved before the send relay".into());
    }
    let class = crate::prompt_class::declared(&d.request).ok().flatten();
    let from = RelayMetadata::new(sender(hub, d), None, class);
    let target = d.target.clone();
    let ran = tokio::task::spawn_blocking(move || {
        let deadline = Some(tokio::time::Instant::now() + SEND_DEADLINE);
        let done = send_relay::relay_with_deadline(&relay, &target, &text, &from, true, deadline);
        if let Ok(done) = &done {
            send_relay::audit_sent(&target, &text, &from, done);
        }
        done
    })
    .await;
    let clear = |why: String| {
        hub.outbox.update(&d.id, |x| x.broker_maybe = false);
        Broker::NotSent(why)
    };
    match ran {
        Ok(Ok(done)) if done.status == 0 => {
            tracing::info!(delivery = %d.id, target = %d.target, "the send relay took it");
            Broker::Taken(json!({
                "via": "sendRelay",
                "relayed": true,
                "output": done.output,
            }))
        }
        Ok(Ok(done)) => {
            let said = done.stderr.filter(|s| !s.is_empty()).unwrap_or_default();
            clear(format!("the send relay refused it too (exit {}) {said}", done.status))
        }
        Ok(Err(e))
            if e.downcast_ref::<crate::errors::AppError>()
                .is_some_and(|a| a.code == crate::errors::Code::Timeout) =>
        {
            Broker::Maybe(format!(
                "the hub lists no such session and the send relay, which lists it, did not \
                 answer in {}s; it may have delivered it, so it is not sent again",
                SEND_DEADLINE.as_secs()
            ))
        }
        Ok(Err(e)) => clear(format!("the send relay could not run: {e:#}")),
        Err(e) => Broker::Maybe(format!("the send relay's task stopped: {e}")),
    }
}

/// [`hand_over`] as an attempt's outcome on top of the hub's `outcome`.
pub(super) async fn after_unlisted(
    hub: &Arc<Hub>,
    d: &Delivery,
    outcome: Result<Value, (String, Next)>,
) -> Result<Value, (String, Next)> {
    let Err((why, next)) = outcome else { return outcome };
    match hand_over(hub, d).await {
        Broker::Taken(accepted) => Ok(accepted),
        Broker::NotSent(more) if more.is_empty() => Err((why, next)),
        Broker::NotSent(more) => Err((format!("{why}; {more}"), next)),
        Broker::Maybe(more) => Err((format!("{why}; {more}"), Next::Fail)),
    }
}
