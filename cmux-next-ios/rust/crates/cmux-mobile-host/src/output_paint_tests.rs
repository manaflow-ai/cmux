use super::*;
use base64::Engine as _;

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

#[test]
fn only_what_the_phone_parses_is_counted() {
    let mut grid = None;
    let vt = format!(
        r#"{{"event":"vt-state","surface":1,"cols":80,"rows":24,"data":"{}","pending":"{}"}}"#,
        b64(b"hello"),
        b64(b"\x1b[")
    );
    assert_eq!(output_bytes(vt.as_bytes(), &mut grid), 7);
    assert_eq!(grid, Some((80, 24)));
    let out = format!(r#"{{"event":"output","surface":1,"data":"{}"}}"#, b64(b"abcd"));
    assert_eq!(output_bytes(out.as_bytes(), &mut grid), 4);
    // A resize at the grid the mirror holds is not replayed; at another it is.
    let same = format!(r#"{{"event":"resized","surface":1,"cols":80,"rows":24,"replay":"{}"}}"#, b64(b"xyz"));
    assert_eq!(output_bytes(same.as_bytes(), &mut grid), 0);
    let other =
        format!(r#"{{"event":"resized","surface":1,"cols":100,"rows":24,"replay":"{}"}}"#, b64(b"xyz"));
    assert_eq!(output_bytes(other.as_bytes(), &mut grid), 3);
    assert_eq!(output_bytes(br#"{"id":1,"ok":true}"#, &mut grid), 0);
    assert_eq!(output_bytes(br#"{"event":"agent-cli-lean","f":"AAAA"}"#, &mut grid), 0);
}

#[test]
fn a_pan_is_timed_against_the_channel_that_sent_its_bytes() {
    let phone = "phone-output-paint-test";
    let quiet = Tracker::start(phone);
    let busy = Tracker::start(phone);
    let out = |bytes: &[u8]| format!(r#"{{"event":"output","surface":1,"data":"{}"}}"#, b64(bytes));
    quiet.line_at(out(b"ab").as_bytes(), 1_000);
    // 10 bytes at 100 ms, 10 more at 110 ms.
    busy.line_at(out(&[b'x'; 10]).as_bytes(), 100_000);
    busy.line_at(out(&[b'y'; 10]).as_bytes(), 110_000);
    // The report came at 200 ms: frames 95, 80 and 70 ms before it (105, 120, 130 ms).
    let painted = [(0, 95.0), (10, 80.0), (20, 70.0)];
    let w = window_for(phone, &painted, 200_000, Some(10.0)).unwrap();
    assert_eq!((w.raw.events, w.raw.p50_ms, w.raw.max_ms), (2, 20.0, 20.0));
    assert_eq!(w.less_half_rtt.unwrap().max_ms, 10.0);
    drop(busy);
    drop(quiet);
    assert!(window_for(phone, &painted, 200_000, None).is_none(), "closed channels are forgotten");
}
