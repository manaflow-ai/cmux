//! Read grants and their asks (`machine_read_grant.rs`), for the app's card and the CLI:
//! - `_acpmux/read_grants_get {}` -> `{grants, asks}`: the live grants and the pending asks.
//! - `_acpmux/read_grant_set {machine, name?, folder, expiresAt?}` -> `{grant}`: the person makes
//!   a grant here.
//! - `_acpmux/read_grant_answer {id, allow, scope?, expiresAt?}` -> `{grant?}`: the person's answer
//!   to a card. Allow on a read ask makes its grant: of its folder (`scope` "folder", the default),
//!   or of every read from that machine (`scope` "all"); on an owner ask it lets that one call run
//!   once.
//! - `_acpmux/read_grant_revoke {id}` -> `{revoked}`: drops a grant or a pending ask.
//!
//! Reading and widening are the app's person-proven connection on this machine's own socket only
//! (it asks for Touch ID or the login password before an Allow); revoking only narrows, so any
//! local, non-web caller may (`cmux mac revoke`).

use serde_json::{Value, json};

use super::{Conn, Origin};
use crate::rpc::{RpcError, method};

/// The read-grant methods: `None` for every other method.
pub(super) async fn dispatch(
    conn: &Conn,
    m: &str,
    params: &Value,
) -> Option<Result<Value, RpcError>> {
    let narrowing = match m {
        method::MUX_READ_GRANT_REVOKE => true,
        method::MUX_READ_GRANTS_GET
        | method::MUX_READ_GRANT_SET
        | method::MUX_READ_GRANT_ANSWER => false,
        _ => return None,
    };
    if let Err(refused) = allowed(conn.is_person(), conn.origin, narrowing) {
        return Some(Err(refused));
    }
    let params = params.clone();
    let m = m.to_owned();
    Some(
        tokio::task::spawn_blocking(move || run(&m, &params))
            .await
            .unwrap_or_else(|e| Err(RpcError::internal(e.to_string()))),
    )
}

/// Reading and widening: the app's person-proven local connection. Narrowing: any local caller
/// that is not a web page.
fn allowed(person: bool, origin: Origin, narrowing: bool) -> Result<(), RpcError> {
    let local = origin == Origin::Local && !origin.web_class();
    if local && (person || narrowing) {
        Ok(())
    } else {
        Err(crate::hub::person::person_required(
            "letting your other machines read files here; use the cmux app on this machine",
        ))
    }
}

fn text<'a>(params: &'a Value, key: &str) -> Result<&'a str, RpcError> {
    params
        .get(key)
        .and_then(Value::as_str)
        .filter(|v| !v.is_empty() && v.len() <= 4096)
        .ok_or_else(|| RpcError::invalid_params(format!("{key} is required")))
}

fn run(m: &str, params: &Value) -> Result<Value, RpcError> {
    let store_error = |e: String| RpcError::internal(e);
    let home = dirs::home_dir().unwrap_or_default();
    let expires_at = params.get("expiresAt").and_then(Value::as_u64);
    match m {
        method::MUX_READ_GRANTS_GET => crate::machine_files::with_store(|store, now| {
            let asks: Vec<_> = store.pending(now).cloned().collect();
            json!({"grants": store.grants, "asks": asks})
        })
        .map_err(store_error),
        method::MUX_READ_GRANT_SET => {
            let machine = text(params, "machine")?.to_owned();
            let folder = std::path::PathBuf::from(text(params, "folder")?);
            let name = params.get("name").and_then(Value::as_str).map(str::to_owned);
            let mut made = crate::machine_read_grant::grant(
                &machine,
                &folder,
                &home,
                expires_at,
                crate::machine_files::new_id(),
            )
            .map_err(RpcError::invalid_params)?;
            made.name = name;
            crate::machine_files::with_store(
                |store, now| json!({"grant": store.add_grant(made, now)}),
            )
            .map_err(store_error)
        }
        method::MUX_READ_GRANT_ANSWER => {
            let id = text(params, "id")?;
            let allow = params
                .get("allow")
                .and_then(Value::as_bool)
                .ok_or_else(|| RpcError::invalid_params("allow must be true or false"))?;
            let scope = crate::machine_read_grant::Scope::parse(
                params.get("scope").and_then(Value::as_str),
            )
            .ok_or_else(|| RpcError::invalid_params("scope must be \"folder\" or \"all\""))?;
            crate::machine_files::with_store(|store, now| {
                store.answer(
                    id,
                    allow,
                    scope,
                    &home,
                    now,
                    expires_at,
                    crate::machine_files::new_id(),
                )
            })
            .map_err(store_error)?
            .map(|grant| json!({"grant": grant}))
            .map_err(RpcError::invalid_params)
        }
        _ => {
            let id = text(params, "id")?;
            crate::machine_files::with_store(|store, _| json!({"revoked": store.revoke(id)}))
                .map_err(store_error)
        }
    }
}

#[cfg(all(test, acpmux_tests_server))]
mod tests {
    use super::*;

    #[test]
    fn read_grant_rpcs_widen_only_for_the_local_person() {
        assert!(allowed(true, Origin::Local, false).is_ok());
        assert!(allowed(false, Origin::Local, false).is_err());
        assert!(allowed(false, Origin::Local, true).is_ok());
        assert!(allowed(true, Origin::Web, false).is_err());
        assert!(allowed(true, Origin::Web, true).is_err());
    }
}
