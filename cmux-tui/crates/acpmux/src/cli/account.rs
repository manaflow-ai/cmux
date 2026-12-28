//! `acpmux account sign-in|sign-out|switch|remove|list|readiness|usage`: the subscription and
//! GitHub accounts this machine's (or a connected `--peer`'s) agents run on, through the daemon's
//! `_acpmux/account/*` methods (Leo, 2026-11-22: "this is simply logins, done righr").
//!
//! - `sign-in --account ID`: sign that account in again; `--family codex|claude|github`: add
//!   one (`--name` names it). Prints the link and code, then waits for the browser; Ctrl-C
//!   cancels, and a cancelled add leaves nothing behind. Claude asks for the code it shows on
//!   its page: paste it here (an empty line cancels; Ctrl-C there leaves the add until it
//!   expires).
//! - `sign-out ID`: the CLI's own logout in the account's home; the account stays listed.
//! - `switch ID`: make it its family's default (GitHub: gh's active account).
//! - `remove ID`: drop its route (its login folder stays), or sign it out of gh.
//! - `list [--peer NAME] [--family FAMILY]`: every account, from `_acpmux/accounts`.
//! - `readiness [--peer NAME]`: GitHub, Codex and Claude each installed, signed in, and on which
//!   account.
//! - `usage [ID] [--peer NAME] [--kept-only]`: 5-hour and weekly plan usage limits, from
//!   `_acpmux/account/usage`.

use std::io::{BufRead as _, IsTerminal as _, Write as _};

use anyhow::{Result, bail};
use clap::{Args, Subcommand};
use serde_json::{Map, Value, json};

use crate::output::print_json;
use crate::rpc::method;

#[derive(Args, Debug, PartialEq, Eq)]
pub struct AccountArgs {
    /// Inspect accounts, readiness, or usage on a connected peer machine (read-only).
    #[arg(long, global = true)]
    pub peer: Option<String>,
    #[command(subcommand)]
    pub cmd: AccountCmd,
}

#[derive(Subcommand, Debug, PartialEq, Eq)]
pub enum AccountCmd {
    /// Sign in: an account again (`--account ID`) or a new one (`--family codex|claude|github`).
    #[command(name = "sign-in")]
    SignIn {
        /// The account to sign in again (an id from `acpmux account list`).
        #[arg(long, conflicts_with = "family")]
        account: Option<String>,
        /// Add a new account of this family: codex, claude or github.
        #[arg(long, required_unless_present = "account")]
        family: Option<String>,
        /// The new account's name (default: "ChatGPT 2", "Claude 2", ...).
        #[arg(long, conflicts_with = "account")]
        name: Option<String>,
    },
    /// Sign an account out (its CLI's own logout); it stays listed.
    #[command(name = "sign-out")]
    SignOut { id: String },
    /// Make an account its family's default (GitHub: gh's active account).
    Switch { id: String },
    /// Remove an account: its route goes and its login folder stays; GitHub: gh signs it out.
    Remove { id: String },
    /// Every account: id, family, name, signed in, default.
    #[command(alias = "ls")]
    List {
        /// Filter to one family (codex, claude, antigravity, github, ...).
        #[arg(long)]
        family: Option<String>,
    },
    /// Whether GitHub, Codex and Claude are installed and signed in, and on which account.
    Readiness,
    /// Plan usage limits (5-hour and weekly windows) for one account or every signed-in account.
    Usage {
        /// Account id from `acpmux account list` (omit to query every signed-in subscription account).
        id: Option<String>,
        /// Return the last kept usage numbers without running a live refresh.
        #[arg(long)]
        kept_only: bool,
    },
}

fn require_local_peer(peer: &Option<String>) -> Result<()> {
    if peer.is_some() {
        bail!("--peer is supported only for read-only inspection (list, readiness, usage)");
    }
    Ok(())
}

pub fn list_params(peer: Option<&str>, family: Option<&str>) -> Value {
    let mut params = Map::new();
    if let Some(peer) = peer {
        params.insert("peer".to_owned(), json!(peer));
    }
    if let Some(family) = family {
        params.insert("family".to_owned(), json!(family));
    }
    Value::Object(params)
}

pub fn readiness_params(peer: Option<&str>) -> Value {
    let mut params = Map::new();
    if let Some(peer) = peer {
        params.insert("peer".to_owned(), json!(peer));
    }
    Value::Object(params)
}

pub fn usage_params(id: &str, peer: Option<&str>, kept_only: bool) -> Value {
    let mut params = Map::new();
    params.insert("id".to_owned(), json!(id));
    if let Some(peer) = peer {
        params.insert("peer".to_owned(), json!(peer));
    }
    if kept_only {
        params.insert("keptOnly".to_owned(), json!(true));
    }
    Value::Object(params)
}

/// Whether an account row from `_acpmux/accounts` is a signed-in subscription account whose plan
/// usage limits `_acpmux/account/usage` can read.
pub fn account_supports_usage(account: &Value) -> bool {
    flag(account, "signedIn")
        && !flag(account, "key")
        && matches!(text(account, "family"), Some("codex" | "claude" | "antigravity"))
}

pub async fn run(args: AccountArgs, json_out: bool) -> Result<()> {
    let AccountArgs { peer, cmd } = args;
    match &cmd {
        AccountCmd::SignIn { .. }
        | AccountCmd::SignOut { .. }
        | AccountCmd::Switch { .. }
        | AccountCmd::Remove { .. } => require_local_peer(&peer)?,
        AccountCmd::List { .. } | AccountCmd::Readiness | AccountCmd::Usage { .. } => {}
    }
    let client = crate::daemon::connect(true).await?;
    match cmd {
        AccountCmd::SignIn { account, family, name } => {
            let mut params = serde_json::Map::new();
            for (key, value) in [("account", account), ("family", family), ("name", name)] {
                if let Some(v) = value {
                    params.insert(key.to_owned(), json!(v));
                }
            }
            let params = Value::Object(params);
            let started = client.request(method::MUX_ACCOUNT_SIGN_IN, params).await?;
            let Some(login_id) = started.get("loginId").and_then(Value::as_str).map(str::to_owned)
            else {
                bail!("the daemon started no sign-in");
            };
            show_start(&started, json_out);
            // No code (an empty line, a closed stdin) cancels the sign-in, so the daemon drops the
            // account folder it made now, not when it expires. Ctrl-C at the prompt keeps its usual
            // exit: the stdin read cannot be cancelled, and a runtime with a blocked read in its
            // pool would hang on drop until Enter. The daemon drops that folder at expiry.
            let code = if flag(&started, "needsCode") {
                let read = tokio::task::spawn_blocking(move || read_code(json_out))
                    .await
                    .map_err(anyhow::Error::from)
                    .and_then(|code| code);
                match read {
                    Ok(code) => Some(code),
                    Err(e) => {
                        let _ = client
                            .request(
                                method::MUX_ACCOUNT_SIGN_IN_CANCEL,
                                json!({"loginId": login_id}),
                            )
                            .await;
                        return Err(e);
                    }
                }
            } else {
                None
            };
            let finish = json!({"loginId": login_id, "code": code});
            let done = tokio::select! {
                done = client.request(method::MUX_ACCOUNT_SIGN_IN_FINISH, finish) => done?,
                _ = tokio::signal::ctrl_c() => {
                    let _ = client
                        .request(method::MUX_ACCOUNT_SIGN_IN_CANCEL, json!({"loginId": login_id}))
                        .await;
                    bail!("sign-in cancelled");
                }
            };
            if json_out {
                print_json(&done);
            } else if flag(&done, "signedIn") {
                println!("signed in: {}", text(&done, "account").unwrap_or("(account)"));
            } else {
                bail!("not signed in");
            }
            Ok(())
        }
        AccountCmd::SignOut { id } => {
            let reply =
                client.request(method::MUX_ACCOUNT_SIGN_OUT, json!({"account": id})).await?;
            if json_out {
                print_json(&reply);
            } else {
                println!("{id} signed out");
            }
            Ok(())
        }
        AccountCmd::Switch { id } => {
            let reply = client.request(method::MUX_ACCOUNT_SWITCH, json!({"account": id})).await?;
            if json_out {
                print_json(&reply);
            } else {
                println!("{id} is now the default");
            }
            Ok(())
        }
        AccountCmd::Remove { id } => {
            let reply = client.request(method::MUX_ACCOUNT_REMOVE, json!({"account": id})).await?;
            if json_out {
                print_json(&reply);
            } else {
                println!("{id} removed");
            }
            Ok(())
        }
        AccountCmd::Readiness => {
            let reply = client
                .request(method::MUX_ACCOUNT_READINESS, readiness_params(peer.as_deref()))
                .await?;
            if json_out {
                print_json(&reply);
                return Ok(());
            }
            for line in readiness_lines(&reply) {
                println!("{line}");
            }
            Ok(())
        }
        AccountCmd::List { family } => {
            let reply = client
                .request(method::MUX_ACCOUNTS, list_params(peer.as_deref(), family.as_deref()))
                .await?;
            if json_out {
                print_json(&reply);
                return Ok(());
            }
            for row in rows(&reply) {
                println!("{row}");
            }
            Ok(())
        }
        AccountCmd::Usage { id: Some(id), kept_only } => {
            let reply = client
                .request(method::MUX_ACCOUNT_USAGE, usage_params(&id, peer.as_deref(), kept_only))
                .await?;
            if json_out {
                print_json(&reply);
                return Ok(());
            }
            println!("{}", usage_line(&reply));
            Ok(())
        }
        AccountCmd::Usage { id: None, kept_only } => {
            let listed =
                client.request(method::MUX_ACCOUNTS, list_params(peer.as_deref(), None)).await?;
            let ids: Vec<String> = listed
                .get("accounts")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter(|a| account_supports_usage(a))
                .filter_map(|a| text(a, "id").map(str::to_owned))
                .collect();
            let mut results = Vec::with_capacity(ids.len());
            for id in ids {
                let params = usage_params(&id, peer.as_deref(), kept_only);
                let reply = match client.request(method::MUX_ACCOUNT_USAGE, params).await {
                    Ok(reply) => reply,
                    Err(err) => json!({
                        "id": id,
                        "usageLimits": Value::Null,
                        "error": err.to_string(),
                    }),
                };
                results.push(reply);
            }
            if json_out {
                let mut out = Map::new();
                if let Some(peer) = peer {
                    out.insert("peer".to_owned(), json!(peer));
                }
                out.insert("usage".to_owned(), Value::Array(results));
                print_json(&Value::Object(out));
                return Ok(());
            }
            if results.is_empty() {
                println!("no signed-in subscription accounts");
                return Ok(());
            }
            for reply in &results {
                println!("{}", usage_line(reply));
            }
            Ok(())
        }
    }
}

/// The link and code to show, on stderr when `--json` keeps stdout for the result.
fn show_start(started: &Value, json_out: bool) {
    let mut lines = Vec::new();
    if let Some(url) = text(started, "url") {
        lines.push(format!("Open {url}"));
    }
    if let Some(code) = text(started, "userCode") {
        lines.push(format!("and enter the code {code}"));
    }
    if flag(started, "needsCode") {
        lines.push("then paste the code the page shows here.".to_owned());
    } else {
        lines.push("Waiting for the browser (Ctrl-C cancels)...".to_owned());
    }
    let text = lines.join("\n");
    if json_out {
        eprintln!("{text}");
    } else {
        println!("{text}");
    }
}

fn read_code(json_out: bool) -> Result<String> {
    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        if json_out {
            eprint!("code: ");
        } else {
            print!("code: ");
        }
        let _ = std::io::stdout().flush();
    }
    let mut line = String::new();
    stdin.lock().read_line(&mut line)?;
    let code = line.trim().to_owned();
    if code.is_empty() {
        bail!("no code given");
    }
    Ok(code)
}

/// One line per account: id, family, name, signed in, default.
pub fn rows(reply: &Value) -> Vec<String> {
    let list = reply.get("accounts").unwrap_or(reply);
    list.as_array()
        .into_iter()
        .flatten()
        .map(|a| {
            let signed = match a.get("signedIn").and_then(Value::as_bool) {
                Some(true) => "signed in",
                Some(false) => "signed out",
                None => "",
            };
            format!(
                "{:<28} {:<7} {:<24} {:<10}{}",
                text(a, "id").unwrap_or_default(),
                text(a, "family").unwrap_or_default(),
                text(a, "name").unwrap_or_default(),
                signed,
                if flag(a, "default") { " default" } else { "" },
            )
        })
        .collect()
}

fn format_percent(used: f64) -> String {
    let rounded = (used * 10.0).round() / 10.0;
    if (rounded - rounded.round()).abs() < 1e-6 {
        format!("{}%", rounded.round() as i64)
    } else {
        format!("{rounded:.1}%")
    }
}

fn format_reset(secs: i64) -> Option<String> {
    chrono::DateTime::from_timestamp(secs, 0).map(|t| t.format("%Y-%m-%d %H:%MZ").to_string())
}

fn window_label(window: &Value) -> &str {
    match text(window, "id") {
        Some("session") => "5h",
        Some("weekly") => "7d",
        Some(other) => other,
        None => match window.get("windowMins").and_then(Value::as_u64) {
            Some(300) => "5h",
            Some(10080) => "7d",
            _ => "window",
        },
    }
}

/// One line per `_acpmux/account/usage` reply: account id, 5h/7d windows & reset times, plan,
/// and skipped/kept/stale state.
pub fn usage_line(reply: &Value) -> String {
    let id = text(reply, "id").unwrap_or("(unknown)");
    if let Some(why) = text(reply, "skipped") {
        return format!("{id:<28} skipped ({why})");
    }
    let limits = reply.get("usageLimits").filter(|v| !v.is_null());
    let mut parts = Vec::new();
    if let Some(limits) = limits {
        if let Some(windows) = limits.get("windows").and_then(Value::as_array) {
            for window in windows {
                let label = window_label(window);
                let pct = window
                    .get("usedPercent")
                    .and_then(Value::as_f64)
                    .map(format_percent)
                    .unwrap_or_else(|| "?".to_owned());
                let reset = window
                    .get("resetsAt")
                    .and_then(Value::as_i64)
                    .and_then(format_reset)
                    .map(|r| format!(" (resets {r})"))
                    .unwrap_or_default();
                parts.push(format!("{label} {pct}{reset}"));
            }
        }
        if let Some(plan) = text(limits, "plan") {
            parts.push(format!("[{plan}]"));
        }
    }
    if parts.is_empty() {
        parts.push("no usage data".to_owned());
    }
    if flag(reply, "stale") {
        match text(reply, "error") {
            Some(err) => parts.push(format!("(stale: {err})")),
            None => parts.push("(stale)".to_owned()),
        }
    } else if flag(reply, "kept") {
        parts.push("(kept)".to_owned());
    } else if let Some(err) = text(reply, "error") {
        parts.push(format!("(error: {err})"));
    }
    format!("{id:<28} {}", parts.join("  "))
}

fn text<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

fn flag(v: &Value, key: &str) -> bool {
    v.get(key).and_then(Value::as_bool) == Some(true)
}

/// One line per provider: family, what it needs, and the account it is ready on.
pub fn readiness_lines(reply: &Value) -> Vec<String> {
    reply
        .get("providers")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|p| {
            let state = match text(p, "state") {
                Some("ready") => "ready",
                Some("signInRequired") => "sign-in required",
                Some("notInstalled") => "not installed",
                Some(other) => other,
                None => "",
            };
            let on = match (text(p, "label"), text(p, "account")) {
                (Some(label), Some(id)) => format!("  {label} ({id})"),
                (None, Some(id)) => format!("  {id}"),
                _ => String::new(),
            };
            format!("{:<7} {state}{on}", text(p, "family").unwrap_or_default())
        })
        .collect()
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "account_tests.rs"]
mod tests;
