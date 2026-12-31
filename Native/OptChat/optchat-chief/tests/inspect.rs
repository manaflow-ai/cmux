//! The memory inspector (inspect/): a turn's prompt laid out again from the
//! trace is byte for byte what the turn sent; nodes and their children agree
//! with the agent's zoom; the HTTP server is loopback only, needs its token,
//! takes GET only, and never writes the memory.

use crate::common;

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::sync::Arc;

use common::*;
use optchat_chief::inspect::{Inspector, http, turn_prompt};
use optchat_chief::trace::Trace;
use optchat_host::Kind;
use serde_json::Value;

/// A harness with a trace and a memory big enough that the view has cache
/// marks and merged lines (450-byte messages, a 128 KB view).
fn harness(cached: bool, preload: usize) -> Harness {
    let mut h = Harness::new(default_script());
    let traces = h.dir.path().join("traces");
    h.brain.set_trace(Trace::open(&traces, false).unwrap());
    h.agents.inner.lock().unwrap().system_prompts = cached;
    for k in 0..preload {
        let text = format!("note {k}: {}", "context words ".repeat(31));
        h.chat.append(Kind::User, &text).unwrap();
    }
    assert!(h.chat.wait_idle(None, Some(WAIT)), "the compactor settles");
    h.connect();
    // Connecting may log (the engine note): its node is built before a test
    // reads the view twice (the API's, then the status's).
    assert!(
        h.chat.wait_idle(None, Some(WAIT)),
        "the compactor settles again"
    );
    h
}

fn inspector(h: &Harness) -> Arc<Inspector> {
    Arc::new(Inspector::new(
        h.chat.clone(),
        h.dir.path().join("traces"),
        h.dir.path().join("state").join("settle.json"),
        optchat_chief::prompt::claude_md(None),
    ))
}

fn starts(h: &Harness) -> Vec<Value> {
    optchat_chief::report::read(&h.dir.path().join("traces"), 0)
        .unwrap()
        .into_iter()
        .filter(|e| e["ev"] == "turn.start")
        .collect()
}

#[test]
fn backup_warning_follows_the_last_report_without_exposing_it() {
    use optchat_chief::paths::Paths;
    let home = tempfile::tempdir().unwrap();
    let primary = Paths::new(home.path());
    let named = Paths::new(&home.path().join("c/second"));
    let open = |paths: &Paths| {
        std::fs::create_dir_all(&paths.root).unwrap();
        Inspector::new(
            open_chat(&paths.chat),
            paths.traces.clone(),
            paths.settle_status.clone(),
            String::new(),
        )
    };
    let read = |inspector: &Inspector| {
        let response = optchat_chief::inspect::tool_answer(
            inspector,
            &serde_json::json!({"path": "/api/status"}),
            1 << 20,
            false,
        );
        assert_eq!(response["status"], 200);
        assert!(!response.to_string().contains("private-marker"));
        response["body"]["backup_blocked"].as_bool().unwrap()
    };

    let report = primary.root.join("backup.json");
    let first = open(&primary);
    let second = open(&named);
    assert!(!read(&first));
    assert!(!report.exists());
    let blocked = r#"{"state":"blocked","error":"private-marker","repo":"private-marker","text":"private-marker"}"#;
    std::fs::write(&report, blocked).unwrap();
    assert!(read(&first));
    assert!(!read(&second));
    drop(first);
    let reopened = open(&primary);
    assert!(read(&reopened));
    assert_eq!(std::fs::read_to_string(&report).unwrap(), blocked);

    std::fs::write(named.root.join("backup.json"), blocked).unwrap();
    for state in [
        "ok", "off", "retrying", "held", "unknown", "Blocked", "blocked ",
    ] {
        std::fs::write(&report, serde_json::json!({"state": state}).to_string()).unwrap();
        assert!(!read(&reopened), "{state}");
    }
    assert!(read(&second));
    for invalid in [
        "{",
        "{}",
        "null",
        "true",
        "3",
        r#""blocked""#,
        r#"{"state":true}"#,
        r#"{"state":null}"#,
        r#"{"state":1}"#,
        r#"{"state":["blocked"]}"#,
        r#"{"state":{"state":"blocked"}}"#,
        r#"{"state":"ok","state":"blocked"}"#,
        r#"["blocked"]"#,
    ] {
        std::fs::write(&report, invalid).unwrap();
        assert!(!read(&reopened), "{invalid}");
    }
}

#[test]
fn probes_and_review_requests_are_not_memory_nodes_on_the_timeline() {
    use serde_json::json;
    let h = harness(false, 0);
    let trace = Trace::open(&h.dir.path().join("traces"), false).unwrap();
    trace.emit("node", json!({"node":"probe","ms":233}));
    trace.emit("node", json!({"node":"memory_review","ms":127}));
    trace.emit("node", json!({"node":"0+1","ms":41}));
    trace.emit("turn.start", json!({"turn":"sample"}));
    trace.emit("node", json!({"node":"describe"}));
    trace.emit("node", json!({"node":"reaction"}));
    trace.emit("node", json!({"node":"0+2"}));
    let list = inspector(&h).answer("/api/turns", &[]).unwrap();
    let row = list["turns"].as_array().unwrap().last().unwrap();
    assert_eq!(row["nodes_before"], 1);
    assert_eq!(row["nodes_before_ms"], 41);
    assert_eq!(row["nodes_during"], 1);
}

/// The cached layout (Claude harness, a preset system prompt): the system
/// prompt with the view's head and every user block come back exactly.
#[test]
fn view_at_turn_equals_the_bytes_the_turn_sent_cached_layout() {
    let mut h = harness(true, 320);
    h.say("user_local", "first question");
    h.settle();
    for k in 0..20 {
        h.chat
            .append(
                Kind::Talk,
                &format!("later reply {k}: {}", "more ".repeat(90)),
            )
            .unwrap();
    }
    assert!(h.chat.wait_idle(None, Some(WAIT)));
    h.say("user_local", "second question");
    h.settle();
    let starts = starts(&h);
    assert_eq!(starts.len(), 2);
    let agents = h.agents.inner.lock().unwrap();
    for (k, start) in starts.iter().enumerate() {
        let prompt = turn_prompt(&h.chat, start, &optchat_chief::prompt::claude_md(None));
        assert_eq!(prompt.layout, "cached");
        assert!(
            prompt.view_matches && prompt.system_matches && prompt.messages_match,
            "{:?}",
            prompt.note
        );
        assert_eq!(
            prompt.blocks, agents.prompts[k],
            "turn {k}: the user blocks"
        );
        assert_eq!(
            Some(&prompt.system),
            agents.systems[k].as_ref(),
            "turn {k}: the system prompt"
        );
        assert_eq!(
            prompt.system,
            optchat_chief::prompt::claude_md(None),
            "the system prompt is the constant text alone (spec 3.3)"
        );
    }
    // Spec 5a: the view is frozen; the later entries went in the delta.
    assert_eq!(
        starts[0]["view"]["hash"], starts[1]["view"]["hash"],
        "the second turn sends the first turn's view again"
    );
    assert!(starts[1]["layout"]["delta"]["bytes"].as_u64().unwrap() > 9_000);
}

/// The blocks layout (no preset system prompt): view pieces, then the messages.
#[test]
fn view_at_turn_equals_the_bytes_the_turn_sent_blocks_layout() {
    let mut h = harness(false, 200);
    h.say("user_local", "hello there");
    h.settle();
    let start = &starts(&h)[0];
    let prompt = turn_prompt(&h.chat, start, &optchat_chief::prompt::claude_md(None));
    assert_eq!(prompt.layout, "blocks");
    assert!(
        prompt.view_matches && prompt.messages_match,
        "{:?}",
        prompt.note
    );
    assert_eq!(prompt.blocks, h.agents.inner.lock().unwrap().prompts[0]);
    assert_eq!(prompt.messages.len(), 1);
    assert_eq!(prompt.messages[0].2, "hello there");
}

/// Each view line names its node; a node's children are the two lines the
/// agent's zoom answers; one message zooms to the message whole.
#[test]
fn nodes_and_children_agree_with_zoom() {
    let h = harness(true, 320);
    let insp = inspector(&h);
    let now = insp
        .answer("/api/turn", &[("key".into(), "now".into())])
        .unwrap();
    let lines = now["lines"].as_array().unwrap();
    assert_eq!(lines.len(), h.chat.status().view_lines);
    assert!(
        lines.iter().any(|l| l["level"].as_u64().unwrap() > 0),
        "the view has merged lines"
    );
    let view = now["view"]["text"].as_str().unwrap();
    for line in lines {
        let off = line["offset"].as_u64().unwrap() as usize;
        let len = line["bytes"].as_u64().unwrap() as usize;
        assert!(view[off..off + len].starts_with(&format!("{}|", line["name"].as_str().unwrap())));
    }
    let merged = lines
        .iter()
        .find(|l| l["level"].as_u64().unwrap() > 0)
        .unwrap();
    let name = merged["name"].as_str().unwrap();
    let node = insp
        .answer("/api/node", &[("name".into(), name.into())])
        .unwrap();
    let (start, n) = (node["start"].as_u64().unwrap(), node["n"].as_u64().unwrap());
    assert_eq!(
        node["zoom"]["answer"].as_str().unwrap(),
        h.chat.zoom(start, n).unwrap()
    );
    let kids = node["children"].as_array().unwrap();
    assert_eq!(kids[0]["name"], format!("{}+{}", start, n / 2));
    assert_eq!(kids[1]["name"], format!("{}+{}", start + n / 2, n / 2));
    let zoomed: Vec<&str> = node["zoom"]["answer"].as_str().unwrap().lines().collect();
    for (kid, line) in kids.iter().zip(zoomed) {
        assert!(line.starts_with(&format!("{}|", kid["name"].as_str().unwrap())));
        assert!(
            kid["built"].as_bool().unwrap(),
            "a merged line's children are built"
        );
    }
    // Three hops down to one message.
    let mut at = name.to_owned();
    for _ in 0..n.trailing_zeros() {
        let node = insp
            .answer("/api/node", &[("name".into(), at.clone())])
            .unwrap();
        at = node["children"][0]["name"].as_str().unwrap().to_owned();
    }
    let leaf = insp
        .answer("/api/node", &[("name".into(), at.clone())])
        .unwrap();
    assert_eq!(leaf["n"], 1);
    let (_, text) = h.chat.message(start).unwrap();
    assert_eq!(leaf["message"]["text"].as_str().unwrap(), text);
    // A level lists 2^l-message nodes; bad names are refused.
    let level = insp
        .answer("/api/level", &[("l".into(), "1".into())])
        .unwrap();
    assert_eq!(
        level["count"].as_u64().unwrap(),
        h.chat.status().messages / 2
    );
    assert_eq!(
        insp.answer("/api/node", &[("name".into(), "3+2".into())])
            .unwrap_err()
            .0,
        400
    );
    assert_eq!(
        insp.answer("/api/node", &[("name".into(), "0+1048576".into())])
            .unwrap_err()
            .0,
        404
    );
    // date(id) and search answer like the tools.
    let date = insp
        .answer("/api/date", &[("id".into(), "5".into())])
        .unwrap();
    assert_eq!(date["date"].as_str(), h.chat.date(5).as_deref());
    let hits = insp
        .answer("/api/search", &[("q".into(), "note 7:".into())])
        .unwrap();
    assert!(
        hits["hits"]
            .as_array()
            .unwrap()
            .iter()
            .any(|x| x["name"] == "7+1")
    );
}

struct Got {
    status: u16,
    headers: String,
    body: String,
}

fn get(addr: SocketAddr, method: &str, path: &str, host: &str, extra: &str) -> Got {
    let mut s = TcpStream::connect(addr).unwrap();
    write!(s, "{method} {path} HTTP/1.1\r\nHost: {host}\r\n{extra}\r\n").unwrap();
    let mut raw = String::new();
    s.read_to_string(&mut raw).unwrap();
    let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
    let status = head.split_whitespace().nth(1).unwrap().parse().unwrap();
    Got {
        status,
        headers: head.to_owned(),
        body: body.to_owned(),
    }
}

/// Loopback only, token or ticket only, GET only.
#[test]
fn the_server_refuses_non_loopback_missing_tokens_and_writes() {
    let h = harness(true, 40);
    let token = http::new_secret().unwrap();
    let wide: SocketAddr = "0.0.0.0:0".parse().unwrap();
    assert!(
        http::start(inspector(&h), wide, token.clone()).is_err(),
        "a non-loopback bind is refused"
    );
    let running =
        http::start(inspector(&h), "127.0.0.1:0".parse().unwrap(), token.clone()).unwrap();
    let addr = running.addr;
    let host = format!("127.0.0.1:{}", addr.port());
    let bearer = format!("Authorization: Bearer {token}\r\n");
    assert_eq!(get(addr, "GET", "/api/status", &host, "").status, 401);
    assert_eq!(
        get(
            addr,
            "GET",
            "/api/status",
            &host,
            "Authorization: Bearer nope\r\n"
        )
        .status,
        401
    );
    let ok = get(addr, "GET", "/api/status", &host, &bearer);
    assert_eq!(ok.status, 200);
    let status: Value = serde_json::from_str(&ok.body).unwrap();
    assert_eq!(status["messages"], 40);
    assert_eq!(
        get(addr, "GET", "/api/status", "evil.example:80", &bearer).status,
        403,
        "DNS rebinding"
    );
    for method in ["POST", "PUT", "DELETE", "PATCH"] {
        assert_eq!(
            get(addr, method, "/api/status", &host, &bearer).status,
            405,
            "{method}"
        );
    }
    assert!(!running.url().contains(&token), "no secret in the URL");
    // The page: a one-time ticket buys a cookie session.
    assert_eq!(get(addr, "GET", "/", &host, "").status, 401);
    assert_eq!(get(addr, "GET", "/api/ticket", &host, "").status, 401);
    let ticket: Value =
        serde_json::from_str(&get(addr, "GET", "/api/ticket", &host, &bearer).body).unwrap();
    let ticket = ticket["ticket"].as_str().unwrap();
    let probe = get(addr, "HEAD", &format!("/?ticket={ticket}"), &host, "");
    assert_eq!(probe.status, 401, "a HEAD does not spend the ticket");
    let spent = get(addr, "GET", &format!("/?ticket={ticket}"), &host, "");
    assert_eq!(spent.status, 303);
    assert!(
        spent
            .headers
            .contains(&format!("optchat_inspector_{}=", addr.port())),
        "the cookie is per port"
    );
    let cookie = spent
        .headers
        .lines()
        .find_map(|l| l.strip_prefix("Set-Cookie: "))
        .unwrap()
        .split(';')
        .next()
        .unwrap()
        .to_owned();
    assert!(spent.headers.contains("HttpOnly") && spent.headers.contains("SameSite=Strict"));
    // The browser loads the ticket URL again when the tab moves into its
    // column: within 10 s that reload gets the same session, not a new one.
    let again = get(addr, "GET", &format!("/?ticket={ticket}"), &host, "");
    assert_eq!(again.status, 303);
    assert!(again.headers.contains(&cookie), "the same session");
    // A ticket nobody minted buys nothing.
    assert_eq!(
        get(
            addr,
            "GET",
            &format!("/?ticket={}", "0".repeat(64)),
            &host,
            ""
        )
        .status,
        401
    );
    let page = get(addr, "GET", "/", &host, &format!("Cookie: {cookie}\r\n"));
    assert_eq!(page.status, 200);
    assert!(page.headers.contains("Content-Security-Policy"));
    assert_eq!(
        get(
            addr,
            "GET",
            "/api/status",
            &host,
            &format!("Cookie: {cookie}\r\n")
        )
        .status,
        200
    );
}

/// A web page cannot read the inspector: a foreign or `null` Origin is
/// refused even with the token or a session, so neither a cross-site fetch
/// nor a DNS-rebound name on another port gets an answer. A same-origin
/// request (no Origin, or the inspector's own loopback origin) is served.
#[test]
fn a_foreign_origin_is_refused_even_with_the_token() {
    let h = harness(true, 40);
    let token = http::new_secret().unwrap();
    let running =
        http::start(inspector(&h), "127.0.0.1:0".parse().unwrap(), token.clone()).unwrap();
    let addr = running.addr;
    let port = addr.port();
    let host = format!("127.0.0.1:{port}");
    let bearer = format!("Authorization: Bearer {token}\r\n");
    for origin in [
        "https://evil.example".to_owned(),
        "null".to_owned(),
        format!("http://evil.example:{port}"),
        format!("http://127.0.0.1:{}", port.wrapping_add(1)),
        format!("https://127.0.0.1:{port}"),
    ] {
        let extra = format!("{bearer}Origin: {origin}\r\n");
        for path in ["/api/status", "/api/ticket", "/"] {
            assert_eq!(
                get(addr, "GET", path, &host, &extra).status,
                403,
                "{origin} {path}"
            );
        }
    }
    for origin in [
        format!("http://127.0.0.1:{port}"),
        format!("http://localhost:{port}"),
        format!("http://[::1]:{port}"),
    ] {
        let extra = format!("{bearer}Origin: {origin}\r\n");
        assert_eq!(
            get(addr, "GET", "/api/status", &host, &extra).status,
            200,
            "{origin}"
        );
    }
    assert_eq!(
        get(addr, "GET", "/api/status", &host, &bearer).status,
        200,
        "no Origin"
    );
    // HEAD gets the same rule; two Origin headers are refused.
    let foreign = format!("{bearer}Origin: https://evil.example\r\n");
    assert_eq!(
        get(addr, "HEAD", "/api/status", &host, &foreign).status,
        403
    );
    let two =
        format!("{bearer}Origin: http://127.0.0.1:{port}\r\nOrigin: https://evil.example\r\n");
    assert_eq!(get(addr, "GET", "/api/status", &host, &two).status, 403);
    // The localhost Host with the localhost origin is served.
    let localhost = format!("localhost:{port}");
    let own = format!("{bearer}Origin: http://localhost:{port}\r\n");
    assert_eq!(
        get(addr, "GET", "/api/status", &localhost, &own).status,
        200
    );
    // A page on another loopback port sends no Origin on a no-cors request
    // but its browser marks it same-site: refused, also with the token.
    for site in ["same-site", "cross-site"] {
        let extra = format!("{bearer}Sec-Fetch-Site: {site}\r\nSec-Fetch-Mode: no-cors\r\n");
        assert_eq!(
            get(addr, "GET", "/api/status", &host, &extra).status,
            403,
            "{site}"
        );
    }
    let same = format!("{bearer}Sec-Fetch-Site: same-origin\r\nSec-Fetch-Mode: cors\r\n");
    assert_eq!(get(addr, "GET", "/api/status", &host, &same).status, 200);
    // A top-level navigation to the page is not refused for its site (it
    // still needs a ticket or a session).
    let nav = "Sec-Fetch-Site: cross-site\r\nSec-Fetch-Mode: navigate\r\n";
    assert_eq!(get(addr, "GET", "/", &host, nav).status, 401);
}

/// Every endpoint, called on a quiet memory, leaves the database as it was.
#[test]
fn the_api_never_writes_the_memory() {
    let mut h = harness(true, 120);
    h.say("user_local", "a question");
    h.settle();
    assert!(h.chat.wait_idle(None, Some(WAIT)));
    let db = h.chat.db_path();
    let wal = db.with_extension("sqlite3-wal");
    let before = (
        std::fs::read(&db).unwrap(),
        std::fs::metadata(&wal).map(|m| m.len()).ok(),
        h.chat.status(),
    );
    let insp = inspector(&h);
    let key = starts(&h)[0]["turn"].as_str().unwrap().to_owned();
    let q = |k: &str, v: &str| vec![(k.to_owned(), v.to_owned())];
    for (path, query) in [
        ("/api/status", vec![]),
        ("/api/turns", vec![]),
        ("/api/turn", q("key", &key)),
        ("/api/turn", q("key", "now")),
        ("/api/node", q("name", "0+64")),
        ("/api/level", q("l", "2")),
        ("/api/date", q("id", "3")),
        ("/api/search", q("q", "context")),
    ] {
        insp.answer(path, &query)
            .unwrap_or_else(|e| panic!("{path}: {e:?}"));
    }
    let after = (
        std::fs::read(&db).unwrap(),
        std::fs::metadata(&wal).map(|m| m.len()).ok(),
        h.chat.status(),
    );
    assert!(before.0 == after.0, "the database file is unchanged");
    assert_eq!(before.1, after.1, "the WAL did not grow");
    assert_eq!(before.2, after.2);
}

/// After its reload window a spent ticket buys nothing.
#[test]
fn a_spent_ticket_expires() {
    let h = harness(true, 10);
    let token = http::new_secret().unwrap();
    let running =
        http::start(inspector(&h), "127.0.0.1:0".parse().unwrap(), token.clone()).unwrap();
    let addr = running.addr;
    let host = format!("127.0.0.1:{}", addr.port());
    let bearer = format!("Authorization: Bearer {token}\r\n");
    let ticket: Value =
        serde_json::from_str(&get(addr, "GET", "/api/ticket", &host, &bearer).body).unwrap();
    let url = format!("/?ticket={}", ticket["ticket"].as_str().unwrap());
    assert_eq!(get(addr, "GET", &url, &host, "").status, 303);
    std::thread::sleep(std::time::Duration::from_secs(11));
    assert_eq!(get(addr, "GET", &url, &host, "").status, 401);
}

/// The tools socket's `inspect` tool (a remote owner's route, through the
/// brain's daemon): the same answers as HTTP for the read-only paths,
/// nothing else, GET only (POST only for the owner's change paths, which
/// tests/memory_edit.rs covers), and a size cap.
#[test]
fn the_tools_socket_inspect_tool_is_read_only_by_construction() {
    let mut h = harness(true, 120);
    h.say("user_local", "a question");
    h.settle();
    assert!(h.chat.wait_idle(None, Some(WAIT)));
    let insp = inspector(&h);
    let sock = h.dir.path().join("tools.sock");
    optchat_chief::tools::serve_all(
        &sock,
        optchat_chief::tools::Served {
            memory: h.chat.clone(),
            orchestrator: None,
            control: None,
            inspector: Some(insp.clone()),
            chief: None,
            turn: None,
            peers: None,
            fork: None,
            mcp: None,
        },
    )
    .unwrap();
    let ask = |req: Value| -> Value {
        use std::io::{BufRead, BufReader};
        let mut s = std::os::unix::net::UnixStream::connect(&sock).unwrap();
        writeln!(s, "{req}").unwrap();
        let mut line = String::new();
        BufReader::new(s).read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    };
    let db = h.chat.db_path();
    let before = std::fs::read(&db).unwrap();
    for (path, query) in [
        ("/api/status", serde_json::json!({})),
        ("/api/turns", serde_json::json!({})),
        ("/api/turn", serde_json::json!({"key": "now"})),
        ("/api/node", serde_json::json!({"name": "0+8"})),
        ("/api/level", serde_json::json!({"l": "1"})),
        ("/api/date", serde_json::json!({"id": "3"})),
        ("/api/search", serde_json::json!({"q": "context"})),
    ] {
        let got = ask(
            serde_json::json!({"tool": "inspect", "method": "GET", "path": path, "query": query}),
        );
        assert_eq!(got["status"], 200, "{path}: {got}");
        let pairs: Vec<(String, String)> = query
            .as_object()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_owned()))
            .collect();
        let direct = insp.answer(path, &pairs).unwrap();
        if path != "/api/status" && path != "/api/turns" {
            assert_eq!(got["body"], direct, "{path}: same answer as HTTP");
        }
    }
    // Only the seven paths; GET only; an unknown tool path is refused.
    for path in [
        "/api/ticket",
        "/",
        "/index.html",
        "/api/../etc",
        "/api/write",
    ] {
        let got = ask(serde_json::json!({"tool": "inspect", "path": path}));
        assert_eq!(got["status"], 404, "{path}: {got}");
    }
    for method in ["POST", "PUT", "DELETE"] {
        let got =
            ask(serde_json::json!({"tool": "inspect", "method": method, "path": "/api/status"}));
        assert_eq!(got["status"], 405, "{method}");
    }
    // Answers above the cap are refused, not cut.
    const { assert!(optchat_chief::inspect::INSPECT_MAX_BYTES <= 8 * 1024 * 1024) };
    let big = optchat_chief::inspect::tool_answer(
        &insp,
        &serde_json::json!({"tool": "inspect", "path": "/api/turn", "query": {"key": "now"}}),
        64,
        false,
    );
    assert_eq!(big["status"], 413);
    assert!(big.get("body").is_none());
    assert!(
        std::fs::read(&db).unwrap() == before,
        "the tool never writes the memory"
    );
}
