use super::*;

#[test]
fn parses_requests_with_remote_origin() {
    let (ctx, name, args) = parse_request(&json!({
        "name": "click", "arguments": {"x": 1}, "session": "s", "label": "Codex",
        "call_id": "c", "origin": {"kind": "remote", "machine": "mini", "same_account": true}
    }))
    .unwrap();
    assert_eq!(name, "click");
    assert_eq!(args["x"], 1);
    assert_eq!(ctx.origin, OriginKind::Remote { machine: "mini".into(), same_account: true });
    assert!(parse_request(&json!({})).is_err());
}

#[cfg(unix)]
#[test]
fn serve_and_stop_through_the_c_abi() {
    use std::io::{BufRead, BufReader, Write};
    let desktop: Arc<dyn cmux_computer_use::Desktop> =
        Arc::new(cmux_computer_use::desktop::fake::FakeDesktop::standard());
    let engine = Box::into_raw(Box::new(CmuxCuEngine {
        engine: Arc::new(Engine::new(EngineParts::new(desktop))),
    }));
    let dir = format!("/tmp/cuffi{}", std::process::id());
    let path = format!("{dir}/s.sock");
    let secret = "ab".repeat(32);
    let mut error = CmuxCuBuffer::empty();
    // SAFETY: valid pointers for the call.
    let server = unsafe {
        cmux_cu_serve(engine, path.as_ptr(), path.len(), secret.as_ptr(), secret.len(), &mut error)
    };
    assert!(!server.is_null());
    let mut stream = std::os::unix::net::UnixStream::connect(&path).unwrap();
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    writeln!(stream, "{}", json!({"secret": secret})).unwrap();
    writeln!(stream, "{}", json!({"id": 1, "method": "status"})).unwrap();
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    assert!(line.contains("\"ok\":true"), "{line}");
    line.clear();
    reader.read_line(&mut line).unwrap();
    assert!(line.contains("\"mode\":\"fullAccess\""), "{line}");
    // SAFETY: from cmux_cu_serve / create.
    unsafe {
        cmux_cu_serve_stop(server);
        cmux_cu_engine_destroy(engine);
    }
    assert!(!std::path::Path::new(&path).exists());
    // A short secret is refused.
    let short = "ab";
    let engine = Box::into_raw(Box::new(CmuxCuEngine {
        engine: Arc::new(Engine::new(EngineParts::new(Arc::new(
            cmux_computer_use::desktop::fake::FakeDesktop::standard(),
        )))),
    }));
    // SAFETY: valid pointers for the call.
    let server = unsafe {
        cmux_cu_serve(engine, path.as_ptr(), path.len(), short.as_ptr(), short.len(), &mut error)
    };
    assert!(server.is_null() && !error.data.is_null());
    // SAFETY: from the library.
    unsafe {
        cmux_cu_buffer_free(error);
        cmux_cu_engine_destroy(engine);
    }
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn stop_and_resume_through_the_c_abi() {
    let desktop: Arc<dyn cmux_computer_use::Desktop> =
        Arc::new(cmux_computer_use::desktop::fake::FakeDesktop::standard());
    let inner = Arc::new(Engine::new(EngineParts::new(desktop)));
    let engine = Box::into_raw(Box::new(CmuxCuEngine { engine: Arc::clone(&inner) }));
    let call = |action: &str, session: &str| {
        let label = "Claude";
        // SAFETY: valid pointers for the call; engine from Box::into_raw.
        unsafe {
            cmux_cu_engine_session(
                engine,
                action.as_ptr(),
                action.len(),
                session.as_ptr(),
                session.len(),
                label.as_ptr(),
                label.len(),
            )
        }
    };
    assert_eq!(call("stop", "s1"), 0);
    assert_eq!(call("stop", "s1"), 2);
    assert!(inner.is_stopped("s1"));
    assert_eq!(call("resume", "s1"), 0);
    assert_eq!(call("resume", "s1"), 2);
    assert!(!inner.is_stopped("s1"));
    assert_eq!(call("pause", "s1"), 1);
    assert_eq!(call("stop", ""), 1);
    // SAFETY: from Box::into_raw.
    unsafe { cmux_cu_engine_destroy(engine) };
}

#[test]
fn buffers_round_trip() {
    let b = cmux_cu_tools_list();
    // SAFETY: from the library.
    let s = unsafe { std::str::from_utf8(std::slice::from_raw_parts(b.data, b.len)) }
        .unwrap()
        .to_string();
    assert!(s.contains("\"screenshot\""));
    // SAFETY: from the library.
    unsafe { cmux_cu_buffer_free(b) };
}

#[test]
fn target_windows_evicts_only_stalest_session_at_capacity() {
    let mut map = TargetWindows::default();
    for i in 0..TargetWindows::MAX_SESSIONS {
        map.set(&format!("s{i}"), Some(&format!("{i}")));
    }
    // Touch s0 so s1 becomes the stalest session.
    assert_eq!(map.get("s0").as_deref(), Some("0"));
    map.set("s_new", Some("999"));
    assert_eq!(map.get("s1"), None);
    assert_eq!(map.get("s0").as_deref(), Some("0"));
    assert_eq!(map.get("s63").as_deref(), Some("63"));
    assert_eq!(map.get("s_new").as_deref(), Some("999"));
}

#[test]
fn display_level_look_clears_and_omits_previous_window_id() {
    use std::ffi::c_void;

    unsafe extern "C" fn record(ctx: *mut c_void, ptr: *const u8, len: usize) {
        // SAFETY: test passes a valid Mutex<Vec<Value>> pointer and UTF-8 JSON slice.
        let out = unsafe { &*(ctx as *const Mutex<Vec<Value>>) };
        let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
        let value: Value = serde_json::from_slice(bytes).unwrap();
        out.lock().unwrap().push(value);
    }

    let events: Mutex<Vec<Value>> = Mutex::new(Vec::new());
    let host = Host::new(CmuxCuHost {
        struct_size: size_of::<CmuxCuHost>() as u32,
        context: (&raw const events) as *mut c_void,
        capture: None,
        release_frame: None,
        capture_apps: None,
        ask: None,
        cursor: Some(record),
        preview: None,
        request_permission: None,
        wait_idle: None,
        person_events: None,
        person_keys_epoch: None,
    });
    host.set_target_window("s1", Some("42"));
    host.show(CursorEvent::Move {
        session: "s1".into(),
        label: "Codex".into(),
        at: Point { x: 10.0, y: 20.0 },
    });
    host.show(CursorEvent::Look {
        session: "s1".into(),
        label: "Codex".into(),
        at: None,
        rect: None,
    });
    let recorded = events.lock().unwrap();
    assert_eq!(recorded.len(), 2);
    assert_eq!(recorded[0]["window_id"], "42");
    assert!(recorded[1].get("window_id").is_none());
}

#[test]
fn direct_json_formatters_match_serde_value_parity() {
    let win = format_capture_target_json(&CaptureTarget::Window("win\"1\\a".into()));
    assert_eq!(serde_json::from_slice::<Value>(&win).unwrap(), json!({"window": "win\"1\\a"}));
    let disp_some = format_capture_target_json(&CaptureTarget::Display(Some("main".into())));
    assert_eq!(serde_json::from_slice::<Value>(&disp_some).unwrap(), json!({"display": "main"}));
    let disp_none = format_capture_target_json(&CaptureTarget::Display(None));
    assert_eq!(
        serde_json::from_slice::<Value>(&disp_none).unwrap(),
        json!({"display": Value::Null})
    );

    let excl = format_capture_display_excluding_json(Some("d1"), &[10, 42, 999]);
    assert_eq!(
        serde_json::from_slice::<Value>(&excl).unwrap(),
        json!({"display": "d1", "exclude_pids": [10, 42, 999]})
    );

    let prev = format_preview_stream_json(&["w1".into(), "w\"2".into()], 1024, 15, 7);
    assert_eq!(
        serde_json::from_slice::<Value>(&prev).unwrap(),
        json!({"windows": ["w1", "w\"2"], "long_side": 1024, "fps": 15, "generation": 7})
    );

    let q = Question {
        session: "s1".into(),
        agent: "Claude".into(),
        app: cmux_computer_use::policy::TargetApp {
            id: "com.apple.Safari".into(),
            name: "Safari \"Beta\"".into(),
        },
        remember: true,
        from_machine: Some("dev-box".into()),
    };
    let ask_bytes = format_ask_json(&q);
    assert_eq!(
        serde_json::from_slice::<Value>(&ask_bytes).unwrap(),
        json!({
            "session": "s1",
            "agent": "Claude",
            "app": {"id": "com.apple.Safari", "name": "Safari \"Beta\""},
            "remember": true,
            "from_machine": "dev-box",
        })
    );

    let ev = CursorEvent::Hide { session: "s1".into() };
    let with_wid = format_cursor_event_json(&ev, Some("win-99")).unwrap();
    let mut expected = serde_json::to_value(&ev).unwrap();
    expected.as_object_mut().unwrap().insert("window_id".into(), Value::String("win-99".into()));
    assert_eq!(serde_json::from_slice::<Value>(&with_wid).unwrap(), expected);

    let without_wid = format_cursor_event_json(&ev, None).unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&without_wid).unwrap(),
        serde_json::to_value(&ev).unwrap()
    );
}

#[test]
fn parse_request_owned_matches_borrowed_parse_request() {
    let raw = json!({
        "name": "cu_click",
        "session": "sess-7",
        "label": "Agent-X",
        "call_id": "call-42",
        "tag": "t1",
        "arguments": {"x": 100, "y": 200, "nested": [1, 2, 3]}
    });
    let (ctx_b, name_b, args_b) = parse_request(&raw).unwrap();
    let (ctx_o, name_o, args_o) = parse_request_owned(raw).unwrap();
    assert_eq!(name_b, name_o);
    assert_eq!(args_b, args_o);
    assert_eq!(ctx_b.session, ctx_o.session);
    assert_eq!(ctx_b.label, ctx_o.label);
    assert_eq!(ctx_b.call_id, ctx_o.call_id);
    assert_eq!(ctx_b.tag, ctx_o.tag);
}
