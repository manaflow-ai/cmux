//! The home folder rule of an `acp.trust.set` from a connection that is not the unix socket (T45):
//! the rule the Mac's pane and the daemon's `agent-session-trust` hold, from one definition
//! (`cmux_agent_pane_policy::home_rule`), so a phone, a Web client or a peer daemon records a
//! folder's trust only where the Mac itself would.
//!
//! - An answer that trusts `/` or a folder above this user's home folder is refused
//!   (`trust.above_home`).
//! - One that trusts the home folder itself needs `homeConfirmed: true`, the client's word that the
//!   person chose the home folder as the chat's folder (`trust.home_unconfirmed`).
//! - Only an answer that trusts is judged, as the daemon judges it: Don't Trust and Undo stay open
//!   for any folder.
//!
//! The folder is judged once it is canonical (symlinks, `..` and a trailing slash resolved, in the
//! spelling the filesystem stores). Only the owner's phone is told the resolved folder
//! (`data.cwd`); a peer gets the reason alone.
//!
//! Two places judge it: `check_inner`'s folder step, before the Web roots, for the connections
//! [`before_roots`] names; and `local_trust_folder`, the last guard of every set recorded here, the
//! only one for a set that skipped that step because it named a peer's chat and found the chat
//! gone when the forward looked. A Web-class client that is not the person's own daemon (the Web,
//! a phone with Full access off, a read-only machine, a Cloud teammate, a peer forwarding for any
//! of them) keeps the roots refusal it had (`remote.cwd_outside_roots`; no root is home or above
//! it), and is refused every trust answer anyway (`trust.remote`): the rule's reason would tell it
//! which folder is home (`trust.home_unconfirmed`) and which folders hold it (`trust.above_home`).
//!
//! Not held: the unix socket (the person's CLI, the app's own calls, and the daemon, whose
//! `agent-session-trust` judged the rule before it asks), and the Mac app's own pane, proven by
//! this launch's app token (`ConnAuth::LocalApp`), whose host holds the same line with its roots
//! (`AcpmuxPathPolicy`). The owner's phone served as the pane (`ConnAuth::Device`) is held.

use std::path::{Path, PathBuf};

use cmux_agent_pane_policy::home_rule::{HomeRefusal, judge};
use serde_json::{Value, json};

use crate::hub::Hub;
use crate::no_panic::LockExt as _;
use crate::rpc::RpcError;
use crate::server::{ConnAuth, Origin};
use crate::trust::Level;

/// The refusal of a trust answer for `/` or a folder above the home folder.
pub(crate) const ABOVE_HOME: &str = "trust.above_home";
/// The refusal of a trust answer for the home folder the person did not choose.
pub(crate) const HOME_UNCONFIRMED: &str = "trust.home_unconfirmed";
/// The `acp.trust.set` key that says the person chose the home folder as the chat's folder.
const HOME_CONFIRMED: &str = "homeConfirmed";

impl Hub {
    /// Names the home folder a remote trust answer is judged against, in place of this user's
    /// (tests use their own). None: this user's again.
    pub fn set_trust_home(&self, home: Option<PathBuf>) {
        self.trust_here.lock_or_recover().home = home;
    }

    /// Whether a remote trust answer is judged as on a Mac, in place of what this machine is
    /// (tests run the Mac's rule on any machine). None: this machine again.
    pub fn set_trust_mac(&self, mac: Option<bool>) {
        self.trust_here.lock_or_recover().mac = mac;
    }

    /// Whether this machine answers a remote trust answer as a Mac does.
    pub(in crate::server) fn trust_mac(&self) -> bool {
        self.trust_here.lock_or_recover().mac.unwrap_or(cfg!(target_os = "macos"))
    }
}

/// Whether `check_inner` judges the rule before the Web roots for this connection: the owner's
/// phone served as the pane (not Web-class), and the person's own daemon on another machine
/// (`cancel_owner::owner`, the phone's and the app's forwards included). Any other Web-class client
/// gets the roots refusal, which says nothing of home.
pub(super) fn before_roots(origin: Origin, auth: ConnAuth, params: &Value) -> bool {
    !origin.web_class() || super::cancel_owner::owner(origin, auth, params)
}

/// Whether an `acp.trust.set` from `origin`, proven by `auth`, is held to the rule.
pub(in crate::server) fn held(origin: Origin, auth: ConnAuth) -> bool {
    origin != Origin::Local && !(origin == Origin::LocalApp && auth == ConnAuth::LocalApp)
}

/// Judges `params`, an `acp.trust.set` whose folder is `canonical` (`folder_path::canonical_dir`).
pub(super) async fn check(
    hub: &Hub,
    origin: Origin,
    auth: ConnAuth,
    params: &Value,
    canonical: &str,
) -> Result<(), RpcError> {
    if !held(origin, auth) {
        return Ok(());
    }
    let confirmed = match params.get(HOME_CONFIRMED) {
        None | Some(Value::Null) => false,
        Some(Value::Bool(confirmed)) => *confirmed,
        Some(_) => return Err(RpcError::invalid_params("homeConfirmed must be true or false")),
    };
    if params.get("level").and_then(Value::as_str).and_then(Level::parse) != Some(Level::Trusted) {
        return Ok(());
    }
    let home = home(hub).await;
    judge(Path::new(canonical), home.as_deref(), confirmed).map_err(|refusal| {
        let reason = match refusal {
            HomeRefusal::AboveHome => ABOVE_HOME,
            HomeRefusal::HomeUnconfirmed => HOME_UNCONFIRMED,
        };
        // The owner's phone is told the folder its answer resolved to; the Web and a peer are not
        // told this machine's folders (home, a link's target), as `peer_folder.rs` holds.
        let data = if origin.web_class() {
            json!({"reason": reason})
        } else {
            json!({"reason": reason, "cwd": canonical})
        };
        RpcError::invalid_params(refusal.message()).with_data(data)
    })
}

/// The home folder the rule compares with, in the filesystem's spelling (as `canonical_dir`
/// spells the folder); None when none is known, and then the rule fails closed.
pub(in crate::server) async fn home(hub: &Hub) -> Option<PathBuf> {
    let named = hub.trust_here.lock_or_recover().home.clone();
    let home = named.or_else(dirs::home_dir)?;
    super::fs_spelling(&home.to_string_lossy()).await
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "home_rule_tests.rs"]
mod tests;
