//! `_acpmux/trust_ask {cwd, peek?}` -> `{asked}`: the app on another computer answered the folder
//! trust question of a chat that runs here (`agent-session-trust`, cmux-tui). That answer was
//! given at the other computer, so on a Mac it only asks: the card
//! of the read grants (`machine_read_grant.rs`) shows the folder, and the person's Allow there
//! (Touch ID or the login password, `_acpmux/read_grant_answer`) records the trust.
//!
//! - A Mac always asks, also when no app runs, no app gave this daemon a key and nobody signed in:
//!   the question waits until the person opens the app. Nothing is ever taken as their answer.
//! - `asked: false` with no ask made: no Mac (a server has no card to show), where the caller
//!   records the trust as before; or, with `trusted: true`, the folder is trusted already and
//!   there is nothing to record.
//! - `peek` records nothing and says whether the folder's ask still waits.
//! - Not Now holds for a while (`trust.declined`, `machine_read_grant.rs` `TRUST_QUIET`). A trust
//!   answer given here for the folder ends the ask.
//! - At most `MAX_ASKS_PER_CALLER` questions of one caller wait, and `MAX_ASKS` in all: the next one is
//!   refused (`trust.full`), and none that waits is dropped for it. A caller is the paired computer or
//!   the signed-in person its connection proved; all that prove nothing are one caller.
//! - Allow trusts the folder the card showed: when its path leads elsewhere by then, or the home
//!   folder rule refuses it now, nothing is trusted and the ask ends.
//!
//! `acp.trust.set` from another machine ([`from_client`]) is held to the same rule: the link
//! between two acpmux and a paired machine's own credential ask here too. The owner's phone with
//! Full access answers as this Mac's own pane does (`owner_phone_app.rs`). A server takes the answer
//! only over its owner's own connection (`trust.remote` otherwise).
//!
//! Not a boundary against a program that runs as this user: it can call `acp.trust.set` itself.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde_json::{Value, json};

use crate::hub::Hub;
use crate::machine_files::{new_id, read_grants_path, with_store};
use crate::machine_read_grant::{TrustAsked, load_store};
use crate::rpc::{RpcError, method};
use crate::server::remote_guard::{self, cancel_owner, home_rule};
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
    // The daemon speaks for whoever is on its own connections, and says no name it cannot prove.
    Some(ask(hub, "", params).await)
}

/// `acp.trust.get` and `acp.trust.set` from any connection, for a folder of this machine.
pub(in crate::server) async fn from_client(
    hub: &Arc<Hub>,
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    let origin = conn.app_origin(hub);
    let setting = m == method::ACP_TRUST_SET;
    // Recorded here, not on a peer: only a folder that exists here (`remote_guard.rs`).
    if setting && conn.origin != Origin::Local {
        remote_guard::local_trust_folder(hub, origin, conn.auth, params).await?;
    }
    let phone = conn.owner_phone_as_app(hub);
    if phone || !home_rule::held(origin, conn.auth) {
        return trust_gate::answer(hub, m, params).await;
    }
    let trusts = setting && params.get("level").and_then(Value::as_str) == Some("trusted");
    if !trusts {
        // No trust and an Undo record at once. A read says when the person's answer is awaited.
        let mut reply = trust_gate::answer(hub, m, params).await?;
        let open = !setting && reply["level"] != "trusted" && hub.trust_mac();
        if open
            && folder(params).is_some_and(|folder| waits(&folder))
            && let Some(fields) = reply.as_object_mut()
        {
            fields.insert("asked".into(), json!(true));
        }
        return Ok(reply);
    }
    if hub.trust_mac() {
        if ask(hub, &caller(conn), params).await?["asked"] == true {
            return Ok(json!({"cwd": params["cwd"], "level": "unknown", "asked": true}));
        }
        // Trusted here already: the answer that stands, recorded by nobody else.
        return trust_gate::answer(hub, method::ACP_TRUST_GET, params).await;
    }
    if !cancel_owner::owner(conn.origin, conn.auth, params) {
        return Err(refused("trust.remote", "only this machine's owner answers its folder trust"));
    }
    trust_gate::answer(hub, m, params).await
}

fn refused(reason: &str, why: &str) -> RpcError {
    RpcError::invalid_params(format!("{reason}: {why}")).with_data(json!({"reason": reason}))
}

/// The computer that asks, by what its connection proved: a paired machine, or the person the Cloud
/// carrier attested. Empty when it proved neither, never a name it declares.
fn caller(conn: &Conn) -> String {
    match (&conn.device, &conn.carrier) {
        (Some(device), _) => device.clone(),
        (None, Some(person)) => format!("carrier:{}", person.sub),
        (None, None) => String::new(),
    }
}

async fn ask(hub: &Arc<Hub>, caller: &str, params: &Value) -> Result<Value, RpcError> {
    let folder = folder(params);
    let (true, Some(folder)) = (hub.trust_mac(), folder) else {
        return Ok(json!({"asked": false}));
    };
    if params.get("peek").and_then(Value::as_bool) == Some(true) {
        return Ok(json!({"asked": waits(&folder)}));
    }
    home_rule(hub, &folder).await?;
    let read = trust_gate::answer(hub, method::ACP_TRUST_GET, params).await?;
    if read.get("level").and_then(Value::as_str) == Some("trusted") {
        return Ok(json!({"asked": false, "trusted": true}));
    }
    let caller = caller.to_owned();
    reply(store(move |store, now| store.ask_trust(&folder, &caller, now, new_id())).await?)
}

fn reply(asked: TrustAsked) -> Result<Value, RpcError> {
    match asked {
        TrustAsked::Waits => Ok(json!({"asked": true})),
        TrustAsked::Declined => {
            Err(refused("trust.declined", "the person at this Mac chose Not Now a moment ago"))
        }
        TrustAsked::Full => Err(refused(
            "trust.full",
            "too many folder questions wait for the person at this Mac; ask again once they answered some",
        )),
    }
}

/// The home folder rule for a folder the card shows. The person sees which folder it is, so the
/// home folder itself passes; `/` and the folders above it never do.
async fn home_rule(hub: &Hub, folder: &Path) -> Result<(), RpcError> {
    let home = home_rule::home(hub).await;
    cmux_agent_pane_policy::home_rule::judge(folder, home.as_deref(), true)
        .map_err(|refusal| RpcError::invalid_params(refusal.message()))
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
    if !allow {
        return Some(store(move |s, now| s.decline_trust(&id, now)).await.map(|_| json!({})));
    }
    // The trust first: an ask whose trust did not save stays on the card. One about a folder that
    // is not there any more, or that may not be trusted now, can never be answered: it ends.
    let trusted = match home_rule(hub, &ask.folder).await {
        Ok(()) => trust_shown(hub, ask.folder).await,
        Err(refused) => Ok(Err(refused)),
    };
    let refusal = match trusted {
        Err(e) => return Some(Err(e)),
        Ok(answered) => answered.err(),
    };
    let ended = store(move |store, _| store.take_trust_ask(&id)).await;
    Some(match refusal {
        Some(refusal) => Err(refusal),
        None => ended.map(|_| json!({})),
    })
}

/// Trusts the folder the card showed. The inner error ends the ask: the path leads elsewhere now.
async fn trust_shown(hub: &Arc<Hub>, folder: PathBuf) -> Result<Result<(), RpcError>, RpcError> {
    let gate = hub.trust_gate();
    let saved = tokio::task::spawn_blocking(move || {
        let paths = gate
            .or_else(crate::trust::Paths::current)
            .ok_or_else(|| crate::trust::Failure::Record("no home directory".into()))?;
        crate::trust::set_shown(&paths, &folder)
    })
    .await
    .map_err(|e| RpcError::internal(e.to_string()))?;
    match saved {
        Ok(Some(_)) => {
            hub.trust_changed();
            Ok(Ok(()))
        }
        Ok(None) => {
            let why = "the folder the card showed is not there any more, so nothing was trusted";
            Ok(Err(refused("trust.folder_changed", why)))
        }
        Err(crate::trust::Failure::Invalid(why)) => Ok(Err(RpcError::invalid_params(why))),
        Err(crate::trust::Failure::Record(why)) => Err(RpcError::internal(why)),
    }
}

/// Ends the folder's ask after a trust answer given here.
pub(in crate::server) async fn settle(params: &Value) {
    let Some(folder) = folder(params).filter(|folder| waits(folder)) else { return };
    let ended = store(move |store, _| {
        store.trust_asks.retain(|ask| ask.folder != folder);
        store.trust_declined.retain(|declined| declined.folder != folder);
    })
    .await;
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

#[cfg(all(test, acpmux_tests_server, unix))]
#[path = "trust_ask_tests.rs"]
mod tests;
