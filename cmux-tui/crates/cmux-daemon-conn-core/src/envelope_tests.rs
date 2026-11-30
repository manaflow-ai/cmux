use super::*;
use crate::ffi::{CmuxLineEnvelope, cmux_daemon_conn_line_envelope};

fn text<'a>(line: &'a str, range: &Option<Range<usize>>) -> Option<&'a str> {
    range.clone().map(|r| &line[r])
}

#[test]
fn reads_an_event_line() {
    let line = r#"{"event":"workspace-changed","workspace":"a1b2","surface":"c3d4","nested":{"x":[1,2,{"y":"z"}]}}"#;
    let e = scan(line.as_bytes()).expect("routed");
    assert_eq!(text(line, &e.event), Some("workspace-changed"));
    assert_eq!(
        (e.id, e.ok, e.line_type, e.lines_written_before_read),
        (None, None, LineType::None, None)
    );
}

#[test]
fn reads_a_reply_and_its_read_barrier() {
    let line =
        r#"{"id":42,"ok":true,"data":{"workspaces":[{"id":"w"}],"lines_written_before_read":17}}"#;
    let e = scan(line.as_bytes()).expect("routed");
    assert_eq!((e.id, e.ok, e.lines_written_before_read), (Some(42), Some(true), Some(17)));
    // The barrier is read whichever order `ok` and `data` come in.
    let later = r#"{"data":{"lines_written_before_read":9},"id":"7","ok":true}"#;
    let e = scan(later.as_bytes()).expect("routed");
    assert_eq!((e.id, e.ok, e.lines_written_before_read), (Some(7), Some(true), Some(9)));
}

#[test]
fn barrier_only_on_an_ok_reply_and_only_an_unsigned_integer() {
    let no_ok = r#"{"id":1,"data":{"lines_written_before_read":9}}"#;
    assert_eq!(scan(no_ok.as_bytes()).unwrap().lines_written_before_read, None);
    for data in [r#""9""#, "-1", "true", "[]", "{}", "null"] {
        let line = format!(r#"{{"id":1,"ok":true,"data":{{"lines_written_before_read":{data}}}}}"#);
        assert_eq!(scan(line.as_bytes()).unwrap().lines_written_before_read, None, "{line}");
    }
    let not_object = r#"{"id":1,"ok":true,"data":[1,2]}"#;
    assert_eq!(scan(not_object.as_bytes()).unwrap().lines_written_before_read, None);
    // A fraction the general decoder may read as an integer: its call.
    assert_eq!(scan(br#"{"id":1,"ok":true,"data":{"lines_written_before_read":5.0}}"#), None);
    // A repeat inside data: the general decoder's.
    assert_eq!(scan(br#"{"id":1,"ok":true,"data":{"lines_written_before_read":1,"lines_written_before_read":2}}"#), None);
}

#[test]
fn reads_stream_lines_and_their_type() {
    let line = r#"{"type":"stream_item","stream_id":"s-1","item":{"a":1}}"#;
    let e = scan(line.as_bytes()).expect("routed");
    assert_eq!((e.line_type, text(line, &e.stream_id)), (LineType::StreamItem, Some("s-1")));
    assert_eq!(
        scan(br#"{"type":"stream_end","stream_id":"s"}"#).unwrap().line_type,
        LineType::StreamEnd
    );
    assert_eq!(
        scan(br#"{"type":"refused","code":"server.busy"}"#).unwrap().line_type,
        LineType::Refused
    );
    assert_eq!(scan(br#"{"type":"other"}"#).unwrap().line_type, LineType::Other);
    assert_eq!(scan(br#"{"type":3}"#).unwrap().line_type, LineType::None);
    // An escaped type is only compared, so it is read.
    assert_eq!(scan(br#"{"type":"stream\u005fend"}"#).unwrap().line_type, LineType::StreamEnd);
}

#[test]
fn ids_as_the_app_reads_them() {
    assert_eq!(scan(br#"{"id":18446744073709551615,"ok":true}"#).unwrap().id, Some(u64::MAX));
    assert_eq!(scan(br#"{"id":"12","ok":true}"#).unwrap().id, Some(12));
    for absent in ["null", "true", "{}", "[1]"] {
        let line = format!(r#"{{"id":{absent},"ok":true}}"#);
        assert_eq!(scan(line.as_bytes()).unwrap().id, None, "{line}");
    }
    for refused in [
        "-1",
        "1.5",
        "1e3",
        r#""""#,
        r#""+5""#,
        r#""x""#,
        r#""99999999999999999999""#,
        "18446744073709551616",
    ] {
        let line = format!(r#"{{"id":{refused},"ok":true}}"#);
        assert_eq!(scan(line.as_bytes()), None, "{line}");
    }
}

#[test]
fn values_of_another_type_read_as_absent() {
    let e = scan(br#"{"ok":"yes","event":7,"stream_id":["x"]}"#).expect("routed");
    assert_eq!((e.ok, e.event, e.stream_id), (None, None, None));
}

#[test]
fn keys_are_compared_unescaped() {
    let line = r#"{"\u0065vent":"output"}"#;
    assert_eq!(text(line, &scan(line.as_bytes()).unwrap().event), Some("output"));
}

#[test]
fn hands_the_general_decoder_every_line_it_cannot_read_exactly() {
    let lines: [&[u8]; 14] = [
        br#"{"id":1,"ok":false,"error":"boom"}"#,
        br#"{"id":1,"ok":false}"#,
        br#"{"id":1,"ok":true,"error":null}"#,
        br#"{"id":1,"error_code":"x"}"#,
        br#"{"event":"a\"b"}"#,
        br#"{"stream_id":"s\n"}"#,
        br#"{"event":"a","event":"b"}"#,
        br#"{"id":1,"id":2}"#,
        br#"[1,2]"#,
        br#""text""#,
        br#"{"event":"a"} trailing"#,
        br#"{"event":"a""#,
        b"{\"event\":\"a\",\"x\":\"\xff\"}",
        b"",
    ];
    for line in lines {
        assert_eq!(scan(line), None, "{}", String::from_utf8_lossy(line));
    }
}

#[test]
fn skips_a_large_payload() {
    let payload = "A".repeat(5 << 20);
    let line = format!(
        r#"{{"id":3,"ok":true,"data":{{"vt":"{payload}","rows":[[1,2],[3]],"lines_written_before_read":4}}}}"#
    );
    let e = scan(line.as_bytes()).expect("routed");
    assert_eq!((e.id, e.lines_written_before_read), (Some(3), Some(4)));
    let event = format!(r#"{{"event":"output","surface":1,"data":"{payload}"}}"#);
    assert_eq!(text(&event, &scan(event.as_bytes()).unwrap().event), Some("output"));
}

#[test]
#[cfg_attr(debug_assertions, ignore = "a timing bound: release builds only")]
fn a_megabyte_reply_scans_in_well_under_a_millisecond_per_hundred_kilobytes() {
    let payload = "x".repeat(1 << 20);
    let line = format!(r#"{{"id":1,"ok":true,"data":{{"items":[{{"name":"{payload}"}}]}}}}"#);
    let start = std::time::Instant::now();
    for _ in 0..20 {
        assert!(scan(line.as_bytes()).is_some());
    }
    let per_line = start.elapsed() / 20;
    assert!(per_line < std::time::Duration::from_millis(5), "{per_line:?} per 1 MiB line");
}

#[test]
#[allow(clippy::needless_update)] // the rest keeps this test compiling when a field is added
fn the_c_abi_fills_the_struct_and_refuses_null() {
    let line = br#"{"id":5,"ok":true,"event":"e","stream_id":"sid","type":"stream_end","data":{"lines_written_before_read":2}}"#;
    let mut out = CmuxLineEnvelope::default();
    // SAFETY: a live slice and a writable struct.
    assert!(unsafe { cmux_daemon_conn_line_envelope(line.as_ptr(), line.len(), &mut out) });
    assert_eq!(
        out,
        CmuxLineEnvelope {
            id: 5,
            lines_written_before_read: 2,
            event_offset: 27,
            event_len: 1,
            stream_id_offset: 43,
            stream_id_len: 3,
            has_id: true,
            has_ok: true,
            ok: true,
            has_event: true,
            has_stream_id: true,
            has_lines_written_before_read: true,
            type_kind: 2,
            // A new field is caught by the size check in line_envelope_layout_matches_the_header.
            ..Default::default()
        }
    );
    assert_eq!(&line[out.event_offset..out.event_offset + out.event_len], b"e");
    assert_eq!(&line[out.stream_id_offset..out.stream_id_offset + out.stream_id_len], b"sid");
    // SAFETY: null pointers are allowed by the contract.
    unsafe {
        assert!(!cmux_daemon_conn_line_envelope(std::ptr::null(), 0, &mut out));
        assert_eq!(out, CmuxLineEnvelope::default());
        assert!(!cmux_daemon_conn_line_envelope(line.as_ptr(), line.len(), std::ptr::null_mut()));
        let error = br#"{"id":1,"ok":false,"error":"x"}"#;
        assert!(!cmux_daemon_conn_line_envelope(error.as_ptr(), error.len(), &mut out));
        assert_eq!(out, CmuxLineEnvelope::default());
    }
}

#[test]
fn line_envelope_layout_matches_the_header() {
    use std::mem::{offset_of, size_of};
    type E = CmuxLineEnvelope;
    assert_eq!(size_of::<E>(), 56);
    assert_eq!(
        [
            offset_of!(E, id),
            offset_of!(E, lines_written_before_read),
            offset_of!(E, event_offset),
            offset_of!(E, has_id)
        ],
        [0, 8, 16, 48]
    );
}
