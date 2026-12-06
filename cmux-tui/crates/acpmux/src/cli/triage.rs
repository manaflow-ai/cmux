//! `acpmux session settle|unsettle|auto-settle|snooze|unsnooze` CLI runners, split from
//! `orchestrate.rs`.

use std::sync::Arc;

use anyhow::Result;
use serde_json::{Value, json};

use crate::cli::command::Command;
use crate::cli::orchestrate::expand_session_key;
use crate::cli::output::print_json;
use crate::cli::run::resolve_id;
use crate::client::Client;
use crate::rpc::method;

pub(crate) fn handles(cmd: &Command) -> bool {
    matches!(
        cmd,
        Command::SettleCmd { .. }
            | Command::UnsettleCmd { .. }
            | Command::AutoSettleCmd { .. }
            | Command::SnoozeCmd { .. }
            | Command::UnsnoozeCmd { .. }
    )
}

pub(crate) async fn run(client: Arc<Client>, cmd: Command, json_out: bool) -> Result<()> {
    match cmd {
        Command::SettleCmd { session } => settle(client, &session, json_out).await,
        Command::UnsettleCmd { session } => unsettle(client, &session, json_out).await,
        Command::AutoSettleCmd { session, never } => {
            auto_settle(client, &session, never, json_out).await
        }
        Command::SnoozeCmd { session, until } => snooze(client, &session, &until, json_out).await,
        Command::UnsnoozeCmd { session } => unsnooze(client, &session, json_out).await,
        _ => anyhow::bail!("non-triage command passed to cli::triage::run"),
    }
}

/// `acpmux session settle NAME`: marks a chat done/settled (`_acpmux/settle` true).
pub(crate) async fn settle(client: Arc<Client>, key: &str, json_out: bool) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v = client.request(method::MUX_SETTLE, json!({"sessionId": id, "settled": true})).await?;
    if json_out {
        print_json(&v);
    } else {
        println!("{key}: settled");
    }
    Ok(())
}

/// `acpmux session unsettle NAME`: reopens a settled (or archived) chat (`_acpmux/settle` false).
pub(crate) async fn unsettle(client: Arc<Client>, key: &str, json_out: bool) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v = client.request(method::MUX_SETTLE, json!({"sessionId": id, "settled": false})).await?;
    if json_out {
        print_json(&v);
    } else {
        println!("{key}: back on the lists");
    }
    Ok(())
}

/// `acpmux session auto-settle NAME never|follow`: toggles per-chat auto-settle opt-out.
pub(crate) async fn auto_settle(
    client: Arc<Client>,
    key: &str,
    never: bool,
    json_out: bool,
) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v =
        client.request(method::MUX_AUTO_SETTLE, json!({"sessionId": id, "never": never})).await?;
    if json_out {
        print_json(&v);
    } else if never {
        println!("{key}: never auto-settle");
    } else {
        println!("{key}: follows auto-settle settings");
    }
    Ok(())
}

/// `acpmux session snooze NAME --until TARGET`: hides a chat until `until` or agent need.
pub(crate) async fn snooze(
    client: Arc<Client>,
    key: &str,
    until: &str,
    json_out: bool,
) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v = client.request(method::MUX_SNOOZE, json!({"sessionId": id, "until": until})).await?;
    if json_out {
        print_json(&v);
    } else {
        println!("{key}: snoozed ({until})");
    }
    Ok(())
}

/// `acpmux session unsnooze NAME`: wakes a snoozed chat immediately.
pub(crate) async fn unsnooze(client: Arc<Client>, key: &str, json_out: bool) -> Result<()> {
    let id = resolve_id(&client, &expand_session_key(key)?).await?;
    let v =
        client.request(method::MUX_SNOOZE, json!({"sessionId": id, "until": Value::Null})).await?;
    if json_out {
        print_json(&v);
    } else {
        println!("{key}: awake");
    }
    Ok(())
}
