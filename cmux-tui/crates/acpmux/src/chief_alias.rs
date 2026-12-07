//! The Chief's stable addresses. Leo: "chiefs need to be aliased/aliasable and messageable and
//! visible to all other agent sessions".
//!
//! A Chief (`optchat-chief`, the acpmux session named `chief`, or `chief-<name>`) runs each turn
//! in an ephemeral pipe session named `optchat-<home id>-<n>` (also `optchat-compact-*`,
//! `optchat-sub-*`) that is deleted when the turn ends. Anything stamped with that name (the
//! `Sent-by:` trailer, `createdBy.session`, a lane's report-to parent) is an address nobody can
//! answer an hour later: `acpmux: runtime: no session named "optchat-6b68ac4a-1128"`.
//!
//! So: a turn name is an alias for the live Chief that owned it ([`owner_row`]), the daemon
//! stamps the Chief, never the pipe ([`crate::sent_by::of_session`], `hub/created_by.rs`,
//! `server/lane_parent.rs`), and `chief` / `Chief` / `chief-<name>` prefer a live local Chief
//! over an offline peer's ([`prefer_live_local`]).

use serde_json::Value;

/// `optchat-<home id>-<n>`, `optchat-compact-*`, `optchat-sub-*`: a Chief's turn, compaction or
/// subagent pipe. Not `optchat-chief` (the host process) or a bare `optchat-`.
pub fn is_turn_name(name: &str) -> bool {
    let name = name.rsplit_once('/').map_or(name, |(_, n)| n);
    name.strip_prefix("optchat-").is_some_and(|rest| !rest.is_empty() && rest != "chief")
}

/// `chief` in any case, or `chief-<name>`: the names a Chief's own session answers to.
pub fn is_chief_query(q: &str) -> bool {
    let q = q.trim().to_ascii_lowercase();
    q == "chief" || (q.starts_with("chief-") && q.len() > "chief-".len())
}

fn s<'a>(row: &'a Value, k: &str) -> &'a str {
    row[k].as_str().unwrap_or_default()
}

fn bare(row: &Value) -> &str {
    let name = s(row, "name");
    match row["peer"].as_str() {
        Some(p) => name.strip_prefix(p).and_then(|n| n.strip_prefix('/')).unwrap_or(name),
        None => name,
    }
}

/// Whether the session row is a Chief's own session (never its turn pipe).
pub fn is_chief_row(row: &Value) -> bool {
    let name = bare(row);
    if is_turn_name(name) {
        return false;
    }
    is_chief_query(name) || s(row, "harness") == "chief" || s(row, "family") == "chief"
}

/// A turn pipe still listed but with no turn in it (idle, closed, dead child): nobody reads
/// its inbox, so its address is the owning Chief's.
pub fn is_stale_turn_row(row: &Value) -> bool {
    is_turn_name(bare(row)) && matches!(s(row, "status"), "idle" | "closed" | "disconnected")
}

/// Not closed, not a peer's stale or offline mirror.
pub fn is_live_row(row: &Value) -> bool {
    s(row, "status") != "closed"
        && row["stale"].as_bool() != Some(true)
        && !matches!(s(row, "peerState"), "offline" | "reconnecting" | "disconnected")
}

/// `found` with live sessions before dead ones and this machine's before a peer's, otherwise in
/// the order they came (`acpmux resolve chief` listed air-blue's offline Chief first).
pub fn prefer_live_local(mut found: Vec<&Value>) -> Vec<&Value> {
    found.sort_by_key(|r| (!is_live_row(r), r["peer"].as_str().is_some()));
    found
}

/// The live Chief that owns a turn pipe: this machine's before a peer's; the one whose folder is
/// the pipe's `cwd` when that is known; else the one named `chief`; else the first.
pub fn owner_row<'a>(rows: &'a [Value], cwd: Option<&str>) -> Option<&'a Value> {
    let mut chiefs: Vec<&Value> =
        rows.iter().filter(|r| is_chief_row(r) && is_live_row(r)).collect();
    chiefs = prefer_live_local(chiefs);
    let local: Vec<&Value> =
        chiefs.iter().copied().filter(|r| r["peer"].as_str().is_none()).collect();
    let pool = if local.is_empty() { chiefs } else { local };
    cwd.and_then(|c| pool.iter().copied().find(|r| !c.is_empty() && s(r, "cwd") == c))
        .or_else(|| pool.iter().copied().find(|r| bare(r) == "chief"))
        .or_else(|| pool.first().copied())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn rows() -> Vec<Value> {
        vec![
            json!({"sessionId": "a", "name": "air-blue/chief", "peer": "air-blue",
                   "peerState": "offline", "stale": true, "harness": "chief"}),
            json!({"sessionId": "b", "name": "cmux33/chief", "peer": "cmux33",
                   "peerState": "connected", "harness": "chief"}),
            json!({"sessionId": "c", "name": "chief", "harness": "chief", "status": "ready",
                   "cwd": "/h/default/optchat/session"}),
            json!({"sessionId": "d", "name": "chief-mango", "harness": "chief",
                   "status": "ready", "cwd": "/h/mango/optchat/session"}),
            json!({"sessionId": "e", "name": "optchat-6b68ac4a-1876",
                   "harness": "claude-sr2-pipe", "status": "running"}),
        ]
    }

    #[test]
    fn turn_names_are_recognised() {
        for n in [
            "optchat-6b68ac4a-1128",
            "optchat-compact-x",
            "optchat-sub-home-a1",
            "cosmic-gray/optchat-6b68ac4a-1",
        ] {
            assert!(is_turn_name(n), "{n}");
        }
        for n in ["optchat-chief", "optchat-", "chief", "lane-optchat"] {
            assert!(!is_turn_name(n), "{n}");
        }
    }

    #[test]
    fn chief_names_any_case() {
        assert!(
            is_chief_query("Chief") && is_chief_query("chief-mango") && is_chief_query("CHIEF")
        );
        assert!(!is_chief_query("chief-") && !is_chief_query("chiefs") && !is_chief_query("mango"));
    }

    #[test]
    fn the_local_live_chief_beats_an_offline_peer() {
        let rows = rows();
        let found = prefer_live_local(vec![&rows[0], &rows[1], &rows[2]]);
        let ids: Vec<&str> = found.iter().map(|r| r["sessionId"].as_str().unwrap()).collect();
        assert_eq!(ids, ["c", "b", "a"]);
    }

    #[test]
    fn a_turn_pipe_belongs_to_the_chief_of_its_folder_else_the_one_named_chief() {
        let rows = rows();
        assert_eq!(owner_row(&rows, Some("/h/mango/optchat/session")).unwrap()["sessionId"], "d");
        assert_eq!(owner_row(&rows, None).unwrap()["sessionId"], "c");
        assert_eq!(owner_row(&rows, Some("/gone")).unwrap()["sessionId"], "c");
    }

    #[test]
    fn a_listed_pipe_with_no_turn_is_stale() {
        let mut r = rows().remove(4);
        assert!(!is_stale_turn_row(&r));
        r["status"] = json!("idle");
        assert!(is_stale_turn_row(&r));
        assert!(!is_stale_turn_row(&rows()[2]));
    }

    #[test]
    fn a_pipe_is_never_its_own_chief_and_no_chief_is_none() {
        let rows = vec![rows().remove(4)];
        assert!(owner_row(&rows, None).is_none());
    }
}
