use super::*;

#[test]
fn the_recorders_feedback_reads_back() {
    let mut recorder = Recorder::new(1);
    // 10..20 sent; 13 and 17 lost; arrivals 1 ms apart from 5 s.
    let mut expected = Vec::new();
    for seq in 10u16..20 {
        let arrival = 5_000_000 + i64::from(seq) * 1_000;
        if seq == 13 || seq == 17 {
            expected.push(PacketResult { seq, arrival_us: None });
        } else {
            recorder.record(42, seq, arrival);
            expected.push(PacketResult { seq, arrival_us: Some(arrival) });
        }
    }
    let packets = recorder.build_feedback_packet();
    assert_eq!(packets.len(), 1);
    let feedback = packets[0].as_any().downcast_ref::<TransportLayerCc>().unwrap();
    assert_eq!(feedback.media_ssrc, 42);
    let got = results(feedback);
    assert_eq!(got.len(), expected.len());
    for (g, e) in got.iter().zip(&expected) {
        assert_eq!(g.seq, e.seq);
        match (g.arrival_us, e.arrival_us) {
            // 250 us resolution.
            (Some(a), Some(b)) => assert!((a - b).abs() < 250, "{a} vs {b}"),
            (None, None) => {}
            other => panic!("seq {}: {other:?}", g.seq),
        }
    }
}
