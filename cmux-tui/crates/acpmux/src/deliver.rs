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
    let to = Delivery { session, text, prompt_id, steer, provenance, paths, from: None };
    deliver_as(client, to, say).await
}

/// One prompt [`deliver_as`] hands a session.
pub struct Delivery<'a> {
    pub session: &'a str,
    pub text: &'a str,
    /// The prompt id: a resend with it runs once.
    pub prompt_id: &'a str,
    /// Into a running turn of an agent that steers (`_meta.acpmux.steer`).
    pub steer: bool,
    /// The agent that sent it (`_meta.acpmux.provenance`, `prompt_provenance.rs`).
    pub provenance: Option<&'a Value>,
    /// Files added as `acpmux send --attach` adds them.
    pub paths: &'a [PathBuf],
    /// The name its sender gives (`_meta.acpmux.fromAgent`), as `acpmux send --from` does: the
    /// prompt is that agent's message, never the person's words.
    pub from: Option<&'a str>,
}

/// [`deliver_attached`] for any [`Delivery`]. A named one presents the sender token of the home
/// whose daemon `client` reaches (`sender_token::for_socket`), as `acpmux send --from` presents
/// its own, so the receiver shows it verified by the host token. No caller has to remember to:
/// `cmux agents chat new` from a Chief turn's shell named nobody and presented nothing, and the
/// app's chat drew the Chief's first prompt as "Unverified sender" (2026-12-16).
pub async fn deliver_as(client: Arc<Client>, to: Delivery<'_>, say: Say<'_>) -> Result<Value> {
    let attachments = if to.paths.is_empty() {
        Vec::new()
    } else {
        crate::attach::blocks_for(&client, to.session, to.text, to.paths, say).await?
    };
    let from = to.from.map(str::trim).filter(|name| !name.is_empty()).map(|name| {
        // What the daemon accepts as a sender (`hub/digest.rs` `declared_sender`).
        let name: String = name
            .chars()
            .filter(|c| !c.is_control())
            .take(crate::hub::MAX_FROM_AGENT_CHARS)
            .collect();
        name.trim().to_owned()
    });
    let sender_token = from.as_ref().and_then(|_| crate::sender_token::for_socket(client.socket()));
    let prompt = PromptId {
        id: to.prompt_id.to_owned(),
        resend: true,
        from_agent: from,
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
        sender_token,
        wake_or_fail: false,
        gather: false,
        within: None,
        fanout_ok: false,
    };
    queue_prompt(client, to.session, to.text, to.steer, to.provenance, &prompt).await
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

    /// A named delivery (`cmux agents chat new`'s first prompt from an agent's shell) names its
    /// sender and presents the sender token of the home whose socket it reaches, whatever this
    /// process's own `ACPMUX_HOME` is; an unnamed one (the person's own) presents none. A Chief
    /// turn's shell started a chat on the app's acpmux with neither, and the chat drew the
    /// Chief's first prompt as "Unverified sender" (2026-12-16).
    #[tokio::test]
    async fn a_named_delivery_presents_its_daemons_own_home_token() {
        let dir = cmux_unix_socket::short_test_dir("deliver-token");
        crate::sender_token::ensure(dir.path()).unwrap();
        let token = crate::sender_token::read_trusted(&crate::sender_token::path_in(dir.path()))
            .expect("the home's token");
        let socket = dir.path().join("acpmux.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let (seen_tx, mut seen) = tokio::sync::mpsc::unbounded_channel::<Value>();
        let scope = cmux_scope::Scope::new("deliver-token test");
        scope.spawn_until_cancelled("fake-daemon", async move {
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                let (read, mut write) = stream.into_split();
                let mut lines = BufReader::new(read).lines();
                let seen_tx = seen_tx.clone();
                while let Ok(Some(line)) = lines.next_line().await {
                    let msg: Value = serde_json::from_str(&line).unwrap();
                    let Some(id) = msg.get("id") else { continue };
                    let result = match msg["method"].as_str() {
                        Some(method::INITIALIZE) => json!({"protocolVersion": 1,
                            "_meta": {"acpmux": {"features": [crate::sender_token::FEATURE]}}}),
                        Some(method::SESSION_PROMPT) => {
                            let _ = seen_tx.send(msg["params"].clone());
                            json!({"stopReason": "end_turn"})
                        }
                        _ => json!({}),
                    };
                    let response = json!({"jsonrpc": "2.0", "id": id, "result": result});
                    write.write_all(format!("{response}\n").as_bytes()).await.unwrap();
                }
            }
        });
        let delivery = |from| Delivery {
            session: "s",
            text: "hello",
            prompt_id: "p",
            steer: false,
            provenance: None,
            paths: &[],
            from,
        };
        let client = Client::connect(&socket).await.unwrap();
        deliver_as(client, delivery(Some("Chief")), &|_| {}).await.unwrap();
        let named = seen.recv().await.unwrap();
        let mux = &named["_meta"]["acpmux"];
        assert_eq!(mux["fromAgent"], "Chief", "{named}");
        assert_eq!(mux[crate::sender_token::META_KEY], token.as_str(), "the home's own token");
        let client = Client::connect(&socket).await.unwrap();
        deliver_as(client, delivery(None), &|_| {}).await.unwrap();
        let unnamed = seen.recv().await.unwrap();
        let mux = &unnamed["_meta"]["acpmux"];
        assert!(
            mux.get("fromAgent").is_none() && mux.get(crate::sender_token::META_KEY).is_none(),
            "{unnamed}"
        );
        let closed = scope.close(std::time::Duration::from_secs(5)).await;
        assert!(closed.joined(), "the fake daemon ignored the end: {closed:?}");
    }
}
