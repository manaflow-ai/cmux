//! The `acpmux` MCP server's tools against a daemon with the fake agent behind a real socket.

use super::*;
use crate::config::{Config, HarnessProfile, PermissionPolicy, StoreMode};
use cmux_json::JsonSet as _;
use std::collections::BTreeMap;

pub(super) async fn daemon() -> (Arc<crate::hub::Hub>, Arc<Client>, cmux_unix_socket::TestDir) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut harnesses = BTreeMap::new();
    harnesses.insert(
        "fake".to_owned(),
        HarnessProfile {
            kind: Default::default(),
            argv: vec!["python3".into(), fake.into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    let mut cfg = Config { harnesses, default_harness: Some("fake".into()), ..Default::default() };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(cfg, store);
    let dir = cmux_unix_socket::short_test_dir("acpmux-mcp");
    let path = dir.path().join("d.sock");
    let listener = crate::server::bind_unix(&path).await.unwrap();
    tokio::spawn(crate::server::serve_unix(hub.clone(), listener));
    let client = Client::connect(&path).await.unwrap();
    (hub, client, dir)
}

pub(super) async fn session(client: &Arc<Client>, name: &str) -> String {
    let s = client
        .request(
            method::SESSION_NEW,
            json!({"cwd": std::env::temp_dir(), "mcpServers": [], "_meta": {"acpmux": {"name": name}}}),
        )
        .await
        .unwrap();
    s["sessionId"].as_str().unwrap().to_owned()
}

fn tool(name: &str, arguments: Value) -> Value {
    json!({"name": name, "arguments": arguments})
}

fn text(result: &Value) -> String {
    result["content"][0]["text"].as_str().unwrap_or_default().to_owned()
}

#[test]
fn the_tools_say_they_message_other_sessions_instead_of_the_shell() {
    let tools = tools();
    let names: Vec<&str> =
        tools.as_array().unwrap().iter().filter_map(|t| t["name"].as_str()).collect();
    assert_eq!(
        names,
        [
            "send",
            "inbox_read",
            "inbox_reply",
            "ls",
            "last",
            "info",
            "machine_info",
            "team_send",
            "team_inbox",
            "team_ack",
            "team_listen",
            "search",
            "github_status",
            "bg_start",
            "bg_list",
            "bg_output",
            "bg_stop",
            "run_wait",
            "pr_state",
            "pr_wait",
            "wrap_up",
            "settings_ask",
            "who_else",
            "look",
            "goal_set",
            "goal_update",
            "goal_get",
            "chat_history",
            "watch_add",
            "watch_ls",
            "watch_rm",
            "race_start",
            "race_show",
            "send_status",
            "machines",
            "machine_start",
            "new",
            "fork",
            "wait",
            "cancel",
            "machine_read",
            "machine_edit",
            "machine_exec",
            "machine_request",
            "machine_keep_warm"
        ]
    );
    let send = tools[0]["description"].as_str().unwrap();
    assert!(send.contains("Message another agent session"), "{send}");
    assert!(send.contains("`cmux agent send` front door"), "{send}");
    assert!(send.contains("batch them in one call with messages"), "{send}");
    assert_eq!(tools[7]["inputSchema"]["required"], json!(["to", "body"]));
    assert_eq!(tools[9]["inputSchema"]["required"], json!(["id"]));
}

/// The first shape's fields are as they were (a snapshot of names, types and enums; their
/// descriptions were shortened, since every schema byte is sent on every turn): only new
/// optional fields were added, and `required` went, because a batch names its recipients and
/// texts in `messages`; a call without them is still refused for want of to and text (below).
#[test]
fn the_send_schema_keeps_its_first_shape() {
    let props = &tools()[0]["inputSchema"]["properties"];
    let first = json!({
        "to": {"type": "string"},
        "text": {"type": "string"},
        "steer": {"type": "boolean"},
        "class": {"type": "string", "enum": ["block", "question", "result", "fyi", "blocker", "action"]},
        "pr": {"type": "integer"},
        "thread": {"type": "string"}
    });
    for (key, want) in first.as_object().unwrap() {
        let mut have = props[key].clone();
        have.as_object_mut().unwrap().remove("description");
        assert_eq!(&have, want, "{key}");
        assert!(props[key]["description"].is_string(), "{key} lost its description");
    }
    let mut names: Vec<&String> = props.as_object().unwrap().keys().collect();
    names.sort_unstable();
    assert_eq!(
        names,
        [
            "attach",
            "class",
            "file",
            "messages",
            "notice",
            "pr",
            "steer",
            "supersede",
            "tag",
            "text",
            "thread",
            "to"
        ]
    );
    assert!(tools()[0]["inputSchema"].get("required").is_none());
    let item = &props["messages"]["items"]["properties"];
    let mut item_keys: Vec<&String> = item.as_object().unwrap().keys().collect();
    item_keys.sort_unstable();
    assert_eq!(
        item_keys,
        [
            "attach",
            "class",
            "file",
            "notice",
            "pr",
            "steer",
            "supersede",
            "tag",
            "text",
            "thread",
            "to"
        ]
    );
    assert_eq!(props["notice"]["required"], json!(["severity", "title"]));
    assert_eq!(props["notice"]["properties"]["severity"]["enum"], json!(["info", "warn", "fire"]));
    assert!(props["messages"].get("maxItems").is_none());
}

/// Waits for a user message carrying `needle` in `session`'s log.
async fn received(hub: &crate::hub::Hub, session: &str, needle: &str) -> bool {
    for _ in 0..100 {
        let events = hub.events(session, 0, 1000).unwrap();
        if events.iter().any(|e| e.kind == "user_message" && e.msg.to_string().contains(needle)) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    false
}

/// A batch of three with one bad recipient: two rows sent, one row with its error, and the bad
/// one stops neither of the others (the one after it still goes).
#[tokio::test]
async fn a_batch_sends_every_good_recipient_and_names_the_bad_one() {
    let (hub, client, _dir) = daemon().await;
    let a = session(&client, "batch-a").await;
    let b = session(&client, "batch-b").await;
    let args = json!({"class": "fyi", "messages": [
        {"to": "batch-a", "text": "first order"},
        {"to": "nobody-here", "text": "lost"},
        {"to": "batch-b", "text": "second order"}
    ]});
    let started = std::time::Instant::now();
    let r = call(&client, &tool("send", args)).await;
    let took = started.elapsed();
    assert_eq!(r["isError"], false, "{r}");
    let rows = r["structuredContent"]["results"].as_array().unwrap();
    assert_eq!(rows.len(), 3, "{r}");
    let oks: Vec<bool> = rows.iter().map(|r| r["ok"].as_bool().unwrap()).collect();
    assert_eq!(oks, [true, false, true], "{r}");
    assert_eq!(rows[0]["to"], "batch-a");
    assert_eq!(rows[0]["sessionId"], json!(a));
    assert_eq!(rows[2]["sessionId"], json!(b));
    assert_eq!(rows[1]["status"], "failed");
    assert_eq!(rows[1]["index"], 1);
    assert!(rows[1]["error"].as_str().unwrap().contains("nobody-here"), "{r}");
    for row in [&rows[0], &rows[2]] {
        assert!(!row["promptId"].as_str().unwrap().is_empty(), "{row}");
        assert!(!row["deliveryId"].as_str().unwrap().is_empty(), "{row}");
        assert_eq!(row["status"], "delivered", "{row}");
    }
    assert_eq!(r["structuredContent"]["sent"], 2);
    assert_eq!(r["structuredContent"]["failed"], 1);
    assert!(text(&r).ends_with("2 of 3 sent."), "{r}");
    assert!(received(&hub, &a, "first order").await, "batch-a never got its message");
    assert!(received(&hub, &b, "second order").await, "batch-b never got its message");
    // The deliveries settle together: the batch takes no longer than one send's wait.
    eprintln!("batch of 3 (one bad) answered in {took:?}");
    assert!(took < STATUS_WAIT * 2, "{took:?}");
    // A batch where nothing went is the call's error.
    let none = json!({"messages": [{"to": "nobody-1", "text": "x"}, {"text": "no recipient"}]});
    let r = call(&client, &tool("send", none)).await;
    assert_eq!(r["isError"], true, "{r}");
    assert_eq!(r["structuredContent"]["results"][1]["error"], "to (or tag) is required", "{r}");
}

/// Top-level fields are each item's defaults: one text to many sessions, or many texts to one.
#[test]
fn top_level_fields_are_each_items_defaults() {
    let args = json!({"text": "rebase", "class": "fyi", "steer": false, "messages": [
        {"to": "a"}, {"to": "b", "class": "block", "steer": true}, {"tag": "area=x", "file": "f.md"}
    ]});
    let items: Vec<send::Item> =
        send::items(&args).unwrap().into_iter().map(Result::unwrap).collect();
    assert_eq!(items[0].to.as_deref(), Some("a"));
    assert_eq!(items[0].text.as_deref(), Some("rebase"));
    assert_eq!(items[0].class.as_deref(), Some("fyi"));
    assert!(!items[0].steer);
    assert_eq!(items[1].class.as_deref(), Some("block"));
    assert!(items[1].steer);
    // An item's own message (a file) replaces the default text; its tag the default to.
    assert_eq!((items[2].text.as_deref(), items[2].file.as_deref()), (None, Some("f.md")));
    assert_eq!((items[2].to.as_deref(), items[2].tag.as_deref()), (None, Some("area=x")));
    let both = json!({"messages": [{"to": "a", "tag": "t", "text": "x"}, {"to": "a", "text": "x", "file": "y"}, 3]});
    let errors: Vec<String> =
        send::items(&both).unwrap().into_iter().map(Result::unwrap_err).collect();
    assert_eq!(
        errors,
        ["give to or tag, not both", "give text or file, not both", "not an object"]
    );
    assert!(send::items(&json!({"messages": []})).is_err());
}

/// A large coordinator round is valid, including its final item; the delivery window must
/// never become a count-based admission limit again.
#[test]
fn a_batch_has_no_message_count_cap() {
    let many: Vec<Value> =
        (0..1001).map(|n| json!({"to": format!("lane-{n}"), "text": "rebase"})).collect();
    let items = send::items(&json!({"messages": many})).unwrap();
    assert_eq!(items.len(), 1001);
    assert!(items.iter().all(Result::is_ok));
    assert_eq!(items.last().unwrap().as_ref().unwrap().to.as_deref(), Some("lane-1000"));
}

/// `notice`: a tool's notice, checked as the daemon checks it, its sender this session's name by
/// default, its links `{url, label?}` or `--link` strings; the text (optional) is its body.
#[tokio::test]
async fn a_notice_argument_is_checked_and_defaults_its_sender_and_host() {
    let env = |pairs: &'static [(&'static str, &'static str)]| {
        move |k: &str| pairs.iter().find(|(key, _)| *key == k).map(|(_, v)| (*v).to_owned())
    };
    let given = json!({"severity": "fire", "title": "fast tier failed", "host": "ci-mini-3",
                       "links": [{"url": "https://x.dev/pull/1", "label": "#1"}, "https://x.dev/run/2=run 2"]});
    let notice =
        send::notice_arg(Some(&given), env(&[("ACPMUX_SESSION_NAME", "lane-1")])).unwrap().unwrap();
    assert_eq!(
        notice,
        json!({"sender": "lane-1", "host": "ci-mini-3", "severity": "fire", "title": "fast tier failed",
               "links": [{"url": "https://x.dev/pull/1", "label": "#1"}, {"url": "https://x.dev/run/2", "label": "run 2"}]})
    );
    let named = json!({"sender": "base-red-watch", "severity": "info", "title": "t", "host": "h"});
    let kept = send::notice_arg(Some(&named), env(&[("ACPMUX_SESSION_NAME", "lane-1")])).unwrap();
    assert_eq!(kept.unwrap()["sender"], "base-red-watch");
    assert_eq!(send::notice_arg(None, env(&[])).unwrap(), None);
    assert_eq!(send::notice_arg(Some(&Value::Null), env(&[])).unwrap(), None);
    let no_sender = json!({"severity": "info", "title": "t"});
    assert!(send::notice_arg(Some(&no_sender), env(&[])).unwrap_err().contains("sender"));
    let loud = json!({"sender": "s", "severity": "loud", "title": "t"});
    assert!(send::notice_arg(Some(&loud), env(&[])).unwrap_err().contains("severity"));
    assert!(send::notice_arg(Some(&json!("fire")), env(&[])).is_err());

    // In a call: the item carries it, its body is optional, and the text is the rendered notice.
    let args = json!({"to": "coord", "notice": {"sender": "s", "host": "h", "severity": "warn", "title": "T"}});
    let mut items: Vec<send::Item> =
        send::items(&args).unwrap().into_iter().map(Result::unwrap).collect();
    assert_eq!(items[0].notice.as_ref().unwrap()["severity"], "warn");
    assert_eq!(send::body(&mut items[0]).await.unwrap().0, "[notice from s on h · WARN] T");
    let dir = tempfile::tempdir().unwrap();
    let empty = dir.path().join("empty.txt");
    std::fs::write(&empty, "").unwrap();
    let mut from_file = send::Item {
        file: Some(empty.to_str().unwrap().to_owned()),
        notice: items[0].notice.clone(),
        ..Default::default()
    };
    assert_eq!(send::body(&mut from_file).await.unwrap().0, "[notice from s on h · WARN] T");
    let bad = json!({"to": "coord", "text": "x", "notice": {"sender": "s", "severity": "fire"}});
    let errors: Vec<String> =
        send::items(&bad).unwrap().into_iter().map(Result::unwrap_err).collect();
    assert!(errors[0].contains("title"), "{errors:?}");
}

/// A notice sent with the tool reaches the receiver as one: its `user_message` carries the notice
/// provenance and the rendered text.
#[tokio::test]
async fn a_notice_sent_with_the_tool_is_recorded_as_a_notice() {
    let (hub, client, _dir) = daemon().await;
    let coord = session(&client, "notice-coord").await;
    let args = json!({"to": "notice-coord", "text": "3 PRs red", "notice": {
        "sender": "base-red-watch", "host": "ci-mini-3", "severity": "fire", "title": "fast tier failed"}});
    let r = call(&client, &tool("send", args)).await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(received(&hub, &coord, "fast tier failed").await, "never received");
    let events = hub.events(&coord, 0, 1000).unwrap();
    let message = events
        .iter()
        .filter(|e| e.kind == "user_message" || e.kind == "inbox")
        .find(|e| e.msg.to_string().contains("fast tier failed"))
        .expect("its record");
    let provenance = &message.msg["_meta"]["provenance"];
    assert_eq!(provenance["kind"], "notice", "{}", message.msg);
    assert_eq!(provenance["fromName"], "base-red-watch", "{}", message.msg);
    assert_eq!(provenance["notice"]["severity"], "fire", "{}", message.msg);
    assert!(
        message
            .msg
            .to_string()
            .contains("[notice from base-red-watch on ci-mini-3 · FIRE] fast tier failed"),
        "{}",
        message.msg
    );
}

/// `file`: small text stays inline, while large files arrive as attachments.
#[tokio::test]
async fn a_message_can_be_a_file_of_yours() {
    let (hub, client, _dir) = daemon().await;
    let lane = session(&client, "file-lane").await;
    let dir = tempfile::tempdir().unwrap();
    let brief = dir.path().join("brief.md");
    std::fs::write(
        &brief,
        "Brief: land #1 when green.
",
    )
    .unwrap();
    let args = json!({"to": "file-lane", "file": brief.to_str().unwrap()});
    let r = call(&client, &tool("send", args)).await;
    assert_eq!(r["isError"], false, "{r}");
    // The first shape's result, as for text.
    assert!(text(&r).starts_with("Sent to file-lane:"), "{r}");
    assert_eq!(r["structuredContent"]["sessionId"], json!(lane), "{r}");
    assert!(received(&hub, &lane, "Brief: land #1 when green.").await, "the file never arrived");

    let binary = dir.path().join("bin");
    std::fs::write(&binary, [0xff, 0xfe, 0x00]).unwrap();
    let empty = dir.path().join("empty");
    std::fs::write(
        &empty, "  
",
    )
    .unwrap();
    let cases = [
        (binary, "not UTF-8 text"),
        (empty, "the file is empty"),
        (dir.path().to_owned(), "not a regular file"),
        (dir.path().join("missing"), "cannot read"),
    ];
    for (path, want) in cases {
        let r = call(&client, &tool("send", json!({"to": "file-lane", "file": path}))).await;
        assert_eq!(r["isError"], true, "{r}");
        assert!(text(&r).contains(want), "{want}: {r}");
    }
    // A FIFO is refused at once, never waited on for a writer.
    #[cfg(unix)]
    {
        let fifo = dir.path().join("fifo");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // SAFETY: c is a valid NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        let err = send::read_message_file(fifo.to_str().unwrap()).unwrap_err();
        assert!(err.contains("not a regular file"), "{err}");
    }
    // Another user's file is refused even when readable.
    #[cfg(unix)]
    {
        // SAFETY: geteuid has no preconditions.
        if unsafe { libc::geteuid() } != 0 {
            let err = send::read_message_file("/etc/passwd").unwrap_err();
            assert!(err.contains("not your file"), "{err}");
        }
    }
    let both = json!({"to": "file-lane", "text": "x", "file": brief});
    let r = call(&client, &tool("send", both)).await;
    assert_eq!(text(&r), "give text or file, not both", "{r}");
}

/// An image handed over with `attach` reaches the receiver as an image, as with `acpmux send
/// --attach`: its chat draws a preview, never a name or an id nobody can open. A relative path is
/// refused before anything is sent.
#[tokio::test]
async fn an_attached_image_reaches_the_receiver_as_an_image() {
    let (hub, client, _dir) = daemon().await;
    let lane = session(&client, "attach-lane").await;
    let dir = tempfile::tempdir().unwrap();
    let shot = dir.path().join("shot.png");
    let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
    png.resize(4096, 7);
    std::fs::write(&shot, &png).unwrap();
    let args = json!({"to": "attach-lane", "text": "the broken card", "attach": [shot]});
    let r = call(&client, &tool("send", args)).await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(received(&hub, &lane, "the broken card").await, "never received");
    let events = hub.events(&lane, 0, 1000).unwrap();
    let message = events
        .iter()
        .find(|e| e.kind == "user_message" && e.msg.to_string().contains("the broken card"))
        .expect("the message");
    assert_eq!(message.msg["images"][0]["mimeType"], "image/png", "{}", message.msg);

    let relative = json!({"to": "attach-lane", "text": "x", "attach": ["shot.png"]});
    let r = call(&client, &tool("send", relative)).await;
    assert_eq!(r["isError"], true, "{r}");
    assert!(text(&r).contains("absolute file paths"), "{r}");
}

/// The send relay carries text alone: a send with `attach` to a session neither here nor on a peer
/// is refused, never relayed without its files.
#[tokio::test]
async fn an_attach_to_an_unknown_session_is_refused_not_relayed_as_text() {
    let item = send::Item { attach: vec!["/tmp/shot.png".into()], ..Default::default() };
    let (to, text) = ("elsewhere".to_owned(), "the broken card".to_owned());
    let target =
        send::Target { index: 0, to: to.clone(), key: to, tag: None, text, file: None, item };
    let row = send::relay(
        &target,
        &anyhow::anyhow!("no session named elsewhere"),
        None,
        tokio::time::Instant::now() + std::time::Duration::from_secs(25),
    )
    .await;
    let row = row.expect("a refusal row, not the relay skipped or taken");
    assert_eq!(row["ok"], false, "{row}");
    assert!(row["error"].as_str().unwrap_or_default().contains("attachments"), "{row}");
}

/// Past both the old 256 KiB file refusal and the 31 MiB RPC envelope: the agent
/// receives the complete file by reference, through the same durable outbox.
#[tokio::test]
async fn a_large_message_file_is_uploaded_and_reaches_the_agent_intact() {
    large_message_arrives(true, false).await;
}

#[tokio::test]
async fn text_past_the_rpc_envelope_reaches_the_agent_intact() {
    large_message_arrives(false, false).await;
}

#[tokio::test]
async fn a_large_notice_keeps_its_metadata_and_complete_body() {
    large_message_arrives(true, true).await;
    large_message_arrives(false, true).await;
}

#[test]
fn json_expansion_is_counted_before_deciding_to_upload_text() {
    let plain = "a".repeat(6 << 20);
    assert!(!send::text_needs_file(&plain));
    let escaped = "\0".repeat(6 << 20);
    assert!(send::text_needs_file(&escaped));
}

async fn large_message_arrives(from_file: bool, notice: bool) {
    use sha2::Digest;
    use std::io::{Read, Write};
    let (hub, client, _socket) = daemon().await;
    let lane = session(&client, "large-file-lane").await;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("instructions.md");
    let chunk = b"Read every part of these instructions.\n".repeat(2048);
    let mut expected = sha2::Sha256::new();
    {
        let mut file = std::fs::File::create(&path).unwrap();
        for _ in 0..540 {
            file.write_all(&chunk).unwrap();
            expected.update(&chunk);
        }
    }
    assert!(std::fs::metadata(&path).unwrap().len() > 40 << 20);
    let mut args = if from_file {
        json!({"to": "large-file-lane", "file": path})
    } else {
        json!({"to": "large-file-lane", "text": std::fs::read_to_string(&path).unwrap()})
    };
    if notice {
        args.set(
            "notice",
            json!({"sender": "audit", "host": "test", "severity": "warn", "title": "large brief"}),
        );
    }
    let name = if from_file { "instructions.md" } else { "message.txt" };
    let started = std::time::Instant::now();
    let r = call(&client, &tool("send", args)).await;
    assert_eq!(r["isError"], false, "{r}");
    eprintln!(
        "41.133 MiB MCP message (from_file={from_file}) delivered in {:?}",
        started.elapsed()
    );
    assert!(received(&hub, &lane, name).await, "file was not recorded");
    if notice {
        let events = hub.events(&lane, 0, 1000).unwrap();
        let message = events
            .iter()
            .find(|e| e.kind == "user_message" && e.msg.to_string().contains("large brief"))
            .expect("notice message");
        let provenance = &message.msg["_meta"]["provenance"];
        assert_eq!(provenance["kind"], "notice", "{}", message.msg);
        assert_eq!(provenance["notice"]["severity"], "warn", "{}", message.msg);
        assert!(message.msg.to_string().contains("[notice from audit on test · WARN] large brief"));
    }
    let finished = client
        .request(
            method::MUX_WAIT,
            json!({"sessions": [lane], "until": ["ready"], "timeoutMs": 20000}),
        )
        .await
        .unwrap();
    assert_eq!(finished["timedOut"], false, "{finished}");
    let reply = last_replies(&client, &lane, 1).await.unwrap().pop().unwrap();
    // The fake agent prints resource_link:name:mime:file:///path.
    let uri = reply
        .split_whitespace()
        .find_map(|word| {
            word.strip_prefix("resource_link:")?
                .split_once(":file://")
                .map(|(_, path)| format!("file://{path}"))
        })
        .unwrap_or_else(|| panic!("agent got no file reference: {reply}"));
    let saved = reqwest::Url::parse(&uri).unwrap().to_file_path().unwrap();
    assert_eq!(saved.file_name().unwrap(), name);
    let mut file = std::fs::File::open(saved).unwrap();
    let mut actual = sha2::Sha256::new();
    let mut bytes = [0u8; 65536];
    loop {
        let n = file.read(&mut bytes).unwrap();
        if n == 0 {
            break;
        }
        actual.update(bytes.get(..n).unwrap());
    }
    assert_eq!(actual.finalize(), expected.finalize());
}

/// `supersede`: a second message under the same key replaces the first while it still waits.
/// A gated turn holds the queue (no timing): it ends only when the test opens its FIFO.
#[cfg(unix)]
#[tokio::test]
async fn supersede_replaces_your_queued_message() {
    let (hub, client, _dir) = daemon().await;
    let lane = session(&client, "sup-lane").await;
    let dir = tempfile::tempdir().unwrap();
    let fifo = dir.path().join("gate");
    let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
    // SAFETY: c is a valid NUL-terminated path.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
    let gate =
        json!({"to": "sup-lane", "text": format!("gate: {}", fifo.display()), "steer": false});
    let r = call(&client, &tool("send", gate)).await;
    assert_eq!(r["structuredContent"]["delivery"], "started", "{r}");
    let order = json!({"to": "sup-lane", "text": "order", "steer": false, "supersede": "cause-1"});
    let first = call(&client, &tool("send", order)).await;
    assert_eq!(first["structuredContent"]["delivery"], "queued", "{first}");
    assert_eq!(first["structuredContent"]["replaced"], 0, "{first}");
    let fix = json!({"messages": [{"to": "sup-lane", "text": "correction", "steer": false, "supersede": "cause-1"}]});
    let second = call(&client, &tool("send", fix)).await;
    let row = &second["structuredContent"]["results"][0];
    assert_eq!(row["delivery"], "queued", "{second}");
    assert_eq!(row["replaced"], 1, "{second}");
    assert_eq!(
        row["replacedPromptIds"],
        json!([first["structuredContent"]["promptId"]]),
        "{second}"
    );
    let removed: Vec<Value> = hub
        .events(&lane, 0, 1000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "queue_removed")
        .map(|e| e.msg)
        .collect();
    assert_eq!(removed.len(), 1, "{removed:?}");
    assert_eq!(removed[0]["reason"], "superseded");
    // The gated turn ends; the correction runs, the order never does.
    tokio::task::spawn_blocking(move || std::fs::write(fifo, b"go")).await.unwrap().unwrap();
    assert!(received(&hub, &lane, "correction").await, "the correction never ran");
}

fn target(index: usize, to: &str, key: &str) -> send::Target {
    send::Target {
        index,
        to: to.to_owned(),
        key: key.to_owned(),
        tag: None,
        text: "x".to_owned(),
        file: None,
        item: send::Item::default(),
    }
}

/// Targets that share any alias, directly or through another, form one chain, in order.
#[test]
fn messages_to_one_session_form_one_chain() {
    let aliases: Vec<Vec<String>> = [
        vec!["lane-a", "id-a"],
        vec!["lane-b", "id-b"],
        vec!["id-a"],
        vec!["nobody", "\0unresolved"],
        vec!["huge-blue/id-c", "huge-blue/lane-c"],
        vec!["ghost", "\0unresolved"],
        // Joins lane-b's chain through x, which only it and seat 1's later alias share.
        vec!["x"],
        vec!["x", "id-b"],
    ]
    .into_iter()
    .map(|names| names.into_iter().map(str::to_owned).collect())
    .collect();
    assert_eq!(send::same_session(&aliases), vec![vec![0, 2], vec![1, 6, 7], vec![3, 5], vec![4]]);
}

/// The detailed record is fetched once, and finding aliases for any number of sends uses the
/// daemon's mirrored list. Only the initial info read may reach the peer.
#[cfg(unix)]
#[tokio::test]
async fn far_work_info_and_batch_aliases_read_each_source_once() {
    use crate::rpc::Message;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let dir = cmux_unix_socket::short_test_dir("acpmux-far-info");
    let socket = dir.path().join("d.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (rd, mut wr) = stream.into_split();
        let mut lines = BufReader::new(rd).lines();
        for expected in [method::INITIALIZE, method::MUX_INFO, method::MUX_RESOLVE] {
            let line = lines.next_line().await.unwrap().unwrap();
            let Message::Request { id, method, params } = Message::parse(&line).unwrap() else {
                panic!("expected an RPC request");
            };
            assert_eq!(method, expected);
            let params = params.unwrap();
            let reply = match expected {
                method::MUX_INFO => {
                    assert_eq!(params["sessionId"], "far/lane");
                    assert_ne!(params["row"], true, "info needs the full record");
                    json!({"sessionId":"abc", "peer":"far", "lastSeq":42})
                }
                method::MUX_RESOLVE => {
                    assert_eq!(params["query"], "far/lane");
                    json!({"matches":[{"sessionId":"abc","peer":"far","status":"idle"}]})
                }
                _ => json!({}),
            };
            wr.write_all(Message::ok(id, reply).to_line().as_bytes()).await.unwrap();
        }
    });
    let client = Client::connect(&socket).await.unwrap();
    let info = call(&client, &tool("info", json!({"name":"far/lane"}))).await;
    assert_eq!(info["structuredContent"]["lastSeq"], 42, "{info}");
    let targets = [target(0, "far/lane", "far/lane"), target(1, "far/lane", "far/lane")];
    let aliases = send::aliases(&client, &targets).await;
    assert!(aliases.iter().all(|names| names.iter().any(|n| n == "far/abc")), "{aliases:?}");
    server.await.unwrap();
}

/// Codex review: a session named by its name in one item and by its id in another is one
/// session, so its messages are one chain; a tag's target is its id already.
#[tokio::test]
async fn one_session_by_name_and_by_id_is_one_chain() {
    let (_hub, client, _dir) = daemon().await;
    let a = session(&client, "ident-a").await;
    session(&client, "ident-b").await;
    let mut by_tag = target(3, "ident-a", &a);
    by_tag.tag = Some("area=x".to_owned());
    let targets = [
        target(0, "ident-a", "ident-a"),
        target(1, &a, &a),
        target(2, "ident-b", "ident-b"),
        by_tag,
        target(4, "nobody", "nobody"),
    ];
    let aliases = send::aliases(&client, &targets).await;
    assert!(aliases[0].contains(&a), "{aliases:?}");
    assert_eq!(send::same_session(&aliases), vec![vec![0, 1, 3], vec![2], vec![4]]);
}

/// Codex review: a peer that is down answers no lookup, so a session there named `peer/id`
/// resolves to nothing, while a tag's target for the same session (from the cached list) is
/// `peer/id` too. Its identical key keeps them one chain, and since an unresolved id there could
/// be any session on that peer, every other target there joins it.
#[tokio::test]
async fn an_unresolved_peer_session_stays_in_one_chain_with_its_tag_target() {
    let (_hub, client, _dir) = daemon().await;
    session(&client, "here").await;
    let p = "down-host/01a1acb2-5bb4-75a3-b5eb-a0eeea1d59d5";
    let mut tagged = target(1, "down-host/lane-p", p);
    tagged.tag = Some("area=x".to_owned());
    let mut other = target(2, "down-host/lane-q", "down-host/lane-q");
    other.tag = Some("area=x".to_owned());
    let targets = [target(0, p, p), tagged, other, target(3, "here", "here")];
    let aliases = send::aliases(&client, &targets).await;
    assert_eq!(send::same_session(&aliases), vec![vec![0, 1, 2], vec![3]], "{aliases:?}");
    // A healthy batch's tag targets on one host stay side by side.
    let mut q = target(0, "down-host/lane-q", "down-host/id-q");
    q.tag = Some("t".to_owned());
    let mut p = target(1, "down-host/lane-p", "down-host/id-p");
    p.tag = Some("t".to_owned());
    let aliases = send::aliases(&client, &[q, p]).await;
    assert_eq!(send::same_session(&aliases), vec![vec![0], vec![1]], "{aliases:?}");
}

/// cmuxterm-hq#17418: one batch to 9 lanes on other hosts sent 7: the second and third to
/// sessions on one host were refused as "the message before it ... must not arrive first",
/// naming another host's delivery. Sessions named by name are different sessions, on one host or
/// several, so each is its own chain; the same name twice, or a bare name and `host/name`, is
/// one.
#[tokio::test]
async fn different_sessions_on_one_host_are_different_chains() {
    let (_hub, client, _dir) = daemon().await;
    let targets = [
        target(0, "host-a/standing-lane", "host-a/standing-lane"),
        target(1, "host-b/ci-lane", "host-b/ci-lane"),
        target(2, "host-b/dep-land", "host-b/dep-land"),
        target(3, "host-b/fleet-repair", "host-b/fleet-repair"),
        target(4, "host-b/dep-land", "host-b/dep-land"),
        target(5, "fleet-repair", "fleet-repair"),
    ];
    let aliases = send::aliases(&client, &targets).await;
    assert_eq!(
        send::same_session(&aliases),
        vec![vec![0], vec![1], vec![2, 4], vec![3, 5]],
        "{aliases:?}"
    );
}

/// Codex review: the outbox runs every delivery on its own and retries it, so a message queued
/// while the one before it to the same session is still on its way could arrive first. Here the
/// first delivery settles late: the second is not queued until it did. One still on its way at
/// the deadline holds the next in the outbox behind it (`after`), and that row is sent, never
/// an error asking to send it again (cmuxterm-hq#17418: one batch took 4 calls).
#[tokio::test]
async fn a_message_waits_for_the_one_before_it_to_the_same_session() {
    let targets = [
        target(0, "lane-a", "lane-a"),
        target(1, "lane-a", "lane-a"),
        target(2, "lane-a", "lane-a"),
    ];
    let log = std::sync::Mutex::new(Vec::new());
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    let rows = send::in_order(&targets, vec![0, 1, 2], deadline, |t, wait, after| {
        let log = &log;
        async move {
            log.lock().unwrap().push(format!("queue {} after {after:?}", t.index));
            assert!(wait <= Duration::from_secs(5));
            // The first is slow to settle, then delivered; the others stay on their way.
            if t.index == 0 {
                tokio::time::sleep(Duration::from_millis(300)).await;
            }
            log.lock().unwrap().push(format!("settled {}", t.index));
            let status = if t.index == 0 { "delivered" } else { "queued" };
            json!({"index": t.index, "to": t.to, "ok": true, "status": status,
                "deliveryId": format!("d{}", t.index)})
        }
    })
    .await;
    assert_eq!(
        *log.lock().unwrap(),
        [
            "queue 0 after None",
            "settled 0",
            "queue 1 after None",
            "settled 1",
            "queue 2 after Some(\"d1\")",
            "settled 2"
        ]
    );
    assert_eq!(rows.len(), 3);
    assert_eq!(rows[2].0, 2);
    assert_eq!(rows[2].1["ok"], true, "{:?}", rows[2]);
    assert_eq!(rows[2].1["after"], "d1", "{:?}", rows[2]);
    assert!(rows[2].1.get("error").is_none_or(Value::is_null), "{:?}", rows[2]);
    // A refusal settles too: the next one goes with nothing to wait behind.
    let refused = send::in_order(&targets, vec![0, 1], deadline, |t, _, after| {
        let status = if t.index == 0 { "failed" } else { "delivered" };
        let row = json!({"index": t.index, "ok": t.index != 0, "status": status,
            "waited": after.is_some()});
        async move { row }
    })
    .await;
    assert_eq!(refused[1].1["status"], "delivered");
    assert_eq!(refused[1].1["waited"], false);
}

/// A batch of two to one live session: both arrive, in the order given.
#[tokio::test]
async fn two_messages_to_one_session_arrive_in_order() {
    let (hub, client, _dir) = daemon().await;
    let lane = session(&client, "order-lane").await;
    let args = json!({"steer": false, "messages": [
        {"to": "order-lane", "text": "one-first"}, {"to": "order-lane", "text": "two-second"}
    ]});
    let r = call(&client, &tool("send", args)).await;
    assert_eq!(r["structuredContent"]["sent"], 2, "{r}");
    assert!(received(&hub, &lane, "two-second").await);
    let texts: Vec<String> = hub
        .events(&lane, 0, 1000)
        .unwrap()
        .into_iter()
        .filter(|e| e.kind == "user_message")
        .map(|e| e.msg.to_string())
        .collect();
    let first = texts.iter().position(|t| t.contains("one-first")).unwrap();
    let second = texts.iter().position(|t| t.contains("two-second")).unwrap();
    assert!(first < second, "{texts:?}");
}

/// `tag`: every live session carrying it, expanded into one row each; none is an error row.
#[tokio::test]
async fn a_tag_expands_to_every_live_session_carrying_it() {
    let (hub, client, _dir) = daemon().await;
    let tagged = |name: &str, area: &str| {
        let client = client.clone();
        let (name, area) = (name.to_owned(), area.to_owned());
        async move {
            let s = client
                .request(
                    method::SESSION_NEW,
                    json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                        "_meta": {"acpmux": {"name": name, "tags": {"area": area}}}}),
                )
                .await
                .unwrap();
            s["sessionId"].as_str().unwrap().to_owned()
        }
    };
    let x = tagged("tag-x", "acpmux").await;
    let y = tagged("tag-y", "acpmux").await;
    tagged("tag-z", "cloud").await;
    let r = call(&client, &tool("send", json!({"tag": "area=acpmux", "text": "all hands"}))).await;
    assert_eq!(r["isError"], false, "{r}");
    let rows = r["structuredContent"]["results"].as_array().unwrap();
    let mut names: Vec<&str> = rows.iter().map(|r| r["to"].as_str().unwrap()).collect();
    names.sort_unstable();
    assert_eq!(names, ["tag-x", "tag-y"], "{r}");
    assert!(rows.iter().all(|r| r["ok"] == true && r["tag"] == "area=acpmux"), "{r}");
    assert!(received(&hub, &x, "all hands").await);
    assert!(received(&hub, &y, "all hands").await);
    let r = call(
        &client,
        &tool(
            "send",
            json!({"messages": [
                {"tag": "area=nowhere", "text": "x"}, {"to": "tag-z", "text": "just you"}
            ]}),
        ),
    )
    .await;
    let rows = r["structuredContent"]["results"].as_array().unwrap();
    assert_eq!(rows[0]["ok"], false, "{r}");
    assert!(rows[0]["error"].as_str().unwrap().contains("no live session carries"), "{r}");
    assert_eq!(rows[1]["ok"], true, "{r}");
}

/// Both explicit messages and tag expansion cross the old 32-message, 32-tag and 64-recipient
/// caps. Every session receives both messages, including those beyond the dispatch window.
#[tokio::test]
async fn large_batch_and_tag_sends_reach_every_recipient() {
    let (hub, client, _dir) = daemon().await;
    let mut lanes = Vec::new();
    for n in 0..65 {
        let name = format!("uncapped-{n}");
        let s = client
            .request(
                method::SESSION_NEW,
                json!({"cwd": std::env::temp_dir(), "mcpServers": [],
                    "_meta": {"acpmux": {"name": name, "tags": {"area": "uncapped"}}}}),
            )
            .await
            .unwrap();
        lanes.push((name, s["sessionId"].as_str().unwrap().to_owned()));
    }
    let messages: Vec<Value> = lanes.iter().map(|(name, _)| json!({"to": name})).collect();
    for (args, needle) in [
        (json!({"messages": messages, "text": "large batch", "steer": false}), "large batch"),
        (json!({"tag": "area=uncapped", "text": "large tag", "steer": false}), "large tag"),
    ] {
        let result = call(&client, &tool("send", args)).await;
        assert_eq!(result["isError"], false, "{result}");
        let rows = result["structuredContent"]["results"].as_array().unwrap();
        assert_eq!(rows.len(), lanes.len(), "{result}");
        assert!(rows.iter().all(|row| row["ok"] == true), "{result}");
        let names: std::collections::BTreeSet<&str> =
            rows.iter().map(|row| row["to"].as_str().unwrap()).collect();
        assert_eq!(names, lanes.iter().map(|(name, _)| name.as_str()).collect());
        for (name, id) in &lanes {
            assert!(received(&hub, id, needle).await, "{name} never received {needle}");
        }
    }
}

#[tokio::test]
async fn send_delivers_to_the_named_session_and_returns_its_prompt_id() {
    let (hub, client, _dir) = daemon().await;
    let lane = session(&client, "lane-a").await;
    let r = call(&client, &tool("send", json!({"to": "lane-a", "text": "rebase on main"}))).await;
    assert_eq!(r["isError"], false, "{r}");
    let prompt_id = r["structuredContent"]["promptId"].as_str().unwrap().to_owned();
    assert_eq!(r["structuredContent"]["sessionId"], json!(lane), "{r}");
    assert!(text(&r).starts_with("Sent to lane-a:"), "{r}");
    assert!(text(&r).contains(&prompt_id), "{r}");
    // The message reached the lane's agent.
    let mut seen = false;
    for _ in 0..100 {
        let events = hub.events(&lane, 0, 1000).unwrap();
        if events
            .iter()
            .any(|e| e.kind == "user_message" && e.msg.to_string().contains("rebase on main"))
        {
            seen = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(seen, "the lane never got the message");
}

/// Codex review: a send goes through this daemon's outbox (`_acpmux/send_queue`), as
/// `acpmux send --no-wait` does, so a peer that is down or a slow target is retried and survives a
/// restart; the result names the delivery, and `send_status` knows it.
#[tokio::test]
async fn send_goes_through_the_outbox_and_names_its_delivery() {
    let (_hub, client, _dir) = daemon().await;
    session(&client, "lane-c").await;
    let r = call(&client, &tool("send", json!({"to": "lane-c", "text": "status?"}))).await;
    assert_eq!(r["isError"], false, "{r}");
    let delivery = r["structuredContent"]["deliveryId"].as_str().unwrap_or_default().to_owned();
    assert!(!delivery.is_empty(), "no delivery id: {r}");
    let status = client
        .request(method::MUX_SEND_STATUS, json!({"deliveryId": delivery, "waitMs": 5000}))
        .await
        .unwrap();
    assert_eq!(status["status"], "delivered", "{status}");
    assert_eq!(status["promptId"], r["structuredContent"]["promptId"], "{status} {r}");
}

/// `send_status` reads a send's receipt by its deliveryId with the CLI's line, or lists the
/// chat's sent messages; with neither an id nor a chat it is refused before the daemon.
#[tokio::test]
async fn send_status_reads_a_delivery_by_id_or_lists_the_chats() {
    assert_eq!(
        send_status::request("chat-1", &json!({})).unwrap(),
        json!({"list": true, "caller": "chat-1", "limit": 20})
    );
    assert_eq!(
        send_status::request("", &json!({"deliveryId": "d1"})).unwrap(),
        json!({"deliveryId": "d1"})
    );
    assert!(send_status::request("", &json!({})).is_err());
    let (_hub, client, _dir) = daemon().await;
    session(&client, "lane-s").await;
    let r = call(&client, &tool("send", json!({"to": "lane-s", "text": "status?"}))).await;
    let delivery = r["structuredContent"]["deliveryId"].as_str().unwrap_or_default().to_owned();
    client
        .request(method::MUX_SEND_STATUS, json!({"deliveryId": delivery, "waitMs": 5000}))
        .await
        .unwrap();
    let s = send_status::call(&client, "", &json!({"deliveryId": delivery})).await;
    assert_eq!(s["isError"], false, "{s}");
    assert!(text(&s).starts_with("delivered  "), "{s}");
    assert!(text(&s).contains("  attempt 1"), "{s}");
    assert_eq!(s["structuredContent"]["status"], "delivered", "{s}");
    let unknown = send_status::call(&client, "", &json!({"deliveryId": "nope"})).await;
    assert_eq!(unknown["isError"], true, "{unknown}");
}

/// `class` (`prompt_class.rs`) goes with the message; a class that is not one of the four is
/// this call's error, sent nowhere.
#[tokio::test]
async fn send_carries_its_class_and_refuses_any_other() {
    let (_hub, client, _dir) = daemon().await;
    session(&client, "lane-d").await;
    let bad = json!({"to": "lane-d", "text": "x", "class": "urgent"});
    let r = call(&client, &tool("send", bad)).await;
    assert_eq!(r["isError"], true, "{r}");
    assert!(text(&r).contains("class must be one of"), "{r}");
    let block = json!({"to": "lane-d", "text": "stuck on review", "class": "block"});
    let r = call(&client, &tool("send", block)).await;
    assert_eq!(r["isError"], false, "{r}");
    assert_eq!(send_class(&json!({"class": "fyi"})), Ok(Some("fyi".to_owned())));
    assert_eq!(send_class(&json!({})), Ok(None));
    assert!(send_class(&json!({"class": 2})).is_err());
    let schema = &tools()[0]["inputSchema"]["properties"]["class"]["enum"];
    assert_eq!(schema, &json!(["block", "question", "result", "fyi", "blocker", "action"]));
}

#[tokio::test]
async fn ls_last_and_info_read_the_sessions() {
    let (_hub, client, _dir) = daemon().await;
    let lane = session(&client, "lane-b").await;
    let r = call(&client, &tool("last", json!({"name": "lane-b"}))).await;
    assert_eq!(text(&r), "lane-b has not replied yet.", "{r}");
    let prompt = PromptId::new(None);
    crate::cli::output::collect_reply(
        client.clone(),
        &lane,
        "hello",
        crate::cli::output::CollectOpts {
            deadline: None,
            timeout: Some(20),
            on_permission: crate::cli::output::OnPermission::Fail,
            stall_secs: 30,
            retries: 0,
            steer: false,
        },
        &prompt,
    )
    .await
    .unwrap();
    let r = call(&client, &tool("last", json!({"name": "lane-b"}))).await;
    assert_eq!(text(&r), "echo: hello", "{r}");
    let r = call(&client, &tool("ls", json!({}))).await;
    assert!(text(&r).lines().any(|l| l.starts_with("lane-b  [")), "{r}");
    let r = call(&client, &tool("info", json!({"name": "lane-b"}))).await;
    assert_eq!(r["structuredContent"]["sessionId"], json!(lane), "{r}");
    // `search` reads the named session, or this server's own chat when none is named.
    let r = search_tool(&client, "", &json!({"query": "HELLO echo", "name": "lane-b"})).await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(text(&r).ends_with("(assistant): echo: hello"), "{r}");
    let r = search_tool(&client, &lane, &json!({"query": "hello", "role": "user"})).await;
    let hits = r["structuredContent"]["hits"].as_array().unwrap();
    assert_eq!(hits.len(), 1, "{r}");
    assert_eq!(hits[0]["snippet"], "hello", "{r}");
    let r = search_tool(&client, "", &json!({"query": "hello"})).await;
    assert_eq!(r["isError"], true, "no chat and no name: {r}");
}

/// A fleet-sized list (thousands of closed sessions, each row carrying its last prompt and
/// receipts) answers in a reply small enough for any harness's MCP pipe: live sessions only by
/// default, newest first, slim rows, a cap that says how many more there are. The whole list
/// once came to 29 MB and every `acpmux_ls` call in a Chief turn ended in "Connection closed".
#[test]
fn a_fleet_sized_list_answers_small_and_live_first() {
    let big = "x".repeat(4000);
    let mut sessions: Vec<Value> = (0..3000)
        .map(|i| {
            json!({"name": format!("old-{i}"), "status": "closed", "title": "done", "peer": "peer-a",
                "sessionId": format!("c{i}"), "updatedAt": i, "lastPrompt": big, "sessionReceipt": big})
        })
        .collect();
    for i in 0..300 {
        sessions.push(
            json!({"name": format!("lane-{i}"), "status": if i % 2 == 0 {"idle"} else {"running"},
            "title": format!("Lane {i}"), "sessionId": format!("l{i}"), "updatedAt": 10_000 + i,
            "lastPrompt": big, "lastTurn": big, "enforcement": {"detail": big}}),
        );
    }
    let newest = sessions.last_mut().unwrap();
    newest["via"] = json!("relay");
    newest["asOfMs"] = json!(42);
    let all = json!({"sessions": sessions});

    let r = ls_result(&all, &json!({}));
    let size = r.to_string().len();
    // A default answer fits a byte budget, as every tool schema does (`every_tool_schema_fits_its_byte_budget`).
    assert!(size < 16 * 1024, "reply is {size} bytes");
    let rows = r["structuredContent"]["sessions"].as_array().unwrap();
    assert_eq!(rows.len(), LS_DEFAULT_LIMIT, "{}", text(&r));
    assert!(rows.iter().all(|s| s["status"] != "closed"), "closed rows by default");
    assert!(rows[0].get("lastPrompt").is_none(), "rows are slim: {}", rows[0]);
    assert_eq!(rows[0]["name"], "lane-299", "newest first");
    assert_eq!(rows[0]["via"], "relay");
    assert_eq!(rows[0]["asOfMs"], 42);
    assert!(rows[0].get("updatedAt").is_none(), "the folder and time only with detail");
    let full = ls_result(&all, &json!({"detail": true}));
    assert_eq!(full["structuredContent"]["sessions"][0]["updatedAt"], json!(10_299));
    assert_eq!(r["structuredContent"]["more"], json!(300 - LS_DEFAULT_LIMIT));
    assert!(text(&r).lines().last().unwrap().contains("more"), "{}", text(&r));

    // query narrows by name or title; status=closed still reaches the closed ones.
    let r = ls_result(&all, &json!({"query": "LANE 7"}));
    let names: Vec<&str> = r["structuredContent"]["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|s| s["name"].as_str())
        .collect();
    assert!(
        names.contains(&"lane-7") && names.iter().all(|n| n.starts_with("lane-7")),
        "{names:?}"
    );
    let r = ls_result(&all, &json!({"status": "closed", "limit": 5}));
    assert_eq!(r["structuredContent"]["sessions"].as_array().unwrap().len(), 5);
    assert!(text(&r).starts_with("peer-a/old-2999  [closed]"), "{}", text(&r));
    assert!(text(&r).contains("raise limit (up to 500)"), "{}", text(&r));

    // A closed session is found by query once status asks for closed ones, and only then.
    let r = ls_result(&all, &json!({"query": "old-42", "status": "closed"}));
    assert!(text(&r).lines().any(|l| l.starts_with("peer-a/old-42  [closed]")), "{}", text(&r));
    let r = ls_result(&all, &json!({"query": "old-42"}));
    assert_eq!(text(&r), "No sessions.", "{r}");
}

#[tokio::test]
async fn an_unknown_session_or_a_missing_argument_is_an_error_the_agent_reads() {
    let (_hub, client, _dir) = daemon().await;
    let r = call(&client, &tool("send", json!({"to": "nobody", "text": "hi"}))).await;
    assert_eq!(r["isError"], true, "{r}");
    let r = call(&client, &tool("send", json!({"to": "nobody"}))).await;
    assert_eq!(r["isError"], true, "{r}");
    assert_eq!(text(&r), "to and text are required", "{r}");
    let r = call(&client, &tool("nope", json!({}))).await;
    assert_eq!(text(&r), "unknown tool: nope", "{r}");
    // A typo of a real tool names the tool it was likely meant to be.
    let r = call(&client, &tool("team_sned", json!({}))).await;
    assert_eq!(r["isError"], true, "{r}");
    assert_eq!(text(&r), "unknown tool: team_sned; did you mean team_send?", "{r}");
}

/// Arguments that are not an object are an error the agent reads, never a panic.
#[tokio::test]
async fn bg_tools_refuse_arguments_that_are_not_an_object() {
    let (_hub, client, _dir) = daemon().await;
    for name in bg::TOOLS {
        let r = bg::call(&client, "any", name, &json!([])).await;
        assert_eq!(r["isError"], true, "{name}: {r}");
        assert_eq!(text(&r), "arguments must be an object", "{name}: {r}");
    }
}

/// run_wait given a background task's id (`{"id": "bg-..."}`, the bounce "repo is required"
/// agents met 6 times in a day) reads that task as bg_output does and says why, naming bg_output.
#[tokio::test]
async fn run_wait_given_a_bg_task_id_reads_the_task_and_names_bg_output() {
    let (_hub, client, _dir) = daemon().await;
    // The census of 2026-11-23 (cmuxterm-hq docs/findings/2026-11-23-mcp-tool-error-census.md):
    // the shapes refused "give run or pr" and "repo must be OWNER/REPO" gave a repo beside the id.
    for args in [
        json!({"id": "bg-581e5d78d9cd"}),
        json!({"task": "bg-581e5d78d9cd", "timeout": "600"}),
        json!({"repo": "manaflow-ai/cmux", "id": "bg-581e5d78d9cd", "description": "step A"}),
        json!({"repo": "-", "id": "bg-581e5d78d9cd", "description": "hq main fetch"}),
    ] {
        let r = bg::call(&client, "any", "run_wait", &args).await;
        let t = text(&r);
        assert!(!t.contains("repo is required"), "{args}: {r}");
        assert!(!t.contains("give run"), "{args}: {r}");
        assert!(!t.contains("repo must be"), "{args}: {r}");
        assert!(t.contains("bg-581e5d78d9cd is a background task"), "{args}: {r}");
        assert!(t.contains("bg_output"), "{args}: {r}");
    }
    // A run id with no repo is still the repo refusal: only a bg- value is a task.
    let r = bg::call(&client, "any", "run_wait", &json!({"run": 5})).await;
    assert!(text(&r).contains("repo is required"), "{r}");
}

/// Exercise the actual MCP-to-daemon socket path without substituting an MCP
/// implementation. Any wrong RPC method, argument, lost receipt field or hidden
/// refusal fails independently of the mesh client's tests.
#[cfg(unix)]
#[tokio::test]
async fn team_tools_use_the_shared_rpc_paths_and_preserve_receipts_and_refusals() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let receipt = json!({"messageId": "msg_example", "state": "queued",
        "resolution": {"teamAddress": "@team/reviewer", "sessionId": "resolved-agent"},
        "startWork": "information"});
    let inbox = json!({"messages": [{"messageId": "msg_example", "body": "review ready",
        "from": {"teamAddress": "@member/coordinator"}, "state": "delivered",
        "startWork": "information"}]});
    let acknowledged = json!({"messageId": "msg_example", "state": "acked"});
    let listening = json!({"messages": [], "next": 3});
    let cases = vec![
        (
            "team_send",
            json!({"to": "@team/reviewer", "body": "review ready"}),
            "_acpmux/team/send",
            json!({"to": "@team/reviewer", "body": "review ready"}),
            receipt,
        ),
        ("team_inbox", json!({}), "_acpmux/team/inbox", json!({"unreadOnly": true}), inbox.clone()),
        (
            "team_inbox",
            json!({"unreadOnly": false}),
            "_acpmux/team/inbox",
            json!({"unreadOnly": false}),
            inbox,
        ),
        (
            "team_ack",
            json!({"id": "msg_example"}),
            "_acpmux/team/ack",
            json!({"id": "msg_example"}),
            acknowledged,
        ),
        (
            "team_listen",
            json!({"op": "read", "to": "@member/agent", "before": 9, "body": "dropped"}),
            "_acpmux/team/listen",
            json!({"op": "read", "to": "@member/agent", "before": 9}),
            listening,
        ),
    ];
    let expected = cases
        .iter()
        .map(|(_, _, method, args, result)| (*method, args.clone(), result.clone()))
        .collect::<Vec<_>>();
    let dir = cmux_unix_socket::short_test_dir("acpmux-team-mcp");
    let path = dir.path().join("d.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        let mut requests = vec![("initialize", None, json!({}))];
        requests.extend(expected.into_iter().map(|(m, a, r)| (m, Some(a), r)));
        for (method, arguments, result) in requests {
            let request: Value =
                serde_json::from_str(&lines.next_line().await.unwrap().unwrap()).unwrap();
            assert_eq!(request["method"], method, "{request}");
            if let Some(arguments) = arguments {
                // team_send stamps a fresh idempotencyKey per call (#60515) so a retried send
                // lands once; check it is there, then compare the rest exactly.
                let mut params = request["params"].clone();
                if method == "_acpmux/team/send" {
                    let key = params.as_object_mut().and_then(|p| p.remove("idempotencyKey"));
                    assert!(key.as_ref().is_some_and(Value::is_string), "{request}");
                }
                assert_eq!(params, arguments, "{request}");
            }
            let response = json!({"jsonrpc": "2.0", "id": request["id"], "result": result});
            write.write_all(format!("{response}\n").as_bytes()).await.unwrap();
        }
        let request: Value =
            serde_json::from_str(&lines.next_line().await.unwrap().unwrap()).unwrap();
        assert_eq!(request["method"], "_acpmux/team/send");
        let response = json!({"jsonrpc": "2.0", "id": request["id"],
            "error": {"code": -32602, "message": "team messaging is off on this daemon"}});
        write.write_all(format!("{response}\n").as_bytes()).await.unwrap();
    });
    let client = Client::connect(&path).await.unwrap();
    for (name, arguments, _, _, expected) in cases {
        let result =
            tokio::time::timeout(Duration::from_secs(5), call(&client, &tool(name, arguments)))
                .await
                .unwrap();
        assert_eq!(result["isError"], false, "{result}");
        assert_eq!(result["structuredContent"], expected, "{result}");
        assert_eq!(serde_json::from_str::<Value>(&text(&result)).unwrap(), expected);
    }
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        call(&client, &tool("team_send", json!({"to": "@team/reviewer", "body": "retry"}))),
    )
    .await
    .unwrap();
    assert_eq!(result["isError"], true, "{result}");
    assert!(text(&result).contains("team messaging is off on this daemon"), "{result}");
    server.await.unwrap();
}

/// A Chief turn's `CMUX_MCP_TOOLS` reaches this server too (`agent_tools::scoped`): standalone,
/// without a `cmux` server to fold into, it lists only the ten coordinator tools, never `bg_*` or
/// `team_*` (#30082 review).
#[test]
fn an_allowlist_keeps_only_the_acpmux_tools_it_names() {
    let names = |v: &Value| crate::mcp_hint::names(v).map(str::to_owned).collect::<Vec<_>>();
    let all = tools();
    assert_eq!(names(&allowed(all.clone(), None)), names(&all));
    let chief = allowed(all.clone(), Some(crate::agent_tools::CHIEF_TURN_TOOLS));
    assert_eq!(
        names(&chief),
        [
            "send",
            "inbox_read",
            "inbox_reply",
            "ls",
            "last",
            "info",
            "watch_add",
            "watch_ls",
            "watch_rm",
            "send_status"
        ]
    );
    assert!(names(&allowed(all, Some("render,agents_wait"))).is_empty());
}

/// Every chat's `acpmux` server lists `github_status` and tells the agent when to call it, and a
/// Chief turn's allowlist (which does not name it) leaves it out like any other tool.
#[test]
fn github_status_is_listed_with_its_instruction() {
    let all = tools_with_artifacts(false);
    assert!(crate::mcp_hint::names(&all).any(|n| n == crate::github_status::TOOL));
    let text = instructions(&all).unwrap();
    assert!(text.contains("call github_status"), "{text}");
    assert!(text.contains("bg_start"), "{text}");
    assert!(text.contains("as one batch of independent tool calls"), "{text}");
    let scoped = allowed(all.clone(), Some("acpmux_github_status"));
    assert_eq!(crate::mcp_hint::names(&scoped).collect::<Vec<_>>(), ["github_status"]);
    assert_eq!(instructions(&scoped).unwrap(), crate::github_status::STEER);
    let chief = allowed(all, Some(crate::agent_tools::CHIEF_TURN_TOOLS));
    assert!(!crate::mcp_hint::names(&chief).any(|n| n == crate::github_status::TOOL));
}

/// Every chat's `acpmux` server lists `wrap_up` and tells the agent to end a turn with it; a Chief
/// turn's allowlist leaves it out like any other tool.
#[test]
fn wrap_up_is_listed_with_its_instruction() {
    let all = tools_with_artifacts(false);
    assert!(crate::mcp_hint::names(&all).any(|n| n == "wrap_up"));
    let text = instructions(&all).unwrap();
    assert!(text.contains("call wrap_up as your last step"), "{text}");
    let chief = allowed(all, Some(crate::agent_tools::CHIEF_TURN_TOOLS));
    assert!(!crate::mcp_hint::names(&chief).any(|n| n == "wrap_up"));
}

/// Every chat's `acpmux` server lists `who_else` and tells the agent to call it instead of git
/// archaeology; its params name the chat's session, and `since` reads as a duration.
#[test]
fn who_else_is_listed_with_its_instruction_and_names_the_chat() {
    let all = tools_with_artifacts(false);
    assert!(crate::mcp_hint::names(&all).any(|n| n == "who_else"));
    let text = instructions(&all).unwrap();
    assert!(text.contains("call who_else"), "{text}");
    let p = who_else::params("s1", &json!({"files": ["a.rs", " "], "since": "2h"})).unwrap();
    assert_eq!(p, json!({"sessionId": "s1", "files": ["a.rs"], "sinceMs": 7_200_000}));
    assert!(who_else::params("s1", &json!({"files": "a.rs"})).is_err());
    let chief = allowed(all, Some(crate::agent_tools::CHIEF_TURN_TOOLS));
    assert!(!crate::mcp_hint::names(&chief).any(|n| n == "who_else"));
}

/// The tool's text names the peers that gave no answer, as the CLI does: a quiet peer is not
/// read as no one working there.
#[test]
fn who_else_text_names_the_peers_it_could_not_ask() {
    let answer =
        json!({"sessions": [], "unreached": [{"host": "my-vm", "error": "no answer in 5 s"}]});
    assert_eq!(
        who_else::text(&answer),
        "No other session works on these.\n(not asked: my-vm: no answer in 5 s)"
    );
}

/// Every chat's `acpmux` server lists the goal tools and says when to use them.
#[test]
fn goal_tools_are_listed_with_their_instruction() {
    let all = tools_with_artifacts(false);
    for name in ["goal_set", "goal_update", "goal_get"] {
        assert!(crate::mcp_hint::names(&all).any(|n| n == name), "{name}");
    }
    let text = instructions(&all).unwrap_or_default();
    assert!(text.contains("call goal_set with the objective and a checkable done-when"), "{text}");
}

/// `chat_history` is listed with its bounds stated, says when to use it, and builds one request
/// from its arguments; a range with a seq is refused before the daemon.
#[test]
fn chat_history_is_listed_with_its_bounds_and_builds_its_request() {
    let all = tools_with_artifacts(false);
    assert!(crate::mcp_hint::names(&all).any(|n| n == "chat_history"));
    let tool = super::history::tool();
    let described = tool["description"].as_str().unwrap();
    for bound in ["200 turns", "32 KiB", "64 KiB", "600 bytes", "first 160 bytes"] {
        assert!(described.contains(bound), "{bound}: {described}");
    }
    assert!(instructions(&all).unwrap_or_default().contains("call chat_history with a range"));
    let range = "s@3-9";
    assert_eq!(
        super::history::request("s", &json!({"range": range, "limit": null})).unwrap(),
        json!({"sessionId": "s", "range": range})
    );
    assert_eq!(
        super::history::request("s", &json!({"seq": 7, "offset": 100})).unwrap(),
        json!({"sessionId": "s", "seq": 7, "offset": 100})
    );
    assert!(super::history::request("s", &json!({"range": range, "seq": 7})).is_err());
    assert!(super::history::request("s", &json!("x")).is_err());
}

/// The watch tools are listed with their instruction and build the CLI's requests; a malformed
/// call is refused before it reaches the daemon.
#[test]
fn watch_tools_are_listed_and_build_the_cli_requests() {
    let all = tools_with_artifacts(false);
    let text = instructions(&all).unwrap_or_default();
    assert!(text.contains("call watch_add once"), "{text}");
    assert_eq!(
        watch::request("watch_add", &json!({"sessions": ["w"], "match": "BLOCKER"})).unwrap(),
        (method::MUX_WATCH_ADD, json!({"sessions": ["w"], "once": true, "match": "BLOCKER"}))
    );
    assert_eq!(
        watch::request("watch_rm", &json!({"id": "w1"})).unwrap(),
        (method::MUX_WATCH_RM, json!({"id": "w1"}))
    );
    assert!(watch::request("watch_add", &json!({"sessions": [1]})).is_err());
    assert!(watch::request("watch_rm", &json!({})).is_err());
}

/// Every Claude chat loads these instructions on every turn, so they stay a short steer per tool
/// (the tool descriptions carry the details): 2,842 bytes before the 2026-11-21 cut, 1,398 after.
#[test]
fn instructions_stay_short() {
    let text = instructions(&tools_with_artifacts(false)).unwrap();
    assert!(text.len() <= 1_600, "{} bytes: {text}", text.len());
    assert!(crate::offer_mcp::INSTRUCTIONS.len() <= 300);
    assert!(crate::subsession_mcp::instructions().len() <= 1_100);
    assert!(crate::computer_use::tools::INSTRUCTIONS.len() <= 900);
}

/// `inbox_read`'s list filters: `unread` keeps threads with unread messages, `from` the threads a
/// sender (by shown name, HOST/NAME or session id) wrote, `limit` the first N, saying how many
/// more match. None of them leaves the listing whole.
#[test]
fn an_inbox_listing_filters_by_unread_sender_and_limit() {
    let listing = || {
        json!({"threads": [
            {"threadId": "a", "from": ["lane-a"], "unread": 2, "count": 2,
             "sender": {"label": "lane-a", "session": "s-a", "machine": "host1"}},
            {"threadId": "b", "from": ["lane-b"], "unread": 0, "count": 4,
             "sender": {"label": "lane-b", "session": "s-b", "machine": null}},
            {"threadId": "c", "from": ["lane-a"], "unread": 1, "count": 1,
             "sender": {"label": "lane-a", "session": "s-a", "machine": "host1"}},
            {"threadId": "d", "from": ["lane-c"], "unread": 5, "count": 5, "sender": {}}]})
    };
    let ids = |v: &Value| -> Vec<String> {
        v["threads"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["threadId"].as_str().unwrap().to_owned())
            .collect()
    };
    let run = |args: Value| {
        let mut v = listing();
        let more = filter_threads(&mut v, &args);
        (ids(&v), more, v)
    };
    assert_eq!(run(json!({})).0, ["a", "b", "c", "d"]);
    assert_eq!(run(json!({"unread": true})).0, ["a", "c", "d"]);
    assert_eq!(run(json!({"from": "lane-a"})).0, ["a", "c"]);
    assert_eq!(run(json!({"from": "host1/lane-a"})).0, ["a", "c"]);
    assert_eq!(run(json!({"from": "s-b"})).0, ["b"]);
    assert_eq!(run(json!({"from": "nobody"})).0, Vec::<String>::new());
    let (kept, more, v) = run(json!({"unread": true, "limit": 2}));
    assert_eq!((kept, more), (vec!["a".to_owned(), "c".to_owned()], 1));
    assert_eq!(v["moreThreads"], 1);
    // A thread read is not a listing: left whole.
    let mut read = json!({"threadId": "a", "messages": [{"text": "hi"}]});
    assert_eq!(filter_threads(&mut read, &json!({"unread": true, "limit": 1})), 0);
    assert_eq!(read, json!({"threadId": "a", "messages": [{"text": "hi"}]}));
}

/// A thread listing says each thread once: the id it is replied by, not that id again under
/// another name; the sender's shown name in `from`, not the whole sender record the chat pane
/// reads; and no flag that is off, no count that is none, no id of the chat doing the reading.
/// The text line keeps printing the unread count the rows no longer carry.
#[test]
fn a_thread_listing_names_its_sender_once_and_the_reader_never() {
    let as_the_daemon_lists = || {
        json!({"sessionId": "00000000-0000-4000-8000-000000000001", "threads": [
            {"threadId": "pr:12", "key": "pr:12", "label": "#12", "class": "action",
             "from": ["lane-a"], "unread": 0, "new": 0, "count": 3, "newestAt": 1,
             "surgeHeld": false, "needYou": false, "newestPreview": "merged",
             "sender": {"label": "lane-a", "session": null, "machine": null, "relay": null,
                        "harness": null, "kind": null, "pid": null, "owner": null}}]})
    };
    let mut listed = as_the_daemon_lists();
    let text = crate::cli::session_inbox::describe(&listed);
    trim_threads(&mut listed);
    assert!(text.contains("0 unread of 3"), "the text line stopped saying it: {text}");
    assert!(listed.get("sessionId").is_none(), "the reader's own id: {listed}");
    let row = listed["threads"][0].as_object().unwrap();
    for gone in ["key", "sender", "unread", "new", "surgeHeld", "needYou"] {
        assert!(!row.contains_key(gone), "{gone} is said twice or not at all: {listed}");
    }
    for kept in ["threadId", "label", "class", "from", "count", "newestPreview"] {
        assert!(row.contains_key(kept), "{kept} was dropped: {listed}");
    }
    let before = as_the_daemon_lists().to_string().len();
    assert!(listed.to_string().len() * 2 < before, "{listed} of {before} bytes");
    // A thread's own read is not a listing: every sender it names stays, less its nulls, and
    // what a message says twice or leaves off goes.
    let mut read = json!({"threadId": "pr:12", "sessionId": "s-1",
        "messages": [{"from": "lane-a", "fromName": "lane-a", "class": "fyi", "kind": "fyi",
            "text": "hi", "details": null, "read": true, "surgeHeld": false,
            "sender": {"label": "lane-a", "session": "s-2", "relay": null}}]});
    trim_threads(&mut read);
    assert_eq!(
        read,
        json!({"threadId": "pr:12", "messages": [{"from": "lane-a", "class": "fyi", "text": "hi",
            "sender": {"label": "lane-a", "session": "s-2"}}]}),
        "a thread read kept what it says twice or not at all"
    );
}

/// The census of 2026-11-23 (cmuxterm-hq docs/findings/2026-11-23-mcp-tool-error-census.md)
/// counted inbox_reply's `inbox.no_sender` refusals and calls naming `to` but no thread: both
/// now reach the sender by name, and say so.
#[tokio::test]
async fn inbox_reply_with_no_session_in_its_thread_sends_to_the_thread_sender_by_name() {
    let (hub, client, _dir) = daemon().await;
    let me = session(&client, "reply-me").await;
    let them = session(&client, "reply-them").await;
    // A thread keyed by its sender's name with no message here: the old code refused it.
    let args = json!({"thread": "from:reply-them/pr:12", "text": "answer one"});
    let r = inbox_tool(&client, &me, "inbox_reply", &args).await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(text(&r).contains("as send sends it"), "{r}");
    assert!(r["structuredContent"]["rewritten"].as_str().unwrap().contains("reply-them"), "{r}");
    assert!(received(&hub, &them, "answer one").await, "reply-them never got the reply");
    // `to` with no thread is a send to it.
    let args = json!({"to": "reply-them", "text": "answer two"});
    let r = inbox_tool(&client, &me, "inbox_reply", &args).await;
    assert_eq!(r["isError"], false, "{r}");
    assert!(text(&r).contains("sent with send to `to`"), "{r}");
    assert!(received(&hub, &them, "answer two").await, "reply-them never got the second reply");
    // A thread whose sender is nobody known is still refused, naming both failures.
    let args = json!({"thread": "declared:nobody-anywhere", "text": "lost"});
    let r = inbox_tool(&client, &me, "inbox_reply", &args).await;
    assert_eq!(r["isError"], true, "{r}");
    assert!(text(&r).contains("inbox.no_sender") && text(&r).contains("nobody-anywhere"), "{r}");
    // Neither thread nor to: refused as before.
    let r = inbox_tool(&client, &me, "inbox_reply", &json!({"text": "x"})).await;
    assert_eq!(r["isError"], true, "{r}");
}

/// 2026-11-27: lanes woken with the person's asks called inbox_read with the thread id's shape
/// and every letter changed, read an empty thread with no error, and ended their turns. An id
/// this inbox does not hold is read as its one thread of that shape, else refused naming them.
#[test]
fn an_unknown_thread_id_is_read_as_its_one_listed_thread_of_that_shape() {
    let ids = ["from:one-host/main-ask-coord", "from:vm-host-2/asks-router", "pr:12"];
    let like = |t: &str| thread_like(t, &ids);
    assert_eq!(like("uegh:pew-yfka/jcoy-ufb-xrjkw"), Some("from:one-host/main-ask-coord"));
    assert_eq!(like("from:one-host/main-ask-coord"), Some("from:one-host/main-ask-coord"));
    assert_eq!(like("uegh:pew-yfka/jcoy-uf-xrjkw"), None, "a different shape is no match");
    assert_eq!(like("pr:34"), None, "short ids share shapes too often to guess");
    let twins = ["from:lane-aa/x-yy", "from:lane-bb/z-ww"];
    assert_eq!(thread_like("qwer:asdf-gh/j-kl", &twins), None, "two of the shape: no guess");
}

#[tokio::test]
async fn an_unknown_thread_read_is_an_error_not_an_empty_thread() {
    let (_hub, client, _dir) = daemon().await;
    let me = session(&client, "read-me").await;
    let r =
        inbox_tool(&client, &me, "inbox_read", &json!({"thread": "uegh:pewclu-yfka/jcoyso"})).await;
    assert_eq!(r["isError"], true, "{r}");
    assert!(text(&r).contains("no thread uegh:pewclu-yfka/jcoyso here"), "{r}");
}

#[test]
fn a_threads_sender_names_come_from_its_relay_its_name_then_its_key() {
    let thread = json!({"messages": [
        {"from": "codex-a", "sender": {"relay": {"machine": "mac-1", "session": "codex-a"}}},
        {"from": "codex-a"}
    ]});
    assert_eq!(thread_sender_names("from:codex-a/pr:7", &thread), ["mac-1/codex-a", "codex-a"]);
    assert_eq!(thread_sender_names("declared:claude-b", &Value::Null), ["claude-b"]);
    assert!(thread_sender_names("t-123", &Value::Null).is_empty());
}

/// 2026-11-28: five inbox_reply answers to notices that
/// programs relayed (`sender.relay` with `by` and `machine`, no session) went to the bare
/// machine name, which the mesh hub refused 404 `mesh.unknown_recipient`; each was dead-lettered.
/// Now such a reply is refused up front, saying the program reads no reply.
#[test]
fn a_reply_to_a_program_relays_notice_is_refused_up_front() {
    let relayed = |by: &str, machine: &str| json!({"messages": [{"from": machine, "sender": {"relay": {"by": by, "machine": machine}}}]});
    let notifier = relayed("notifier", "vm-2");
    assert_eq!(thread_program_relays(&notifier), [("notifier".to_owned(), "vm-2".to_owned())]);
    let why = reply_names("from:vm-2", &notifier).unwrap_err();
    assert!(why.contains("notifier on vm-2") && why.contains("reads no reply"), "{why}");
    let why = reply_names("from:cp-1", &relayed("now", "cp-1")).unwrap_err();
    assert!(why.contains("now on cp-1") && why.contains("not sent"), "{why}");
    let why = reply_names("t-1", &relayed("bot", "cp-1")).unwrap_err();
    assert!(why.contains("bot on cp-1") && why.contains("reads no reply"), "{why}");
    // A relay that names its session is a session's message: answered by name as before.
    let lane = json!({"messages": [{"from": "vm-1/fork-6",
        "sender": {"relay": {"by": "lane-gh", "machine": "vm-1", "session": "fork-6"}}}]});
    assert!(thread_program_relays(&lane).is_empty());
    assert_eq!(reply_names("from:vm-1/fork-6", &lane).unwrap(), ["vm-1/fork-6"]);
    // A thread a session also wrote in keeps that session, less the program's machine.
    let mixed = json!({"messages": [
        {"from": "cp-1", "sender": {"relay": {"by": "now", "machine": "cp-1"}}},
        {"from": "coord-a"}
    ]});
    assert_eq!(reply_names("from:cp-1", &mixed).unwrap(), ["coord-a"]);
    // No thread read at all: the key's name, as before.
    assert_eq!(reply_names("declared:claude-b", &Value::Null).unwrap(), ["claude-b"]);
}

/// The census of 2026-11-23 (cmuxterm-hq docs/findings/2026-11-23-mcp-tool-error-census.md)
/// replayed: each refused call shape of wrap_up, run_wait and inbox_reply it counted, by its
/// keys and value types (names made up), weighted by how often it came. Prints how many of
/// them still bounce; the same test on the code before this change gives the before number.
/// Left out: calls whose meaning is not clear (`{}`, a Claude Code shell id given as a run) and
/// failures that were no refusal (the client's own timeouts, hooks).
#[tokio::test]
async fn census_replay_wrap_up_run_wait_inbox_reply() {
    let (_hub, client, _dir) = daemon().await;
    let me = session(&client, "census-me").await;
    for name in ["census-a", "census-b"] {
        session(&client, name).await;
    }
    let bounced = |r: &Value| r["isError"] == true;
    let mut rows: Vec<(&str, u32, u32)> = Vec::new();

    let wrap_up = [
        (json!({"recap": "Did X.", "learned": "Use pnpm, not npm."}), 51),
        (
            json!({"recap": "Did X.", "learned": "a fact", "ask": "Merge?", "actions": ["Yes", "No"]}),
            2,
        ),
        (json!({"summary": "Did X.", "learned": "a fact"}), 1),
    ];
    let (mut n, mut bad) = (0, 0);
    for (args, weight) in wrap_up {
        n += weight;
        bad += if bounced(&wrap_up::call(&args)) { weight } else { 0 };
    }
    rows.push(("wrap_up", n, bad));

    let id = "bg-0123456789ab";
    let run_wait = [
        (json!({"repo": "o/r", "id": id, "timeoutSeconds": 600, "description": "d"}), 81),
        (json!({"repo": "-", "id": id, "timeoutSeconds": 600, "description": "d"}), 5),
        (json!({"id": id}), 5),
        (json!({"id": id, "timeout": "600"}), 6),
    ];
    let (mut n, mut bad) = (0, 0);
    for (args, weight) in run_wait {
        n += weight;
        let t = text(&bg::call(&client, &me, "run_wait", &args).await);
        let refused =
            ["repo is required", "give run", "repo must be"].iter().any(|r| t.contains(r));
        bad += if refused { weight } else { 0 };
    }
    rows.push(("run_wait", n, bad));

    // Senders named in the thread key (`from:`, `declared:NAME`) are sessions here; a label
    // (`declared:a session on HOST`) or an opaque key with no message here names nobody.
    let inbox_reply = [
        (json!({"thread": "from:census-a/pr:12", "text": "t"}), 22),
        (json!({"thread": "declared:census-b", "text": "t"}), 21),
        (json!({"thread": "declared:a session on host-x", "text": "t"}), 8),
        (json!({"thread": "topic:pr/o/r/12", "text": "t"}), 12),
        (json!({"to": "census-a", "text": "t"}), 7),
    ];
    let (mut n, mut bad) = (0, 0);
    for (args, weight) in inbox_reply {
        n += weight;
        bad +=
            if bounced(&inbox_tool(&client, &me, "inbox_reply", &args).await) { weight } else { 0 };
    }
    rows.push(("inbox_reply", n, bad));
    for (tool, n, bad) in rows {
        eprintln!("census replay: {tool}: {bad} of {n} bounce");
    }
}

/// Only the tools in `ALWAYS_LOADED` carry `anthropic/alwaysLoad`; every other one is deferred
/// behind ToolSearch. Today none qualifies by its cost rule, so every tool is deferred and still
/// listed.
#[test]
fn only_the_always_loaded_tools_skip_toolsearch() {
    let tools = super::tools();
    let list = tools.as_array().unwrap();
    for name in super::ALWAYS_LOADED {
        let tool =
            list.iter().find(|t| t["name"] == name).unwrap_or_else(|| panic!("{name} is listed"));
        assert_eq!(tool["_meta"]["anthropic/alwaysLoad"], true, "{name}");
    }
    let rest = list.iter().filter(|t| !super::ALWAYS_LOADED.contains(&t["name"].as_str().unwrap()));
    assert!(rest.clone().count() > 5);
    assert!(rest.into_iter().all(|t| t.get("_meta").is_none()));
    for name in ["wrap_up", "bg_start", "bg_output", "who_else", "inbox_read", "inbox_reply"] {
        assert!(list.iter().any(|t| t["name"] == name), "{name} is still listed");
    }
}

/// Why the bloat was possible: nothing measured what a tool costs, so a description, a field
/// or a whole sub-schema could grow by a sentence per fix and nobody saw it. Codex sends every
/// schema on every turn, and Claude reads a result's `structuredContent` whole, so these bytes
/// are tokens. This fails when one tool's schema, or a server's whole list, goes past its
/// budget; `--nocapture` prints every size. A tool that needs more says why in its own budget.
#[test]
fn every_tool_schema_fits_its_byte_budget() {
    const PER_TOOL: usize = 3 * 1024;
    let mut over = Vec::new();
    for (server, list, budget) in [
        // 28 KiB at #55308 (11-24); the tools added since earn the rest: settings_ask (#56129,
        // #56432), look (#55387), team_listen (#53713), watch_add's time wakes (#55530) and
        // wrap_up's customize answers (#54952), 31.1 KiB in all on 11-25. machine_request (#56624,
        // 970 B) merged without that count: 32,836 B on 11-26, so its own text was cut to fit
        // (32,745 B). chat_history and the tools that grew while the test crate did not compile
        // came to 35,680 B on 11-29: cut to fit, the budget kept.
        ("acpmux", tools(), 32 * 1024),
        ("cmux-subsessions", crate::subsession_mcp::tools(), 11 * 1024),
    ] {
        let mut total = 0;
        for tool in list.as_array().into_iter().flatten() {
            let bytes = tool.to_string().len();
            total += bytes;
            println!("SCHEMA {server} {} {bytes}", tool["name"].as_str().unwrap_or("?"));
            if bytes > PER_TOOL {
                over.push(format!("{server}/{}: {bytes} B > {PER_TOOL}", tool["name"]));
            }
        }
        println!("SCHEMA {server} TOTAL {total}");
        if total > budget {
            over.push(format!("{server}: {total} B of schemas > {budget}"));
        }
    }
    assert!(over.is_empty(), "tool schemas over budget (shorten them): {over:#?}");
}
