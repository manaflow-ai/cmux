//! `acpmux resolve LINK|ID|NAME` (`hub/locate.rs`): the session an agent link (the
//! `cmux.com/deeplink/agent?...` of a PR footer), a session id or a name names, on this daemon
//! or a peer, with its host, ids, harness, model, folder, lane, pull requests and last turn.

use anyhow::{Result, anyhow};
use serde_json::{Value, json};

use crate::errors::{AppError, Code};
use crate::output::{age, print_json, short};
use crate::rpc::method;

/// Resolve a lifecycle operation once, before sending it to the owning daemon. A name is
/// only a lookup key; every subsequent request carries the stable id and its peer route.
pub(crate) async fn control_id(client: &crate::client::Client, key: &str) -> Result<String> {
    let (id, _) = control_route(client, key).await?;
    Ok(id)
}

/// A purge names one machine's copy, but a chat that moved leaves its id on the machines it passed
/// through, and a purge there has reached the copy that is running (2026-12-10: purging the closed
/// source record deleted the moved chat on its new host). Two machines holding the id: refuse, list
/// them, and name `--all-hosts` as the way to mean it.
pub(crate) async fn refuse_shared_purge(
    client: &crate::client::Client,
    key: &str,
    routed: &str,
) -> Result<()> {
    let bare = routed.rsplit_once('/').map_or(routed, |(_, id)| id);
    let reply = client.request(method::MUX_RESOLVE, json!({"query": bare})).await?;
    let cards = reply["matches"].as_array().map(Vec::as_slice).unwrap_or_default();
    match shared_hosts(cards) {
        Some(hosts) => Err(AppError::new(
            Code::Usage,
            "purge_shared_id",
            format!(
                "{key:?} is a session id held on {} machines: {}; a purge there can delete the \
                 copy that is running. Nothing was deleted; add --all-hosts to delete it anyway",
                hosts.len(),
                hosts.join(", ")
            ),
        )
        .into()),
        None => Ok(()),
    }
}

/// The hosts of `resolve` cards when more than one machine holds the session, else None.
pub(crate) fn shared_hosts(cards: &[Value]) -> Option<Vec<String>> {
    let mut hosts: Vec<String> =
        cards.iter().filter_map(|c| c["host"].as_str()).map(str::to_owned).collect();
    hosts.sort();
    hosts.dedup();
    (hosts.len() > 1).then_some(hosts)
}

/// The stable id from this daemon’s own or mirrored list, and whether its row is current.
pub(crate) async fn control_route(
    client: &crate::client::Client,
    key: &str,
) -> Result<(String, bool)> {
    let query = crate::cli::orchestrate::expand_session_key(key)?;
    let reply =
        client.request(method::MUX_RESOLVE, json!({"query": query})).await.map_err(|e| {
            if e.downcast_ref::<crate::client::DaemonError>().is_some_and(|e| e.0.code == -32002) {
                let mut app = AppError::new(Code::NoSession, "no_session", e.to_string());
                app.data = AppError::no_session_from(&query, &e).data;
                app.into()
            } else {
                e
            }
        })?;
    let matches = reply["matches"]
        .as_array()
        .ok_or_else(|| anyhow!("resolve returned no session matches for {query:?}"))?;
    let card = one_match(&query, matches)?;
    Ok((routed_id(card)?, card["stale"] != true))
}

/// The one session of `resolve`'s cards a control command acts on: the one live card, else (none
/// live) the one closed card; several are refused (`hub/key_route.rs`).
fn one_match<'a>(query: &str, matches: &'a [Value]) -> Result<&'a Value, AppError> {
    // `HOST/NAME` names that host's copy. A chat that moved leaves its id on each machine it
    // passed through, and `resolve` answers with every copy; taking "the one live card" then chose
    // the running copy on another machine, so `session stop --purge SOURCE/NAME` deleted the
    // chat on the machine it runs on (2026-12-10).
    let named = query
        .split_once('/')
        .map(|(host, _)| host)
        .filter(|h| matches.iter().any(|s| s["host"].as_str() == Some(*h)));
    let matches: Vec<&Value> = match named {
        Some(host) => matches.iter().filter(|s| s["host"].as_str() == Some(host)).collect(),
        None => matches.iter().collect(),
    };
    let live: Vec<&Value> = matches.iter().copied().filter(|s| s["status"] != "closed").collect();
    let choices: Vec<&Value> = if live.is_empty() { matches } else { live };
    match choices.as_slice() {
        [] => Err(AppError::no_session(query)),
        [session] => Ok(session),
        many => Err(ambiguous(query, many)),
    }
}

/// The refusal for `query` naming several sessions (resolve cards): each as `HOST/NAME`, or its
/// qualified id when two share that, the same `session_ambiguous` refusal the daemon gives.
fn ambiguous(query: &str, many: &[&Value]) -> AppError {
    let text = |s: &Value, k: &str| s[k].as_str().unwrap_or_default().to_owned();
    let host_name = |s: &Value| {
        let name = text(s, "name");
        let host = text(s, "host");
        let bare = name.strip_prefix(&format!("{host}/")).unwrap_or(&name).to_owned();
        if host.is_empty() { bare } else { format!("{host}/{bare}") }
    };
    let choices: Vec<Value> = many
        .iter()
        .map(|s| {
            let unique = many.iter().filter(|o| host_name(o) == host_name(s)).count() == 1;
            json!({
                "host": s["host"],
                "name": s["name"],
                "route": s["qualifiedSessionId"],
                "status": s["status"],
                "use": if unique { host_name(s) } else { text(s, "qualifiedSessionId") },
            })
        })
        .collect();
    let list: Vec<&str> = choices.iter().filter_map(|c| c["use"].as_str()).collect();
    AppError::new(
        Code::Usage,
        crate::hub::key_route::AMBIGUOUS,
        format!("{query:?} names {} sessions: {}; name one of them", many.len(), list.join(", ")),
    )
    .with_data(
        json!({"reason": crate::hub::key_route::AMBIGUOUS, "session": query, "choices": choices}),
    )
}

/// The command line to run for each choice of a `session_ambiguous` refusal: this one, with
/// the ambiguous key swapped for the choice.
pub(crate) fn choice_commands(args: &[String], data: &Value) -> Vec<String> {
    let Some(key) = data["session"].as_str() else { return Vec::new() };
    // The session argument: the one argument that is the key, or, when an option's value is the
    // key too (`--from review review`), the one no option precedes.
    let at: Vec<usize> = args
        .iter()
        .enumerate()
        .skip(1)
        .filter(|(_, a)| a.as_str() == key)
        .map(|(i, _)| i)
        .collect();
    let at = match at.as_slice() {
        [one] => *one,
        many => match many.iter().find(|&&i| {
            i.checked_sub(1)
                .and_then(|before| args.get(before))
                .is_some_and(|a| !a.starts_with('-'))
        }) {
            Some(&i) => i,
            None => return Vec::new(),
        },
    };
    let program = args.first().map_or("acpmux", |p| p.rsplit('/').next().unwrap_or(p));
    data["choices"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|c| c["use"].as_str())
        .map(|choice| {
            let mut line = vec![program.to_owned()];
            line.extend(args.iter().enumerate().skip(1).map(|(i, a)| {
                crate::harness_health::channel::quote(if i == at { choice } else { a })
            }));
            line.join(" ")
        })
        .collect()
}

pub(crate) use crate::session_identity::routed_id;

pub async fn run(query: String, json_out: bool) -> Result<()> {
    let query = crate::cli::orchestrate::expand_session_key(&query)?;
    let client = crate::daemon::connect(true).await?;
    let reply = client.request(method::MUX_RESOLVE, json!({"query": query})).await?;
    if json_out {
        print_json(&reply);
        return Ok(());
    }
    let matches = reply["matches"].as_array().cloned().unwrap_or_default();
    for (i, s) in matches.iter().enumerate() {
        if i > 0 {
            println!();
        }
        print!("{}", card(s));
    }
    if matches.len() > 1 {
        println!("\n{} sessions match; the first is the likeliest.", matches.len());
    }
    Ok(())
}

/// One session as `resolve` prints it.
fn card(s: &Value) -> String {
    let text = |k: &str| s[k].as_str().unwrap_or_default().to_owned();
    let name = text("name");
    let name = s["handle"].as_str().map_or_else(|| name.clone(), |h| format!("{h} · {name}"));
    let mut out = format!("{name}  ({}, {})\n", text("host"), text("status"));
    let mut row = |label: &str, value: String| {
        if !value.is_empty() {
            out.push_str(&format!("  {label:<9} {value}\n"));
        }
    };
    row("session", format!("{}  ({})", text("qualifiedSessionId"), text("sessionId")));
    row("harness", format!("{} session {}", text("harness"), text("agentSessionId")));
    row("model", model(&s["model"]));
    let branch = s["gitBranch"].as_str().map(|b| format!("  [{b}]")).unwrap_or_default();
    row("cwd", format!("{}{branch}", text("cwd")));
    if s["movedTo"].is_object() {
        row("moved", crate::session_move_plan::moved_to_text(&s["movedTo"]));
    }
    let lane = &s["lane"];
    if let Some(state) = lane["state"].as_str() {
        let title = lane["title"].as_str().or(s["title"].as_str()).unwrap_or_default();
        row("lane", format!("{state}  {}", short(title, 100)));
    }
    let prs: Vec<&str> =
        s["pullRequests"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
    row("PRs", prs.join(" "));
    let turn = &s["lastTurn"];
    if turn.is_object() {
        let how = turn["stopReason"].as_str().or(turn["status"].as_str()).unwrap_or_default();
        let when =
            turn["endedAt"].as_u64().map(|t| format!(", {} ago", age(t))).unwrap_or_default();
        row("last turn", format!("{how}{when}"));
    }
    // The latest message, the agent's or the person's (`LastMessage`), else the last prompt.
    if let Some(text) = s["lastMessage"]["text"].as_str().or(s["lastPrompt"].as_str()) {
        row("last", short(text, 120));
    }
    row("link", text("link"));
    out
}

/// The session's model: a string, or an object with an id or name.
fn model(v: &Value) -> String {
    v.as_str()
        .or_else(|| v["modelId"].as_str())
        .or_else(|| v["id"].as_str())
        .or_else(|| v["name"].as_str())
        .unwrap_or_default()
        .to_owned()
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "resolve_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_cli))]
mod shared_purge_tests {
    use super::*;

    /// The 2026-12-10 case: the chat's id on the machine it left and on the one it runs on.
    #[test]
    fn two_hosts_holding_one_id_are_listed() {
        let cards = [
            json!({"host": "source-box", "status": "closed", "sessionId": "01a2"}),
            json!({"host": "target-box", "status": "idle", "sessionId": "01a2"}),
        ];
        assert_eq!(shared_hosts(&cards), Some(vec!["source-box".into(), "target-box".into()]));
    }

    #[test]
    fn one_host_is_not_shared() {
        let cards = [json!({"host": "a"}), json!({"host": "a"})];
        assert_eq!(shared_hosts(&cards), None);
        assert_eq!(shared_hosts(&[]), None);
    }
}
