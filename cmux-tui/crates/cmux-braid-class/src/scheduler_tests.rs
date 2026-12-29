use super::*;

fn drain(s: &mut Scheduler<&'static str>) -> Vec<(Class, &'static str)> {
    std::iter::from_fn(|| s.pop()).collect()
}

#[test]
fn a_keystroke_goes_ahead_of_queued_bulk_and_state() {
    let mut s = Scheduler::new([1024; 4]);
    assert_eq!(s.offer(Class::Bulk, 0, 100, "chunk1"), Offer::Queued);
    assert_eq!(s.offer(Class::Ordered, 0, 10, "rpc"), Offer::Queued);
    assert_eq!(s.offer(Class::State, 1, 50, "screen"), Offer::Queued);
    assert_eq!(s.offer(Class::Input, 0, 5, "key"), Offer::Queued);
    assert_eq!(
        drain(&mut s),
        [
            (Class::Input, "key"),
            (Class::State, "screen"),
            (Class::Ordered, "rpc"),
            (Class::Bulk, "chunk1"),
        ]
    );
    assert!(s.is_empty());
}

#[test]
fn a_newer_state_replaces_the_queued_one_for_its_stream() {
    let mut s = Scheduler::new([1024; 4]);
    s.offer(Class::State, 1, 50, "screen a v1");
    s.offer(Class::State, 2, 50, "screen b v1");
    assert_eq!(s.offer(Class::State, 1, 70, "screen a v2"), Offer::Replaced("screen a v1"));
    assert_eq!(s.queued_bytes(Class::State), 120);
    assert_eq!(drain(&mut s), [(Class::State, "screen a v2"), (Class::State, "screen b v1")]);
}

#[test]
fn full_classes_follow_their_drop_rule() {
    let mut s = Scheduler::new([10, 10, 10, 10]);
    // Input and ordered refuse the newest; nothing is lost silently.
    assert_eq!(s.offer(Class::Input, 0, 8, "k1"), Offer::Queued);
    assert_eq!(s.offer(Class::Input, 0, 8, "k2"), Offer::Refused("k2"));
    // An empty class takes one item even past its bound, so a big item still moves.
    assert_eq!(s.offer(Class::Ordered, 0, 50, "big"), Offer::Queued);
    // Bulk drops its oldest.
    assert_eq!(s.offer(Class::Bulk, 0, 8, "c1"), Offer::Queued);
    assert_eq!(s.offer(Class::Bulk, 0, 8, "c2"), Offer::DroppedOldest(vec!["c1"]));
    assert_eq!(s.queued_bytes(Class::Bulk), 8);
    // A new stream's state past the bound is refused; its own stream still replaces.
    assert_eq!(s.offer(Class::State, 1, 8, "s1"), Offer::Queued);
    assert_eq!(s.offer(Class::State, 2, 8, "s2"), Offer::Refused("s2"));
    assert_eq!(s.offer(Class::State, 1, 9, "s1b"), Offer::Replaced("s1"));
}

#[test]
fn bulk_drops_as_many_old_items_as_the_new_one_needs() {
    let mut s = Scheduler::new([1024, 1024, 1024, 10]);
    for chunk in ["c1", "c2", "c3", "c4", "c5"] {
        assert_eq!(s.offer(Class::Bulk, 0, 2, chunk), Offer::Queued);
    }
    // 8 more bytes on a full 10: four 2-byte chunks go, so the class stays at its bound.
    assert_eq!(
        s.offer(Class::Bulk, 0, 8, "big"),
        Offer::DroppedOldest(vec!["c1", "c2", "c3", "c4"])
    );
    assert_eq!(s.queued_bytes(Class::Bulk), 10);
    assert_eq!(drain(&mut s), [(Class::Bulk, "c5"), (Class::Bulk, "big")]);
}

#[test]
fn a_bigger_state_replacement_still_goes_in() {
    // Refusing it would leave the stale screen queued; the class may run over by the growth.
    let mut s = Scheduler::new([1024, 10, 1024, 1024]);
    s.offer(Class::State, 1, 5, "a v1");
    s.offer(Class::State, 2, 5, "b v1");
    assert_eq!(s.offer(Class::State, 1, 10, "a v2"), Offer::Replaced("a v1"));
    assert_eq!(s.queued_bytes(Class::State), 15);
    // A new stream is still held to the bound.
    assert_eq!(s.offer(Class::State, 3, 1, "c v1"), Offer::Refused("c v1"));
}

#[test]
fn indexed_state_latest_wins_preserves_fifo_order_and_replaces_in_place() {
    let mut s = Scheduler::new([1024, 100_000, 1024, 1024]);
    // Push 32 distinct streams (crossing STATE_INDEX_THRESHOLD).
    for stream in 0u64..32 {
        assert_eq!(s.offer(Class::State, stream, 100, (stream, 1u32)), Offer::Queued);
    }
    assert_eq!(s.queued_bytes(Class::State), 3200);

    // Replace several streams in-place with different sizes.
    for stream in [0u64, 7, 8, 9, 15, 31] {
        assert_eq!(s.offer(Class::State, stream, 250, (stream, 2)), Offer::Replaced((stream, 1)));
    }
    assert_eq!(s.queued_bytes(Class::State), 3200 + 6 * 150);

    // Pop half, replace remaining, push more, then drain all and check exact FIFO order.
    for stream in 0u64..16 {
        let expected_ver = if matches!(stream, 0 | 7 | 8 | 9 | 15) { 2 } else { 1 };
        assert_eq!(s.pop(), Some((Class::State, (stream, expected_ver))));
    }
    // Stream 0 was popped so offering it again queues at the back rather than replacing.
    assert_eq!(s.offer(Class::State, 0, 50, (0, 3)), Offer::Queued);
    // Stream 20 is still queued so offering it replaces in-place.
    assert_eq!(s.offer(Class::State, 20, 300, (20, 9)), Offer::Replaced((20, 1)));

    let mut remaining = Vec::new();
    while let Some((c, item)) = s.pop() {
        assert_eq!(c, Class::State);
        remaining.push(item);
    }
    assert!(s.is_empty());
    assert_eq!(s.queued_bytes(Class::State), 0);

    let mut expected: Vec<(u64, u32)> = (16u64..32)
        .map(|st| {
            (
                st,
                if st == 31 {
                    2
                } else if st == 20 {
                    9
                } else {
                    1
                },
            )
        })
        .collect();
    expected.push((0, 3));
    assert_eq!(remaining, expected);
}

#[test]
fn offer_handles_usize_max_len_without_overflow() {
    let mut s = Scheduler::new([1024; 4]);
    assert_eq!(s.offer(Class::Ordered, 0, 10, "a"), Offer::Queued);
    assert_eq!(s.offer(Class::Ordered, 0, usize::MAX, "huge"), Offer::Refused("huge"));
    assert_eq!(s.queued_bytes(Class::Ordered), 10);
}

#[test]
fn state_replacement_past_usize_max_keeps_exact_queued_bytes_after_pop() {
    let mut s = Scheduler::new([1024, 2, 1024, 1024]);
    assert_eq!(s.offer(Class::State, 1, 1, "first"), Offer::Queued);
    assert_eq!(s.offer(Class::State, 2, 1, "second"), Offer::Queued);
    assert_eq!(s.offer(Class::State, 1, usize::MAX, "giant"), Offer::Replaced("first"));
    assert_eq!(s.queued_bytes(Class::State), usize::MAX);

    assert_eq!(s.pop(), Some((Class::State, "giant")));
    assert_eq!(s.queued_bytes(Class::State), 1);
    assert_eq!(s.offer(Class::State, 3, 2, "too-big"), Offer::Refused("too-big"));
    assert_eq!(s.pop(), Some((Class::State, "second")));
    assert_eq!(s.queued_bytes(Class::State), 0);
    assert!(s.is_empty());
}
