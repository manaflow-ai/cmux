use super::*;

#[test]
fn nearest_rank_percentiles() {
    let values: Vec<f64> = (1..=100).map(f64::from).collect();
    assert_eq!(percentile(&values, 50.0), Some(50.0));
    assert_eq!(percentile(&values, 95.0), Some(95.0));
    assert_eq!(percentile(&values, 99.0), Some(99.0));
    assert_eq!(percentile(&values, 100.0), Some(100.0));
    assert_eq!(percentile(&values, 0.0), Some(1.0));
    assert_eq!(percentile(&[7.0], 99.0), Some(7.0));
    assert_eq!(percentile(&[], 50.0), None);
    // Ten values: p95 and p99 are both the largest.
    let ten: Vec<f64> = (1..=10).map(f64::from).collect();
    assert_eq!(percentile(&ten, 50.0), Some(5.0));
    assert_eq!(percentile(&ten, 95.0), Some(10.0));
}

#[test]
fn summary_counts_loss_and_ignores_order() {
    let samples = [Some(3.0), None, Some(1.0), Some(2.0), None];
    let summary = Summary::of(&samples);
    assert_eq!(summary.n, 5);
    assert_eq!(summary.lost, 2);
    assert_eq!(summary.loss_pct, 40.0);
    assert_eq!(summary.min, Some(1.0));
    assert_eq!(summary.p50, Some(2.0));
    assert_eq!(summary.max, Some(3.0));
    assert_eq!(summary.mean, Some(2.0));
}

#[test]
fn summary_of_nothing_or_all_lost() {
    let empty = Summary::of(&[]);
    assert_eq!((empty.n, empty.lost, empty.loss_pct, empty.p50), (0, 0, 0.0, None));
    let lost = Summary::of(&[None, None]);
    assert_eq!((lost.n, lost.lost, lost.loss_pct, lost.p99, lost.mean), (2, 2, 100.0, None, None));
}

#[test]
fn summary_rounds_to_a_tenth() {
    let summary = Summary::of(&[Some(1.234), Some(1.26)]);
    assert_eq!(summary.min, Some(1.2));
    assert_eq!(summary.max, Some(1.3));
}

#[test]
fn rtt_floor_between_known_sites() {
    let dalles = Site::parse("us-west1:45.60,-121.18").unwrap();
    let ashburn = Site::parse("us-east4:39.04,-77.49").unwrap();
    let km = great_circle_km(&dalles, &ashburn);
    assert!((3500.0..3700.0).contains(&km), "{km}");
    // 2 * ~3600 km / ~200 km per ms: about 36 ms.
    let floor = rtt_floor_ms(&dalles, &ashburn);
    assert!((35.0..37.0).contains(&floor), "{floor}");
    assert_eq!(rtt_floor_ms(&dalles, &dalles), 0.0);
}

#[test]
fn site_parse_rejects_bad_input() {
    assert_eq!(Site::parse("x:1,2").unwrap().label, "x");
    assert!(Site::parse("x:91,0").is_none());
    assert!(Site::parse("x:1").is_none());
    assert!(Site::parse("1,2").is_none());
    // A label may hold colons: the coordinates follow the last one.
    assert_eq!(Site::parse("gcp:us-west1:45.6,-121.2").unwrap().label, "gcp:us-west1");
}

#[test]
fn stun_binding_round_trip() {
    let transaction = [7u8; 12];
    let request = stun::binding_request(transaction);
    assert_eq!(&request[..4], &[0, 1, 0, 0]);
    assert_eq!(&request[4..8], &stun::MAGIC.to_be_bytes());

    // A success response: XOR-MAPPED-ADDRESS 203.0.113.5:40000, SOFTWARE "cf".
    let mut body = Vec::new();
    let port = 40000u16 ^ (stun::MAGIC >> 16) as u16;
    let mut ip = [203u8, 0, 113, 5];
    ip.iter_mut().zip(stun::MAGIC.to_be_bytes()).for_each(|(o, k)| *o ^= k);
    body.extend_from_slice(&[0x00, 0x20, 0x00, 0x08, 0x00, 0x01]);
    body.extend_from_slice(&port.to_be_bytes());
    body.extend_from_slice(&ip);
    body.extend_from_slice(&[0x80, 0x22, 0x00, 0x02, b'c', b'f', 0, 0]);
    let mut response = vec![0x01, 0x01];
    response.extend_from_slice(&(body.len() as u16).to_be_bytes());
    response.extend_from_slice(&stun::MAGIC.to_be_bytes());
    response.extend_from_slice(&transaction);
    response.extend_from_slice(&body);

    let parsed = stun::parse_binding_response(&response, transaction).unwrap();
    assert_eq!(parsed.mapped, Some("203.0.113.5:40000".parse().unwrap()));
    assert_eq!(parsed.software.as_deref(), Some("cf"));
    // Another transaction's answer, or a request, is not ours.
    assert!(stun::parse_binding_response(&response, [8u8; 12]).is_none());
    assert!(stun::parse_binding_response(&request, transaction).is_none());
    assert!(stun::parse_binding_response(&response[..10], transaction).is_none());
}

#[test]
fn markdown_rows() {
    let rows = [
        Row {
            name: "wg-relay".into(),
            path: Some("turn".into()),
            setup: Some(Summary::of(&[Some(100.0), Some(120.0)])),
            rtt: Some(Summary::of(&[Some(10.0), Some(12.0), None, Some(11.0)])),
            note: "a|b".into(),
        },
        Row { name: "ice".into(), setup: Some(Summary::of(&[Some(40.0)])), ..Row::default() },
    ];
    let table = markdown(&rows);
    let lines: Vec<&str> = table.lines().collect();
    assert_eq!(lines.len(), 4);
    assert_eq!(lines[2], "| wg-relay | turn | 100.0 | 120.0 | 11.0 | 12.0 | 12.0 | 25.0% | 4 | a/b |");
    assert_eq!(lines[3], "| ice | - | 40.0 | 40.0 | - | - | - | - | 1 |  |");
}
