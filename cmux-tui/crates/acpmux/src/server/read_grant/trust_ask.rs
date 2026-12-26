//! `_acpmux/trust_ask {cwd, peek?}` -> `{asked}`: the app on another computer answered the folder
//! trust question of a chat that runs here (`agent-session-trust`, cmux-tui). That answer was
//! given at the other computer, so on a Mac whose person uses the cmux app it only asks: the card
//! of the read grants (`machine_read_grant.rs`) shows the folder, and the person's Allow there
//! (Touch ID or the login password, `_acpmux/read_grant_answer`) records the trust.
//!
//! - `asked: false` with no ask made: nobody could answer a card here (no Mac, or one with
//!   no cmux app's person key and nobody signed in), or the folder is trusted already. The caller records the trust
//!   as before.
//! - `peek` records nothing and says whether the folder's ask still waits.
//! - Not Now, and a trust answer given here for the folder, end the ask.
//!
//! Not a boundary against a program that runs as this user: it can call `acp.trust.set` itself.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::{Value, json};

use crate::hub::Hub;
use crate::machine_files::{new_id, read_grants_path, with_store};
use crate::machine_read_grant::load_store;
use crate::rpc::{RpcError, method};
use crate::server::{Conn, Origin, trust_gate};

/// `_acpmux/trust_ask`; `None` for every other method.
pub(in crate::server) async fn dispatch(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    if m != method::MUX_TRUST_ASK {
        return None;
    }
    if conn.origin != Origin::Local {
        return Some(Err(RpcError::invalid_params("trust_ask is for this machine's own daemon")));
    }
    Some(ask(hub, params).await)
}

/// Whether a card is answered here: a Mac whose cmux app gave this daemon its person key, or one
/// somebody signed in on. That app may not run now: the ask waits for it, as a quit app must not
/// let another computer's answer stand.
fn card_here(mac: bool, keyed: bool, signed_in: bool) -> bool {
    mac && (keyed || signed_in)
}

async fn answered_here(hub: &Hub) -> bool {
    let keyed = hub.person.has_key();
    let signed_in = tokio::task::spawn_blocking(crate::machine_record::signed_in_here);
    card_here(cfg!(target_os = "macos"), keyed, !keyed && signed_in.await.unwrap_or(true))
}

async fn ask(hub: &Arc<Hub>, params: &Value) -> Result<Value, RpcError> {
    let folder = folder(params);
    let (true, Some(folder)) = (answered_here(hub).await, folder) else {
        return Ok(json!({"asked": false}));
    };
    if params.get("peek").and_then(Value::as_bool) == Some(true) {
        return Ok(json!({"asked": waits(&folder)}));
    }
    let home = dirs::home_dir().and_then(|home| home.canonicalize().ok());
    cmux_agent_pane_policy::home_rule::judge(&folder, home.as_deref(), true)
        .map_err(|refused| RpcError::invalid_params(refused.message()))?;
    let read = trust_gate::answer(hub, method::ACP_TRUST_GET, params).await?;
    if read.get("level").and_then(Value::as_str) == Some("trusted") {
        return Ok(json!({"asked": false}));
    }
    store(move |store, now| store.ask_trust(&folder, now, new_id())).await?;
    Ok(json!({"asked": true}))
}

/// The person's answer when it is one to a trust ask; `None` for every other ask. The connection
/// is already known to be the person's (`read_grant.rs`).
pub(in crate::server) async fn answer(
    hub: &Arc<Hub>,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    let id = params.get("id").and_then(Value::as_str)?.to_owned();
    let allow = params.get("allow").and_then(Value::as_bool)?;
    let path = read_grants_path()?;
    let ask = load_store(&path).trust_asks.into_iter().find(|ask| ask.id == id)?;
    if allow {
        // The trust first: an ask whose trust did not save stays on the card.
        let trust = json!({"cwd": ask.folder, "level": "trusted"});
        if let Err(e) = trust_gate::answer(hub, method::ACP_TRUST_SET, &trust).await {
            return Some(Err(e));
        }
    }
    Some(store(move |store, _| store.take_trust_ask(&id)).await.map(|_| json!({})))
}

/// Ends the folder's ask after a trust answer given here.
pub(in crate::server) async fn settle(params: &Value) {
    let Some(folder) = folder(params).filter(|folder| waits(folder)) else { return };
    let ended = store(move |store, _| store.trust_asks.retain(|ask| ask.folder != folder)).await;
    if let Err(e) = ended {
        tracing::warn!("a trust ask stays on the card after its answer: {}", e.message);
    }
}

fn folder(params: &Value) -> Option<PathBuf> {
    let cwd = params.get("cwd").and_then(Value::as_str)?;
    Path::new(cwd).canonicalize().ok()
}

fn waits(folder: &Path) -> bool {
    read_grants_path().is_some_and(|path| {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_secs());
        load_store(&path).trust_asked(folder, now)
    })
}

async fn store<T: Send + 'static>(
    f: impl FnOnce(&mut crate::machine_read_grant::Store, u64) -> T + Send + 'static,
) -> Result<T, RpcError> {
    tokio::task::spawn_blocking(move || with_store(f))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?
        .map_err(RpcError::internal)
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    #[test]
    fn only_a_mac_with_a_person_shows_the_card() {
        assert!(card_here(true, true, false));
        assert!(card_here(true, false, true), "a quit app let another computer's answer stand");
        assert!(!card_here(true, false, false));
        assert!(!card_here(false, true, true));
    }
}
