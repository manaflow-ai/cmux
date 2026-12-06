use super::{
    MAX_EVENT_PAGES, SETTLE_WAIT, Transcript, Waiting, delivery_failed, load, sender_name_of,
    settle_queued, shown_in_workspace, turn_failure, waiting_in_chat,
};
use serde_json::{Map, Value, json};
use std::time::Duration;

fn update(seq: u64, update: Value) -> Value {
    json!({"seq": seq, "dir": "in", "kind": "session/update",
        "msg": {"method": "session/update", "params": {"update": update}}})
}

fn mux(seq: u64, kind: &str, msg: Value) -> Value {
    json!({"seq": seq, "dir": "mux", "kind": kind, "msg": msg})
}

fn transcript(events: &[Value]) -> Transcript {
    let mut transcript = Transcript::default();
    for event in events {
        transcript.apply(event);
    }
    transcript
}

/// An event source serving `events` one page of `per_page` at a time,
/// then, when `live`, one new answer chunk per request forever (a chat
/// still writing its turn); `loads` counts the requests.
fn source(
    events: Vec<Value>,
    per_page: usize,
    live: bool,
    loads: &mut usize,
) -> impl FnMut(u64) -> Result<Value, String> + '_ {
    move |cursor| {
        *loads += 1;
        let rest: Vec<Value> =
            events.iter().filter(|event| event["seq"].as_u64() > Some(cursor)).cloned().collect();
        if rest.is_empty() && live {
            let chunk = update(
                cursor + 1,
                json!({"sessionUpdate": "agent_message_chunk", "content": {"text": "."}}),
            );
            return Ok(json!({"events": [chunk], "hasMore": true}));
        }
        let page: Vec<Value> = rest.iter().take(per_page).cloned().collect();
        Ok(json!({"events": page, "hasMore": live || rest.len() > per_page}))
    }
}

fn running_tool(seq: u64, id: &str) -> Value {
    update(
        seq,
        json!({"sessionUpdate": "tool_call", "toolCallId": id, "kind": "execute", "status": "in_progress"}),
    )
}

fn chunk(seq: u64) -> Value {
    update(seq, json!({"sessionUpdate": "agent_message_chunk", "content": {"text": "."}}))
}

#[test]
fn a_read_of_a_live_turn_with_a_running_tool_stops_at_the_newest_event() {
    // The tool holds `next_after`, and its turn is still being written:
    // no turn end settles it yet, so the read stops where acpmux says
    // the log ends and holds `next_after` at the item before the tool.
    let mut events = vec![mux(1, "user_message", json!({"text": "run it"})), running_tool(2, "t1")];
    events.extend((3..=9).map(chunk));
    let mut loads = 0;
    let (transcript, more, cursor) = load(0, 2, source(events, 3, false, &mut loads)).unwrap();
    assert_eq!(loads, 3);
    assert!(!more);
    let page = transcript.page("c", 0, 2, more, cursor);
    assert_eq!(page["items"][1]["partial"], true, "{page}");
    assert_eq!(page["next_after"], 1, "{page}");
    assert_eq!(page["has_more"], true);
}

#[test]
fn a_tool_whose_turn_ends_pages_past_a_full_read_still_settles_in_it() {
    // A harness that never finishes a tool call leaves its turn end to
    // settle it. Were the read to stop a few pages after it is full, a
    // turn end further on would never be read: every read restarts at
    // `after`, so `next_after` would stay at the tool for good.
    let mut events = vec![mux(1, "user_message", json!({"text": "run it"})), running_tool(2, "t1")];
    events.extend((3..=12).map(chunk));
    events.push(mux(13, "turn_result", json!({"status": "cancelled"})));
    let mut loads = 0;
    let (transcript, more, cursor) = load(0, 2, source(events, 3, false, &mut loads)).unwrap();
    assert_eq!(loads, 5);
    assert!(loads < MAX_EVENT_PAGES);
    let page = transcript.page("c", 0, 2, more, cursor);
    assert_eq!(page["items"][1]["partial"], Value::Null, "{page}");
    assert_eq!(page["next_after"], 2, "{page}");
    assert_eq!(page["has_more"], true);
}

#[test]
fn a_running_tool_past_the_items_a_read_returns_does_not_extend_it() {
    let events = vec![
        mux(1, "user_message", json!({"text": "one"})),
        mux(2, "user_message", json!({"text": "two"})),
        running_tool(3, "t1"),
    ];
    let mut loads = 0;
    let (transcript, more, cursor) = load(0, 1, source(events, 3, true, &mut loads)).unwrap();
    assert_eq!(loads, 1);
    let page = transcript.page("c", 0, 1, more, cursor);
    assert_eq!(page["next_after"], 1, "{page}");
    assert_eq!(page["has_more"], true);
}

#[test]
fn a_read_loads_on_to_the_turn_end_that_settles_a_tool_it_returns() {
    let events = vec![
        mux(1, "user_message", json!({"text": "run it"})),
        running_tool(2, "t1"),
        update(3, json!({"sessionUpdate": "agent_message_chunk", "content": {"text": "a"}})),
        update(4, json!({"sessionUpdate": "agent_message_chunk", "content": {"text": "b"}})),
        mux(5, "turn_result", json!({"status": "cancelled"})),
    ];
    let mut loads = 0;
    let (transcript, more, cursor) = load(0, 2, source(events, 3, false, &mut loads)).unwrap();
    assert_eq!(loads, 2);
    let page = transcript.page("c", 0, 2, more, cursor);
    assert_eq!(page["items"][1]["partial"], Value::Null, "{page}");
    assert_eq!(page["next_after"], 2, "{page}");
    assert_eq!(page["has_more"], true);
}

#[test]
fn a_tool_call_left_running_by_an_ended_turn_does_not_hold_the_read() {
    let mut events = vec![
        mux(1, "user_message", json!({"text": "run it"})),
        update(
            2,
            json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "execute", "status": "in_progress"}),
        ),
        mux(3, "turn_result", json!({"status": "cancelled"})),
    ];
    for seq in 4..10 {
        events.push(mux(seq, "user_message", json!({"text": format!("prompt {seq}")})));
    }
    let transcript = transcript(&events);
    let page = transcript.page("c", 1, 2, false, 9);
    assert_eq!(page["items"][0]["role"], "tool");
    assert_eq!(page["items"][0]["partial"], Value::Null);
    assert_eq!(page["next_after"], 3, "{page}");
    assert_eq!(page["has_more"], true);
}

#[test]
fn a_tool_call_in_a_running_turn_still_holds_the_read() {
    let events = vec![
        update(
            2,
            json!({"sessionUpdate": "tool_call", "toolCallId": "t1", "kind": "execute", "status": "in_progress"}),
        ),
        update(
            3,
            json!({"sessionUpdate": "agent_message_chunk", "content": {"text": "still going"}}),
        ),
        update(
            4,
            json!({"sessionUpdate": "tool_call", "toolCallId": "t2", "kind": "read", "status": "completed"}),
        ),
    ];
    let page = transcript(&events).page("c", 1, 10, false, 4);
    assert_eq!(page["items"][0]["partial"], true);
    assert_eq!(page["next_after"], 1, "{page}");
}

#[test]
fn only_agent_message_provenance_marks_a_prompt_as_another_agents() {
    let events = vec![
        mux(
            1,
            "user_message",
            json!({"text": "hi", "_meta": {"provenance": {"kind": "agent_message", "from": "chat-a", "fromName": "A", "msgId": "m1"}}}),
        ),
        mux(
            2,
            "user_message",
            json!({"text": "resume", "_meta": {"provenance": {"kind": "auto_resume", "promptId": "p", "attempt": 1, "turnId": "t"}}}),
        ),
        mux(
            3,
            "user_message",
            json!({"text": "result", "_meta": {"provenance": {"kind": "offer_result", "offerId": "o", "childSessionId": "c2", "title": "x"}}}),
        ),
    ];
    let page = transcript(&events).page("c", 0, 10, false, 3);
    let items = page["items"].as_array().unwrap();
    assert_eq!(items[0]["origin"], "agent_message");
    assert_eq!(items[0]["from"], "chat-a");
    assert_eq!(items[0]["from_name"], "A");
    assert_eq!(items[0]["message_id"], "m1");
    for item in &items[1..] {
        assert_eq!(item["origin"], Value::Null, "{item}");
        assert_eq!(item["from"], Value::Null, "{item}");
    }
}

#[test]
fn a_turn_of_agent_messages_names_its_senders() {
    let events = vec![mux(
        1,
        "user_message",
        json!({"text": "2 messages", "_meta": {"provenance": {"kind": "agent_digest", "messages": [{"promptId": "p1", "from": "lane-a"}, {"promptId": "p2", "from": "lane-b"}]}}}),
    )];
    let page = transcript(&events).page("c", 0, 10, false, 1);
    let item = &page["items"][0];
    assert_eq!(item["origin"], "agent_digest", "{item}");
    assert_eq!(item["senders"], json!(["lane-a", "lane-b"]), "{item}");
}

#[test]
fn a_read_masks_a_secret_split_across_chunks_and_holds_back_a_half_written_one() {
    let key = format!("AKIA{}", "Q7ZJ4XK2MD5P3WRT");
    let (head, tail) = key.split_at(9);
    let chunk = |seq, text: &str| {
        update(seq, json!({"sessionUpdate": "agent_message_chunk", "content": {"text": text}}))
    };
    let mut events = vec![
        mux(
            1,
            "user_message",
            json!({"text": format!("use {key} now"),
            "_meta": {"provenance": {"kind": "agent_message", "from": "c1",
                                     "fromName": format!("bot {key}"), "msgId": "m1"}}}),
        ),
        chunk(2, &format!("set {head}")),
    ];
    // Still being written: the half of the key is not shown.
    let page = transcript(&events).page("c", 0, 10, false, 2);
    assert_eq!(page["items"][1]["partial"], true, "{page}");
    assert_eq!(page["items"][1]["text"], "set", "{page}");
    events.push(chunk(3, &format!("{tail} done")));
    events.push(mux(4, "turn_result", json!({"status": "completed"})));
    let page = transcript(&events).page("c", 0, 10, false, 4);
    assert!(!page.to_string().contains(head), "{page}");
    assert_eq!(page["items"][0]["text"], "use [AWS access key] now", "{page}");
    assert_eq!(page["items"][0]["from_name"], "bot [AWS access key]", "{page}");
    assert_eq!(page["items"][1]["text"], "set [AWS access key] done", "{page}");
}

/// manaflow-ai/cmux#51004: a Chief turn's send names the Chief (its `mux.label`), never its
/// session name (`optchat-<home>-<n>`); any other chat names itself; a name is one line of at
/// most 64 characters, and a chat with no shown name names none.
#[test]
fn a_chat_send_names_the_chief_or_the_sending_chat() {
    let chief = json!({"name": "optchat-b902d10e-10474",
                       "tags": {"mux.label": "Chief", "cmux.chief.participant": "agent_mux"}});
    assert_eq!(sender_name_of(&chief).as_deref(), Some("Chief"));
    let lane = json!({"name": "45953: Cloud first-token speed", "tags": {}});
    assert_eq!(sender_name_of(&lane).as_deref(), Some("45953: Cloud first-token speed"));
    let messy = json!({"name": "x", "tags": {"mux.label": "  Night\nshift\u{200B}  Chief "}});
    assert_eq!(sender_name_of(&messy).as_deref(), Some("Night shift Chief"));
    let long = json!({"name": "n".repeat(100)});
    assert_eq!(sender_name_of(&long).map(|name| name.chars().count()), Some(64));
    assert_eq!(sender_name_of(&json!({"name": "  ", "tags": {"mux.label": ""}})), None);
    assert_eq!(sender_name_of(&json!({})), None);
}

/// `cmux chat --wait`'s reads after its wait (the wait, the turn's start, the turn) reach acpmux
/// on one connection: before, each built a runtime and dialed again, hello and all.
#[cfg(unix)]
#[test]
fn reads_of_one_acpmux_share_one_connection() {
    use std::io::{BufRead as _, BufReader, Write as _};
    use std::os::unix::net::UnixListener;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("acpmux.sock");
    let listener = UnixListener::bind(&path).unwrap();
    let accepted = Arc::new(AtomicUsize::new(0));
    let requests = Arc::new(AtomicUsize::new(0));
    {
        let (accepted, requests) = (accepted.clone(), requests.clone());
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                accepted.fetch_add(1, Ordering::SeqCst);
                let requests = requests.clone();
                std::thread::spawn(move || {
                    let mut writer = stream.try_clone().unwrap();
                    for line in BufReader::new(stream).lines() {
                        let Ok(line) = line else { return };
                        let request: Value = serde_json::from_str(&line).unwrap();
                        requests.fetch_add(1, Ordering::SeqCst);
                        let result = match request["method"].as_str() {
                            Some("_acpmux/wait") => json!({"sessions": [{"status": "ready"}],
                                "resolved": [{"status": "ready"}], "timedOut": false}),
                            Some("_acpmux/events") => json!({"events": [], "hasMore": false}),
                            _ => json!({}),
                        };
                        let answer =
                            json!({"jsonrpc": "2.0", "id": request["id"], "result": result});
                        writeln!(writer, "{answer}").unwrap();
                    }
                });
            }
        });
    }
    let socket = Some(path.as_path());
    let waited = super::acp::wait_turn("chat", Duration::from_secs(5), socket).unwrap();
    assert_eq!(waited["timedOut"], false);
    super::acp::events_before("chat", u64::MAX, 1000, socket).unwrap();
    super::acp::events("chat", 0, 100, socket).unwrap();
    super::acp::events("chat", 1, 100, socket).unwrap();
    assert_eq!(accepted.load(Ordering::SeqCst), 1, "one connection for every read");
    // The hello, then one request per read.
    assert_eq!(requests.load(Ordering::SeqCst), 5);
}

/// A NIGHTLY, 2026-11-25: a failed turn read back as `turn_end status:failed text:""`. Its turn end
/// now carries what acpmux recorded: the error (stderr tail included), code and recovery.
#[test]
fn a_failed_turn_end_carries_its_cause() {
    let events = vec![
        mux(1, "user_message", json!({"text": "go"})),
        mux(
            2,
            "turn_result",
            json!({"status": "failed", "error": "agent exited (code 1)\nstderr: boom",
                   "code": -32603, "errorKind": "agent_exit", "recovery": "send again to restart it"}),
        ),
    ];
    let page = transcript(&events).page("c", 0, 10, false, 2);
    let end = &page["items"][1];
    assert_eq!(end["role"], "turn_end", "{page}");
    assert_eq!(end["status"], "failed", "{page}");
    assert_eq!(end["error"], "agent exited (code 1)\nstderr: boom", "{page}");
    assert_eq!(end["code"], -32603, "{page}");
    assert_eq!(end["error_kind"], "agent_exit", "{page}");
    assert_eq!(end["recovery"], "send again to restart it", "{page}");

    // A completed turn carries none of it.
    let page = transcript(&[mux(1, "turn_result", json!({"status": "completed"}))])
        .page("c", 0, 10, false, 1);
    assert!(page["items"][0].get("error").is_none(), "{page}");
}

/// A turn refused before its agent starts (acpmux `fail_unstarted_turn`: a `turn_error` such as
/// -32000, then a failed `turn_result` with turnSeq 0) still reads back as a failed turn end that
/// carries the error, so `chat send --wait` ends on it instead of waiting for a start.
#[test]
fn a_turn_refused_before_its_agent_starts_ends_failed_with_its_error() {
    let refused = "the agent could not start: its sandbox refused the folder";
    let events = vec![
        mux(1, "user_message", json!({"text": "go"})),
        mux(2, "turn_error", json!({"error": refused, "code": -32000, "turnSeq": 0})),
        mux(
            3,
            "turn_result",
            json!({"status": "failed", "errorText": refused, "code": -32000, "turnSeq": 0,
                   "agentStarted": false}),
        ),
    ];
    let page = transcript(&events).page("c", 0, 10, false, 3);
    let items = page["items"].as_array().unwrap();
    let end = items.last().unwrap();
    assert_eq!(end["role"], "turn_end", "{page}");
    assert_eq!(end["status"], "failed", "{page}");
    assert_eq!(end["error"], refused, "{page}");
    assert_eq!(end["code"], -32000, "{page}");
    assert_eq!(items.iter().filter(|i| i["role"] == "turn_end").count(), 1, "{page}");
}

#[test]
fn a_turn_failure_prefers_error_text_reads_objects_masks_and_caps() {
    let failure = turn_failure(&json!({"errorText": "  shown  ", "error": "raw"}));
    assert_eq!(failure["error"], "shown");
    let failure = turn_failure(&json!({"error": {"message": "from an object", "code": 7}}));
    assert_eq!(failure["error"], "from an object");
    let failure = turn_failure(&json!({"error": "", "errorText": "   "}));
    assert!(failure.get("error").is_none(), "blank is no error: {failure:?}");
    let key = format!("AKIA{}", "Q7ZJ4XK2MD5P3WRT");
    let failure = turn_failure(&json!({"error": format!("bad key {key}"), "recovery": key}));
    assert_eq!(failure["error"], "bad key [AWS access key]");
    assert_eq!(failure["recovery"], "[AWS access key]");
    let long = "é".repeat(5000);
    let failure = turn_failure(&json!({"error": long}));
    let error = failure["error"].as_str().unwrap();
    assert!(error.ends_with('…') && error.len() <= 4096 + '…'.len_utf8(), "{}", error.len());
    let failure = turn_failure(&json!({"stalledMs": 325000, "detail": "stalled"}));
    assert_eq!(failure["stalled_ms"], 325000);
    assert_eq!(failure["detail"], "stalled");
    assert!(turn_failure(&json!({"status": "completed"})).is_empty());
}

fn reported(waiting: Waiting) -> Map<String, Value> {
    match waiting {
        Waiting::Reported(out) => out,
        Waiting::Settles(step) => panic!("expected a report, it settles in {step:?}"),
    }
}

/// A NIGHTLY, 2026-11-25: a `chat send` while the agent was still starting answered `delivered`,
/// then the first turn failed, paused the queue, and the message never ran. A prompt still in
/// acpmux's queue answers `queued`, with what it waits for.
#[test]
fn a_send_still_in_the_queue_says_what_it_waits_for() {
    let entry = json!({"promptId": "m1"});
    let wait = SETTLE_WAIT;
    let info = json!({"queued": 1, "queuePaused": false, "starting": true, "turn": null});
    let waiting = reported(waiting_in_chat(&info, &entry, wait));
    assert_eq!(waiting["state"], "queued");
    assert_eq!(waiting["waits_for"], "agent_start");
    assert_eq!(waiting["queued"], 1);

    let paused = json!({"queued": 2, "queuePaused": true, "starting": false, "turn": null});
    let waiting = reported(waiting_in_chat(&paused, &entry, wait));
    assert_eq!(waiting["waits_for"], "resume");
    assert!(waiting["reason"].as_str().unwrap().contains("paused"), "{waiting:?}");

    let busy = json!({"queued": 1, "queuePaused": false, "starting": false, "turn": {"id": "t"}});
    assert_eq!(reported(waiting_in_chat(&busy, &entry, wait))["waits_for"], "turn_end");

    let owner = json!({"promptId": "m1", "awaitingOwner": true});
    assert_eq!(
        reported(waiting_in_chat(&json!({"queued": 1}), &owner, wait))["waits_for"],
        "owner"
    );
}

/// Chief, 2026-12-04 (chats 01a243c6, 01a24383, 01a24399): `chat continue` to an idle chat
/// answered `queued` "behind earlier prompts" because acpmux held the agent message in the
/// chat's 2 s gather window; the turn then ran and ended, `state` read `queued: 0, running:
/// false`, and the sender took the message for lost. A send waits the window out and answers
/// `delivered` once the prompt went in.
#[test]
fn a_send_to_an_idle_chat_waits_out_its_gather_window_and_is_delivered() {
    let idle = json!({"queued": 1, "queuePaused": false, "starting": false, "turn": null});
    let mut looks = 0;
    let mut slept = Duration::ZERO;
    let settled = settle_queued(
        || {
            looks += 1;
            // Held for the window on the first look, gone (its turn started) on the next.
            Ok(match looks {
                1 => (Some(json!({"promptId": "m1", "gatherMs": 1800})), idle.clone()),
                _ => (None, Value::Null),
            })
        },
        |step| slept += step,
        SETTLE_WAIT,
    );
    assert!(settled.is_none(), "it went in: delivered stands, got {settled:?}");
    assert_eq!(looks, 2);
    assert!(slept >= Duration::from_millis(1800) && slept < SETTLE_WAIT, "{slept:?}");

    // An acpmux that does not say `gatherMs`: the send still waits, a poll at a time.
    let mut looks = 0;
    let settled = settle_queued(
        || {
            looks += 1;
            Ok(if looks < 5 {
                (Some(json!({"promptId": "m1"})), idle.clone())
            } else {
                (None, Value::Null)
            })
        },
        |_| {},
        SETTLE_WAIT,
    );
    assert!(settled.is_none(), "{settled:?}");
}

/// A gather window longer than the send's wait (a cold chat's batch) is reported, with when the
/// turn starts, never as a wait behind other prompts.
#[test]
fn a_long_gather_window_is_reported_with_when_the_turn_starts() {
    let idle = json!({"queued": 1, "turn": null});
    let settled = settle_queued(
        || Ok((Some(json!({"promptId": "m1", "gatherMs": 90_000})), idle.clone())),
        |_| panic!("nothing to wait for"),
        SETTLE_WAIT,
    )
    .unwrap();
    assert_eq!(settled["state"], "queued");
    assert_eq!(settled["waits_for"], "gather");
    assert_eq!(settled["starts_in_ms"], 90_000);
}

/// An idle chat that still holds the prompt once the wait ran out, with no turn, start, pause,
/// approval or gather window to explain it, is stalled: the receipt fails loudly
/// (`delivery_failed`) instead of answering a `queued` no turn takes.
#[test]
fn a_prompt_an_idle_chat_never_starts_fails_loudly() {
    let idle = json!({"queued": 1, "queuePaused": false, "starting": false, "turn": null});
    let mut slept = Duration::ZERO;
    let settled = settle_queued(
        || Ok((Some(json!({"promptId": "m1"})), idle.clone())),
        |step| slept += step,
        SETTLE_WAIT,
    )
    .unwrap();
    assert_eq!(settled["state"], "stalled");
    assert_eq!(settled["waits_for"], "nothing");
    assert!(slept >= SETTLE_WAIT, "it waited the whole settle first: {slept:?}");
    let receipt = json!({"action": "chat.send", "result": Value::Object(settled)});
    assert!(delivery_failed(&receipt), "a stalled send is an error");
}

/// A chat brought back from a Cloud machine runs with no workspace in its env (the move clears
/// it); the app's tab for it in a workspace of this session puts it in scope (probe
/// cloud-session-move-to-local-production, chat.out_of_scope). A tab in another session's
/// workspace, or a tab of another chat, does not.
#[test]
fn a_chat_a_tab_of_this_session_shows_is_in_scope() {
    let chat = "01a218d8-3400-74e8-bd76-510a00992eb2";
    let other = "01a218d8-1111-7000-8000-000000000000";
    let snapshot = json!({"workspaces": [{"id": "ws_ours", "extra": {"key": "k1"}}]});
    let topology = json!({"workspaces": [
        {"id": "ws_ours", "panes": [{"tabs": [
            {"id": "tab-moved", "kind": "conversation", "agent_session": format!("acp:{chat}")},
        ]}]},
        {"id": "ws_theirs", "panes": [{"tabs": [
            {"id": "tab-elsewhere", "kind": "conversation", "agent_session": other},
        ]}]},
    ]});
    assert!(shown_in_workspace(&snapshot, &topology, chat));
    assert!(!shown_in_workspace(&snapshot, &topology, other));
    assert!(!shown_in_workspace(&json!({"workspaces": []}), &topology, chat));
    assert!(!shown_in_workspace(&snapshot, &json!({}), chat));
}

/// The live shapes: the daemon names its workspace by its own id with the app's key in
/// `extra.key` (a dashed UUID); the app names it `ws_<hex>` with that key in `key`.
#[test]
fn a_tab_matches_this_session_by_workspace_key_not_by_id() {
    let chat = "01a2290c-e0e1-76a4-9c32-2b633f390da4";
    let snapshot = json!({"workspaces": [{
        "id": "ws_9f00aa11bb22cc33dd44ee55ff660077",
        "extra": {"key": "3F2A6B10-8C1D-4E5F-9A0B-1C2D3E4F5A6B"},
    }]});
    let tab = json!({"panes": [{"tabs": [{"kind": "conversation", "agent_session": format!("acp:{chat}")}]}]});
    let mut ours = tab.clone();
    ours["id"] = json!("ws_3f2a6b108c1d4e5f9a0b1c2d3e4f5a6b");
    ours["key"] = json!("3F2A6B10-8C1D-4E5F-9A0B-1C2D3E4F5A6B");
    assert!(shown_in_workspace(&snapshot, &json!({"workspaces": [ours]}), chat));
    let mut theirs = tab;
    theirs["id"] = json!("ws_00000000000040008000000000000001");
    theirs["key"] = json!("00000000-0000-4000-8000-000000000001");
    assert!(!shown_in_workspace(&snapshot, &json!({"workspaces": [theirs]}), chat));
}
