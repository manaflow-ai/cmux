//! Core session-resolution and session-move helpers shared between the daemon (`server`, `hub`),
//! `acpmux_mcp`, and `acpmux-cli`. The interactive CLI command dispatchers (`extra`, `standard`,
//! `ls`, `launch`, ...) live in `acpmux-cli`.

use crate::cli::errors;
use crate::cli::output::*;
use crate::cli::session_key as orchestrate;
use crate::client::Client;
use crate::daemon::connect;
use crate::rpc::method;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};

pub use crate::cli::send_async_core::{
    list_lines as sent_list_lines, status_line as sent_status_line,
};

pub mod move_end;
pub mod session_move;
pub use session_move::move_auto;
pub mod transfer;

pub async fn resolve_id(client: &Client, key: &str) -> Result<String> {
    crate::cli::resolve::routed_id(&session_info(client, key, true).await?)
}

/// Resolve the name and read its record in one request. Identity-only callers can use the
/// peer's current mirrored row. Detail callers need the owner's full record.
pub async fn session_info(client: &Client, key: &str, row_will_do: bool) -> Result<Value> {
    let key = orchestrate::expand_session_key(key)?;
    let params = json!({"sessionId": key, "row": row_will_do});
    match client.request(method::MUX_INFO, params).await.map_err(|e| {
        if e.downcast_ref::<crate::client::DaemonError>()
            .is_some_and(|e| e.0.code == crate::rpc::RpcError::not_found("").code)
        {
            anyhow::Error::from(errors::AppError::no_session_from(&key, &e))
        } else {
            e
        }
    }) {
        Ok(v) => Ok(v),
        // A row `ls` lists from the send relay (`send_relay.rs`) is no session here: the refusal
        // says what reaches it and carries its row.
        Err(e) if crate::cli::send_relay::no_such_session(&e) => {
            use crate::cli::send_relay::{Lookup, listed_refusal, listed_row, unknown_refusal};
            Err(match listed_row(&key).await {
                Lookup::Listed(row) => listed_refusal(&key, row).into(),
                Lookup::NotListed => e,
                Lookup::Unknown(why) => unknown_refusal(&key, e, &why),
            })
        }
        Err(e) => Err(e),
    }
}

/// `session info KEY --fields F`: the record those fields are read from.
pub async fn session_info_fields(
    client: &Client,
    key: &str,
    fields: &[String],
) -> Result<Value> {
    let row = session_info(client, key, true).await?;
    let mirrored = row.get("row") == Some(&Value::Bool(true));
    let stale = row.get("stale") == Some(&Value::Bool(true));
    let holds = |path: &String| crate::cli::select::field(&row, path).is_some();
    if !mirrored || (!stale && fields.iter().all(holds)) {
        return Ok(row);
    }
    session_info(client, key, false).await
}

/// Resume the first held prompt in `info["queue"]`, returning whether one was resumed.
pub async fn resume_held(client: &Client, id: &str, info: &Value) -> Result<bool> {
    let held = info["queue"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|q| q["held"] == true)
        .and_then(|q| q["promptId"].as_str());
    let Some(prompt_id) = held else { return Ok(false) };
    let v = client
        .request(
            method::MUX_QUEUE_EDIT,
            json!({"sessionId": id, "promptId": prompt_id, "op": "resume"}),
        )
        .await?;
    Ok(v["ok"] == true)
}

#[cfg(all(test, acpmux_tests_cli, unix))]
#[path = "run/info_fields_tests.rs"]
mod info_fields_tests;

#[cfg(all(test, acpmux_tests_cli, unix))]
mod tests {
    use super::*;
    use crate::rpc::{Message, RpcError};
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    #[tokio::test]
    async fn missing_peer_session_allows_relay_but_other_rpc_errors_do_not() {
        for (error, should_relay) in [
            (RpcError::not_found("no session matches \"peer/name\""), true),
            (RpcError::invalid_params("ambiguous session"), false),
            (RpcError::internal("credentials not found"), false),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let socket = dir.path().join("daemon.sock");
            let listener = tokio::net::UnixListener::bind(&socket).unwrap();
            let server = tokio::spawn(async move {
                let (stream, _) = listener.accept().await.unwrap();
                let (rd, mut wr) = stream.into_split();
                let mut lines = BufReader::new(rd).lines();
                for expected in [method::INITIALIZE, method::MUX_INFO] {
                    let line = lines.next_line().await.unwrap().unwrap();
                    let Message::Request { id, method, params } = Message::parse(&line).unwrap()
                    else {
                        panic!("expected request");
                    };
                    assert_eq!(method, expected);
                    let response = if expected == method::INITIALIZE {
                        Message::ok(id, json!({}))
                    } else {
                        assert_eq!(params.unwrap()["sessionId"], "peer/name");
                        Message::err(id, error.clone())
                    };
                    wr.write_all(response.to_line().as_bytes()).await.unwrap();
                }
            });
            let client = Client::connect(&socket).await.unwrap();
            let error = resolve_id(&client, "peer/name").await.unwrap_err();
            server.await.unwrap();
            assert_eq!(crate::cli::send_relay::no_such_session(&error), should_relay, "{error}");
        }
    }
}
