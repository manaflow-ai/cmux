//! The per-subscriber mailbox: adjacent `TreeChanged` collapsing and predicate filters.

use super::*;

fn drain(receiver: &MuxEventReceiver) -> Vec<MuxEvent> {
    std::iter::from_fn(|| receiver.try_recv().ok()).collect()
}

fn kinds(events: &[MuxEvent]) -> Vec<&'static str> {
    events
        .iter()
        .map(|event| match event {
            MuxEvent::TreeChanged => "tree",
            MuxEvent::TreeSelectionChanged(_) => "selection",
            MuxEvent::TitleChanged { .. } => "title",
            MuxEvent::Empty => "empty",
            _ => "other",
        })
        .collect()
}

#[test]
fn a_tree_changed_right_behind_an_unread_one_is_dropped() {
    let bus = MuxEventBroadcaster::default();
    let receiver = bus.subscribe();
    for _ in 0..5 {
        bus.emit(MuxEvent::TreeChanged);
    }
    assert_eq!(kinds(&drain(&receiver)), ["tree"]);

    // Once read, the next one is delivered again.
    bus.emit(MuxEvent::TreeChanged);
    assert_eq!(kinds(&drain(&receiver)), ["tree"]);
}

#[test]
fn a_tree_changed_after_another_event_is_kept_in_order() {
    let bus = MuxEventBroadcaster::default();
    let receiver = bus.subscribe();
    bus.emit(MuxEvent::TreeChanged);
    bus.emit(MuxEvent::TreeSelectionChanged(None));
    bus.emit(MuxEvent::TreeChanged);
    // A coalesced event newer than the queued TreeChanged keeps the next one too.
    bus.emit(MuxEvent::terminal_title(7, Arc::from("t")));
    bus.emit(MuxEvent::TreeChanged);
    bus.emit(MuxEvent::TreeChanged);
    assert_eq!(kinds(&drain(&receiver)), ["tree", "selection", "tree", "title", "tree"]);
}

#[test]
fn a_matching_subscriber_gets_only_what_its_predicate_takes() {
    let bus = MuxEventBroadcaster::default();
    let all = bus.subscribe();
    let trees = bus.subscribe_matching(|event| matches!(event, MuxEvent::TreeSelectionChanged(_)));
    bus.emit(MuxEvent::terminal_title(3, Arc::from("busy")));
    bus.emit(MuxEvent::TreeSelectionChanged(None));
    bus.emit(MuxEvent::TreeChanged);
    assert_eq!(kinds(&drain(&trees)), ["selection"]);
    assert_eq!(kinds(&drain(&all)), ["title", "selection", "tree"]);
}

#[test]
fn a_matching_subscriber_never_overflows_on_events_it_does_not_take() {
    let bus = MuxEventBroadcaster::default();
    let trees = bus.subscribe_matching(|event| matches!(event, MuxEvent::TreeChanged));
    for _ in 0..MAX_PENDING_EVENTS + 10 {
        bus.emit(MuxEvent::TreeSelectionChanged(None));
    }
    assert!(!trees.overflowed());
    bus.emit(MuxEvent::TreeChanged);
    assert_eq!(kinds(&drain(&trees)), ["tree"]);
}

#[test]
fn screen_device_identity_does_not_reach_surface_only_clients() {
    let bus = MuxEventBroadcaster::default();
    let all = bus.subscribe();
    let surface = bus.subscribe_surface_session(1, 2, 3, 4);
    bus.emit(MuxEvent::ScreenDeviceChanged(Some("host-device".into())));
    bus.emit(MuxEvent::ScreenDeviceChanged(None));
    assert!(drain(&surface).is_empty());
    let events = drain(&all);
    assert!(
        matches!(&events[..], [MuxEvent::ScreenDeviceChanged(Some(id)), MuxEvent::ScreenDeviceChanged(None)] if id == "host-device")
    );
}

#[test]
fn coalesced_event_refreshed_after_interleaved_event_stays_ordered() {
    let bus = MuxEventBroadcaster::default();
    let receiver = bus.subscribe();
    bus.emit(MuxEvent::terminal_title(7, Arc::from("first")));
    bus.emit(MuxEvent::TreeSelectionChanged(None));
    bus.emit(MuxEvent::terminal_title(7, Arc::from("second")));
    let events = drain(&receiver);
    assert_eq!(kinds(&events), ["selection", "title"]);
    assert!(matches!(&events[1], MuxEvent::TitleChanged { title, .. } if title.as_ref() == "second"));
}

#[test]
fn coalesced_burst_with_interleaved_events_never_starves_sequenced_watermark() {
    let bus = MuxEventBroadcaster::default();
    let receiver = bus.subscribe();
    bus.emit(MuxEvent::Bell(1));
    bus.emit(MuxEvent::TreeSelectionChanged(None));
    let target = receiver.current_sequence();
    let interrupt = crate::stream_interrupt::StreamInterrupt::new();

    // Continuously interleave refreshes of the same coalesced key with non-coalesced events
    // while draining one event at a time. Bounded deferral guarantees the coalesced event pops
    // and advances `drained_through >= target` promptly instead of starving forever.
    let mut reached_target_at = None;
    for step in 0..32usize {
        bus.emit(MuxEvent::Bell(1));
        bus.emit(MuxEvent::Status(format!("burst-{step}")));
        let (drained_through, _event) = receiver.recv_sequenced_until_interrupted(&interrupt).unwrap();
        if drained_through >= target {
            reached_target_at = Some(step);
            break;
        }
    }
    let step = reached_target_at.expect("coalesced + non-coalesced burst starved sequenced watermark");
    assert!(
        step <= usize::from(MAX_COALESCED_DEFERS) + 4,
        "watermark took too many pops ({step}) to pass coalesced origin"
    );
}
