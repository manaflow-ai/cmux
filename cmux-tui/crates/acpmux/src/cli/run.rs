//! Dispatch of every parsed CLI command against the daemon.

use crate::cli::command::*;
use crate::cli::host_budget::{host_pressure_line, warn_host_pressure};
use crate::cli::session_folder::new_session_cwd;
use crate::cli::{errors, orchestrate};
use crate::client::Client;
use crate::config::{Config, home};
use crate::daemon::connect;
use crate::output::*;
use crate::rpc::method;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
mod board;
mod permission;
pub(crate) use permission::{Answer, answer_permission, answer_question};
pub(crate) use send_async::{list_lines as sent_list_lines, status_line as sent_status_line};

pub(crate) mod batch_read;
mod batch_tail;
mod extra;
pub(crate) mod fanout;
mod history_upkeep;
mod host_drain;
pub(crate) mod launch;
pub(crate) mod ls;
pub(crate) mod ls_archived;
mod ls_filter;
mod ls_follow_cache;
mod ls_leads;
mod ls_pages;
mod ls_tools;
mod machine_unreachable;
pub use batch_read::{InfoArgs, LastArgs};
pub use batch_tail::TailArgs;
pub use ls::LsArgs;
mod move_end;
mod parent;
mod pending;
pub use pending::PendingArgs;
mod rebalance;
mod route_death;
mod send_async;
pub(crate) mod session_move;
pub(crate) use session_move::move_auto;
mod standard;
pub(crate) mod transfer;

pub(crate) async fn run_client(cmd: Command, json_out: bool, suppress_reads: bool) -> Result<()> {
    if let Command::DetachParent { session } = &cmd {
        crate::cli::detach::run(session, json_out).await
    } else if standard::handles(&cmd) {
        standard::run(cmd, json_out, suppress_reads).await
    } else {
        extra::run(cmd, json_out, suppress_reads).await
    }
}

pub(crate) async fn resolve_id(client: &Client, key: &str) -> Result<String> {
    crate::resolve::routed_id(&session_info(client, key, true).await?)
}

/// Resolve the name and read its record in one request. Identity-only callers can use the
/// peer's current mirrored row. Detail callers need the owner's full record.
pub(crate) async fn session_info(client: &Client, key: &str, row_will_do: bool) -> Result<Value> {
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
        Err(e) if crate::send_relay::no_such_session(&e) => {
            use crate::send_relay::{Lookup, listed_refusal, listed_row, unknown_refusal};
            Err(match listed_row(&key).await {
                Lookup::Listed(row) => listed_refusal(&key, row).into(),
                Lookup::NotListed => e,
                Lookup::Unknown(why) => unknown_refusal(&key, e, &why),
            })
        }
        Err(e) => Err(e),
    }
}

/// `session info KEY --fields F`: the record those fields are read from. A peer chat's mirrored
/// row (`row: true`, `server/peer_forward.rs` `ROW_WILL_DO`) when it holds every field asked and is
/// not a parked peer's last-known row; else the owner's full record, as without `--fields`.
/// Scripts on a fleet machine ask `--fields status,name` of other machines' chats every few
/// seconds, and each such read went to the peer for its whole detail (fs-agent-lane-28,
/// 2026-11-29: `_acpmux/info` from peers at 8-18 a minute, 47-131 KB a reply, the daemon at
/// 120-160% CPU) to print two members its row already held.
pub(crate) async fn session_info_fields(
    client: &Client,
    key: &str,
    fields: &[String],
) -> Result<Value> {
    let row = session_info(client, key, true).await?;
    // `from_row` marks a mirrored row `row: true`; the owner's own detail carries no such member.
    let mirrored = row.get("row") == Some(&Value::Bool(true));
    let stale = row.get("stale") == Some(&Value::Bool(true));
    let holds = |path: &String| crate::cli::select::field(&row, path).is_some();
    if !mirrored || (!stale && fields.iter().all(holds)) {
        return Ok(row);
    }
    session_info(client, key, false).await
}

#[cfg(all(test, acpmux_tests_cli, unix))]
mod list_callers_tests;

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
            assert_eq!(crate::send_relay::no_such_session(&error), should_relay, "{error}");
        }
    }
}
