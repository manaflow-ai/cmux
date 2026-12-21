use super::*;

/// The file the fake Antigravity agent reads at each load for the turns another process ran
/// since (`FAKE_LOAD_REPLAY_FILE`: one `prompt<TAB>reply` per line).
fn later_turns(root: &std::path::Path) -> std::path::PathBuf {
    root.join("later-turns.tsv")
}

/// A hub whose fake harness is Antigravity-family and replays a past turn on its load, and a
/// fixture Antigravity store holding one conversation file (`conversations/<id>.db`).
/// Returns the hub, a client, the temp root, a project folder and the conversation's id.
async fn antigravity_setup()
-> (Arc<Hub>, TestClient, std::path::PathBuf, std::path::PathBuf, String) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let root =
        std::path::PathBuf::from("/tmp").join(format!("acpmux-adopt-agy-{}", uuid::Uuid::now_v7()));
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::from([
            ("FAKE_LOAD_REPLAY_REPLY".to_owned(), "an earlier reply".to_owned()),
            // What a terminal ran since, when a test writes it (`later_turns`).
            ("FAKE_LOAD_REPLAY_FILE".to_owned(), later_turns(&root).display().to_string()),
        ]),
        description: None,
        fallback: None,
        family: Some("antigravity".into()),
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("fakeagy".to_owned(), profile)]),
        default_harness: Some("fakeagy".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);

    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let id = session_id();
    let conversations = root.join("antigravity/conversations");
    std::fs::create_dir_all(&conversations).unwrap();
    std::fs::write(conversations.join(format!("{id}.db")), b"").unwrap();
    hub.set_harness_homes(HarnessHomes {
        claude: root.join("claude"),
        codex: root.join("codex"),
        antigravity: root.join("antigravity"),
        antigravity_desktop: root.join("antigravity-desktop"),
    });

    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    client
        .request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}))
        .await
        .unwrap();
    (hub, client, root, project, id)
}

/// An Antigravity conversation started in a terminal opens as a chat: found by its file in the
/// store, loaded by the agent itself (ACP `session/load`), in the folder the adopt names (the
/// store records none acpmux reads), and it shows the turns the agent replayed on that load.
#[tokio::test]
async fn an_antigravity_chat_adopts_by_its_conversation_file_and_shows_its_replayed_past() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let meta = session.meta();
    assert_eq!(meta.agent_session_id.as_deref(), Some(chat.as_str()));
    assert_eq!(meta.cwd, project);
    let events = hub.events(&session.id, 0, 10_000).unwrap();
    assert!(events.iter().any(|e| e.dir == "out" && e.kind == "session/load"));
    assert!(!events.iter().any(|e| e.dir == "out" && e.kind == "session/new"));
    // The log keeps nothing of the replay itself; the turn built from it is what a client
    // draws, in a live turn's order.
    let shown: Vec<&str> = events
        .iter()
        .filter(|e| {
            matches!(
                e.kind.as_str(),
                "turn_started"
                    | "user_message"
                    | "agent_message_chunk"
                    | "turn_end"
                    | "turn_result"
            )
        })
        .map(|e| e.kind.as_str())
        .collect();
    assert_eq!(
        shown,
        ["turn_started", "user_message", "agent_message_chunk", "turn_end", "turn_result"]
    );
    let prompt = events.iter().find(|e| e.kind == "user_message").unwrap();
    assert_eq!(prompt.msg["text"], "replayed");
    let answer = events.iter().find(|e| e.kind == "agent_message_chunk").unwrap();
    assert_eq!(answer.msg["params"]["update"]["content"]["text"], "an earlier reply");
    assert_eq!(meta.title.as_deref(), Some("replayed"));

    // Adopting the same conversation again opens the same chat, and its past is not doubled.
    let again = c.request(method::SESSION_NEW, adopt("fakeagy", &chat)).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    let prompts = hub
        .events(&session.id, 0, 10_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "user_message")
        .count();
    assert_eq!(prompts, 1);
    let _ = std::fs::remove_dir_all(root);
}

/// Fails closed, as every adopt does: a conversation the Antigravity store lacks is refused
/// before any agent starts, and a watch (which follows a transcript acpmux reads) is refused.
#[tokio::test]
async fn an_antigravity_adopt_refuses_an_unknown_conversation_and_a_watch() {
    let (hub, mut c, root, _, chat) = antigravity_setup().await;
    let missing = "0199a1b2-0000-7000-8000-000000000000";
    let unknown = c.request(method::SESSION_NEW, adopt("fakeagy", missing)).await;
    assert!(unknown.unwrap_err().contains("no antigravity session"));
    let mut watch = adopt("fakeagy", &chat);
    watch["_meta"]["acpmux"]["adopt"]["watch"] = json!(true);
    let refused = c.request(method::SESSION_NEW, watch).await.unwrap_err();
    assert!(refused.contains("only Claude Code and Codex chats can be watched"), "{refused}");
    assert!(hub.sessions().is_empty());
    let _ = std::fs::remove_dir_all(root);
}

/// The texts of the prompts chat `id` shows, oldest first.
fn shown_prompts(hub: &Hub, id: &str) -> Vec<String> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "user_message")
        .filter_map(|e| e.msg["text"].as_str().map(str::to_owned))
        .collect()
}

/// A process the tests name as a terminal's Antigravity: a script called `agy` that runs until it
/// is told to stop (`/bin/sh <root>/agy`).
fn fake_terminal_agy(root: &std::path::Path) -> std::process::Child {
    let script = root.join("agy");
    // It waits on a pipe nobody writes, with no child process: an agent that runs a process it
    // started is not ended unasked (`terminal.works_below`).
    let waits = "#!/bin/sh\nmkfifo \"$0.wait\" 2>/dev/null\nread _ < \"$0.wait\"\n";
    std::fs::write(&script, waits).unwrap();
    std::process::Command::new("/bin/sh").arg(&script).spawn().unwrap()
}

/// `endsTerminal` for `child`, seen now, as the app names a terminal's agent.
fn ends_terminal(child: &std::process::Child) -> Value {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    json!({"pid": child.id(), "seenMs": u64::try_from(now.as_millis()).unwrap()})
}

/// Whether `child` has exited.
fn exited(child: &mut std::process::Child) -> bool {
    child.try_wait().unwrap().is_some()
}

/// Only one process runs an Antigravity conversation. The chat hands it to a terminal and waits:
/// it takes no prompt and is tagged as held. When the terminal's process exits, the chat takes
/// the conversation back with no gesture and shows the turn the terminal ran, once.
#[tokio::test]
async fn an_antigravity_chat_takes_its_conversation_back_when_the_terminal_ends() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(shown_prompts(&hub, &id), ["replayed"]);

    let mut terminal = fake_terminal_agy(&root);
    let released = hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    assert_eq!(released["resume"]["argv"], json!(["agy", "--conversation", chat]));
    // Antigravity names no conversation when it starts: the resume tells the terminal's cmux.
    assert_eq!(released["resume"]["report"]["agent"], "antigravity", "{released}");
    assert_eq!(released["resume"]["report"]["payload"]["conversation_id"], json!(chat));
    let watching = session.meta().watching.expect("the chat waits on the terminal");
    assert_eq!(watching.owner.as_ref().map(|o| o.pid), Some(terminal.id()));
    assert!(watching.terminal.is_none(), "no prompt of the chat goes into that terminal");
    assert_eq!(session.meta().tags.get("held").map(|t| t.value.as_str()), Some("terminal"));
    let refused = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "from the chat"}]}),
        )
        .await;
    assert!(refused.is_err(), "the chat takes no prompt while the terminal holds the conversation");

    // The terminal runs a turn, then its agent ends.
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();
    terminal.kill().unwrap();
    terminal.wait().unwrap();
    for _ in 0..1000 {
        if shown_prompts(&hub, &id).len() == 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    assert!(session.meta().watching.is_none(), "the chat runs its conversation again");
    assert!(!session.meta().tags.contains_key("held"));
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert!(events.iter().any(|e| e.kind == "watch_taken_over"));
    // A switch that asks for the conversation after that finds nothing to take, and says so by
    // a reason the app reads as done (never a failure shown to the person).
    let nothing = hub.watch_take_over(&session, acpmux::adopt::IfLive::Refuse, None).await;
    let reason = nothing.unwrap_err().data.and_then(|d| d["reason"].as_str().map(str::to_owned));
    assert_eq!(reason.as_deref(), Some("watch.not_watching"));
    let _ = std::fs::remove_dir_all(root);
}

/// Switch to Chat on a terminal that runs an Antigravity conversation: the adopt names the
/// terminal's process, acpmux ends it, and only then loads the conversation. A process that is
/// not the agent is never signalled, and nothing opens.
#[tokio::test]
async fn an_antigravity_adopt_ends_the_terminal_agent_it_names_and_no_other_process() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut other = std::process::Command::new("sleep").arg("30").spawn().unwrap();
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&other);
    let refused = c.request(method::SESSION_NEW, params.clone()).await.unwrap_err();
    assert!(refused.contains("does not run this antigravity conversation"), "{refused}");
    assert!(!exited(&mut other), "a process that is not the agent keeps running");
    assert!(hub.sessions().is_empty());
    other.kill().unwrap();
    other.wait().unwrap();

    let mut terminal = fake_terminal_agy(&root);
    params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&terminal);
    let s = c.request(method::SESSION_NEW, params.clone()).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    assert!(exited(&mut terminal), "the terminal's agent ended before the chat loaded");
    assert_eq!(shown_prompts(&hub, &id), ["replayed"]);

    // The process is gone at a second adopt (after Trust, the page adopts again): no error.
    let again = c.request(method::SESSION_NEW, params).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    let _ = std::fs::remove_dir_all(root);
}

/// A terminal that waits for the chat's turn can go first (the person interrupted its
/// `acpmux resume-here`, or closed its tab). The release ends there: the chat's agent is not
/// stopped for a process that is gone, and the chat runs its conversation as before.
#[tokio::test]
async fn a_release_whose_terminal_went_while_it_waited_hands_nothing_over() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let said = |text: &str| json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});

    let mut terminal = fake_terminal_agy(&root);
    let pid = terminal.id();
    let turn = c.request(method::SESSION_PROMPT, said("work-for: 3"));
    let hand_off = async {
        for _ in 0..1000 {
            if hub.session_summary(&session)["status"] == "running" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let (waiter, waits_for) = (hub.clone(), session.clone());
        let release =
            tokio::spawn(
                async move { waiter.release_to_watch(&waits_for, Some(pid), false).await },
            );
        terminal.kill().unwrap();
        terminal.wait().unwrap();
        tokio::time::timeout(Duration::from_secs(20), release).await.unwrap().unwrap()
    };
    let (turn, released) = tokio::join!(turn, hand_off);
    let refused = released.expect_err("no process is left to take the conversation");
    let reason = refused.data.as_ref().and_then(|d| d["reason"].as_str());
    assert_eq!(reason, Some("watch.requester_gone"), "{refused:?}");
    turn.expect("the chat's turn ran to its end");
    assert!(session.meta().watching.is_none(), "the chat still runs its conversation");
    assert!(!session.meta().tags.contains_key("held"), "{:?}", session.meta().tags);
    // Its agent was never stopped: the next prompt runs at once.
    c.request(method::SESSION_PROMPT, said("after")).await.expect("the chat takes a prompt");
    let _ = std::fs::remove_dir_all(root);
}

/// Only one process runs an Antigravity conversation. A chat that runs it is not released to a
/// terminal while another terminal outside acpmux still runs the same conversation (resumed
/// there by hand): the chat's agent keeps running, and no second terminal starts on it.
#[tokio::test]
async fn an_antigravity_chat_is_not_released_while_another_terminal_runs_its_conversation() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let session = hub.resolve(s["sessionId"].as_str().unwrap()).unwrap();
    // A terminal that runs the conversation beside the chat: its command names it.
    let script = root.join("agy");
    // It waits on a pipe nobody writes, with no child process: an agent that runs a process it
    // started is not ended unasked (`terminal.works_below`).
    let waits = "#!/bin/sh\nmkfifo \"$0.wait\" 2>/dev/null\nread _ < \"$0.wait\"\n";
    std::fs::write(&script, waits).unwrap();
    let mut beside = std::process::Command::new("/bin/sh")
        .args([script.to_str().unwrap(), "--conversation", &chat])
        .spawn()
        .unwrap();
    let mut terminal = fake_terminal_agy(&root);
    let refused = hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap_err();
    let reason = refused.data.as_ref().and_then(|d| d["reason"].as_str());
    assert_eq!(reason, Some("adopt.live"), "{refused:?}");
    assert!(session.meta().watching.is_none(), "the chat still runs its conversation");
    // Once that terminal's agent is gone, the hand-off goes through.
    beside.kill().unwrap();
    beside.wait().unwrap();
    let released = hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    assert_eq!(released["resume"]["argv"], json!(["agy", "--conversation", chat]));
    terminal.kill().unwrap();
    terminal.wait().unwrap();
    let _ = std::fs::remove_dir_all(root);
}

/// An adopt that names a conversation no store holds (a wrong id, a terminal agent's process
/// marker) is refused before anything ends: the terminal's agent keeps running, so a switch
/// that cannot open the chat never costs the person their terminal session.
#[tokio::test]
async fn an_antigravity_adopt_of_no_conversation_leaves_the_terminal_agent_running() {
    let (hub, mut c, root, project, _) = antigravity_setup().await;
    let mut terminal = fake_terminal_agy(&root);
    for (id, why) in [
        ("0199a1b2-0000-7000-8000-000000000000", "no antigravity session"),
        ("pid:4242", "is not a session id"),
    ] {
        let mut params = adopt("fakeagy", id);
        params["cwd"] = json!(project);
        params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&terminal);
        let refused = c.request(method::SESSION_NEW, params).await.unwrap_err();
        assert!(refused.contains(why), "{refused}");
        assert!(!exited(&mut terminal), "the terminal's agent keeps running ({id})");
    }
    assert!(hub.sessions().is_empty());
    terminal.kill().unwrap();
    terminal.wait().unwrap();
    let _ = std::fs::remove_dir_all(root);
}

/// Switch to Chat on the terminal a chat handed its Antigravity conversation to: the same chat
/// opens (never a second one), the terminal's agent ends, and the chat shows what it ran.
#[tokio::test]
async fn an_antigravity_adopt_from_the_terminal_gives_the_conversation_back_to_its_chat() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params.clone()).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let mut terminal = fake_terminal_agy(&root);
    hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&terminal);
    let again = c.request(method::SESSION_NEW, params).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    assert!(exited(&mut terminal));
    for _ in 0..1000 {
        if shown_prompts(&hub, &id).len() == 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    assert!(session.meta().watching.is_none());
    assert_eq!(hub.sessions().len(), 1);
    let _ = std::fs::remove_dir_all(root);
}

/// Waits until chat `id` shows `count` prompts (a load's replay became turns), at most 10 s.
async fn until_prompts(hub: &Hub, id: &str, count: usize) {
    for _ in 0..1000 {
        if shown_prompts(hub, id).len() == count {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// The chat's own Switch to Chat has the chat and not its terminal: `endsOwner` ends the
/// terminal process acpmux itself recorded when the chat handed the conversation over, and the
/// chat then shows what that terminal ran. Asked again with the owner gone, it ends nothing.
#[tokio::test]
async fn a_held_antigravity_chat_takes_its_conversation_back_from_the_owner_acpmux_recorded() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let mut terminal = fake_terminal_agy(&root);
    hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    c.request("_acpmux/watch_take_over", json!({"sessionId": id, "endsOwner": true}))
        .await
        .unwrap();
    assert!(exited(&mut terminal), "the recorded owner ended before the chat loaded");
    until_prompts(&hub, &id, 2).await;
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    assert!(session.meta().watching.is_none());
    assert!(!session.meta().tags.contains_key("held"));

    // The chat runs its conversation: no owner is recorded, so a second ask has none to end.
    let mut bystander = fake_terminal_agy(&root);
    let again =
        c.request("_acpmux/watch_take_over", json!({"sessionId": id, "endsOwner": true})).await;
    assert!(again.is_err(), "a chat that watches nothing has nothing to take");
    assert!(!exited(&mut bystander), "no process is ended for a chat with no recorded owner");
    bystander.kill().unwrap();
    bystander.wait().unwrap();
    let _ = std::fs::remove_dir_all(root);
}

/// A reply typed in a held chat goes with its take over: the page sends it as soon as the chat
/// runs its conversation, while the chat's agent still loads. It is admitted after that load, so
/// the turns the terminal ran show before it, in the conversation's own order.
#[tokio::test]
async fn a_reply_sent_with_the_take_over_shows_after_the_turns_the_terminal_ran() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let mut terminal = fake_terminal_agy(&root);
    hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    let taking = {
        let (hub, session) = (hub.clone(), session.clone());
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
        let ends = acpmux::adopt::EndsTerminal {
            pid: terminal.id(),
            seen_ms: u64::try_from(now.as_millis()).unwrap(),
            stops_work: false,
        };
        tokio::spawn(async move {
            hub.watch_take_over(&session, acpmux::adopt::IfLive::Refuse, Some(ends)).await
        })
    };
    // The page's own wait: the chat no longer watches.
    for _ in 0..2000 {
        if session.meta().watching.is_none() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(session.meta().watching.is_none());
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "from the chat"}]}),
    )
    .await
    .unwrap();
    taking.await.unwrap().unwrap();
    assert!(exited(&mut terminal));
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal", "from the chat"]);
    let _ = std::fs::remove_dir_all(root);
}

/// A person resumed a chat's Antigravity conversation in a terminal by hand, beside the chat
/// (nothing was handed over). Switch to Chat on that terminal ends its agent, and the chat's own
/// idle agent starts again, so the chat shows the turns the terminal ran before any prompt.
#[tokio::test]
async fn a_terminal_that_ran_beside_an_antigravity_chat_ends_and_the_chat_shows_its_turns() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    assert!(session.meta().watching.is_none());
    let mut terminal = fake_terminal_agy(&root);
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    c.request(
        "_acpmux/watch_take_over",
        json!({"sessionId": id, "endsTerminal": ends_terminal(&terminal)}),
    )
    .await
    .unwrap();
    assert!(exited(&mut terminal));
    until_prompts(&hub, &id, 2).await;
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    // The chat still takes a prompt of its own.
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "from the chat"}]}),
    )
    .await
    .unwrap();
    let _ = std::fs::remove_dir_all(root);
}
