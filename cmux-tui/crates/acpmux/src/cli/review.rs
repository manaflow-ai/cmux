//! `cmux review`: the Review inbox from a terminal (`server/review_inbox.rs` does the work).
//!
//! - `cmux review inbox [--repo R] [--base B] [--pr N ...] [--fresh S] [--json]`: the pull
//!   requests that need your product decision, one card each, and what was left out and why.
//! - `cmux review ship N --sha HEAD`: approve and merge it through the configured ship command,
//!   only if HEAD is still its head.
//! - `cmux review try N`: open it in a try copy of the app (`cmux app try N`).
//! - `cmux review comment N TEXT...`, `cmux review later N`.

use crate::daemon::connect;
use crate::output::print_json;
use crate::rpc::method;
use anyhow::{Result, bail};
use clap::Subcommand;
use serde_json::{Value, json};

#[derive(Subcommand, Debug, Clone, PartialEq, Eq)]
pub enum ReviewCmd {
    /// The pull requests that need your product decision, one card each.
    Inbox {
        /// OWNER/REPO (default: "repo" in the review-inbox config).
        #[arg(long)]
        repo: Option<String>,
        /// Only pull requests into this branch (default: "base" in the config).
        #[arg(long)]
        base: Option<String>,
        /// Exactly these pull requests instead of every open one (repeat for more).
        #[arg(long = "pr", value_name = "N")]
        prs: Vec<String>,
        /// The oldest kept GitHub answer, in seconds, that may answer instead of a read.
        #[arg(long)]
        fresh: Option<u64>,
    },
    /// Approve and merge a pull request through the configured ship command, only at HEAD.
    Ship {
        /// The pull request number.
        pr: String,
        /// The full head the card showed; a pull request that moved since is not shipped.
        #[arg(long)]
        sha: String,
        /// Why, in your words (default: "Shipped from the cmux Review inbox").
        #[arg(long)]
        why: Option<String>,
        #[arg(long)]
        repo: Option<String>,
    },
    /// Open a pull request in a try copy of the app (`cmux app try N`).
    Try {
        /// The pull request number.
        pr: String,
        #[arg(long)]
        repo: Option<String>,
    },
    /// Comment on a pull request.
    Comment {
        /// The pull request number.
        pr: String,
        /// The comment.
        #[arg(required = true, trailing_var_arg = true)]
        text: Vec<String>,
        #[arg(long)]
        repo: Option<String>,
    },
    /// Put a pull request off until its head moves.
    Later {
        /// The pull request number.
        pr: String,
        #[arg(long)]
        repo: Option<String>,
    },
}

pub async fn run(cmd: ReviewCmd, json_out: bool) -> Result<()> {
    let client = connect(true).await?;
    match cmd {
        ReviewCmd::Inbox { repo, base, prs, fresh } => {
            let mut params = json!({});
            if let Some(p) = params.as_object_mut() {
                if let Some(r) = repo {
                    p.insert("repo".to_owned(), json!(r));
                }
                if let Some(b) = base {
                    p.insert("base".to_owned(), json!(b));
                }
                if !prs.is_empty() {
                    let prs: Vec<String> = prs.iter().flat_map(|s| s.split([',', ' '])).filter(|s| !s.is_empty()).map(str::to_owned).collect();
                    p.insert("prs".to_owned(), json!(prs));
                }
                if let Some(f) = fresh {
                    p.insert("freshSecs".to_owned(), json!(f));
                }
            }
            let reply = client.request(method::MUX_REVIEW_INBOX, params).await?;
            if json_out {
                print_json(&reply);
            } else {
                print!("{}", render(&reply));
            }
            Ok(())
        }
        ReviewCmd::Ship { pr, sha, why, repo } => {
            act(&client, json!({"action": "ship", "pr": pr, "head": sha, "text": why.unwrap_or_default(), "repo": repo}), json_out).await
        }
        ReviewCmd::Try { pr, repo } => act(&client, json!({"action": "try", "pr": pr, "repo": repo}), json_out).await,
        ReviewCmd::Comment { pr, text, repo } => {
            act(&client, json!({"action": "comment", "pr": pr, "text": text.join(" "), "repo": repo}), json_out).await
        }
        ReviewCmd::Later { pr, repo } => act(&client, json!({"action": "later", "pr": pr, "repo": repo}), json_out).await,
    }
}

async fn act(client: &crate::client::Client, mut params: Value, json_out: bool) -> Result<()> {
    if let Some(p) = params.as_object_mut() {
        p.retain(|_, v| !v.is_null());
    }
    let reply = client.request(method::MUX_REVIEW_ACT, params).await?;
    if json_out {
        print_json(&reply);
    } else {
        println!("{}", reply.get("line").and_then(Value::as_str).unwrap_or_default());
    }
    if reply.get("ok").and_then(Value::as_bool) != Some(true) {
        bail!("{}", reply.get("line").and_then(Value::as_str).unwrap_or("not done"));
    }
    Ok(())
}

fn list(v: &Value) -> Vec<String> {
    v.as_array()
        .map(|a| a.iter().map(|n| format!("#{}", n.as_u64().unwrap_or(0))).collect())
        .unwrap_or_default()
}

/// The inbox as text: one block per card, then what was left out.
pub(crate) fn render(reply: &Value) -> String {
    let mut out = String::new();
    let inbox = reply.get("inbox").cloned().unwrap_or(Value::Null);
    let cards = inbox.get("cards").and_then(Value::as_array).cloned().unwrap_or_default();
    let hidden = inbox.get("hidden").cloned().unwrap_or(Value::Null);
    let count = |k: &str| hidden.get(k).and_then(Value::as_array).map_or(0, Vec::len);
    out.push_str(&format!(
        "Review inbox, {}: {} need you ({} fixes approved without you, {} owner proof, {} closed, {} drafts, {} put off)\n",
        reply.get("repo").and_then(Value::as_str).unwrap_or(""),
        cards.len(),
        count("fixes"),
        count("proof"),
        count("closed"),
        count("drafts"),
        count("snoozed"),
    ));
    for c in &cards {
        let g = |k: &str| c.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        let n = c.get("number").and_then(Value::as_u64).unwrap_or(0);
        let checks = c.pointer("/checks/state").and_then(Value::as_str).unwrap_or("unknown");
        let failed: Vec<String> = c
            .pointer("/checks/failed")
            .and_then(Value::as_array)
            .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            .unwrap_or_default();
        let media = c.get("media").and_then(Value::as_array).cloned().unwrap_or_default();
        let videos =
            media.iter().filter(|m| m.get("kind").and_then(Value::as_str) == Some("video")).count();
        let mut tags = Vec::new();
        if c.get("highRisk").and_then(Value::as_bool) == Some(true) {
            tags.push("high risk".to_owned());
        }
        if c.get("ios").and_then(Value::as_bool) == Some(true) {
            tags.push("iPhone".to_owned());
        }
        if !media.is_empty() {
            tags.push(format!("{videos} video, {} pictures", media.len() - videos));
        }
        out.push_str(&format!(
            "\n#{n}  {}  [{checks}{}]{}\n",
            g("title"),
            if failed.is_empty() { String::new() } else { format!(": {}", failed.join(", ")) },
            if tags.is_empty() { String::new() } else { format!("  ({})", tags.join(", ")) }
        ));
        out.push_str(&format!("  {}\n", g("line")));
        out.push_str(&format!("  {}\n", g("decision")));
        let also = list(c.get("also").unwrap_or(&Value::Null));
        if !also.is_empty() {
            out.push_str(&format!("  same change: {}\n", also.join(" ")));
        }
        out.push_str(&format!(
            "  ship: cmux review ship {n} --sha {}   try: cmux review try {n}\n",
            g("head")
        ));
    }
    for (k, what) in [
        ("fixes", "fixes (approved without you)"),
        ("proof", "owner proof"),
        ("unrouted", "not routed yet"),
    ] {
        let l = list(hidden.get(k).unwrap_or(&Value::Null));
        if !l.is_empty() {
            out.push_str(&format!("\n{what}: {}", l.join(" ")));
        }
    }
    for note in
        reply.get("notes").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str)
    {
        out.push_str(&format!("\nnote: {note}"));
    }
    out.push('\n');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_text_names_each_card_its_decision_and_what_was_left_out() {
        let reply = json!({"repo": "o/r", "notes": ["n1"], "inbox": {
            "cards": [{"number": 7, "title": "Chat menu", "line": "Submenus stay open.", "decision": "Changes what you see: ship it?",
                       "head": "a".repeat(40), "checks": {"state": "green", "failed": []}, "media": [{"kind": "video"}],
                       "also": [8], "highRisk": true, "ios": false}],
            "hidden": {"fixes": [3], "proof": [], "closed": [], "drafts": [], "snoozed": [], "unrouted": []}}});
        let text = render(&reply);
        assert!(text.contains("1 need you (1 fixes"), "{text}");
        assert!(
            text.contains("#7  Chat menu  [green]  (high risk, 1 video, 0 pictures)"),
            "{text}"
        );
        assert!(text.contains("same change: #8"), "{text}");
        assert!(text.contains(&format!("cmux review ship 7 --sha {}", "a".repeat(40))), "{text}");
        assert!(text.contains("fixes (approved without you): #3"), "{text}");
        assert!(text.contains("note: n1"), "{text}");
    }
}
