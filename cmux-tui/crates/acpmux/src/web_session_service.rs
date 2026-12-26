//! This machine's cmux session for the person's own browsers: whether a browser the platform lists
//! for this account (`web_peers`) may reach the cmux-tui session daemon (`hub_carrier_web.rs`).
//!
//! The consent is the person's, on this machine: "control from my browsers signed in to this
//! account" (`signedInBrowsers` in `cli/machine_consent.rs`), set by the app on this machine
//! (`_acpmux/machine_consent_set`, the person's connection only) or by this Mac's admin
//! (`sudo acpmux machine consent grant --signed-in-browsers`). It is off by default. Unlike the
//! grant for the person's other machines (`session_service.rs`), joining is never the consent,
//! that other grant does not imply it, and a refused browser records no ask: a browser's key lives
//! in a web page's storage, so nothing but the person's own act here opens a terminal to it.
//!
//! It holds for the account it was given for. A live circuit asks again every
//! [`crate::hub_carrier::web::WebTimings::gate_check`], so turning it off, leaving the account
//! or joining another ends the circuit.

use std::path::PathBuf;

use async_trait::async_trait;
use serde_json::{Value, json};

use crate::hub_carrier::ServiceRefusal;
use crate::hub_carrier::web::WebSessionGate;

/// Whether a browser of `account`'s person may reach the session here. An unreadable consent or a
/// machine joined as nobody refuses.
pub fn decide(consent: &Value, account: Option<&str>) -> Result<(), ServiceRefusal> {
    if crate::machine_record::signed_in_browsers_granted(consent, account) {
        return Ok(());
    }
    Err(ServiceRefusal::new(
        crate::cloud_join::CONSENT_REQUIRED,
        "that machine does not allow control from your browsers; turn it on there",
    ))
}

/// [`decide`] on this machine's consent and account, read now. Blocking.
fn decide_here() -> Result<(), ServiceRefusal> {
    let consent = crate::cloud_join::consent_status_for(&json!({}));
    decide(&consent, crate::cloud_join::machine_user_id().as_deref())
}

/// The daemon's gate: the machine's consent record and its own session socket.
pub struct ConfiguredWebSessionGate;

#[async_trait]
impl WebSessionGate for ConfiguredWebSessionGate {
    async fn admit(&self) -> Result<PathBuf, ServiceRefusal> {
        tokio::task::spawn_blocking(|| {
            decide_here()?;
            crate::session_service::this_session_socket()
        })
        .await
        .unwrap_or_else(|_| Err(ServiceRefusal::new("service.off", "consent unreadable")))
    }

    async fn allowed(&self) -> bool {
        tokio::task::spawn_blocking(decide_here).await.is_ok_and(|decided| decided.is_ok())
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "web_session_service_tests.rs"]
mod tests;
