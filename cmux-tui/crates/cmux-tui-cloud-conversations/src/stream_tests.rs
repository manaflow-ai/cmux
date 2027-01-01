use super::*;

const CONV: &str = "conv_0123456789ABCDEFGHJKMNPQRS";

fn presence(stream: &mut StreamState, frame: Value) -> Vec<Value> {
    stream
        .on_text(&frame.to_string(), 0)
        .into_iter()
        .filter_map(|action| match action {
            StreamAction::Emit(event) => Some(event.wire_json()),
            _ => None,
        })
        .collect()
}

/// `conversation-presence` of this conversation becomes the
/// `cloud-conversation-presence` event (the whole set); another
/// conversation's, a malformed one and an oversized one are dropped; a
/// socket that ends after a non-empty set empties it once.
#[test]
fn the_owners_presence_passes_for_this_conversation_and_empties_when_the_socket_ends() {
    let mut stream =
        StreamState::new(Target::Conversation(CONV.to_string()), SnapshotBackoff::default());
    let frame = |conversation: &str, participants: Value| {
        json!({"t":"conversation-presence","conversation":conversation,
               "participants":participants})
    };
    let one = json!([{"participant":"user_1","viewing":true}]);
    assert!(presence(&mut stream, frame("conv_other", one.clone())).is_empty());
    assert!(presence(&mut stream, frame(CONV, json!({"user_1":true}))).is_empty());
    let unnamed = json!([{"participant":"","viewing":true}]);
    assert!(presence(&mut stream, frame(CONV, unnamed)).is_empty());
    let unbool = json!([{"participant":"user_1","viewing":"yes"}]);
    assert!(presence(&mut stream, frame(CONV, unbool)).is_empty());
    let many: Vec<Value> = (0..=MAX_PRESENCE)
        .map(|n| json!({"participant":format!("user_{n}"),"viewing":true}))
        .collect();
    assert!(presence(&mut stream, frame(CONV, json!(many))).is_empty());
    let long = json!([{"participant":"u".repeat(MAX_PARTICIPANT_ID + 1),"viewing":true}]);
    assert!(presence(&mut stream, frame(CONV, long)).is_empty());
    assert_eq!(stream.presence_ended(), None, "nothing was shown");

    assert_eq!(
        presence(&mut stream, frame(CONV, one.clone())),
        vec![json!({"event":"cloud-conversation-presence","conversation":CONV,
                    "participants":[{"participant":"user_1","viewing":true}]})]
    );
    let ended = stream.presence_ended().map(|event| event.with_account(Some("me")));
    assert_eq!(
        ended.map(|event| event.wire_json()),
        Some(json!({"event":"cloud-conversation-presence","conversation":CONV,
                    "participants":[],"account":"me"}))
    );
    assert_eq!(stream.presence_ended(), None, "emptied once");
    // An empty set from the owner leaves nothing to empty.
    presence(&mut stream, frame(CONV, one));
    presence(&mut stream, frame(CONV, json!([])));
    assert_eq!(stream.presence_ended(), None);
}

/// The snapshot requests and the daemon event names one frame produced.
fn step(stream: &mut StreamState, frame: Value) -> (usize, Vec<String>) {
    let mut requests = 0;
    let mut events = Vec::new();
    for action in stream.on_text(&frame.to_string(), 0) {
        match action {
            StreamAction::Send(text) if text.contains("\"snapshot.request\"") => requests += 1,
            StreamAction::Emit(event) => {
                events.push(event.wire_json()["event"].as_str().unwrap_or_default().to_string());
            }
            _ => {}
        }
    }
    (requests, events)
}

/// An inbox stream past its welcome and first snapshot, at seq 5.
fn inbox_at_5() -> StreamState {
    let mut stream = StreamState::new(Target::Inbox, SnapshotBackoff::default());
    step(&mut stream, json!({"t":"welcome","principal":{"user":"u1"}}));
    let (_, events) = step(&mut stream, json!({"t":"snapshot","stream":"inbox:u1","seq":5}));
    assert_eq!(events, vec!["cloud-inbox-reset"]);
    stream
}

fn inbox_event(seq: u64, op: &str, effects: bool) -> Value {
    let mut frame =
        json!({"t":"event","stream":"inbox:u1","seq":seq,"tx":format!("tx{seq}"),"op":op});
    if effects {
        frame["effects"] = json!({"state":{},"writes":[]});
    }
    frame
}

/// RFD 0246 rule 3: an event of an op this build's catalog does not have
/// (a newer owner's) is skipped and counted, with no snapshot reload, and
/// the events after it keep applying in order.
#[test]
fn an_unknown_event_kind_mid_stream_is_skipped_without_a_reload() {
    let mut stream = inbox_at_5();
    assert_eq!(
        step(&mut stream, inbox_event(6, "inbox.pin", true)),
        (0, vec!["cloud-inbox-changed".into()])
    );
    assert_eq!(step(&mut stream, inbox_event(7, "inbox.from_a_newer_owner", false)), (0, vec![]));
    assert_eq!(
        step(&mut stream, inbox_event(8, "inbox.mute", true)),
        (0, vec!["cloud-inbox-changed".into()])
    );
    assert_eq!(stream.skipped_events(), 1);
    assert!(stream.skipped_kinds().contains("inbox.from_a_newer_owner"));
    assert_eq!(stream.desyncs(), 0);
    // An op the catalog has that does not map is still a desync.
    assert_eq!(step(&mut stream, inbox_event(9, "inbox.pin", false)), (1, vec![]));
    assert_eq!(stream.desyncs(), 1);
}

/// A sequence gap asks for exactly one snapshot however many events
/// follow it; the snapshot that closes it replays the buffered events.
#[test]
fn a_sequence_gap_reloads_exactly_once() {
    let mut stream = inbox_at_5();
    assert_eq!(step(&mut stream, inbox_event(7, "inbox.pin", true)), (1, vec![]));
    assert_eq!(step(&mut stream, inbox_event(8, "inbox.from_a_newer_owner", false)), (0, vec![]));
    assert_eq!(step(&mut stream, inbox_event(9, "inbox.mute", true)), (0, vec![]));
    let (requests, events) = step(&mut stream, json!({"t":"snapshot","stream":"inbox:u1","seq":7}));
    assert_eq!(requests, 0);
    assert_eq!(events, vec!["cloud-inbox-reset", "cloud-inbox-changed"]);
    assert_eq!(stream.skipped_events(), 1);
    assert_eq!(stream.desyncs(), 0, "a gap is not a desync");
}
