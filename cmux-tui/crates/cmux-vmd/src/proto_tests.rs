use super::*;

#[test]
fn frame_round_trip() {
    let req = GuestRequest::Exec {
        program: "echo".into(),
        args: vec!["hi".into()],
        env: vec![("A".into(), "b".into())],
        cwd: None,
        stdin: String::new(),
        timeout_ms: 0,
        raw_output: false,
    };
    let mut buf = Vec::new();
    write_frame(&mut buf, &req).unwrap();
    let back: GuestRequest = read_frame(&mut buf.as_slice()).unwrap();
    assert_eq!(back, req);
}

#[test]
fn set_clock_round_trips_with_its_wire_names() {
    let req = GuestRequest::SetClock { unix_ns: 1_795_000_000_123_456_789 };
    let text = serde_json::to_string(&req).unwrap();
    assert_eq!(text, r#"{"op":"set_clock","unix_ns":1795000000123456789}"#);
    let mut buf = Vec::new();
    write_frame(&mut buf, &req).unwrap();
    assert_eq!(read_frame::<_, GuestRequest>(&mut buf.as_slice()).unwrap(), req);
    let reply = GuestResponse::Clock { stepped_ns: -5 };
    let text = serde_json::to_string(&reply).unwrap();
    assert_eq!(text, r#"{"result":"clock","stepped_ns":-5}"#);
    assert_eq!(serde_json::from_str::<GuestResponse>(&text).unwrap(), reply);
}

#[test]
fn clock_step_is_host_minus_guest_and_clamps() {
    // A guest restored from a snapshot taken an hour ago is an hour behind.
    let hour = 3_600_000_000_000u64;
    assert_eq!(clock_step_ns(10 * hour, 11 * hour), 3_600_000_000_000);
    assert_eq!(clock_step_ns(11 * hour, 10 * hour), -3_600_000_000_000);
    assert_eq!(clock_step_ns(0, u64::MAX), i64::MAX);
    assert_eq!(clock_step_ns(u64::MAX, 0), i64::MIN);
}

/// An agent older than the health fields still parses, and a new reply with none of them
/// set says no more than the old one did.
#[test]
fn health_fields_are_optional_on_the_wire() {
    let old: GuestResponse =
        serde_json::from_str(r#"{"result":"pong","uptime_ms":5}"#).unwrap();
    assert_eq!(old, GuestResponse::Pong { uptime_ms: 5, health: None });
    let old: GuestResponse =
        serde_json::from_str(r#"{"result":"exec","exit_code":0,"stdout":"","stderr":""}"#)
            .unwrap();
    let new = GuestResponse::Exec {
        exit_code: 0,
        stdout: String::new(),
        stderr: String::new(),
        signal: None,
        oom_killed: false,
        disk_full: false,
    };
    assert_eq!(old, new);
    assert_eq!(
        serde_json::to_string(&new).unwrap(),
        r#"{"result":"exec","exit_code":0,"stdout":"","stderr":""}"#
    );
}

/// With the raw fields off the wire is what it was, so a host without the flag sends
/// exactly the bytes an older guest expects.
#[test]
fn raw_fields_off_leave_the_old_wire() {
    let read = GuestRequest::ReadFile { path: "/x".into(), raw: false };
    assert_eq!(serde_json::to_string(&read).unwrap(), r#"{"op":"read_file","path":"/x"}"#);
    let raw = GuestRequest::ReadFile { path: "/x".into(), raw: true };
    assert_eq!(
        serde_json::to_string(&raw).unwrap(),
        r#"{"op":"read_file","path":"/x","raw":true}"#
    );
}

/// An older guest's request type has no `raw`: it must still read the new request (and
/// answer in base64), which is what lets the host ask without knowing the guest's version.
#[test]
fn an_older_guest_reads_a_raw_request_as_a_plain_one() {
    #[derive(Deserialize, Debug, PartialEq)]
    #[serde(tag = "op", rename_all = "snake_case")]
    enum OldRequest {
        ReadFile { path: String },
        Exec { program: String },
    }
    let new =
        serde_json::to_vec(&GuestRequest::ReadFile { path: "/x".into(), raw: true }).unwrap();
    assert_eq!(
        serde_json::from_slice::<OldRequest>(&new).unwrap(),
        OldRequest::ReadFile { path: "/x".into() }
    );
    let exec = GuestRequest::Exec {
        program: "true".into(),
        args: vec![],
        env: vec![],
        cwd: None,
        stdin: String::new(),
        timeout_ms: 0,
        raw_output: true,
    };
    let new = serde_json::to_vec(&exec).unwrap();
    assert_eq!(
        serde_json::from_slice::<OldRequest>(&new).unwrap(),
        OldRequest::Exec { program: "true".into() }
    );
    // A raw write is a new op: the older guest refuses it by name, which the host keys on.
    let write = GuestRequest::WriteFileRaw { path: "/x".into(), len: 3, mode: None };
    let e =
        serde_json::from_slice::<OldRequest>(&serde_json::to_vec(&write).unwrap()).unwrap_err();
    assert!(e.to_string().contains("unknown variant"), "{e}");
}

#[test]
fn body_lengths_come_from_the_frame() {
    assert_eq!(
        GuestRequest::WriteFileRaw { path: "/x".into(), len: 9, mode: None }.body_len(),
        9
    );
    assert_eq!(GuestRequest::Ping.body_len(), 0);
    assert_eq!(GuestResponse::FileRaw { len: 5 }.body_len(), 5);
    let exec = GuestResponse::ExecRaw {
        exit_code: 0,
        stdout_len: 3,
        stderr_len: 4,
        signal: None,
        oom_killed: false,
        disk_full: false,
    };
    assert_eq!(exec.body_len(), 7);
    assert_eq!(GuestResponse::Ok.body_len(), 0);
    assert!(body_size(MAX_FRAME as u64 + 1).is_err());
    assert_eq!(read_body(&mut b"abcdef".as_slice(), 4).unwrap(), b"abcd");
}

#[test]
fn replies_are_capped_per_operation() {
    let exec = GuestRequest::Exec {
        program: "x".into(),
        args: vec![],
        env: vec![],
        cwd: None,
        stdin: String::new(),
        timeout_ms: 0,
        raw_output: true,
    };
    assert_eq!(exec.reply_limit(), MAX_DATA_REPLY);
    let read = GuestRequest::ReadFile { path: "/x".into(), raw: true };
    assert_eq!(read.reply_limit(), MAX_DATA_REPLY);
    // A raw write's body goes to the guest; its reply carries no data back.
    let write = GuestRequest::WriteFileRaw { path: "/x".into(), len: 1 << 30, mode: None };
    assert_eq!(write.reply_limit(), MAX_CONTROL_REPLY);
    assert_eq!(GuestRequest::Ping.reply_limit(), MAX_CONTROL_REPLY);
    assert_eq!(GuestRequest::SetClock { unix_ns: 1 }.reply_limit(), MAX_CONTROL_REPLY);
    const { assert!(MAX_DATA_REPLY < MAX_FRAME) };
    // A pong fits; a control reply padded past its cap is refused before it is read.
    let mut buf = Vec::new();
    write_frame(&mut buf, &GuestResponse::Pong { uptime_ms: 1, health: None }).unwrap();
    read_frame_max::<_, GuestResponse>(&mut buf.as_slice(), MAX_CONTROL_REPLY).unwrap();
    let mut big = u32::try_from(MAX_CONTROL_REPLY + 1).unwrap().to_be_bytes().to_vec();
    big.extend_from_slice(b"{}");
    let err =
        read_frame_max::<_, GuestResponse>(&mut big.as_slice(), MAX_CONTROL_REPLY).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
}

#[test]
fn a_length_with_no_bytes_behind_it_fails_without_allocating_it() {
    // 200 MB promised, 2 bytes sent: the read ends at EOF instead of reserving 200 MB.
    let mut buf = 200_000_000u32.to_be_bytes().to_vec();
    buf.extend_from_slice(b"{}");
    let err = read_frame::<_, GuestResponse>(&mut buf.as_slice()).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof);
}

#[test]
fn oversize_length_is_refused() {
    let mut buf = (u32::MAX).to_be_bytes().to_vec();
    buf.extend_from_slice(b"{}");
    let err = read_frame::<_, GuestResponse>(&mut buf.as_slice()).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::InvalidData);
}
