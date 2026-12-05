//! The gateway's `/mcp/<session>/pool/<key>` route: a shared server of the person's, through
//! the tool hub (`mcp_pool::hub`). The chat's token is the key: no `cmux` server of the chat
//! is needed.

use super::{
    Body, Endpoint, Gateway, Request, body_of, newest_progress, post_progress, respond,
    respond_batch, respond_one, sse_event, valid_session,
};
use serde_json::Value;
use tokio::io::AsyncWriteExt;
use tokio::net::TcpStream;
use tokio::sync::watch;

impl Gateway {
    /// Where a harness reaches the pool's shared server `key` through the tool hub
    /// (`mcp_pool::hub`): the chat's endpoint and token, at `/pool/<key>`.
    pub fn pool_endpoint(&self, session: &str, key: &str) -> Endpoint {
        let Endpoint { url, authorization } = self.endpoint(session);
        Endpoint { url: format!("{url}/pool/{key}"), authorization }
    }
}

pub(super) async fn serve(
    gateway: &Gateway,
    session: &str,
    key: &str,
    request: &Request,
    stream: &mut TcpStream,
) {
    if !valid_session(session) || key.is_empty() || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
        let _ = respond(stream, "404 Not Found", "text/plain", b"not found").await;
        return;
    }
    if !gateway.authorized(session, request.header("authorization")) {
        let _ = respond(stream, "401 Unauthorized", "text/plain", b"unauthorized").await;
        return;
    }
    match request.method.as_str() {
        "POST" => post_pool(session, key, request, stream).await,
        "DELETE" => {
            let _ = respond(stream, "200 OK", "text/plain", b"").await;
        }
        _ => {
            let _ = respond(stream, "405 Method Not Allowed", "text/plain", b"").await;
        }
    }
}

/// A request to the pool's shared server `key` for chat `session` (`mcp_pool::hub`). With an
/// SSE accept, a call that carries a progress token streams its progress as it comes.
async fn post_pool(session: &str, key: &str, request: &Request, stream: &mut TcpStream) {
    let none = |_: Value| {};
    match body_of(request, stream).await {
        None => {}
        Some(Body::One(message)) => {
            let sse = request.header("accept").is_some_and(|a| a.contains("text/event-stream"))
                && message.pointer("/params/_meta/progressToken").is_some();
            if !sse {
                let answer = crate::mcp_pool::hub::call(session, key, message, &none).await;
                respond_one(stream, answer).await;
                return;
            }
            let (tx, mut rx) = watch::channel((0u64, None::<Value>));
            let post = move |note: Value| post_progress(&tx, note);
            let call = crate::mcp_pool::hub::call(session, key, message, &post);
            tokio::pin!(call);
            let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-store\r\nconnection: close\r\n\r\n";
            if stream.write_all(head.as_bytes()).await.is_err() {
                return;
            }
            let mut seen = 0;
            loop {
                tokio::select! {
                    biased;
                    Ok(()) = rx.changed() => {
                        if let Some(note) = newest_progress(&mut rx, &mut seen)
                            && stream.write_all(&sse_event(&note)).await.is_err()
                        {
                            return;
                        }
                    }
                    answer = &mut call => {
                        if let Some(note) = newest_progress(&mut rx, &mut seen) {
                            let _ = stream.write_all(&sse_event(&note)).await;
                        }
                        if let Some(answer) = answer {
                            let _ = stream.write_all(&sse_event(&answer)).await;
                        }
                        let _ = stream.shutdown().await;
                        return;
                    }
                }
            }
        }
        Some(Body::Batch(batch)) => {
            let answers = futures::future::join_all(
                batch.into_iter().map(|m| crate::mcp_pool::hub::call(session, key, m, &none)),
            )
            .await;
            respond_batch(stream, answers).await;
        }
    }
}
