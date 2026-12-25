//! Prompts that another program hands to a session, for `cmux agent
//! message`, and the session list used by `cmux agent list`. The caller's
//! message id is the prompt id, so the daemon runs a message once even when
//! the caller sends it again after a crash or a daemon restart (the id is
//! also looked up in the session's log).

use crate::attach::Say;
use crate::client::Client;
use crate::output::{PromptId, queue_prompt};
use crate::rpc::method;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::Arc;

/// A running daemon, or an error: delivering a message never starts one.
pub async fn connect() -> Result<Arc<Client>> {
    crate::daemon::connect(false).await
}

/// The id and name of the session `key` names (an id, a name, or a unique
/// prefix of either).
pub async fn resolve_session(client: &Client, key: &str) -> Result<(String, String)> {
    let detail = client.request(method::MUX_INFO, json!({"sessionId": key})).await?;
    let id = detail
        .get("sessionId")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("acpmux returned no session id for {key:?}"))?;
    let name = detail.get("name").and_then(Value::as_str).unwrap_or(id);
    Ok((id.to_owned(), name.to_owned()))
}

/// The sessions currently known to the running daemon, every page of the list
/// (`Client::whole_list`: a list past one reply comes as pages with a `nextCursor`). This call
/// never starts acpmux; callers that cannot connect simply omit the acpmux rows.
pub async fn sessions(client: &Client) -> Result<Vec<Value>> {
    let listed = client.whole_list(method::MUX_SESSIONS, json!({})).await?;
    Ok(listed.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default())
}

/// Queue `text` as a prompt of `session` under `prompt_id` and return once
/// the daemon accepted it: started now, or queued behind a running turn.
/// `steer` sends it into a running turn of an agent that steers
/// (`_meta.acpmux.steer`); `provenance` names the agent that sent it
/// (`_meta.acpmux.provenance`, `prompt_provenance.rs`), so the receiver's
/// transcript shows it as that agent's message.
pub async fn deliver(
    client: Arc<Client>,
    session: &str,
    text: &str,
    prompt_id: &str,
    steer: bool,
    provenance: Option<&Value>,
) -> Result<Value> {
    deliver_attached(client, session, text, prompt_id, steer, provenance, &[], &|_| {}).await
}

/// [`deliver`] with the files at `paths` added to the prompt as `acpmux send --attach` adds them
/// (`attach::blocks_for`: inline when they fit one message with the text, else uploaded to the
/// chat first and named by reference, whatever their size or type). A file that cannot be read,
/// or an upload the daemon refuses, fails it before the prompt goes. `say` gets the uploads'
/// progress lines.
#[allow(clippy::too_many_arguments)]
pub async fn deliver_attached(
    client: Arc<Client>,
    session: &str,
    text: &str,
    prompt_id: &str,
    steer: bool,
    provenance: Option<&Value>,
    paths: &[PathBuf],
    say: Say<'_>,
) -> Result<Value> {
    deliver_from(client, session, text, prompt_id, steer, provenance, None, paths, say).await
}

/// [`deliver_attached`] naming its sender `from` (`_meta.acpmux.fromAgent`, as `acpmux send
/// --from` does): the program or chat that sent it, never the person. A named prompt presents
/// the host sender token of the daemon it reached by itself (`cli/output.rs`
/// `with_daemon_sender_token`), so the receiving chat shows its sender verified, whichever home
/// the caller runs with. `None` keeps the prompt unnamed, as a person types it.
#[allow(clippy::too_many_arguments)]
pub async fn deliver_from(
    client: Arc<Client>,
    session: &str,
    text: &str,
    prompt_id: &str,
    steer: bool,
    provenance: Option<&Value>,
    from: Option<&str>,
    paths: &[PathBuf],
    say: Say<'_>,
) -> Result<Value> {
    let attachments = if paths.is_empty() {
        Vec::new()
    } else {
        crate::attach::blocks_for(&client, session, text, paths, say).await?
    };
    let prompt = PromptId {
        id: prompt_id.to_owned(),
        resend: true,
        from_agent: from.map(str::trim).filter(|name| !name.is_empty()).map(str::to_owned),
        supersede: None,
        class: None,
        pr: None,
        thread: None,
        cli_host: None,
        from_harness: None,
        attachments,
        notice: None,
        relay: None,
        sender_harness: None,
        subagent: None,
        // One the caller gave (`ACPMUX_SENDER_TOKEN`); else the reached daemon's.
        sender_token: from.and_then(|_| crate::sender_token::given(None).ok().flatten()),
        wake_or_fail: false,
        gather: false,
        within: None,
        fanout_ok: false,
    };
    queue_prompt(client, session, text, steer, provenance, &prompt).await
}

#[cfg(all(test, acpmux_tests_rest, unix))]
mod sessions_tests {
    use super::*;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    /// A daemon whose list is past one reply answers its first page and a `nextCursor`: about
    /// 530 of 553 rows on a home with several hundred chats. `cmux agent list` and the platform's
    /// shares (`deliver::sessions`) read only that page, so a chat on the next one, live or not,
    /// was not in the list.
    #[tokio::test]
    async fn the_session_list_reads_every_page() {
        let dir = cmux_unix_socket::short_test_dir("deliver-pages");
        let socket = dir.path().join("s");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        // The fake daemon is this test's task: the scope ends it when the test is done.
        let scope = cmux_scope::Scope::new("deliver-pages test");
        scope.spawn_until_cancelled("fake-daemon", async move {
            let (stream, _) = listener.accept().await.unwrap();
            let (read, mut write) = stream.into_split();
            let mut lines = BufReader::new(read).lines();
            while let Some(line) = lines.next_line().await.unwrap() {
                let msg: Value = serde_json::from_str(&line).unwrap();
                let Some(id) = msg.get("id") else { continue };
                let result = match (msg["method"].as_str(), msg["params"]["cursor"].as_str()) {
                    (Some(method::MUX_SESSIONS), None) => json!({"nextCursor": "page-2",
                        "sessions": [{"sessionId": "first", "name": "a", "updatedAt": 2}]}),
                    (Some(method::MUX_SESSIONS), Some("page-2")) => json!({"nextCursor": null,
                        "sessions": [{"sessionId": "second", "name": "b", "updatedAt": 1}]}),
                    _ => json!({}),
                };
                let response = json!({"jsonrpc": "2.0", "id": id, "result": result});
                write.write_all(format!("{response}\n").as_bytes()).await.unwrap();
            }
        });
        let client = Client::connect(&socket).await.unwrap();
        let listed = sessions(&client).await.unwrap();
        let ids: Vec<&str> = listed.iter().filter_map(|s| s["sessionId"].as_str()).collect();
        assert_eq!(ids, ["first", "second"], "a chat on the list's second page was left out");
        let closed = scope.close(std::time::Duration::from_secs(5)).await;
        assert!(closed.joined(), "the fake daemon ignored the end: {closed:?}");
    }
}
