use super::*;

fn fragments(channel: u32, seq: u64, message: &[u8]) -> Vec<Fragment> {
    datagrams(channel, seq, message, Delivery::Latest).iter().map(|d| parse_datagram(d).unwrap()).collect()
}

#[test]
fn datagrams_round_trip_and_fragment() {
    let message: Vec<u8> = (0..3500u32).map(|i| i as u8).collect();
    let parts = datagrams(7, 9, &message, Delivery::Latest);
    assert!(parts.iter().all(|d| d[0] == DATAGRAM_SCREEN));
    assert!(datagrams(7, 9, &message, Delivery::Ordered).iter().all(|d| d[0] == DATAGRAM_CLASS));
    assert_eq!(parts.len(), 3);
    assert!(parts.iter().all(|d| d.len() <= DATAGRAM_HEADER + FRAGMENT));
    let mut sequencer = Sequencer::new(Delivery::Latest);
    let mut out = Vec::new();
    for fragment in fragments(7, 9, &message).into_iter().rev() {
        out.extend(sequencer.fragment(fragment));
    }
    assert_eq!(out, vec![Bytes::from(message)]);
    assert!(parse_datagram(&[DATAGRAM_CLASS, 0, 0]).is_none());
    assert!(parse_datagram(&[1; 10]).is_none());
}

#[test]
fn ordered_takes_the_first_copy_waits_for_gaps_and_drops_duplicates() {
    let mut sequencer = Sequencer::new(Delivery::Ordered);
    // Message 1's datagram arrives before message 0: held.
    assert!(sequencer.fragment(fragments(1, 1, b"b").remove(0)).is_empty());
    // Message 0 from the stream releases both.
    assert_eq!(
        sequencer.stream_chunk(0, true, Bytes::from_static(b"a")),
        vec![Bytes::from_static(b"a"), Bytes::from_static(b"b")]
    );
    // The late copies are dropped.
    assert!(sequencer.stream_chunk(1, true, Bytes::from_static(b"b")).is_empty());
    assert!(sequencer.fragment(fragments(1, 0, b"a").remove(0)).is_empty());
    // A chunked stream message.
    assert!(sequencer.stream_chunk(2, false, Bytes::from_static(b"he")).is_empty());
    assert_eq!(
        sequencer.stream_chunk(2, true, Bytes::from_static(b"llo")),
        vec![Bytes::from_static(b"hello")]
    );
    assert_eq!(sequencer.won_by_datagram, 1);
}

#[test]
fn latest_skips_older_messages() {
    let mut sequencer = Sequencer::new(Delivery::Latest);
    assert_eq!(sequencer.fragment(fragments(1, 3, b"s3").remove(0)), vec![Bytes::from_static(b"s3")]);
    // Older states, from either copy, are dropped.
    assert!(sequencer.stream_chunk(1, true, Bytes::from_static(b"s1")).is_empty());
    assert!(sequencer.stream_chunk(3, true, Bytes::from_static(b"s3")).is_empty());
    assert_eq!(sequencer.stream_chunk(4, true, Bytes::from_static(b"s4")), vec![Bytes::from_static(b"s4")]);
}

#[test]
fn sequenced_payload_round_trips() {
    let payload = sequenced_payload(42, true, b"xyz");
    assert_eq!(parse_sequenced(payload), Some((42, true, Bytes::from_static(b"xyz"))));
    assert_eq!(parse_sequenced(Bytes::from_static(b"short")), None);
}
