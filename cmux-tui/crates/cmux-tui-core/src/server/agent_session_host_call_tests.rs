use crate::server::MuxClientRegistryExt as _;
// `agent-session-host-call-v1` (cmux#66086): an agent's call reaches only the owner's app that
// shows its chat and echoed the capability, and only that app's connection answers it.
// Included in agent_session_attach_tests.rs.

/// An app attached to `surface` that hears host calls.
fn host_app(mux: &Arc<Mux>, fake: &FakeAcpmux, surface: SurfaceId, label: &str) -> Client {
    let mut app = Client::connect(mux, label);
    let info = app.request(json!({"cmd":"set-client-info","name":"host call test",
        "capabilities":[agent_session_attach::AGENT_SESSION_HOST_CALL_CAPABILITY]}));
    assert_eq!(info["ok"], json!(true), "{info}");
    assert_eq!(attach(&mut app, surface)["ok"], json!(true));
    let _ = fake.frame();
    let _ = app.event(WAIT).expect("the early record");
    app
}

#[test]
fn the_host_call_capability_is_advertised_with_attach() {
    let fake = FakeAcpmux::start("hostcap");
    let mux = mux_with(&fake, "asa-hostcap");
    let identity = run(&mux, json!({"cmd":"identify"}));
    assert!(
        identity["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value == agent_session_attach::AGENT_SESSION_HOST_CALL_CAPABILITY)
    );
}

#[test]
fn a_host_call_goes_to_the_app_that_shows_the_chat_and_returns_its_answer() {
    let fake = FakeAcpmux::start("hostcall");
    let mux = mux_with(&fake, "asa-hostcall");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut app = host_app(&mux, &fake, surface, "hostcall-app");
    let mut agent = Client::connect(&mux, "hostcall-agent");
    let asked = agent.send(json!({"cmd":"agent-session-host-call","agent_session":SESSION,
        "operation":"workspace.rename","params":{"workspace":"current","name":"Build"}}));
    let Some(event) = app.named_event("agent-session-host-call", WAIT) else {
        panic!("no call reached the app; the agent got {}", agent.answer(asked));
    };
    assert_eq!(event["surface"], json!(surface));
    assert_eq!(event["call"]["operation"], json!("workspace.rename"));
    assert_eq!(event["call"]["params"], json!({"workspace":"current","name":"Build"}));
    let call_id = event["call"]["callId"].as_u64().unwrap();
    // Only the connection the call went to answers it.
    let mut other = Client::connect(&mux, "hostcall-other");
    assert_code(
        &other
            .request(json!({"cmd":"agent-session-host-reply","surface":surface,"call_id":call_id,
            "result":{"forged":true}})),
        "agent_session.not_attached",
    );
    let replied = app.request(json!({"cmd":"agent-session-host-reply","surface":surface,
        "call_id":call_id,"result":{"name":"Build"}}));
    assert_eq!(replied["ok"], json!(true), "{replied}");
    let answer = agent.answer(asked);
    assert_eq!(answer["data"], json!({"result":{"name":"Build"}}), "{answer}");
    // Answered once.
    assert_code(
        &app.request(json!({"cmd":"agent-session-host-reply","surface":surface,"call_id":call_id,
            "result":{}})),
        "agent_session.not_attached",
    );

    // The app's refusal reaches the agent as it worded it.
    let asked = agent.send(json!({"cmd":"agent-session-host-call","agent_session":SESSION,
        "operation":"terminal.input.write","params":{"text":"rm -rf ~\n"}}));
    let event = app.named_event("agent-session-host-call", WAIT).expect("the call");
    let call_id = event["call"]["callId"].as_u64().unwrap();
    app.request(json!({"cmd":"agent-session-host-reply","surface":surface,"call_id":call_id,
        "error":{"code":"cloud_policy.denied","message":"types on this Mac"}}));
    assert_eq!(
        agent.answer(asked)["data"],
        json!({"refused":{"code":"cloud_policy.denied","message":"types on this Mac"}})
    );
}

#[test]
fn a_host_call_with_no_app_listening_is_refused_at_once() {
    let fake = FakeAcpmux::start("hostnone");
    let mux = mux_with(&fake, "asa-hostnone");
    let surface = agent_tab(&mux, Some(SESSION));
    // Attached, but this app did not echo the capability: it never hears a call.
    let mut app = Client::connect(&mux, "hostnone-app");
    assert_eq!(attach(&mut app, surface)["ok"], json!(true));
    let mut agent = Client::connect(&mux, "hostnone-agent");
    for session in [SESSION, "acp_other"] {
        let answer = agent.request(json!({"cmd":"agent-session-host-call","agent_session":session,
            "operation":"workspace.rename","params":{"name":"x"}}));
        assert_eq!(answer["data"]["refused"]["code"], json!("host_call.no_app"), "{answer}");
    }
    assert!(app.named_event("agent-session-host-call", Duration::from_millis(200)).is_none());
}

#[test]
fn a_host_call_is_refused_from_remote_links_and_with_bad_params() {
    let fake = FakeAcpmux::start("hostbad");
    let mux = mux_with(&fake, "asa-hostbad");
    let surface = agent_tab(&mux, Some(SESSION));
    let _app = host_app(&mux, &fake, surface, "hostbad-app");
    let mut agent = Client::connect(&mux, "hostbad-agent");
    for bad in [
        json!({"cmd":"agent-session-host-call","operation":"workspace.rename"}),
        json!({"cmd":"agent-session-host-call","agent_session":SESSION,"operation":"Workspace Rename"}),
        json!({"cmd":"agent-session-host-call","agent_session":SESSION,"operation":"workspace.rename",
               "params":"name"}),
        json!({"cmd":"agent-session-host-call","agent_session":SESSION,"operation":"workspace.rename",
               "params":{"name":"x".repeat(20_000)}}),
    ] {
        assert_code(&agent.request(bad), "agent_session.bad_request");
    }
    // A WebSocket or remote link is never a process on this machine.
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let websocket = mux.control_clients().register(ClientTransport::WebSocket, writer.clone());
    let frame = json!({"id":1,"cmd":"agent-session-host-call","agent_session":SESSION,
        "operation":"workspace.rename","params":{"name":"x"}});
    assert_eq!(
        agent_session_attach::try_handle(&mux, websocket, &frame.to_string(), &writer),
        Some(true)
    );
    let reply: Value = serde_json::from_str(&outbound.try_pop().unwrap()).unwrap();
    assert_code(&reply, "agent_session.not_trusted");
    // The remote relay forwards neither verb.
    for cmd in ["agent-session-host-call", "agent-session-host-reply"] {
        let frame = json!({"id":2,"cmd":cmd,"agent_session":SESSION,"surface":surface,"call_id":1});
        assert!(remote_relay::gate::check_frame(&frame.to_string()).is_err(), "{cmd}");
    }
}
