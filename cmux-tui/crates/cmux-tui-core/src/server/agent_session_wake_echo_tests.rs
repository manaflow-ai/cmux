// Wake-to-first-echo marks of a Cloud chat (server/activity.rs `ECHO_CAPABILITY`): a person who
// only chats is a person attach, and their prompt's first record back is the echo that ends the
// wake (cmux-host `cloud/wake_echo.rs`). Included by agent_session_attach_tests.rs.

/// A chat connection that names itself `kind`, attached to the agent tab, its early record read.
fn chat_with_kind(mux: &Arc<Mux>, surface: SurfaceId, kind: &str) -> Client {
    let mut client = Client::connect(mux, kind);
    let info = client.request(json!({"cmd":"set-client-info","name":"wake echo","kind":kind}));
    assert_eq!(info["ok"], json!(true), "{info}");
    assert_eq!(attach(&mut client, surface)["ok"], json!(true));
    let _ = client.event(WAIT).expect("the early record");
    client
}

fn prompt_and_answer(fake: &mut FakeAcpmux, client: &mut Client, surface: SurfaceId) {
    let reply = client.request(json!({"cmd":"agent-session-prompt","surface":surface,
                                      "prompt_id":"wake-1","text":"are you there"}));
    assert_eq!(reply["ok"], json!(true), "{reply}");
    fake.notify("_acpmux/event", json!({"sessionId":SESSION,"seq":3,"kind":"agent_message"}));
    let record = client.event(WAIT).expect("the reply record");
    assert_eq!(record["event"], json!("agent-session-record"));
}

#[test]
fn a_cloud_chat_kind_is_a_person_attach() {
    for kind in ["agent-session-attach", "ios"] {
        let fake = FakeAcpmux::start("wake-chat-kind");
        let mux = mux_with(&fake, "asa-wake-chat-kind");
        let surface = agent_tab(&mux, Some(SESSION));
        let _chat = chat_with_kind(&mux, surface, kind);
        let marks = mux.activity.echo_marks_for_test();
        assert!(marks["last_person_attach_at_ms"].is_u64(), "{kind}: {marks}");
        // The record streamed at the attach answered no prompt.
        assert!(marks["echo_at_ms"].is_null(), "{kind}: {marks}");
    }
}

#[test]
fn an_automation_chat_is_no_person_and_times_no_echo() {
    for kind in ["cli", "agent", "agent-session-observe"] {
        let mut fake = FakeAcpmux::start("wake-chat-auto");
        let mux = mux_with(&fake, "asa-wake-chat-auto");
        let surface = agent_tab(&mux, Some(SESSION));
        let mut chat = chat_with_kind(&mux, surface, kind);
        prompt_and_answer(&mut fake, &mut chat, surface);
        let marks = mux.activity.echo_marks_for_test();
        assert_eq!(
            marks,
            json!({"last_person_attach_at_ms":null,"echo_input_at_ms":null,"echo_at_ms":null}),
            "{kind}"
        );
    }
}

#[test]
fn a_chat_persons_prompt_is_the_input_and_its_first_record_back_the_echo() {
    let mut fake = FakeAcpmux::start("wake-chat-echo");
    let mux = mux_with(&fake, "asa-wake-chat-echo");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut chat = chat_with_kind(&mux, surface, "agent-session-attach");
    let attach_at = mux.activity.echo_marks_for_test()["last_person_attach_at_ms"].as_u64();
    let attach_at = attach_at.expect("the person's attach");
    prompt_and_answer(&mut fake, &mut chat, surface);
    let marks = mux.activity.echo_marks_for_test();
    let input = marks["echo_input_at_ms"].as_u64().expect("the prompt is the input");
    let echo = marks["echo_at_ms"].as_u64().expect("the first record back is the echo");
    assert!(attach_at <= input && input <= echo, "{marks}");
    // A later record never replaces the first echo of this attach.
    std::thread::sleep(Duration::from_millis(5));
    fake.notify("_acpmux/event", json!({"sessionId":SESSION,"seq":4,"kind":"agent_message"}));
    let _ = chat.event(WAIT).expect("a later record");
    assert_eq!(mux.activity.echo_marks_for_test(), marks);
}
