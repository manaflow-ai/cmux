//! The plain attach: a session printed to a terminal as it happens (`acpmux attach --plain`),
//! and the terminal half of a hand-off (`cli/resume_here.rs`).

use super::output::{print_item, short};
use crate::client::Client;
use crate::rpc::{Message, method};
use crate::transcript::{Item, Transcript};
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::io::Write;
use std::sync::Arc;

/// How a plain attach prints a session.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) enum Plain {
    /// `acpmux attach --plain`: every item, each with its label.
    Attach,
    /// The terminal half of a hand-off (`cli/resume_here.rs`): the conversation as a person reads it
    /// in a terminal agent. Prompts carry the prompt mark, replies are plain text, and the hub's
    /// own records (status, turn ends, stderr, thoughts) are left out.
    HandOff,
}

/// Plain streaming attach: prints everything that happens in the session.
pub(crate) async fn plain_attach(client: Arc<Client>, id: &str) -> Result<()> {
    plain_attach_as(client, id, Plain::Attach, None).await
}

/// [`plain_attach`] in `style`. `history` is told once the session's history is printed, before
/// the stream is followed: a caller that ends the attach early then never cuts the history.
pub(crate) async fn plain_attach_as(
    client: Arc<Client>,
    id: &str,
    style: Plain,
    history: Option<tokio::sync::oneshot::Sender<()>>,
) -> Result<()> {
    let label = if style == Plain::Attach { "\x1b[1massistant:\x1b[0m " } else { "" };
    let mut notes =
        client.notifications().await.ok_or_else(|| anyhow!("notifications already taken"))?;
    // Shown in the person's terminal: an open (`server/requests.rs` `attach_shows`).
    let page = json!({"sessionId": id, "limit": 200, "visible": true});
    let v = client.request(method::MUX_ATTACH, page).await?;
    let mut t = Transcript::default();
    for e in v.get("events").and_then(Value::as_array).cloned().unwrap_or_default() {
        t.apply_event(&e);
    }
    let mut printed = t.items.len();
    let mut assistant_len = 0usize;
    for (i, item) in t.items.iter().enumerate() {
        match item {
            // A trailing assistant item may still be streaming: leave its
            // line open so the deltas below continue it.
            Item::Assistant { text } if i + 1 == t.items.len() && !text.is_empty() => {
                print!("{label}{text}");
                let _ = std::io::stdout().flush();
                printed = i;
                assistant_len = text.len();
            }
            _ => print_item_as(style, item),
        }
    }
    if let Some(history) = history {
        let _ = std::io::stdout().flush();
        let _ = history.send(());
    }
    // A chat read through the mesh hub (`server/mesh_read.rs`) is its newest page, with no stream
    // to follow: the attach ends after it rather than waiting on events that never come.
    if v.get("via").and_then(Value::as_str) == Some("hub") {
        if assistant_len > 0 {
            println!();
        }
        return Ok(());
    }
    while let Some(m) = notes.recv().await {
        let Message::Notification { method: m, params } = m else { continue };
        if m == method::MUX_DISCONNECTED {
            return Err(client.closed("streaming the session"));
        }
        let p = params.unwrap_or(Value::Null);
        if crate::cli::resolve::routed_id(&p).ok().as_deref() != Some(id) {
            continue;
        }
        match m.as_str() {
            method::SESSION_UPDATE => t.apply_update(&p),
            method::MUX_EVENT => t.apply_event(&p),
            _ => continue,
        }
        // Print new whole items, and stream the trailing assistant item.
        while printed < t.items.len().saturating_sub(1) {
            let Some(item) = t.items.get(printed) else { break };
            match item {
                // The streamed assistant item: finish its open line.
                Item::Assistant { text } if assistant_len > 0 => {
                    println!("{}", text.get(assistant_len..).unwrap_or(""));
                }
                item => print_item_as(style, item),
            }
            printed += 1;
            assistant_len = 0;
        }
        if let Some(last) = t.items.last()
            && printed == t.items.len() - 1
        {
            match last {
                Item::Assistant { text } => {
                    if assistant_len == 0 {
                        print!("{label}");
                    }
                    if text.len() > assistant_len {
                        print!("{}", text.get(assistant_len..).unwrap_or_default());
                        let _ = std::io::stdout().flush();
                        assistant_len = text.len();
                    }
                }
                Item::Thought { .. } => {}
                other => {
                    print_item_as(style, other);
                    printed += 1;
                    assistant_len = 0;
                }
            }
        }
    }
    Ok(())
}

/// Prints `item` in `style`.
fn print_item_as(style: Plain, item: &Item) {
    match style {
        Plain::Attach => print_item(item),
        Plain::HandOff => {
            if let Some(text) = hand_off_text(item) {
                println!("{text}");
            }
        }
    }
}

/// `text` with no control character but a new line and a tab: the words of a prompt, a reply or
/// a tool reach the terminal as text, never as an escape sequence the terminal would run (a
/// title change, a clipboard write).
fn printable(text: &str) -> String {
    text.chars().filter(|c| !c.is_control() || matches!(c, '\n' | '\t')).collect()
}

/// `item` as a hand-off's terminal shows it ([`Plain::HandOff`]); `None` for an item it leaves out.
pub(crate) fn hand_off_text(item: &Item) -> Option<String> {
    match item {
        // The prompt mark terminal agents use, so a prompt reads the same above the harness as in it.
        // A blank line sets each turn apart, and a prompt's further lines stay under its first.
        Item::User { text, .. } => Some(format!(
            "\n\x1b[1m> {}\x1b[0m\n",
            printable(text.trim_end()).replace('\n', "\n  ")
        )),
        Item::Assistant { text } if text.trim().is_empty() => None,
        Item::Assistant { text } => Some(printable(text.trim_end())),
        Item::Tool { title, .. } if title.trim().is_empty() => None,
        Item::Tool { title, .. } => {
            Some(format!("\x1b[2m  {}\x1b[0m", short(&printable(title.trim()), 200)))
        }
        Item::Permission { title, decided: None, .. } => {
            Some(format!("\x1b[33mpermission needed: {}\x1b[0m", printable(title)))
        }
        Item::Error { text } => Some(format!("\x1b[31m{}\x1b[0m", printable(text))),
        Item::TurnEnd { stop } if stop != "end_turn" => {
            Some(format!("\x1b[2m[{}]\x1b[0m", printable(stop)))
        }
        Item::Permission { .. }
        | Item::Thought { .. }
        | Item::Status { .. }
        | Item::TurnEnd { .. }
        | Item::Stderr { .. } => None,
    }
}
