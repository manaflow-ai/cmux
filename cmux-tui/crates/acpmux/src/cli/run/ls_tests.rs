use super::*;
use serde_json::json;

fn rows() -> Vec<Value> {
    vec![
        json!({"name": "hb/old", "peer": "hb", "status": "closed"}),
        json!({"name": "claude-sr2/mac-ci-3", "status": "running"}),
        json!({"name": "hb/review-1", "peer": "hb", "status": "ready"}),
        json!({"name": "done", "status": "closed"}),
        json!({"name": "idle-one", "status": "idle"}),
    ]
}

fn kept(filter: &RowFilter) -> Vec<String> {
    rows().iter().filter(|r| filter.keeps(r)).map(|r| r["name"].as_str().unwrap().into()).collect()
}

#[test]
fn projected_listings_only_refresh_usage_when_they_show_it() {
    let plain = vec!["sessionId".to_owned(), "name".to_owned(), "status".to_owned()];
    assert!(!shows_usage(false, true, false, Some(&plain)));
    assert!(!shows_usage(true, false, false, Some(&plain)));
    assert!(shows_usage(false, false, false, Some(&["usageStats.cost".to_owned()])));
    assert!(shows_usage(false, true, false, None));
    assert!(shows_usage(true, false, false, None));
    assert!(!shows_usage(false, false, false, None));
    // `--count` discards row bodies and skips usage reads even with `--json`.
    assert!(!shows_usage(false, true, true, None));
    assert!(!shows_usage(true, true, true, None));
}

#[test]
fn ls_selection_parses_duration_and_projects_fields() {
    assert_eq!(parse_duration_ms("1h30m").unwrap(), 5_400_000);
    assert!(parse_duration_ms("oops").is_err());
    let fields = parse_fields("name, status").unwrap();
    assert_eq!(fields, ["name", "status"]);
    assert_eq!(
        project_fields(&json!({"name": "one", "status": "idle", "cwd": "/tmp"}), &fields),
        json!({"name": "one", "status": "idle"})
    );
}

#[test]
fn scope_line_names_the_machines_only_when_a_row_is_remote() {
    let local = [json!({"name": "a"}), json!({"name": "b", "peer": ""})];
    assert_eq!(scope_line(&local), None);
    assert_eq!(scope_line(&[]), None);
    let mixed = [
        json!({"name": "a"}),
        json!({"peer": "hb"}),
        json!({"peer": "HB"}),
        json!({"peer": "far"}),
    ];
    assert_eq!(
        scope_line(&mixed).as_deref(),
        Some("ls: 4 sessions on 3 machines; --machine local lists only this one")
    );
    assert_eq!(
        scope_line(&[json!({"peer": "far"})]).as_deref(),
        Some(
            "ls: 1 session on 1 machine, none of them this one; --machine local lists only this one"
        )
    );
}

#[test]
fn live_and_host_filter_the_rows() {
    let own = || "this-mac".to_owned();
    let live = RowFilter::new(true, None, own()).unwrap();
    assert_eq!(kept(&live), ["claude-sr2/mac-ci-3", "hb/review-1", "idle-one"]);
    let peer = RowFilter::new(true, Some("HB"), own()).unwrap();
    assert_eq!(kept(&peer), ["hb/review-1"]);
    let here = RowFilter::new(false, Some("this-mac"), own()).unwrap();
    assert_eq!(kept(&here), ["claude-sr2/mac-ci-3", "done", "idle-one"]);
    let local = RowFilter::new(false, Some("local"), own()).unwrap();
    assert_eq!(kept(&local), kept(&here));
    assert!(!RowFilter::new(false, None, own()).unwrap().narrows());
    assert!(live.narrows() && peer.narrows());
}

/// A listing that names its machines reads only their down ssh peers (lw#15416's class).
#[test]
fn named_machines_scopes_the_far_ssh_reads() {
    let p = |v: &[&str]| v.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
    let set = |v: &[&str]| Some(v.iter().map(|s| (*s).to_owned()).collect());
    assert_eq!(named_machines(&p(&["Box-1/*"]), None), set(&["box-1"]));
    assert_eq!(named_machines(&p(&["box-1/a", "box-2/b*"]), None), set(&["box-1", "box-2"]));
    // A bare pattern or a glob host can match any machine's row.
    assert_eq!(named_machines(&p(&["box-1/*", "review-*"]), None), None);
    assert_eq!(named_machines(&p(&["box-*/x"]), None), None);
    assert_eq!(named_machines(&p(&["/x"]), None), None);
    assert_eq!(named_machines(&[], None), None);
    assert_eq!(named_machines(&[], Some("Box-1")), set(&["box-1"]));
    assert_eq!(named_machines(&p(&["review-*"]), Some("box-1")), set(&["box-1"]));
    // `--machine` and the patterns together: only the machines both name.
    assert_eq!(named_machines(&p(&["box-1/*", "box-2/*"]), Some("box-2")), set(&["box-2"]));
    assert_eq!(named_machines(&p(&["box-1/*"]), Some("box-2")), set(&[]));
}

#[test]
fn list_row_gains_agent_and_tab_links_when_ids_are_present() {
    let mut row = json!({
        "family": "claude", "harness": "agent-a",
        "agentSessionId": "01a26287-0000-4000-8000-000000000001",
        "tabId": "tab_0123456789abcdef0123456789abcdef"
    });
    add_session_links(&mut row);
    assert_eq!(row["agent_link"], "cmux://agent/claude/01a26287-0000-4000-8000-000000000001");
    assert_eq!(row["tab_link"], "cmux://tab/tab_0123456789abcdef0123456789abcdef");
}

#[test]
fn list_row_leaves_links_absent_when_metadata_is_missing() {
    let mut row = json!({"harness": "claude", "agentSessionId": null});
    add_session_links(&mut row);
    assert!(row.get("agent_link").is_none());
    assert!(row.get("tab_link").is_none());
}

#[test]
fn ls_ends_with_the_messages_still_queued() {
    assert_eq!(outbox_line(&json!({"outboxPending": 0})), None);
    assert_eq!(outbox_line(&json!({})), None);
    assert_eq!(
        outbox_line(&json!({"outboxPending": 2})).as_deref(),
        Some("2 messages queued here, not delivered yet (acpmux send --status)")
    );
}
