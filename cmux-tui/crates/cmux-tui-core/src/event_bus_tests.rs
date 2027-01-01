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
            MuxEvent::SurfaceExited(..) => "exited",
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

/// `Empty` drops what a quitting client no longer needs, but keeps what tells a client that
/// stays connected the tree changed: the exit detach of the last workspace announces its close
/// as `TreeChanged` (feedback ssh-last-exit: the Mac kept a dead SSH workspace).
#[test]
fn empty_keeps_the_pending_tree_changed_and_exit_ahead_of_it() {
    let bus = MuxEventBroadcaster::default();
    let receiver = bus.subscribe();
    bus.emit(MuxEvent::terminal_title(7, Arc::from("t")));
    bus.emit(MuxEvent::SurfaceExited(7, None));
    bus.emit(MuxEvent::TreeChanged);
    bus.emit(MuxEvent::TreeSelectionChanged(None));
    bus.emit(MuxEvent::Empty);
    assert_eq!(kinds(&drain(&receiver)), ["exited", "tree", "empty"]);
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
