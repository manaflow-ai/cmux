//! `acpmux session inbox SESSION [--thread T [--mark-read]]`: a chat's inbox (`hub/inbox.rs`),
//! other agents' messages in threads. Without `--thread` it lists the threads
//! (`_acpmux/inbox_threads`); with it, that thread's messages whole, newest first
//! (`_acpmux/inbox_thread`). The MCP tool `inbox_read` reads the same, as text from
//! [`describe`].

use crate::cli::run::resolve_id;
use crate::client::Client;
use crate::output::print_json;
use crate::rpc::method;
use anyhow::Result;
use serde_json::{Value, json};

/// How long the inbox read waits for the session's sent list before showing the inbox without it.
const SENT_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

pub async fn run(
    client: &Client,
    session: &str,
    thread: Option<&str>,
    mark_read: bool,
    search: Option<&str>,
    before: Option<u64>,
    subscribe: Option<&str>,
    unsubscribe: Option<&str>,
    subscriptions: bool,
    ack: Option<&str>,
    why: Option<&str>,
    json_out: bool,
) -> Result<()> {
    let id = resolve_id(client, session).await?;
    if let Some(thread) = subscribe {
        let reply = client
            .request(
                method::MUX_INBOX_SUBSCRIPTION_SET,
                json!({"sessionId": id, "threadId": thread}),
            )
            .await?;
        if json_out {
            print_json(&reply);
        } else {
            println!(
                "Subscribed to surge thread {}.",
                reply.get("threadId").and_then(Value::as_str).unwrap_or(thread)
            );
        }
        return Ok(());
    }
    if let Some(thread) = unsubscribe {
        let reply = client
            .request(
                method::MUX_INBOX_SUBSCRIPTION_REMOVE,
                json!({"sessionId": id, "threadId": thread}),
            )
            .await?;
        if json_out {
            print_json(&reply);
        } else {
            println!(
                "Unsubscribed from surge thread {}.",
                reply.get("threadId").and_then(Value::as_str).unwrap_or(thread)
            );
        }
        return Ok(());
    }
    if subscriptions {
        let reply =
            client.request(method::MUX_INBOX_SUBSCRIPTIONS, json!({"sessionId": id})).await?;
        if json_out {
            print_json(&reply);
        } else {
            let rows =
                reply.get("subscriptions").and_then(Value::as_array).cloned().unwrap_or_default();
            if rows.is_empty() {
                println!("No surge thread subscriptions.");
            } else {
                for row in rows {
                    println!("{}", row.get("threadId").and_then(Value::as_str).unwrap_or_default());
                }
            }
        }
        return Ok(());
    }
    if let Some(target) = ack {
        let reply = client
            .request(
                method::MUX_INBOX_ACK,
                json!({"sessionId": id, "threadId": target, "why": why}),
            )
            .await?;
        if json_out {
            print_json(&reply);
        } else {
            println!(
                "Acknowledged {} by {} at {}.",
                reply.get("condition").and_then(Value::as_str).unwrap_or(target),
                reply.get("ackedBy").and_then(Value::as_str).unwrap_or("unknown"),
                reply.get("ackedAt").and_then(Value::as_u64).unwrap_or_default()
            );
        }
        return Ok(());
    }
    if let Some(query) = search {
        let reply = client
            .request(
                method::MUX_INBOX_THREADS,
                json!({"sessionId":id,"search":query,"before":before}),
            )
            .await?;
        let hits = reply
            .get("hits")
            .and_then(Value::as_array)
            .ok_or_else(|| anyhow::anyhow!("this daemon does not support held-inbox search"))?;
        if json_out {
            print_json(&reply);
        } else {
            for hit in hits {
                let field = |key: &str| hit.get(key).and_then(Value::as_str).unwrap_or_default();
                println!(
                    "[{}] {} · {}\n{}",
                    field("promptId"),
                    field("from"),
                    field("threadId"),
                    field("text")
                );
            }
            if hits.is_empty() {
                println!("No matching held messages.");
            }
            if let Some(next) = reply.get("next").and_then(Value::as_u64) {
                println!("Continue with --before {next}.");
            }
        }
        return Ok(());
    }
    let reply = match thread {
        Some(thread) => {
            let params = json!({"sessionId": id, "threadId": thread, "markRead": mark_read});
            client.request(method::MUX_INBOX_THREAD, params).await?
        }
        None => client.request(method::MUX_INBOX_THREADS, json!({"sessionId": id})).await?,
    };
    // The thread list ends with the messages this session sent and their delivery state: queued
    // here, delivering, delivered or failed (`hub/outbox.rs`). A daemon from before the list,
    // or a session on a peer (whose outbox is that daemon's), adds nothing.
    // The sent list is an extra: a daemon slow to answer it (its outbox book held by a save
    // under load) leaves it out after [`SENT_WAIT`] rather than holding the inbox read.
    let sent = match thread {
        Some(_) => None,
        None => tokio::time::timeout(
            SENT_WAIT,
            client.request(
                method::MUX_SEND_STATUS,
                json!({"list": true, "caller": id, "limit": SENT_SHOWN}),
            ),
        )
        .await
        .ok()
        .and_then(Result::ok)
        .filter(|v| v.get("deliveries").and_then(Value::as_array).is_some_and(|d| !d.is_empty())),
    };
    if json_out {
        let mut reply = reply;
        if let (Some(sent), Some(obj)) = (sent, reply.as_object_mut()) {
            obj.insert("sent".into(), sent);
        }
        print_json(&reply);
    } else {
        println!("{}", describe(&reply));
        if let Some(sent) = sent {
            println!("\nSent by this session:");
            let lines = crate::cli::run::sent_list_lines(&sent, crate::store::now_ms());
            for line in lines.iter().skip(1) {
                println!("{line}");
            }
        }
    }
    Ok(())
}

/// How many of the session's sent messages its inbox shows.
const SENT_SHOWN: u64 = 10;

/// A reply of `_acpmux/inbox_threads`, `_acpmux/inbox_thread` or `_acpmux/inbox_reply` as text.
pub fn describe(reply: &Value) -> String {
    let s = |v: &Value| v.as_str().unwrap_or_default().to_owned();
    if let Some(threads) = reply.get("threads").and_then(Value::as_array) {
        if threads.is_empty() {
            return "The inbox is empty.".to_owned();
        }
        let from = |t: &Value| {
            let names = t["from"].as_array().cloned().unwrap_or_default();
            names.iter().map(&s).collect::<Vec<_>>().join(", ")
        };
        let lines: Vec<String> = threads
            .iter()
            .map(|t| {
                format!(
                    "{} ({}): {} unread of {}, from {}; newest: {} [thread {}]",
                    s(&t["label"]),
                    s(&t["class"]),
                    t["unread"],
                    t["count"],
                    from(t),
                    s(&t["newestPreview"]),
                    s(&t["threadId"]),
                )
            })
            .collect();
        return lines.join("\n");
    }
    if let Some(messages) = reply.get("messages").and_then(Value::as_array) {
        let mut text =
            format!("Thread {} ({}), newest first:", s(&reply["label"]), s(&reply["threadId"]));
        if messages.is_empty() {
            text.push_str(" no messages.");
        }
        for m in messages {
            text.push_str(&format!(
                "\n\n[{}] from {}{}{}{}, promptId {}:\n{}",
                s(&m["kind"]),
                s(&m["from"]),
                sender_link(m, "agent_link"),
                sender_link(m, "tab_link"),
                sent_at(m),
                s(&m["promptId"]),
                s(&m["text"])
            ));
        }
        return text;
    }
    format!("Sent into thread {} (promptId {}).", s(&reply["threadId"]), s(&reply["promptId"]))
}

/// When the message reached the inbox, in UTC (", at 2026-12-05 06:13Z"); "" when it has no time.
/// A thread lists its whole history, newest first, so a message days old reads like a new one
/// without it: a reader that pipes a thread through `tail` gets its oldest messages and took
/// a week-old warning for a fresh one.
fn sent_at(message: &Value) -> String {
    let at = &message["at"];
    let ms = at.as_i64().or_else(|| at.as_str().and_then(|text| text.parse().ok()));
    ms.and_then(chrono::DateTime::<chrono::Utc>::from_timestamp_millis)
        .map(|time| format!(", at {}", time.format("%Y-%m-%d %H:%MZ")))
        .unwrap_or_default()
}

/// A thread can have several senders. Show the address beside its own message.
fn sender_link(message: &Value, key: &str) -> String {
    message["sender"][key].as_str().map(|link| format!(" {link}")).unwrap_or_default()
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "session_inbox_tests.rs"]
mod tests;
