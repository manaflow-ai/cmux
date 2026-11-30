//! Part of `Hub`; see `hub/mod.rs`. `session move --send-env NAME` over the team hub (RFD 0181
//! B7 step 10). Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take
//! breaks unless I put in fleet wide pauses, esp when this is stuff that materially improves the
//! app".
//!
//! Before, `--send-env` was refused for a hub move: its target says what it lacks (`envLacking`)
//! only once the chat lands (`transfer_env_ask.rs`), after the source has sent everything. Now
//! the value goes to the target only after the target names it:
//!
//! 1. Source: the person's own CLI hands the values to its daemon with `_acpmux/transfer_hub`'s
//!    `chatSecrets` (`server/chats.rs` admits the field only from this machine's socket, never an
//!    agent's connection; the CLI also refuses from an agent's shell). The daemon holds them in
//!    memory for that move only ([`hold`]) and op `move` names them (`offersEnv`): names only,
//!    so the hub never sees a value.
//! 2. Target: once it has the chat's manifest it works out what a start here would lack
//!    (`envLacking`), and asks the source for the offered names among those only, over the move's
//!    own Noise circuit (page method `secrets`, served only to the machine the move goes to,
//!    [`Hub::transfer_source_page`]). The source answers each name once.
//! 3. The values ride the in-process finish (`chat_secrets::MOVE_FIELD`) with `envAsk`; the finish
//!    keeps only names a start here lacks (`Hub::offers_lacking`, `transfer_env_ask.rs`; also for a
//!    move over ssh) and
//!    sets them as the chat's secrets before its import (`transfer_in.rs`). The answer names
//!    what was set (`envSent`); no value is in a reply, the manifest, a record or a log.
//!
//! A hub body that carries `chatSecrets` itself is never read for values: the finish is built
//! here from the circuit's answer. Off unless `ACPMUX_SESSION_MANIFEST=1`, as the ask is.

use super::*;
use crate::chat_secrets::Offered;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

/// The op `move` field that names the values its source holds for the move: names only.
pub(super) const OFFERS_FIELD: &str = "offersEnv";

/// The finish (and moved answer) field naming what the finish set as chat secrets.
pub(super) const SET_FIELD: &str = "envSent";

/// Values a source holds for a move it sends over the hub, by its transfer id.
static HELD: LazyLock<Mutex<HashMap<String, Offered>>> = LazyLock::new(Default::default);

fn held() -> std::sync::MutexGuard<'static, HashMap<String, Offered>> {
    HELD.lock().unwrap_or_else(|e| e.into_inner())
}

/// A move's held values: dropped (and zeroed) when this is, whether or not the target asked.
pub(super) struct Hold(String);

impl Drop for Hold {
    fn drop(&mut self) {
        held().remove(&self.0);
    }
}

/// Holds `offer` for `transfer_id` until the hold drops; None when nothing is offered.
pub(super) fn hold(transfer_id: &str, offer: Offered) -> Option<Hold> {
    if offer.0.is_empty() {
        return None;
    }
    held().insert(transfer_id.to_owned(), offer);
    Some(Hold(transfer_id.to_owned()))
}

/// Page `secrets {transferId, names}`: the held values of those names, each answered once, as
/// `{chatSecrets: {NAME: value}}`. The caller checked the circuit's key is the move's target.
pub(super) fn serve(transfer_id: &str, params: &Value) -> Result<Value, RpcError> {
    let names = names_in(params.get("names"));
    let mut map = held();
    let Some(offer) = map.get_mut(transfer_id) else { return Ok(json!({})) };
    let (given, kept): (Vec<_>, Vec<_>) =
        std::mem::take(&mut offer.0).into_iter().partition(|(n, _)| names.contains(n));
    offer.0 = kept;
    let given = Offered(given);
    Ok(match given.to_finish() {
        Some(values) => json!({crate::chat_secrets::MOVE_FIELD: values}),
        None => json!({}),
    })
}

/// The plain offerable names a JSON array lists, at most `chat_secrets::MAX_NAMES`.
pub(super) fn names_in(v: Option<&Value>) -> Vec<String> {
    let mut names: Vec<String> = v
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter(|n| crate::chat_secrets::offerable(n))
        .map(str::to_owned)
        .collect();
    names.dedup();
    names.truncate(crate::chat_secrets::MAX_NAMES);
    names
}

/// The names to ask a source for: those it offers that a start here lacks.
pub(super) fn to_ask(offered: &[String], lacking: &[String]) -> Vec<String> {
    offered.iter().filter(|n| lacking.contains(n)).cloned().collect()
}

impl Hub {
    /// Target: the values the source offers for names a start here lacks, asked over `pages`
    /// (the move's circuit). Nothing when it offers none, none is lacking, or an older source
    /// does not answer the page; a name the source answers that was not asked is dropped.
    pub(super) async fn pull_offers(
        &self,
        pages: &mut dyn super::transfer_pull::PageSource,
        transfer_id: &str,
        body: &Value,
        lacking: &[String],
    ) -> Offered {
        let ask = to_ask(&names_in(body.get(OFFERS_FIELD)), lacking);
        if ask.is_empty() || !crate::chat_secrets::move_offers_on() {
            return Offered::default();
        }
        let Ok(answer) =
            pages.call("secrets", json!({"transferId": transfer_id, "names": ask})).await
        else {
            return Offered::default();
        };
        match Offered::from_finish(true, &answer) {
            Ok(Offered(pairs)) => {
                Offered(pairs.into_iter().filter(|(n, _)| ask.contains(n)).collect())
            }
            Err(_) => Offered::default(),
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "transfer_secrets_tests.rs"]
mod tests;
