use super::*;

#[test]
fn a_shell_line_is_painted_at_the_phone_width() {
    let projection = TerminalProjection::new(120, 40);
    let first = projection.set_viewport(54, 38);
    assert!(matches!(first.as_slice(), [ProjectionSegment::Reset { .. }]));
    let painted = projection.feed(b"$ echo hi\r\nhi\r\n$ ".to_vec(), true);
    let [ProjectionSegment::Paint { bytes }] = painted.as_slice() else { panic!("{painted:?}") };
    let text = String::from_utf8_lossy(bytes);
    assert!(text.contains("echo hi") && text.contains("hi"), "{text}");
    let vim = projection.feed(b"\x1b[?1049hvim".to_vec(), true);
    assert!(vim.contains(&ProjectionSegment::Alternate { on: true }));
    assert!(projection.is_alternate());
}

#[test]
fn a_full_screen_apps_scrolled_rows_are_kept_for_the_phone() {
    let projection = TerminalProjection::new(40, 10);
    projection.set_viewport(40, 10);
    projection.feed(b"\x1b[?1049h".to_vec(), true);
    assert_eq!(projection.transcript_rows_above(), 0);
    assert!(projection.transcript_paint().is_none());
    // An app whose transcript (rows 1-9) moves up 3 rows a frame over a status row.
    for first in (0..=12).step_by(3) {
        let mut frame = String::new();
        for r in 0..9 {
            frame.push_str(&format!("\x1b[{};1H\x1b[2Kline {:03}", r + 1, first + r));
        }
        frame.push_str("\x1b[10;1H\x1b[2K> status");
        projection.feed(format!("\x1b[?2026h{frame}\x1b[?2026l").into_bytes(), true);
    }
    assert_eq!(projection.transcript_rows_above(), 12);
    let paint = projection.transcript_paint().expect("rows kept");
    assert_eq!((paint.rows, paint.screen_top), (22, 12));
    let text = String::from_utf8_lossy(&paint.bytes);
    assert!(text.contains("line 000") && text.contains("line 020") && text.ends_with("> status"), "{text}");
}

#[test]
fn a_pan_within_held_rows_paints_and_forwards_nothing() {
    let projection = TerminalProjection::new(80, 24);
    let _ = projection.set_viewport(54, 38);
    let mut bytes = b"\x1b[?1049h".to_vec();
    for i in 0..60 {
        bytes.extend_from_slice(format!("line {i}\r\n").as_bytes());
    }
    let _ = projection.feed(bytes, true);
    assert_eq!(projection.held().rows, 37);
    let step = projection.alt_pan(3.0);
    assert!(!step.paint.is_empty());
    assert_eq!(step.forward_rows, 0.0);
    assert_eq!(projection.alt_rows_back(), 3);
    assert!(!projection.alt_return_live().is_empty());
    assert_eq!(projection.alt_rows_back(), 0);
}
