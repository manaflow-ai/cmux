//! `cmux machine NAME ports` asks for TCP listeners, returning only `{"ports":[{"port":N}]}`.
//! Only the local socket may forward a request. A matching hub machine takes precedence
//! over a configured peer, even when the hub call fails.
//!
//! On the receiving peer, only a peer token or a live client device may list local ports,
//! subject to this machine's Control consent. A peer request can never name another target.

use std::sync::Arc;

use serde_json::{Value, json};

use super::Conn;
use super::computer_use_relay::{Admission, admit, device_record, requester};
use crate::hub::Hub;
use crate::rpc::{RpcError, method};

/// How long a listing may take: one table read on the far machine, and the way there.
const CALL_WAIT: std::time::Duration = std::time::Duration::from_secs(15);

fn refused(code: &str, message: impl Into<String>) -> RpcError {
    RpcError::invalid_params(message).with_data(json!({"code": code}))
}

/// The machine a listing names.
pub(super) fn parse(params: &Value) -> Result<String, RpcError> {
    let machine = params.get("machine").and_then(Value::as_str).unwrap_or_default().trim();
    if machine.is_empty() || machine.chars().count() > 256 || machine.chars().any(char::is_control)
    {
        return Err(refused("invalid_arguments", "name a machine"));
    }
    Ok(machine.to_owned())
}

pub(super) async fn call(hub: &Arc<Hub>, conn: &Conn, params: &Value) -> Result<Value, RpcError> {
    let device = device_record(hub, conn.device.as_deref());
    match admit(conn.origin, conn.auth, device.as_ref()) {
        Admission::Forward => forward(hub, &parse(params)?).await,
        Admission::Run { .. } => {
            if !params.is_object() && !params.is_null() {
                return Err(refused("invalid_arguments", "expected an object or null"));
            }
            if params.get("machine").is_some() {
                return Err(refused("machine_call_denied", "a call runs on one machine only"));
            }
            let caller = requester(conn.auth);
            tokio::task::spawn_blocking(move || {
                crate::machine_record::require_joined_consent_from("control", caller)
            })
            .await
            .map_err(|_| refused(crate::cloud_join::CONSENT_REQUIRED, "consent unreadable"))?
            .map_err(|_| {
                refused(
                    crate::cloud_join::CONSENT_REQUIRED,
                    "listing ports requires Control consent on this machine",
                )
            })?;
            crate::listening_ports::run_here().await
        }
        Admission::Refused(why) => Err(refused("machine_call_denied", why)),
    }
}

async fn forward(hub: &Arc<Hub>, machine: &str) -> Result<Value, RpcError> {
    #[cfg(feature = "hub-carrier")]
    if let Some(key) = crate::machine_call_service::machine_key(&hub.mesh_book_machines(), machine)
    {
        return crate::machine_call_service::request(
            hub,
            &key,
            crate::machine_call_service::PORTS_LIST,
            json!({}),
            CALL_WAIT,
        )
        .await;
    }
    if let Some(peer) = hub.peer_by_name(machine) {
        let request =
            super::peer_targeted::request(&peer, method::MUX_MACHINE_PORTS_CALL, json!({}));
        return tokio::time::timeout(CALL_WAIT, request)
            .await
            .map_err(|_| refused("unreachable", "the machine did not answer the call"))?
            .map_err(link_error);
    }
    Err(refused(
        "unknown_machine",
        format!("no machine named {machine:?}; `cmux machine ls` lists them"),
    ))
}

fn link_error(e: RpcError) -> RpcError {
    if e.data.as_ref().and_then(|d| d.get("code")).is_some_and(Value::is_string) {
        return e;
    }
    RpcError::new(e.code, e.message).with_data(json!({"code": "unreachable", "link": e.data}))
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "machine_ports_relay_tests.rs"]
mod tests;
