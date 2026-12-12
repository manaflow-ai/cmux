use super::*;
use crate::server::MuxClientRegistryExt as _;
use crate::server::agent_session_attach_tests::{
    Client, FakeAcpmux, Fixture, SESSION, agent_tab, assert_code, mux_with,
};
use crate::server::{
    BoundedOutbound, ClientTransport, ConnectionSurfaceScheduler, QueuedSink,
    handle_connection_frame,
};

#[test]
fn proxy_identity_is_fixed_and_stamps_acpmux_calls() {
    let fake = FakeAcpmux::start("proxy-author");
    let mux = mux_with(&fake, "proxy-author");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut client = Client::connect(&mux, "proxy-author");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let bind = json!({"cmd":"agent-session-proxy-bind", "author":author});
    assert_eq!(client.request(bind.clone())["ok"], true);
    assert_code(&client.request(bind), "agent_session.not_trusted");
    let mut attach = json!({"cmd":"agent-session-attach", "surface":surface});
    assert_code(&client.request(attach.clone()), "agent_session.not_trusted");
    attach["_host_author"] = author.clone();
    attach["_host_session"] = json!(SESSION);
    assert_eq!(client.request(attach)["ok"], true);
    // Every acpmux call carries the author: the attach and the session watch.
    for _ in 0..2 {
        assert_eq!(fake.raw_frame()["params"]["_meta"]["acpmux"]["author"], author);
    }
    // Whatever kinds a teammate asks for, it pages the transcript only.
    let events = json!({"cmd":"agent-session-events", "surface":surface,
        "kinds":["wire", "all"], "_host_author":author, "_host_session":SESSION});
    assert_eq!(client.request(events)["ok"], true);
    assert_eq!(fake.frame()["params"]["kinds"], json!(["transcript"]));
    let prompt = json!({"cmd":"agent-session-prompt", "surface":surface,
        "prompt_id":"p1", "text":"hello", "_host_author":author, "_host_session":SESSION});
    assert_eq!(client.request(prompt)["ok"], true);
    assert_eq!(fake.frame()["params"]["_meta"]["acpmux"]["author"], author);
    let media = json!({"cmd":"agent-session-prompt", "surface":surface, "prompt_id":"media",
        "content":[{"type":"resource_link", "uri":"file:///etc/passwd", "name":"passwd"}],
        "_host_author":author, "_host_session":SESSION});
    assert_code(&client.request(media), "agent_session.not_trusted");
    let mut other = Client::connect(&mux, "proxy-unbound");
    assert_code(
        &other.request(json!({"cmd":"agent-session-observe", "surface":surface,
        "_host_author":author, "_host_session":SESSION})),
        "agent_session.not_trusted",
    );
    fake.no_frame();
}

/// A share pins one chat: once the owner rebinds the shared surface to another chat, a fresh
/// teammate attach or observe (and any frame of an attachment made before) is refused, while
/// the owner's own connection is unaffected. Only the owner reads a surface's session id.
#[test]
fn a_teammate_never_follows_a_rebound_surface_to_another_chat() {
    let fake = FakeAcpmux::start("proxy-rebound");
    let mux = mux_with(&fake, "proxy-rebound");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut owner = Client::connect(&mux, "proxy-rebound-owner");
    let of = json!({"cmd":"agent-session-of", "surface":surface});
    assert_eq!(owner.request(of.clone())["data"]["session"], SESSION);
    let mut client = Client::connect(&mux, "proxy-rebound");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let bind = json!({"cmd":"agent-session-proxy-bind", "author":author});
    assert_eq!(client.request(bind)["ok"], true);
    let mut of_bound = of.clone();
    of_bound["_host_author"] = author.clone();
    of_bound["_host_session"] = json!(SESSION);
    assert_code(&client.request(of_bound), "agent_session.not_trusted");
    let frame = |cmd: &str| {
        let mut frame =
            json!({"cmd":cmd, "surface":surface, "_host_author":author, "_host_session":SESSION});
        if cmd == "agent-session-prompt" {
            frame["prompt_id"] = json!("p1");
            frame["text"] = json!("hello");
        }
        frame
    };
    let mut unpinned = frame("agent-session-attach");
    unpinned.as_object_mut().unwrap().remove("_host_session");
    assert_code(&client.request(unpinned), "agent_session.not_shared");
    assert_eq!(client.request(frame("agent-session-attach"))["ok"], true);
    // The owner's own connection names no chat and is never pinned.
    assert_eq!(
        owner.request(json!({"cmd":"agent-session-observe", "surface":surface}))["ok"],
        true
    );
    crate::server::agent_session_attach_tests::run(
        &mux,
        json!({"cmd":"bind-conversation-tab-session","surface":surface,
            "session":"acp_session_2","expected_session":SESSION}),
    );
    for cmd in [
        "agent-session-events",
        "agent-session-prompt",
        "agent-session-cancel",
        "agent-session-attach",
        "agent-session-observe",
    ] {
        assert_code(&client.request(frame(cmd)), "agent_session.not_shared");
    }
    let mut fresh = Client::connect(&mux, "proxy-rebound-fresh");
    assert_eq!(
        fresh.request(json!({"cmd":"agent-session-proxy-bind", "author":author}))["ok"],
        true
    );
    for cmd in ["agent-session-attach", "agent-session-observe"] {
        assert_code(&fresh.request(frame(cmd)), "agent_session.not_shared");
    }
    assert_eq!(fresh.request(frame("agent-session-detach"))["ok"], true, "a detach needs no chat");
    // The owner reads the new chat, and cannot claim a pin.
    assert_eq!(owner.request(of)["data"]["session"], "acp_session_2");
    let mut claimed = json!({"cmd":"agent-session-observe", "surface":surface});
    claimed["_host_session"] = json!("acp_session_2");
    assert_code(&owner.request(claimed), "agent_session.not_trusted");
}

/// The attached session's family as acpmux knows it: a child the watch
/// answer names, and a draft record in the attach page.
fn family() -> Fixture {
    Fixture {
        page: vec![json!({"sessionId": SESSION, "seq": 2, "at": 1, "dir": "mux",
            "kind": "composer", "msg": {"text": "unsent"}})],
        watch: vec![json!({"sessionId": "acp_watched_child", "startedBy": SESSION})],
        history: vec![
            json!({"sessionId": SESSION, "seq": 1, "at": 1, "dir": "mux", "kind": "user_message"}),
            json!({"sessionId": SESSION, "seq": 2, "at": 1, "dir": "mux", "kind": "composer",
                "msg": {"text": "older draft"}}),
        ],
        ..Fixture::default()
    }
}

/// The changes of a child the watch named and of one started later.
fn child_changes(fake: &mut FakeAcpmux) {
    fake.notify(
        "_acpmux/session_changed",
        json!({"sessionId": "acp_watched_child", "kind": "status",
            "session": {"sessionId": "acp_watched_child", "startedBy": SESSION}}),
    );
    fake.notify(
        "_acpmux/session_changed",
        json!({"sessionId": "acp_new_child", "kind": "added",
            "session": {"sessionId": "acp_new_child", "spawnedBy": SESSION}}),
    );
}

fn kinds(page: &Value) -> Vec<String> {
    let events = page["data"]["events"].as_array().cloned().unwrap_or_default();
    events.iter().map(|e| e["kind"].as_str().unwrap_or_default().to_owned()).collect()
}

/// The owner's own attachment, on the same fake answers, gets the draft in
/// its page and both children's changes: the fixture really names them.
#[test]
fn the_owners_attachment_sees_the_familys_drafts_and_children() {
    use crate::server::agent_session_attach_tests::WAIT;
    let mut fake = FakeAcpmux::start_with("proxy-owner", family());
    let mux = mux_with(&fake, "proxy-owner");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut client = Client::connect(&mux, "proxy-owner");
    let page = client.request(json!({"cmd":"agent-session-attach", "surface":surface}));
    assert_eq!(kinds(&page), ["user_message", "composer"]);
    let older = client.request(json!({"cmd":"agent-session-events", "surface":surface,
        "before_seq": 3}));
    assert_eq!(kinds(&older), ["user_message", "composer"], "{older}");
    child_changes(&mut fake);
    for child in ["acp_watched_child", "acp_new_child"] {
        let change = client.named_event("agent-session-changed", WAIT).expect("a child change");
        assert_eq!(change["change"]["sessionId"], child);
    }
}

/// A bound (teammate) attachment gets no draft record in its page or live,
/// hears no descendant's change (one the watch named, or one started
/// later), lists no descendants and answers no asks.
#[test]
fn a_teammate_attachment_never_sees_drafts_or_descendants() {
    use crate::server::agent_session_attach_tests::WAIT;
    let mut fake = FakeAcpmux::start_with("proxy-private", family());
    let mux = mux_with(&fake, "proxy-private");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut client = Client::connect(&mux, "proxy-private");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    assert_eq!(
        client.request(json!({"cmd":"agent-session-proxy-bind", "author":author}))["ok"],
        true
    );
    // A bound link cannot ask for presence; even one that had the capability gets none.
    let info = client.request(json!({"cmd":"set-client-info","name":"proxy",
        "capabilities":[AGENT_SESSION_PRESENCE_CAPABILITY]}));
    assert_code(&info, "agent_session.not_trusted");
    let bound =
        *mux.control_clients().agent_sessions.proxy_authors.lock().unwrap().keys().next().unwrap();
    mux.control_clients()
        .set_info(bound, None, None, Some(vec![AGENT_SESSION_PRESENCE_CAPABILITY.to_owned()]))
        .unwrap();
    let attach = json!({"cmd":"agent-session-attach", "surface":surface, "_host_author":author, "_host_session":SESSION});
    let page = client.request(attach);
    assert_eq!(kinds(&page), ["user_message"], "the replayed draft is dropped");
    let older = client.request(json!({"cmd":"agent-session-events", "surface":surface,
        "before_seq": 3, "_host_author":author, "_host_session":SESSION}));
    assert_eq!(kinds(&older), ["user_message"], "a history page drops the draft: {older}");
    let record = |seq: u64, kind: &str| json!({"sessionId": SESSION, "seq": seq, "at": 1, "dir": "mux", "kind": kind});
    fake.notify("_acpmux/event", record(3, "composer"));
    child_changes(&mut fake);
    // The chat's own change reaches the teammate, cut to what the chat shows.
    fake.notify(
        "_acpmux/session_changed",
        json!({"sessionId": SESSION, "kind": "status", "seq": 3, "peer": "owner-mini",
            "session": {"sessionId": SESSION, "status": "idle", "cwd": "/Users/owner/secret",
            "tags": {"lane": "x"}}}),
    );
    fake.notify(
        "_acpmux/presence",
        json!({"sessionId": SESSION, "participants": [{"id": "owner", "name": "Owner"}]}),
    );
    fake.notify("_acpmux/event", record(4, "user_message"));
    // Every event up to the prompt record, in order (the fake's own replies may come first):
    // none is the draft, the chat's presence or a child's change.
    let mut own_change = None;
    loop {
        let event = client.event(WAIT).expect("the prompt record");
        if event["event"] == "agent-session-changed" {
            assert_eq!(event["change"]["sessionId"], SESSION, "no descendant reaches a teammate");
            own_change = Some(event["change"].clone());
        }
        assert_ne!(event["record"]["kind"], "composer", "the draft never arrives");
        assert_ne!(event["event"], "agent-session-presence", "no presence reaches a teammate");
        if event["event"] == "agent-session-record" && event["record"]["kind"] == "user_message" {
            break;
        }
    }
    assert!(client.event(Duration::from_millis(300)).is_none(), "nothing after the prompt record");
    assert_eq!(
        own_change,
        Some(json!({"sessionId": SESSION, "kind": "status", "seq": 3,
            "session": {"sessionId": SESSION, "status": "idle"}})),
        "no peer, folder or tags reach a teammate"
    );
    let children = json!({"cmd":"agent-session-children", "surface":surface, "_host_author":author, "_host_session":SESSION});
    assert_code(&client.request(children), "agent_session.not_trusted");
    let answer = json!({"cmd":"agent-session-permission", "surface":surface,
        "permission_id":"perm_attach", "option_id":"allow", "_host_author":author, "_host_session":SESSION});
    assert_code(&client.request(answer), "agent_session.not_trusted");
    // Its typing or view would count as the owner's: refused, and nothing reaches acpmux.
    for frame in [
        json!({"cmd":"agent-session-context", "surface":surface, "op":"get",
            "_host_author":author, "_host_session":SESSION}),
        json!({"cmd":"agent-session-context", "surface":surface, "op":"set", "scope":"user", "text":"edit",
            "_host_author":author, "_host_session":SESSION}),
        // A side question approves reads on the owner's machine: the owner's alone.
        json!({"cmd":"agent-session-btw", "surface":surface, "question":"why?",
            "_host_author":author, "_host_session":SESSION}),
        json!({"cmd":"agent-session-typing", "surface":surface, "on":true,
            "_host_author":author, "_host_session":SESSION}),
        json!({"cmd":"agent-session-view", "surface":surface, "visible":true,
            "_host_author":author, "_host_session":SESSION}),
    ] {
        assert_code(&client.request(frame), "agent_session.not_trusted");
    }
}

/// A teammate that disconnects while acpmux answers the attach (the
/// binding is forgotten then) still has its author on the session watch:
/// the author is read on the request, not after.
#[test]
fn a_disconnect_during_attach_never_unstamps_the_watch() {
    let (open, gate) = std::sync::mpsc::channel();
    let fixture = Fixture { attach_gate: Some(Arc::new(Mutex::new(gate))), ..Fixture::default() };
    let fake = FakeAcpmux::start_with("proxy-gone", fixture);
    let mux = mux_with(&fake, "proxy-gone");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut client = Client::connect(&mux, "proxy-gone");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    assert_eq!(
        client.request(json!({"cmd":"agent-session-proxy-bind", "author":author}))["ok"],
        true
    );
    client
        .send(json!({"cmd":"agent-session-attach", "surface":surface, "_host_author":author, "_host_session":SESSION}));
    assert_eq!(fake.raw_frame()["method"], "_acpmux/attach");
    drop(client);
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while author_of(&mux).is_some() {
        assert!(std::time::Instant::now() < deadline, "the disconnect forgets the binding");
        std::thread::sleep(Duration::from_millis(5));
    }
    open.send(()).unwrap();
    // The worker goes on to the watch or stops; whatever reaches acpmux carries the author.
    while let Some(frame) = fake.next_frame(Duration::from_millis(500)) {
        assert_eq!(frame["params"]["_meta"]["acpmux"]["author"], author, "{frame}");
    }
}

/// A teammate's link reaches the six shared-chat verbs and nothing else: not start, trust,
/// media, children, permission, typing or view, and no other daemon command. A `_host_` field
/// other than the proxy's two is refused on any connection.
#[test]
fn a_teammate_link_reaches_only_the_shared_chats_verbs() {
    let fake = FakeAcpmux::start("proxy-only");
    let mux = mux_with(&fake, "proxy-only");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut owner = Client::connect(&mux, "proxy-only-owner");
    let mut forged = json!({"cmd":"agent-session-of", "surface":surface, "_host_fake":true});
    assert_code(&owner.request(forged.clone()), "agent_session.not_trusted");
    assert_eq!(owner.request(json!({"cmd":"list-workspaces"}))["ok"], true, "the owner is served");
    let mut client = Client::connect(&mux, "proxy-only");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let bind = json!({"cmd":"agent-session-proxy-bind", "author":author});
    assert_eq!(client.request(bind)["ok"], true);
    let pinned = |mut frame: Value| {
        frame["surface"] = json!(surface);
        frame["_host_author"] = author.clone();
        frame["_host_session"] = json!(SESSION);
        frame
    };
    assert_eq!(client.request(pinned(json!({"cmd":"agent-session-attach"})))["ok"], true);
    for frame in [
        json!({"cmd":"agent-session-trust", "cwd":"/tmp"}),
        json!({"cmd":"agent-session-start", "cwd":"/tmp"}),
        json!({"cmd":"agent-session-media", "media_id":"m1"}),
        json!({"cmd":"agent-session-children"}),
        // A fork and a side chat are the owner's.
        json!({"cmd":"agent-session-fork", "through_seq":1}),
        json!({"cmd":"agent-session-side", "live":true}),
        json!({"cmd":"agent-session-side", "live":true, "prompt":"x", "prompt_id":"p"}),
        json!({"cmd":"agent-session-permission", "permission_id":"perm_attach", "option_id":"allow"}),
        json!({"cmd":"agent-session-typing", "on":true}),
        json!({"cmd":"agent-session-view", "visible":true}),
        json!({"cmd":"agent-session-btw", "question":"why?"}),
    ] {
        let reply = client.request(pinned(frame.clone()));
        assert_code(&reply, "agent_session.not_trusted");
    }
    for frame in [
        json!({"cmd":"list-workspaces"}),
        json!({"cmd":"identify"}),
        json!({"cmd":"subscribe"}),
        json!({"protocol":"cmux.protocol/2", "type":"request",
            "operation":"agent_session.trust.get", "params":{"cwd":"/tmp"}}),
        json!({"protocol":"cmux.protocol/2", "type":"request",
            "operation":"workspace.create", "params":{}}),
    ] {
        assert_code(&client.request(frame), "agent_session.not_trusted");
    }
    forged["_host_author"] = author.clone();
    forged["_host_session"] = json!(SESSION);
    forged["cmd"] = json!("agent-session-events");
    assert_code(&client.request(forged), "agent_session.not_trusted");
    // Still attached and served for the shared chat's own verbs.
    assert_eq!(client.request(pinned(json!({"cmd":"agent-session-events"})))["ok"], true);
}

/// The owner rebinds the shared surface while acpmux answers a teammate's attach: the page
/// (and the attachment) never reach the teammate.
#[test]
fn a_rebind_during_a_teammate_attach_refuses_the_page() {
    let (open, gate) = std::sync::mpsc::channel();
    let fixture = Fixture { attach_gate: Some(Arc::new(Mutex::new(gate))), ..Fixture::default() };
    let fake = FakeAcpmux::start_with("proxy-race", fixture);
    let mux = mux_with(&fake, "proxy-race");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut client = Client::connect(&mux, "proxy-race");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    assert_eq!(
        client.request(json!({"cmd":"agent-session-proxy-bind", "author":author}))["ok"],
        true
    );
    let attach = client.send(json!({"cmd":"agent-session-attach", "surface":surface,
        "_host_author":author, "_host_session":SESSION}));
    assert_eq!(fake.raw_frame()["method"], "_acpmux/attach");
    crate::server::agent_session_attach_tests::run(
        &mux,
        json!({"cmd":"bind-conversation-tab-session","surface":surface,
            "session":"acp_session_2","expected_session":SESSION}),
    );
    open.send(()).unwrap();
    assert_code(&client.answer(attach), "agent_session.not_shared");
    assert!(
        client.named_event("agent-session-record", Duration::from_millis(300)).is_none(),
        "no record of the chat follows"
    );
}

/// A remote-relay connection never binds a proxy identity nor reads a surface's session.
#[test]
fn a_remote_relay_connection_cannot_bind_or_read_a_session() {
    let fake = FakeAcpmux::start("proxy-remote");
    let mux = mux_with(&fake, "proxy-remote");
    let surface = agent_tab(&mux, Some(SESSION));
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let remote = mux.control_clients().register(ClientTransport::Remote, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    let author =
        json!({"id":"tailnet:person@example.com", "login":"person@example.com", "node":"n"});
    for frame in [
        json!({"id":1, "cmd":"agent-session-proxy-bind", "author":author}),
        json!({"id":2, "cmd":"agent-session-of", "surface":surface}),
    ] {
        handle_connection_frame(
            &mux,
            remote,
            ClientTransport::Remote,
            &frame.to_string(),
            &writer,
            &scheduler,
        );
    }
    while let Some(line) = outbound.try_pop() {
        assert!(!line.contains(SESSION), "no session id reaches a remote client: {line}");
    }
    assert!(author_of(&mux).is_none(), "no identity is bound");
    fake.no_connection();
}

/// A bind is a link's first line only, and carries no host markers: a connection that
/// subscribed or asked anything first keeps no daemon state into a teammate's session.
#[test]
fn a_bind_is_the_first_line_and_names_no_host_marker() {
    let fake = FakeAcpmux::start("proxy-first");
    let mux = mux_with(&fake, "proxy-first");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let bind = json!({"cmd":"agent-session-proxy-bind", "author":author});
    let mut late = Client::connect(&mux, "proxy-first-late");
    assert_eq!(late.request(json!({"cmd":"list-workspaces"}))["ok"], true);
    assert_code(&late.request(bind.clone()), "agent_session.not_trusted");
    for marker in ["_host_fake", "_host_author", "_host_session"] {
        let mut marked = bind.clone();
        marked[marker] = json!("x");
        let mut client = Client::connect(&mux, "proxy-first-marked");
        assert_code(&client.request(marked), "agent_session.not_trusted");
    }
    assert!(author_of(&mux).is_none(), "nothing bound");
    let mut first = Client::connect(&mux, "proxy-first-ok");
    assert_eq!(first.request(bind)["ok"], true);
}

/// The chat a teammate's request names is the one `check` validated: an attach, a page or a
/// command for an attachment of another chat is refused, never followed to a rebound chat.
#[test]
fn a_teammate_request_uses_the_validated_pin() {
    let fake = FakeAcpmux::start("proxy-pin");
    let mux = mux_with(&fake, "proxy-pin");
    let surface = agent_tab(&mux, Some(SESSION));
    let socket = mux.control_clients().agent_sessions.socket().unwrap();
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let params: PageParams = serde_json::from_value(json!({"surface": surface})).unwrap();
    // The tab shows SESSION, but the request was validated for another chat (a rebind landed
    // between the check and the attach's own read).
    attach(
        &mux,
        client,
        Some(json!(1)),
        AcpmuxSocket::local(socket),
        params,
        false,
        Some(author),
        Some("acp_other".into()),
        &writer,
    );
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let reply = loop {
        if let Some(line) = outbound.try_pop() {
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == 1 {
                break reply;
            }
        }
        assert!(std::time::Instant::now() < deadline, "the attach is answered");
        std::thread::sleep(Duration::from_millis(5));
    };
    assert_code(&reply, "agent_session.not_shared");
    fake.no_connection();
}

/// A rebind while acpmux answers a history page or a repeated attach of a teammate's existing
/// attachment refuses the page.
#[test]
fn a_rebind_during_a_teammate_page_refuses_it() {
    let (open, gate) = std::sync::mpsc::channel();
    let fixture = Fixture { attach_gate: Some(Arc::new(Mutex::new(gate))), ..Fixture::default() };
    let fake = FakeAcpmux::start_with("proxy-page", fixture);
    let mux = mux_with(&fake, "proxy-page");
    let surface = agent_tab(&mux, Some(SESSION));
    let mut client = Client::connect(&mux, "proxy-page");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    assert_eq!(
        client.request(json!({"cmd":"agent-session-proxy-bind", "author":author}))["ok"],
        true
    );
    let frame = json!({"cmd":"agent-session-attach", "surface":surface,
        "_host_author":author, "_host_session":SESSION});
    open.send(()).unwrap();
    assert_eq!(client.request(frame.clone())["ok"], true);
    // Attached: a second attach only pages, through the same gated acpmux answer.
    while fake.next_frame(Duration::from_millis(300)).is_some() {}
    let again = client.send(frame);
    assert_eq!(fake.raw_frame()["method"], "_acpmux/attach");
    crate::server::agent_session_attach_tests::run(
        &mux,
        json!({"cmd":"bind-conversation-tab-session","surface":surface,
            "session":"acp_session_2","expected_session":SESSION}),
    );
    open.send(()).unwrap();
    assert_code(&client.answer(again), "agent_session.not_shared");
}

/// A rebind waits for a write to or for a teammate's attachment that already checked its tab
/// (held here as that write would hold it), so none lands after the tab shows another chat.
#[test]
fn a_rebind_waits_for_a_teammate_write_in_flight() {
    let fake = FakeAcpmux::start("proxy-atomic");
    let mux = mux_with(&fake, "proxy-atomic");
    let surface = agent_tab(&mux, Some(SESSION));
    let in_flight = mux.control_clients().agent_sessions.shared();
    let (done, rebound) = std::sync::mpsc::channel();
    let rebinder = mux.clone();
    let thread = std::thread::spawn(move || {
        crate::server::agent_session_attach_tests::run(
            &rebinder,
            json!({"cmd":"bind-conversation-tab-session","surface":surface,
                "session":"acp_session_2","expected_session":SESSION}),
        );
        done.send(()).unwrap();
    });
    assert!(
        rebound.recv_timeout(Duration::from_millis(300)).is_err(),
        "the rebind waits for the write in flight"
    );
    assert_eq!(tab_session(&mux, surface).as_deref(), Some(SESSION), "the tab still shows it");
    drop(in_flight);
    rebound.recv_timeout(Duration::from_secs(5)).expect("the rebind lands after the write");
    thread.join().unwrap();
    assert_eq!(tab_session(&mux, surface).as_deref(), Some("acp_session_2"));
}

/// A blank line is a line: a bind after one is refused.
#[test]
fn a_bind_after_a_blank_line_is_refused() {
    let fake = FakeAcpmux::start("proxy-blank");
    let mux = mux_with(&fake, "proxy-blank");
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let mut client = Client::connect(&mux, "proxy-blank");
    client.raw("\n");
    let bind = json!({"cmd":"agent-session-proxy-bind", "author":author});
    assert_code(&client.request(bind), "agent_session.not_trusted");
    assert!(author_of(&mux).is_none(), "nothing bound");
}

fn author_of(mux: &Mux) -> Option<Value> {
    let authors = mux.control_clients().agent_sessions.proxy_authors.lock().unwrap();
    authors.values().next().cloned()
}

/// A WebSocket connection cannot bind a proxy identity: the frame goes
/// through the connection dispatch the WebSocket listener runs.
#[test]
fn a_websocket_connection_cannot_bind_a_proxy_identity() {
    let fake = FakeAcpmux::start("proxy-websocket");
    let mux = mux_with(&fake, "proxy-websocket");
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let websocket = mux.control_clients().register(ClientTransport::WebSocket, writer.clone());
    let scheduler =
        Arc::new(ConnectionSurfaceScheduler::new(mux.surface_operation_admission.clone()));
    let author = json!({"id":"tailnet:person@example.com", "login":"person@example.com"});
    let bind = json!({"id":1, "cmd":"agent-session-proxy-bind", "author":author});
    let open = handle_connection_frame(
        &mux,
        websocket,
        ClientTransport::WebSocket,
        &bind.to_string(),
        &writer,
        &scheduler,
    );
    assert!(open);
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let reply = loop {
        if let Some(line) = outbound.try_pop() {
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == 1 {
                break reply;
            }
        }
        assert!(std::time::Instant::now() < deadline, "the bind is answered");
        std::thread::sleep(Duration::from_millis(5));
    };
    assert_code(&reply, "agent_session.not_trusted");
    fake.no_connection();
}

/// `labs.chatMultiplayer` (design chat-multiplayer phase 1b): a bind that asks for presence lists
/// `agent-session-presence-v1` and lets the tailnet teammate's view and typing through, stamped
/// with the bound author. A bind without it is today's: no presence capability, both refused.
#[test]
fn a_teammate_bind_with_presence_views_and_types_as_itself() {
    use crate::server::agent_session_attach_tests::WAIT;
    let mut fake = FakeAcpmux::start("proxy-presence");
    let mux = mux_with(&fake, "proxy-presence");
    let surface = agent_tab(&mux, Some(SESSION));
    let author = json!({"id":"tailnet:person@example.com", "name":"person@example.com",
        "login":"person@example.com", "node":"laptop"});
    let pinned = |mut frame: Value| {
        frame["surface"] = json!(surface);
        frame["_host_author"] = author.clone();
        frame["_host_session"] = json!(SESSION);
        frame
    };
    let presence = AGENT_SESSION_PRESENCE_CAPABILITY;

    // Off: no presence capability, view and typing refused as before.
    let mut off = Client::connect(&mux, "proxy-presence-off");
    let ack = off.request(json!({"cmd":"agent-session-proxy-bind", "author":author}));
    assert_eq!(ack["ok"], true);
    assert!(!ack["data"]["capabilities"].as_array().unwrap().iter().any(|c| c == presence));
    for frame in [
        json!({"cmd":"agent-session-typing", "on":true}),
        json!({"cmd":"agent-session-view", "visible":true}),
    ] {
        assert_code(&off.request(pinned(frame)), "agent_session.not_trusted");
    }

    // On: the ack lists it, and both reach acpmux as the teammate's.
    let mut on = Client::connect(&mux, "proxy-presence-on");
    let ack =
        on.request(json!({"cmd":"agent-session-proxy-bind", "author":author, "presence":true}));
    assert_eq!(ack["ok"], true, "{ack}");
    assert!(ack["data"]["capabilities"].as_array().unwrap().iter().any(|c| c == presence));
    assert_eq!(on.request(pinned(json!({"cmd":"agent-session-attach"})))["ok"], true);
    for _ in 0..2 {
        let _ = fake.raw_frame();
    }
    for (frame, method) in [
        (json!({"cmd":"agent-session-typing", "on":true}), "_acpmux/typing"),
        (json!({"cmd":"agent-session-view", "visible":true}), "_acpmux/view"),
    ] {
        let reply = on.request(pinned(frame));
        assert_eq!(reply["ok"], true, "{reply}");
        let sent = fake.frame();
        assert_eq!(sent["method"], json!(method));
        assert_eq!(sent["params"]["_meta"]["acpmux"]["author"], author);
    }
    // The switch adds no other verb.
    assert_code(
        &on.request(pinned(json!({"cmd":"agent-session-permission",
            "permission_id":"perm_attach", "option_id":"allow"}))),
        "agent_session.not_trusted",
    );
    // And who is here comes back to the teammate, so it sees the owner's face too.
    let people = json!({"sessionId": SESSION, "participants": [
        {"id": "owner", "name": "Owner", "viewing": true, "typing": false},
        {"id": "tailnet:person@example.com", "name": "person@example.com", "viewing": true}]});
    fake.notify("_acpmux/presence", people.clone());
    let event = loop {
        let event = on.event(WAIT).expect("the chat's presence reaches the teammate");
        if event["event"] == "agent-session-presence" {
            break event;
        }
    };
    assert_eq!(event["surface"], json!(surface));
    assert_eq!(event["presence"], people);
}
