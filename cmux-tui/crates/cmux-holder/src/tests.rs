use super::*;

#[test]
fn the_version_line_names_the_wire_range_and_parses_back() {
    assert_eq!(version_line(), format!("cmux-holder wire 1-{}", wire::VERSION));
    assert_eq!(parse_version_line(&version_line()), Some((1, wire::VERSION)));
    assert_eq!(parse_version_line("cmux-holder wire 2-3\n"), Some((2, 3)));
    assert_eq!(parse_version_line("cmux-tui-host 1.2.3"), None);
    assert_eq!(parse_version_line("cmux-holder wire 4-3"), None);
}

#[test]
fn a_holder_ends_terminals_no_daemon_linked_for_ten_minutes() {
    assert_eq!(orphan_grace_from(None), ABANDONED_GRACE);
    assert_eq!(orphan_grace_from(Some("0")), ABANDONED_GRACE);
    assert_eq!(orphan_grace_from(Some("600000")), std::time::Duration::from_secs(600));
    assert_eq!(orphan_grace_from(Some(&u64::MAX.to_string())), ABANDONED_GRACE);
}

#[test]
fn spawn_request_round_trips() {
    let request = SpawnRequest {
        id: [7; 16],
        cols: 80,
        rows: 24,
        px_w: 640,
        px_h: 384,
        cwd: b"/tmp".to_vec(),
        argv: vec![b"/bin/sh".to_vec(), b"-l".to_vec()],
        env: vec![b"TERM=xterm-256color".to_vec()],
    };
    assert_eq!(SpawnRequest::decode(&request.encode()).unwrap(), request);
}

#[test]
fn parse_token_handles_hex_case_and_rejects_invalid() {
    let lower = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    let upper = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    let expected = [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd,
        0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab,
        0xcd, 0xef,
    ];
    assert_eq!(parse_token(lower), Some(expected));
    assert_eq!(parse_token(upper), Some(expected));
    assert_eq!(parse_token(&lower[..63]), None);
    assert_eq!(parse_token(&format!("{lower}0")), None);
    let mut bad = lower.to_string();
    bad.replace_range(10..11, "g");
    assert_eq!(parse_token(&bad), None);
}

#[test]
fn ring_power_of_two_and_non_power_of_two_wrap_parity() {
    for cap in [64usize, 100usize, 256usize] {
        let mut r = ring::Ring::private(10, cap);
        let chunk: Vec<u8> = (0..173u8).collect();
        for _ in 0..5 {
            r.push(&chunk);
        }
        let expected_end = 10 + 5 * 173u64;
        assert_eq!(r.end(), expected_end);
        assert_eq!(r.oldest(), expected_end - cap as u64);
        let (from, got) = r.read(0, cap * 2);
        assert_eq!(from, r.oldest());
        assert_eq!(got.len(), cap);
        let full: Vec<u8> = std::iter::repeat_n(&chunk, 5).flatten().copied().collect();
        assert_eq!(got, &full[full.len() - cap..]);
    }
}

#[test]
fn ring_segment_create_probe_and_adopt_round_trip() {
    let seg = ring::create_segment(4096, 4096).unwrap();
    assert_eq!(ring::segment_end(&seg).unwrap(), 4096);
    assert_eq!(ring::interrupted_read(&seg).unwrap(), None);
    let mut adopted = ring::Ring::adopt(seg).unwrap();
    adopted.push(b"hello-holder");
    assert_eq!(adopted.end(), 4096 + 12);
    let seg_ref = adopted.segment().expect("shared segment");
    assert_eq!(ring::segment_end(seg_ref).unwrap(), 4096 + 12);
    assert_eq!(ring::interrupted_read(seg_ref).unwrap(), None);
}
