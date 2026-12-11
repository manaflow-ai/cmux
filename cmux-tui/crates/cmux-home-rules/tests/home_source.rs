//! Parity with the Swift Home sources (`DaemonHomeSource`, `HomeInboxSource`, `HomeSidebarSource`,
//! `HomeSidebarLaunchCache`) for the `home_source` ops.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("home_source.{name}"), &request)
        .unwrap_or_else(|err| panic!("home_source.{name}: {err:?}"))
}

#[test]
fn a_connection_change_starts_the_replay_over() {
    let reply = op("replayKeep", json!({"kept": ["connection", "inbox"], "event": "connection"}));
    assert_eq!(reply, json!({"keep": [], "append": true}));
}

#[test]
fn an_inbox_replaces_the_older_inbox_and_keeps_the_connection() {
    let reply = op("replayKeep", json!({"kept": ["connection", "inbox"], "event": "inbox"}));
    assert_eq!(reply, json!({"keep": [0], "append": true}));
    let first = op("replayKeep", json!({"kept": [], "event": "inbox"}));
    assert_eq!(first, json!({"keep": [], "append": true}));
}

#[test]
fn other_events_are_not_replayed() {
    let reply = op("replayKeep", json!({"kept": ["connection", "inbox"], "event": "message"}));
    assert_eq!(reply, json!({"keep": [0, 1], "append": false}));
}

#[test]
fn a_subscriber_before_any_event_sees_connecting() {
    assert_eq!(op("replayFirst", json!({"kept": 0})), json!({"connecting": true}));
    assert_eq!(op("replayFirst", json!({"kept": 2})), json!({"connecting": false}));
}

#[test]
fn reads_coalesce_into_one_more_read() {
    let idle = json!({"running": false, "again": false});
    let first = op("readQueue", json!({"state": idle, "event": "request"}));
    assert_eq!(
        first,
        json!({"state": {"running": true, "again": false}, "start": true, "again": false})
    );

    let during = op("readQueue", json!({"state": first["state"], "event": "request"}));
    assert_eq!(
        during,
        json!({"state": {"running": true, "again": true}, "start": false, "again": false})
    );
    let twice = op("readQueue", json!({"state": during["state"], "event": "request"}));
    assert_eq!(twice["state"], during["state"]);

    let done = op("readQueue", json!({"state": twice["state"], "event": {"finished": {}}}));
    assert_eq!(
        done,
        json!({"state": {"running": true, "again": false}, "start": false, "again": true})
    );

    let last =
        op("readQueue", json!({"state": done["state"], "event": {"finished": {"stale": false}}}));
    assert_eq!(
        last,
        json!({"state": {"running": false, "again": false}, "start": false, "again": false})
    );
}

#[test]
fn a_stale_read_reads_again() {
    let running = json!({"running": true, "again": false});
    let reply = op("readQueue", json!({"state": running, "event": {"finished": {"stale": true}}}));
    assert_eq!(reply["again"], json!(true));
    assert_eq!(reply["state"], json!({"running": true, "again": false}));
}

#[test]
fn stopping_clears_the_queue() {
    let busy = json!({"running": true, "again": true});
    let reply = op("readQueue", json!({"state": busy, "event": "stopped"}));
    assert_eq!(
        reply,
        json!({"state": {"running": false, "again": false}, "start": false, "again": false})
    );
}

#[test]
fn submit_routes() {
    assert_eq!(op("submitRoute", json!({"kind": "setTyping"})), json!({"route": "typing"}));
    assert_eq!(
        op("submitRoute", json!({"kind": "createGroup", "invites": 0})),
        json!({"route": "channel"})
    );
    assert_eq!(
        op("submitRoute", json!({"kind": "createGroup", "invites": 2})),
        json!({"route": "refuse", "reason": "unsupported_on_local_owner"})
    );
    assert_eq!(op("submitRoute", json!({"kind": "sendMessage"})), json!({"route": "op"}));
}

#[test]
fn a_new_send_moves_the_cursor_on_an_old_daemon_only() {
    let base = json!({"send": true, "seq": 7, "replayed": false, "threads": false});
    assert_eq!(op("readThrough", base.clone()), json!({"seq": 7}));
    let mut replayed = base.clone();
    replayed["replayed"] = json!(true);
    assert_eq!(op("readThrough", replayed), json!({"seq": null}));
    let mut threads = base.clone();
    threads["threads"] = json!(true);
    assert_eq!(op("readThrough", threads), json!({"seq": null}));
    let mut other = base;
    other["send"] = json!(false);
    assert_eq!(op("readThrough", other), json!({"seq": null}));
    assert_eq!(op("readThrough", json!({"send": true})), json!({"seq": null}));
}

#[test]
fn inbox_rev_is_the_newest() {
    assert_eq!(op("inboxRev", json!({"revs": [3, 9, 4]})), json!({"rev": 9}));
    assert_eq!(op("inboxRev", json!({"revs": []})), json!({"rev": 0}));
}

#[test]
fn link_url() {
    assert_eq!(
        op("linkUrl", json!({"conversation": "c1", "message": "m2"})),
        json!({"url": "cmux://conversation/c1/message/m2"})
    );
}

#[test]
fn deleted_rows_stay_hidden_until_a_newer_message() {
    let rows = json!([
        {"id": "a", "lastSeq": 5},
        {"id": "b", "lastSeq": 9},
        {"id": "c", "lastSeq": 1},
        {"id": "d", "lastSeq": 4}
    ]);
    let hidden = json!({"a": 5, "b": 8, "d": 6});
    assert_eq!(
        op("hiddenRows", json!({"rows": rows, "hidden": hidden})),
        json!({"hidden": ["a", "d"]})
    );
    assert_eq!(op("hiddenRows", json!({"rows": rows, "hidden": {}})), json!({"hidden": []}));
}

#[test]
fn undo_and_show_hidden() {
    let hidden = json!({"a": 5, "b": 8});
    assert_eq!(
        op("unhide", json!({"id": "a", "hidden": hidden})),
        json!({"hidden": {"b": 8}, "removed": 1})
    );
    assert_eq!(
        op("unhide", json!({"id": "z", "hidden": hidden})),
        json!({"hidden": {"a": 5, "b": 8}, "removed": 0})
    );
    assert_eq!(op("unhide", json!({"hidden": hidden})), json!({"hidden": {}, "removed": 2}));
}

#[test]
fn only_cloud_reads_wait_the_network_timeout() {
    assert_eq!(
        op("inboxReadTimeout", json!({"owners": ["local"]})),
        json!({"networkTimeout": false})
    );
    assert_eq!(
        op("inboxReadTimeout", json!({"owners": ["local", "cloud"]})),
        json!({"networkTimeout": true})
    );
    assert_eq!(op("inboxReadTimeout", json!({})), json!({"networkTimeout": false}));
}

/// `HomeConversationSession` sends its buffered events as stubs (`{rev, change: {kind}, index}`)
/// and finds each real event by the `index` the step echoes back.
#[test]
fn session_step_echoes_buffered_stubs_with_their_index() {
    let stub =
        |rev: u64, index: u64| json!({"rev": rev, "change": {"kind": "message"}, "index": index});
    let state = json!({"loading": true, "buffered": [stub(4, 0), stub(6, 1)], "typing": []});
    let reply = call(
        "mapping.sessionStep",
        &json!({"state": state, "event": {"kind": "loaded", "rev": 5}}),
    )
    .unwrap_or_else(|err| panic!("mapping.sessionStep: {err:?}"));
    assert_eq!(
        reply["effects"],
        json!([
            {"kind": "adoptSnapshot"},
            {"kind": "applyToMirror", "event": stub(6, 1)},
            {"kind": "settle"},
            {"kind": "appended", "event": stub(6, 1)},
            {"kind": "settle"},
            {"kind": "reset"},
            {"kind": "resend"}
        ])
    );
    assert_eq!(reply["state"]["buffered"], json!([]));
    assert_eq!(reply["state"]["mirrorRev"], json!(6));
}

#[test]
fn session_step_buffers_a_stub_while_loading() {
    let event = json!({"rev": 2, "change": {"kind": "other"}, "index": 0});
    let reply = call(
        "mapping.sessionStep",
        &json!({"state": {"loading": true}, "event": {"kind": "event", "event": event}}),
    )
    .unwrap_or_else(|err| panic!("mapping.sessionStep: {err:?}"));
    assert_eq!(reply["state"]["buffered"], json!([event]));
    assert_eq!(reply["effects"], json!([]));
    assert_eq!(reply["accepted"], json!(true));
}
