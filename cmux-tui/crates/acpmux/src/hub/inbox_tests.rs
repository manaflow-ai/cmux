#![cfg(acpmux_tests_hub)]
//! The inbox's pure parts (`inbox.rs`): threads, what it takes, what wakes a chat, the notice.

use super::*;
use crate::hub::inbox::admit::notice_waited;

impl Item {
    /// Message `prompt_id` from agent `from`, that a notice carries now.
    pub(in crate::hub) fn carried(prompt_id: &str, from: &str, text: &str) -> Self {
        Self {
            surge_held: false,
            verdict: None,
            prompt_id: prompt_id.to_owned(),
            notice: None,
            answered: None,
            thread: format!("from:{from}"),
            from: from.to_owned(),
            from_session: None,
            asker: None,
            sender: crate::prompt_provenance::sender_record(None, None, None).into(),
            class: PromptClass::Result,
            report: false,
            waited: false,
            gather: false,
            supersede: None,
            watch_due: false,
            at: now_ms(),
            within: None,
            text: text.to_owned(),
            details: None,
            tool_notice: None,
            fire: false,
            noticed: true,
            read: false,
            answer: None,
            reader: None,
        }
    }
}

#[test]
fn fyi_flush_is_a_fifteen_minute_austerity_window() {
    // FYIs are intentionally coalesced to at most four notice turns per hour;
    // blockers and questions still bypass this timer in `wakes_as`.
    assert_eq!(FLUSH_MS, 15 * 60 * 1000);
}

#[test]
fn an_unclassified_notice_defaults_to_fyi_without_changing_explicit_classes() {
    assert_eq!(default_notice_class(None), PromptClass::Fyi);
    for class in PromptClass::ALL {
        assert_eq!(default_notice_class(Some(class)), class);
    }
}

fn item(
    prompt_id: &str,
    thread: &str,
    from: &str,
    class: PromptClass,
    at: u64,
    text: &str,
) -> Item {
    Item {
        surge_held: false,
        verdict: None,
        prompt_id: prompt_id.to_owned(),
        notice: None,
        answered: None,
        thread: thread.to_owned(),
        from: from.to_owned(),
        from_session: None,
        asker: None,
        sender: Value::Null.into(),
        class,
        report: false,
        waited: false,
        gather: false,
        supersede: None,
        watch_due: false,
        at,
        within: None,
        text: text.to_owned(),
        details: None,
        tool_notice: None,
        fire: false,
        noticed: false,
        read: false,
        answer: None,
        reader: None,
    }
}

#[test]
fn a_thread_is_the_senders_pr_or_topic_else_the_pr_its_first_line_names_else_the_sender() {
    assert_eq!(thread_key(Some("pr:12"), "lane-a", "anything"), "pr:12");
    assert_eq!(thread_key(None, "lane-a", "merged #27133 at last\nsee #1"), "from:lane-a/pr:27133");
    let link = "https://github.com/manaflow-ai/cmux/pull/27520 is green";
    assert_eq!(thread_key(None, "lane-a", link), "from:lane-a/pr:27520");
    assert_eq!(thread_key(None, "lane-a", "no number here\n#5 below"), "from:lane-a");
    assert_eq!(thread_key(None, "lane-a", "#0 is nothing"), "from:lane-a");
    // Multibyte text around the markers: the number after `#` or `pull/` is read on its own
    // char boundary.
    assert_eq!(thread_key(None, "lane-a", "合并 #42 完成"), "from:lane-a/pr:42");
    assert_eq!(thread_key(None, "lane-a", "見て pull/7"), "from:lane-a/pr:7");
    assert_eq!(thread_key(None, "lane-a", "末尾#"), "from:lane-a");
}

#[test]
fn a_self_declared_label_has_a_distinct_thread_key_and_display() {
    let provenance = crate::prompt_provenance::named_sender("dot", "target");
    assert_eq!(thread_sender(Some(&provenance), "dot"), "declared:dot");
    assert_eq!(thread_key(None, "declared:dot", "hello"), "declared:dot");
    let sender = crate::prompt_provenance::sender_record(Some(&provenance), None, None);
    assert_eq!(display_sender(&sender, "dot"), "dot (self-declared, unauthenticated)");
    assert_eq!(label("declared:dot"), "dot (self-declared, unauthenticated)");
    assert_eq!(legacy_thread_key(Some(&provenance), "dot", "from:dot".into()), "declared:dot");
    assert_eq!(
        legacy_thread_key(Some(&provenance), "dot", "from:dot/pr:7".into()),
        "declared:dot/pr:7"
    );
    let mut old = item("old", "declared:dot", "dot", PromptClass::Result, 1, "hello");
    assert!(thread_matches(&old, "from:dot", true));
    old.thread = "from:other".into();
    assert!(!thread_matches(&old, "from:dot", true));
    let authenticated = crate::prompt_provenance::stamp_declared(
        crate::prompt_provenance::stamp_sender(
            crate::prompt_provenance::session_message("dot", "dot", "target"),
            Some(&crate::prompt_provenance::BoundSender {
                session_id: Some("dot".into()),
                harness: Some("codex".into()),
                relay: None,
                display_name: None,
            }),
        ),
        Some("other"),
    );
    assert_eq!(thread_sender(Some(&authenticated), "dot"), "dot");
    assert_eq!(thread_key(None, "dot", "hello"), "from:dot");
}

#[test]
fn an_authenticated_session_named_declared_does_not_collide_with_a_declared_label() {
    assert_eq!(thread_key(None, "declared:dot", "hello"), "declared:dot");
    assert_eq!(thread_key(None, "session:declared:dot", "hello"), "from:declared:dot");
    assert_eq!(thread_key(None, &thread_sender(None, "session:dot"), "hello"), "from:session:dot");
}

#[test]
fn an_authenticated_message_and_reply_keep_name_threads_on_each_side() {
    let authenticated = crate::prompt_provenance::stamp_sender(
        crate::prompt_provenance::session_message("dot-session", "dot", "target"),
        Some(&crate::prompt_provenance::BoundSender {
            session_id: Some("dot-session".into()),
            harness: Some("codex".into()),
            relay: None,
            display_name: None,
        }),
    );
    let sender = thread_sender(Some(&authenticated), "dot");
    let incoming = thread_key(None, &sender, "hello");
    assert_eq!(incoming, "from:dot");
    // `inbox_reply` uses this key for the message placed in the original sender's inbox.
    assert_eq!(reply_thread_key(&incoming, "target"), "from:target");
    assert_eq!(thread_key(None, "target", "reply"), "from:target");
}

#[test]
fn an_old_from_key_falls_back_only_when_no_exact_session_thread_exists() {
    let declared = item("declared", "declared:dot", "dot", PromptClass::Result, 1, "old");
    assert!(thread_matches(&declared, "from:dot", true));
    assert!(!thread_matches(&declared, "from:dot", false));
}

#[test]
fn an_explicit_thread_is_a_pr_number_or_a_one_line_topic() {
    let of = |v: Value| explicit_thread(Some(&v));
    assert_eq!(of(json!({"pr": 12})).unwrap().as_deref(), Some("pr:12"));
    assert_eq!(of(json!({"pr": "#12"})).unwrap().as_deref(), Some("pr:12"));
    assert_eq!(of(json!({"topic": "plan"})).unwrap().as_deref(), Some("topic:plan"));
    // A threadId the receiver's inbox named is that thread.
    assert_eq!(
        of(json!({"topic": "from:lane-a/pr:3"})).unwrap().as_deref(),
        Some("from:lane-a/pr:3")
    );
    assert_eq!(of(json!({})).unwrap(), None);
    for bad in [json!({"pr": 0}), json!({"pr": "x"}), json!({"topic": "a\nb"}), json!({"topic": 3})]
    {
        let e = of(bad.clone()).unwrap_err();
        assert_eq!(e.data.as_ref().unwrap()["reason"], "thread.value_refused", "{bad}");
    }
}

#[test]
fn the_inbox_takes_another_agents_text_only() {
    let text = [json!({"type": "text", "text": "merged"})];
    assert!(takes(true, false, Control::Local, &text, None));
    assert!(!takes(false, false, Control::Local, &text, None), "the person's own");
    assert!(!takes(true, true, Control::Local, &text, None), "sent now");
    assert!(!takes(true, false, Control::Web, &text, None), "a Web one");
    let image = [json!({"type": "image", "mimeType": "image/png", "data": ""})];
    assert!(!takes(true, false, Control::Local, &image, None));
    let hidden = [json!({"type": "text", "text": "x", "_meta": {"hidden": true}})];
    assert!(!takes(true, false, Control::Local, &hidden, None));
    let slash = [json!({"type": "text", "text": "/compact"})];
    assert!(!takes(true, false, Control::Local, &slash, None));
    let notice = json!({"kind": NOTICE_KIND});
    assert!(!takes(true, false, Control::Local, &text, Some(&notice)));
}

#[test]
fn only_a_plain_send_goes_to_the_inbox() {
    assert!(plain_send(false, false, false, false, false), "from this host or a peer's forward");
    assert!(!plain_send(true, false, false, false, false), "a team message");
    assert!(!plain_send(false, true, false, false, false), "a correction under a supersede key");
    assert!(plain_send(false, true, false, false, true), "a tool's notice under a supersede key");
    assert!(!plain_send(false, false, true, false, false), "a steer-only send");
    assert!(!plain_send(false, false, false, true, false), "a cmux agent message");
    assert!(plain_kind(None));
    assert!(plain_kind(Some(&json!({"kind": "session_message"}))));
    assert!(plain_kind(Some(&json!({"kind": "agent_message"}))));
    for kind in ["lane_report", "task_result", "offer_result", "agent_digest"] {
        assert!(!plain_kind(Some(&json!({"kind": kind}))), "{kind}");
    }
}

#[test]
fn blockers_wake_any_chat_actions_only_from_its_parent_or_delegator_and_fyis_never() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "lane", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    meta.turn_count = 3;
    let from = |class, session: Option<&str>| {
        let mut i = item("p", "t", "x", class, 0, "");
        i.from_session = session.map(str::to_owned);
        i
    };
    let (block, question) = (from(PromptClass::Block, None), from(PromptClass::Question, None));
    assert!(wakes(&meta, &block) && wakes(&meta, &question));
    assert!(!wakes(&meta, &from(PromptClass::Fyi, Some("parent"))));
    let stranger = from(PromptClass::Result, Some("other"));
    assert!(!wakes(&meta, &stranger));
    meta.delegator = Some("other".into());
    assert!(wakes(&meta, &stranger), "its delegator");
    meta.delegator = None;
    let mut report = from(PromptClass::Result, Some("child"));
    report.report = true;
    assert!(wakes(&meta, &report), "a report of work it gave");
    meta.lineage = Some(crate::store::Lineage {
        parent: "parent".into(),
        root: "parent".into(),
        depth: 1,
        tool_call_id: None,
    });
    assert!(wakes(&meta, &from(PromptClass::Result, Some("parent"))), "its parent");
    meta.delegator = None;
    meta.turn_count = 0;
    assert!(wakes(&meta, &from(PromptClass::Result, None)), "a chat's first work");
}

#[test]
fn a_notice_is_one_line_per_thread_blockers_first_then_the_newest() {
    let items = [
        item("a1", "pr:9", "lane-a", PromptClass::Result, 1, "first"),
        item("b1", "from:lane-b", "lane-b", PromptClass::Fyi, 5, "fyi"),
        item("a2", "pr:9", "lane-c", PromptClass::Result, 3, &format!("{}\nmore", "x".repeat(130))),
        item("q1", "topic:plan", "lane-d", PromptClass::Question, 2, "which branch?"),
    ];
    let refs: Vec<&Item> = items.iter().collect();
    let (text, parts) = render(&refs);
    let lines: Vec<&str> = text.lines().collect();
    // Short: every message whole, and no instructions (the tools say what the inbox is).
    assert_eq!(lines[0], "[inbox] New messages from other agents in 3 threads.", "{text}");
    assert_eq!(
        lines[1],
        "- [blocker] 1 new in \"plan\" from lane-d: which branch? (thread topic:plan)"
    );
    assert_eq!(lines[2], "- 1 new in messages from lane-b: fyi (thread from:lane-b)");
    assert_eq!(lines[3], "- 2 new in #9 from lane-a, lane-c (thread pr:9):");
    assert_eq!(
        lines[4..],
        ["  > lane-a: first", "  >", &format!("  > lane-c: {}", "x".repeat(130)), "  > more"]
    );
    assert_eq!(
        parts[2],
        json!({
            "threadId": "pr:9", "label": "#9", "new": 2, "from": ["lane-a", "lane-c"],
            "promptIds": ["a1", "a2"], "blocker": false,
            "preview": format!("{}…", "x".repeat(120)), "newestAt": 3,
            "messages": [
                {"promptId": "a1", "from": "lane-a", "at": 1, "text": "first"},
                {"promptId": "a2", "from": "lane-c", "at": 3, "text": format!("{}\nmore", "x".repeat(130))},
            ],
        })
    );
    assert_eq!(parts[0]["blocker"], true);
    assert_eq!(parts[0]["label"], "\"plan\"");
}

#[test]
fn a_long_notice_has_previews_and_says_how_to_read_a_thread_from_any_harness() {
    let long = format!("landed\n{}", "y".repeat(WHOLE_BYTES));
    let mut sent = item("a1", "pr:9", "lane-a", PromptClass::Result, 1, &long);
    sent.from_session = Some("s-a".into());
    let items = [sent];
    let refs: Vec<&Item> = items.iter().collect();
    let (text, parts) = render(&refs);
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 2, "{text}");
    assert!(
        lines[0].starts_with("[inbox] New messages from other agents in 1 thread. Read one whole")
    );
    assert!(
        lines[0].contains("acpmux session inbox \"$ACPMUX_SESSION_ID\" --thread ID --mark-read"),
        "the shell form, for an agent with no inbox_read tool: {text}"
    );
    assert_eq!(lines[1], "- 1 new in #9 from lane-a: landed (thread pr:9)");
    assert_eq!(parts[0]["fromSession"], "s-a");
    assert_eq!(parts[0]["preview"], "landed");
    assert!(parts[0].get("messages").is_none(), "previews only: {}", parts[0]);
}

/// Past `WHOLE_BYTES`, a thread's part still holds its newest message whole while it is
/// `NEWEST_BYTES` or less, so the transcript draws it at once rather than a first line that grows
/// into it once read (Leo, 2026-11-09: "we should keep going further into the whole messaging
/// system type situation"); the agent's text keeps its preview, and the notice's newest messages
/// stay within `NEWEST_TOTAL_BYTES`.
#[test]
fn a_long_notice_parts_hold_each_threads_newest_message_whole_under_a_bound() {
    let newest = format!("landed\n{}", "y".repeat(WHOLE_BYTES));
    let too_long = format!("huge\n{}", "z".repeat(NEWEST_BYTES));
    let items = [
        item("a1", "pr:9", "lane-a", PromptClass::Result, 1, "older, first"),
        item("a2", "pr:9", "lane-a", PromptClass::Result, 2, &newest),
        item("b1", "pr:7", "lane-b", PromptClass::Result, 3, &too_long),
    ];
    let refs: Vec<&Item> = items.iter().collect();
    let (text, parts) = render(&refs);
    let thread =
        |key: &str| parts.as_array().unwrap().iter().find(|p| p["threadId"] == key).unwrap();
    assert_eq!(thread("pr:9")["newest"], newest.as_str(), "the newest of the thread, whole");
    assert!(thread("pr:9").get("messages").is_none());
    assert!(thread("pr:7").get("newest").is_none(), "past NEWEST_BYTES: the preview alone");
    assert_eq!(thread("pr:7")["preview"], "huge");
    assert!(!text.contains(&"y".repeat(100)), "the agent's text keeps previews: {text}");
    // Many threads: their newest messages stop at the notice's bound.
    let body = "w".repeat(NEWEST_BYTES);
    let items: Vec<Item> = (0..8)
        .map(|n| {
            item(&format!("c{n}"), &format!("pr:{n}"), "lane-c", PromptClass::Result, n, &body)
        })
        .collect();
    let refs: Vec<&Item> = items.iter().collect();
    let (_, parts) = render(&refs);
    let held: usize = parts
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|p| p.get("newest")?.as_str().map(str::len))
        .sum();
    assert_eq!(held, NEWEST_TOTAL_BYTES, "{held}");
}

#[test]
fn a_whole_notice_keeps_every_message_as_it_was_sent() {
    let items = [
        item("a1", "pr:9", "lane-a", PromptClass::Result, 1, "   \n"),
        item("b1", "pr:7", "lane-b", PromptClass::Result, 2, "\n    let x = 1;\n    x\n\n"),
    ];
    let refs: Vec<&Item> = items.iter().collect();
    let (text, parts) = render(&refs);
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(
        lines[1..],
        [
            "- 1 new in #7 from lane-b (thread pr:7):",
            "  >     let x = 1;",
            "  >     x",
            "- 1 new in #9 from lane-a (thread pr:9):",
            "  >",
        ],
        "a blank message keeps its line, an indented one its indent: {text}"
    );
    assert_eq!(parts[0]["messages"][0]["text"], "\n    let x = 1;\n    x\n\n");
    assert_eq!(parts[1]["messages"][0]["text"], "   \n");
    // The 4 KB counts the text as sent, blank lines and spaces too.
    let padded = format!("ok{}", " ".repeat(WHOLE_BYTES));
    let items = [item("c1", "pr:9", "lane-a", PromptClass::Result, 1, &padded)];
    let refs: Vec<&Item> = items.iter().collect();
    assert!(render(&refs).1[0].get("messages").is_none());
}

/// A tool's notice in the inbox (`prompt_provenance::notice`) keeps its structure in the notice's
/// thread parts, and a thread says its loudest severity, so a fold never hides a fire.
#[test]
fn a_tools_notice_keeps_its_structure_in_the_inbox_notice() {
    let notice =
        |severity: &str| json!({"sender": "base-red-watch", "severity": severity, "title": "t"});
    let mut warn = item("n1", "from:base-red-watch", "base-red-watch", PromptClass::Result, 1, "w");
    warn.tool_notice = Some(notice("warn"));
    let mut fire = item("n2", "from:base-red-watch", "base-red-watch", PromptClass::Result, 2, "f");
    fire.tool_notice = Some(notice("fire"));
    let plain = item("m1", "from:lane-a", "lane-a", PromptClass::Result, 3, "merged");
    let items = [warn, fire, plain];
    let refs: Vec<&Item> = items.iter().collect();
    let (_, parts) = render(&refs);
    let thread =
        |key: &str| parts.as_array().unwrap().iter().find(|p| p["threadId"] == key).unwrap();
    let notices = thread("from:base-red-watch");
    assert_eq!(notices["severity"], "fire", "{notices}");
    assert_eq!(notices["messages"][0]["notice"], notice("warn"));
    assert_eq!(notices["messages"][1]["notice"], notice("fire"));
    let messages = thread("from:lane-a");
    assert!(messages.get("severity").is_none(), "{messages}");
    assert!(messages["messages"][0].get("notice").is_none(), "{messages}");
    // A notice's provenance is a plain message from another agent: it joins the inbox.
    assert!(plain_kind(Some(&crate::prompt_provenance::notice(&notice("info"), "s"))));
    assert_eq!(
        tool_notice_of(Some(&crate::prompt_provenance::notice(&notice("info"), "s"))),
        Some(notice("info"))
    );
    assert_eq!(tool_notice_of(Some(&json!({"kind": "agent_message", "notice": {}}))), None);
}

#[test]
fn class_aliases_name_the_inbox_kinds() {
    assert_eq!(PromptClass::parse("blocker"), Some(PromptClass::Block));
    assert_eq!(PromptClass::parse("action"), Some(PromptClass::Result));
    assert_eq!(kind_of(PromptClass::Question), "blocker");
    assert_eq!(kind_of(PromptClass::Result), "action");
    assert_eq!(kind_of(PromptClass::Fyi), "fyi");
}

#[test]
fn trim_lets_go_only_of_answered_read_messages_and_remembers_them() {
    let mut inbox = Inbox::default();
    for n in 0..KEEP + 3 {
        let mut i = item(&format!("m-{n}"), "from:a", "a", PromptClass::Result, n as u64, "x");
        (i.noticed, i.read) = (true, true);
        // The first two are answered; the third went in with no answer yet (its notice runs).
        if n < 2 {
            i.answered = Some(Ok(json!({"stopReason": "end_turn"})).into());
        }
        inbox.items.push(i);
    }
    trim(&mut inbox);
    assert_eq!(inbox.items.len(), KEEP + 1, "only the answered ones go");
    assert!(inbox.trimmed.contains("m-0") && inbox.trimmed.contains("m-1"));
    assert!(inbox.items.iter().any(|i| i.prompt_id == "m-2"));
}

#[test]
fn trim_lets_go_of_answered_noticed_messages_never_read_past_the_bound() {
    // A chat whose notices carried its messages into turns that ended, few of them read: none
    // was let go, so its inbox and its point grew with every message.
    let mut inbox = Inbox::default();
    for n in 0..KEEP * 4 {
        let mut i = item(&format!("m-{n}"), "from:a", "a", PromptClass::Result, n as u64, "x");
        i.noticed = true;
        // All but the last are answered; one errored notice keeps its message to go in again.
        if n + 1 < KEEP * 4 {
            i.answered = Some(Ok(json!({"stopReason": "end_turn"})).into());
        }
        if n == 7 {
            i.answered = Some(Err(RpcError::internal("the agent died")).into());
        }
        inbox.items.push(i);
    }
    trim(&mut inbox);
    assert_eq!(inbox.items.len(), KEEP, "the bound holds for unread answered messages");
    assert!(inbox.trimmed.contains("m-0"), "the oldest go first");
    assert!(inbox.items.iter().any(|i| i.prompt_id == "m-7"), "an errored notice's message stays");
    let last = format!("m-{}", KEEP * 4 - 1);
    assert!(inbox.items.iter().any(|i| i.prompt_id == last), "an unanswered one stays");
}

#[test]
fn trim_lets_go_of_read_ones_before_unread_ones() {
    let mut inbox = Inbox::default();
    for n in 0..KEEP + 2 {
        let mut i = item(&format!("m-{n}"), "from:a", "a", PromptClass::Result, n as u64, "x");
        i.noticed = true;
        i.answered = Some(Ok(json!({"stopReason": "end_turn"})).into());
        // Two read ones, newest of all: they go before the older unread ones.
        i.read = n >= KEEP;
        inbox.items.push(i);
    }
    trim(&mut inbox);
    assert_eq!(inbox.items.len(), KEEP);
    assert!(inbox.items.iter().all(|i| !i.read), "the read ones went first");
}

/// Under duress: the inbox of one chat fed 20,000 messages, each carried by a notice that
/// ended, a few read. Before the fix it held every unread one; after, at most [`KEEP`].
#[test]
fn inbox_stays_flat_under_a_long_run_of_answered_notices() {
    let mut inbox = Inbox::default();
    let mut peak = 0usize;
    let text = "y".repeat(1024);
    for n in 0..20_000u64 {
        let mut i = item(&format!("m-{n}"), "from:a", "a", PromptClass::Result, n, &text);
        i.noticed = true;
        i.answered = Some(Ok(json!({"stopReason": "end_turn"})).into());
        i.read = n % 50 == 0;
        inbox.items.push(i);
        trim(&mut inbox);
        peak = peak.max(inbox.items.len());
    }
    let bytes: usize = inbox.items.iter().map(|i| i.text.len()).sum();
    eprintln!(
        "inbox duress: 20000 answered notices, peak {peak} items, end {} items, {bytes} text bytes",
        inbox.items.len()
    );
    assert!(peak <= KEEP + 1, "peak {peak} items");
    assert!(bytes <= KEEP_BYTES);
}

#[test]
fn trim_bounds_a_chats_text_bytes_not_only_its_count() {
    let mut inbox = Inbox::default();
    let big = "x".repeat(KEEP_BYTES / 4);
    for n in 0..10 {
        let mut i = item(&format!("m-{n}"), "from:a", "a", PromptClass::Result, n as u64, &big);
        (i.noticed, i.read) = (true, true);
        // The last two are not answered yet: they stay however many bytes the rest hold.
        if n < 8 {
            i.answered = Some(Ok(json!({"stopReason": "end_turn"})).into());
        }
        inbox.items.push(i);
    }
    trim(&mut inbox);
    let bytes: usize = inbox.items.iter().map(|i| i.text.len()).sum();
    assert!(bytes <= KEEP_BYTES, "kept {bytes} bytes of text");
    assert!(inbox.trimmed.contains("m-0"), "the oldest answered one went first");
    assert!(inbox.items.iter().any(|i| i.prompt_id == "m-9"));
}

#[test]
fn an_answered_record_keeps_an_answer_or_an_error() {
    let ok =
        json!({"noticePromptId": "n-1", "promptIds": ["a"], "answer": {"stopReason": "end_turn"}});
    let (notice, answer) = answered_record(&ok).unwrap();
    assert_eq!(
        (notice.as_str(), answer.unwrap()["stopReason"].clone()),
        ("n-1", json!("end_turn"))
    );
    let failed = RpcError::internal("the agent died");
    let err = json!({"noticePromptId": "n-2", "promptIds": ["b"], "error": failed});
    let (_, answer) = answered_record(&err).unwrap();
    assert_eq!(answer.unwrap_err().message, "the agent died");
}

/// An idle chat whose cut turn's automatic continuation may still fire (`auto_resume.rs`) does
/// not wake for its inbox: a turn of its own would supersede the continuation. The inbox is
/// looked at again on its timer, and goes in once nothing waits.
#[tokio::test]
async fn an_idle_chat_waits_for_its_cut_turns_continuation_before_its_inbox() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "inbox-wait",
        "name": "inbox-wait", "harness": "claude", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_surge_inbox(Some(true));
    hub.begin_startup(false);
    let session = hub.resolve("inbox-wait").unwrap();
    let due = now_ms().saturating_sub(FLUSH_MS + 1);
    let blocked = item("p1", "t", "other", PromptClass::Block, due, "blocked on review");
    session.inbox().items.push(blocked);
    hub.set_ending_for_test(&session, Some("cut"));
    hub.inbox_review(&session);
    {
        let inbox = session.inbox();
        assert!(inbox.in_flight.is_none(), "no notice while the continuation may fire");
        assert!(inbox.timer.is_some(), "looked at again on its timer");
    }
    hub.set_ending_for_test(&session, None);
    hub.inbox_review(&session);
    assert!(session.inbox().in_flight.is_some(), "it goes in once nothing waits");
}

/// The inbox goes in as soon as a continuation can no longer fire, however it went: a turn's end
/// reviews the inbox while the turn is still marked ending (`take_turn`), which puts the wake
/// off; the settle that finds no continuation (`schedule_auto_resume`), or a Stop, lets the mark
/// go, and the timer looks again then instead of `REFUSED_RETRY_MS` on.
#[tokio::test]
async fn a_turn_that_ends_with_no_continuation_lets_the_inbox_in_at_once() {
    for stop in [false, true] {
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        let meta = json!({"schema": crate::store::META_SCHEMA, "id": "inbox-ended",
            "name": "inbox-ended", "harness": "claude", "cwd": "/tmp", "status": "idle",
            "createdAt": 1, "updatedAt": 2});
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        let hub = Hub::new(cfg, store);
        hub.set_surge_inbox(Some(true));
        hub.begin_startup(false);
        let session = hub.resolve("inbox-ended").unwrap();
        let due = now_ms().saturating_sub(FLUSH_MS + 1);
        let blocked = item("p1", "t", "other", PromptClass::Block, due, "blocked on review");
        session.inbox().items.push(blocked);
        // A notice went in, or was tried: a hub with no agent refuses it at once, so `in_flight`
        // alone may come and go between two looks (`notice_done`).
        let tried = |inbox: &Inbox| {
            inbox.in_flight.is_some()
                || inbox.refused_at != 0
                || inbox.items.iter().any(|i| i.noticed || i.answered.is_some())
        };
        // The turn's end, as `finish_turn` runs it: marked ending, then the inbox reviewed.
        hub.set_ending_for_test(&session, Some("t1"));
        hub.inbox_review(&session);
        assert!(!tried(&session.inbox()), "not while it may continue");
        if stop {
            hub.stop_auto_resume(&session);
        } else {
            // It ended well: no continuation.
            hub.schedule_auto_resume(&session, "t1", None);
        }
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while !tried(&session.inbox()) {
            assert!(tokio::time::Instant::now() < deadline, "held past the settle (stop: {stop})");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }
}

/// A hub with one idle chat `id` that ran turns before, its store in memory and no agent.
fn hub_with_chat(id: &str) -> (Arc<Hub>, Arc<Session>) {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": id, "name": id,
        "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_surge_inbox(Some(true));
    hub.begin_startup(false);
    let session = hub.resolve(id).unwrap();
    (hub, session)
}

/// The sender gets its acceptance while a configuration writer is still active.
#[tokio::test]
async fn inbox_accepts_a_new_notice_while_configuration_is_being_written() {
    let (hub, session) = hub_with_chat("inbox-writer");
    let _writer = hub.config.write().await;
    let blocks = [json!({"type": "text", "text": "command finished"})];
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let mut accept = |notice| tx.send(notice).unwrap();
    // A caller that reads the reply and stays connected: its send waits past the acceptance
    // (one that reads nothing ends once delivered, `inbox.rs`).
    let (_connected, reader) = tokio::sync::watch::channel(false);
    let prompt = hub.inbox_accept(
        &session,
        &blocks,
        "test",
        "after-restore",
        "acpmux",
        PromptClass::Result,
        true,
        None,
        None,
        None,
        false,
        false,
        Some(reader),
        &mut accept,
    );
    tokio::pin!(prompt);
    let answer = tokio::select! {
        result = &mut prompt => panic!("prompt finished before acceptance: {result:?}"),
        ack = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv()) => ack
            .expect("an inbox delivery is accepted while configuration is being written")
            .expect("acceptance"),
    };
    assert_eq!(answer["promptId"], "after-restore");
    assert_eq!(answer["inbox"], true);
    assert_eq!(answer["queued"], true);
    assert!(session.inbox().items.iter().any(|item| item.prompt_id == "after-restore"));
}

/// Surge admission is a preview (`labs.previewFeatures`): off, the burst that would be held
/// takes the path it took before the surge inbox, with nothing held or counted.
#[tokio::test]
async fn with_the_surge_preview_off_a_burst_is_not_held() {
    for on in [false, true] {
        let (hub, session) = hub_with_chat(if on { "preview-on" } else { "preview-off" });
        hub.set_surge_inbox(Some(on));
        // A finished turn, so a burst after it is one the surge holder would take.
        for (seq, at, kind) in [(1, 10_000, "turn_started"), (2, 40_000, "turn_result")] {
            let msg = json!({"turnSeq":1,"turnId":"finished","status":"completed"});
            session.time_breakdown.lock().unwrap().record(&EventRecord {
                seq,
                at,
                kind: kind.into(),
                dir: "mux".into(),
                msg,
                host_seq: None,
            });
        }
        let blocks = [json!({"type":"text","text":"Runner is still busy"})];
        let opts = PromptOptions {
            agent: Some("runner".into()),
            class: Some(PromptClass::Fyi),
            ..Default::default()
        };
        let held = ["first", "second", "third", "fourth"]
            .iter()
            .filter(|id| {
                hub.hold_surge_message(&session, id, "cli", &blocks, &opts).unwrap().is_some()
            })
            .count();
        if on {
            assert!(held > 0, "preview on: a burst is held");
        } else {
            assert_eq!(held, 0, "preview off: nothing is held");
            assert_eq!(hub.inbox_threads(&session)["surge"]["held"], 0);
        }
    }
}

/// A fire notice wakes and skips the FYI wait only with the surge preview on: off, it is its class
/// alone, as before the surge inbox (router review of #48220 at 2d7dfc02, F1).
#[tokio::test]
async fn a_fire_notice_wakes_only_with_the_surge_preview_on() {
    for on in [false, true] {
        let (hub, session) = hub_with_chat(if on { "fire-on" } else { "fire-off" });
        hub.set_surge_inbox(Some(on));
        let provenance = crate::prompt_provenance::notice(
            &json!({"sender":"watcher","severity":"fire","title":"Runner failure"}),
            "chat",
        );
        hub.append(
            &session,
            "mux",
            "inbox",
            json!({
                "promptId":"fire", "threadId":"watcher", "from":"watcher", "class":"fyi",
                "text":"Runner failure", "_meta": {"provenance": provenance}
            }),
        );
        *session.inbox() = Default::default();
        hub.restore_inbox(&session);
        let inbox = session.inbox();
        let item = inbox.items.iter().find(|i| i.prompt_id == "fire").expect("restored");
        assert!(item.tool_notice.is_some(), "the notice is kept either way");
        assert_eq!(wakes(&session.meta(), item), on, "preview {on}");
        assert_eq!(ordinary_fyi(item), !on, "preview {on}");
    }
}

#[tokio::test]
async fn surge_receipt_restores_the_same_held_message_and_searches_its_original_text() {
    let (hub, session) = hub_with_chat("busy-chat");
    // The receiving chat took 30 seconds to reply before the burst.
    for (seq, at, kind) in [(1, 10_000, "turn_started"), (2, 40_000, "turn_result")] {
        let msg = json!({"turnSeq":1,"turnId":"finished","status":"completed"});
        session.time_breakdown.lock().unwrap().record(&EventRecord {
            seq,
            at,
            kind: kind.into(),
            dir: "mux".into(),
            msg,
            host_seq: None,
        });
    }
    let mut opts = PromptOptions {
        provenance: Some(crate::prompt_provenance::notice(
            &json!({"sender":"watcher","severity":"warn","title":"Runner warning"}),
            "busy-chat",
        )),
        class: Some(PromptClass::Fyi),
        ..Default::default()
    };
    let body = [json!({"type":"text","text":"Read the runner report for #418."})];
    assert!(hub.hold_surge_message(&session, "first", "cli", &body, &opts).unwrap().is_none());
    let receipt = hub.hold_surge_message(&session, "second", "cli", &body, &opts).unwrap().unwrap();
    assert_eq!(receipt["surgeHeld"], true);
    let thread = receipt["threadId"].as_str().unwrap();
    assert_eq!(hub.inbox_threads(&session)["surge"], json!({"held":1,"needYou":0}));
    hub.persist_surge_triage(&session, json!({"batchId":"batch-1"}), 1).unwrap();
    *session.inbox() = Default::default();
    hub.restore_inbox(&session);
    assert_eq!(hub.inbox_threads(&session)["surge"], json!({"held":1,"needYou":1}));
    let thread = hub.inbox_thread(&session, thread, false);
    assert_eq!(thread["messages"][0]["text"], body[0]["text"]);
    assert_eq!(thread["messages"][0]["surgeHeld"], true);
    assert!(session.inbox().items.iter().all(|item| item.noticed));
    let duplicate = hub.logged_inbox_answer(&session, "second").unwrap().unwrap();
    assert_eq!(duplicate.pointer("/_meta/acpmux/surgeHeld").unwrap(), true);
    let needle = crate::chats::search::Needle::parse("runner watcher 418").unwrap();
    let search = hub.search_held_inbox(&session, &needle, None).unwrap();
    assert_eq!(search["hits"].as_array().unwrap().len(), 1);
    assert_eq!(search["hits"][0]["promptId"], "second");
    opts.provenance = Some(crate::prompt_provenance::notice(
        &json!({"sender":"watcher","severity":"fire","title":"Runner failure"}),
        "busy-chat",
    ));
    assert!(hub.hold_surge_message(&session, "fire", "cli", &body, &opts).unwrap().is_none());
    let mut urgent = item("fire", "runner", "watcher", PromptClass::Fyi, now_ms(), "fire");
    urgent.tool_notice = tool_notice_of(opts.provenance.as_ref());
    urgent.fire = fire_notice(urgent.tool_notice.as_ref());
    assert!(wakes(&session.meta(), &urgent));
    assert!(!ordinary_fyi(&urgent));
}

#[tokio::test]
async fn a_thread_read_finds_the_surge_held_messages_that_left_memory() {
    // The surge notice's link, `acpmux session inbox ID --thread T`, answered "no messages" for
    // a busy chat's held thread while `--search` found them (2026-11-23).
    let (hub, session) = hub_with_chat("busy-thread");
    for (seq, at, kind) in [(1, 10_000, "turn_started"), (2, 40_000, "turn_result")] {
        let msg = json!({"turnSeq":1,"turnId":"finished","status":"completed"});
        session.time_breakdown.lock().unwrap().record(&EventRecord {
            seq,
            at,
            kind: kind.into(),
            dir: "mux".into(),
            msg,
            host_seq: None,
        });
    }
    let opts = PromptOptions {
        provenance: Some(crate::prompt_provenance::notice(
            &json!({"sender":"watcher","severity":"warn","title":"Runner warning"}),
            "busy-thread",
        )),
        class: Some(PromptClass::Fyi),
        ..Default::default()
    };
    let body = [json!({"type":"text","text":"Read the runner report for #418."})];
    assert!(hub.hold_surge_message(&session, "first", "cli", &body, &opts).unwrap().is_none());
    let receipt = hub.hold_surge_message(&session, "held", "cli", &body, &opts).unwrap().unwrap();
    let thread = receipt["threadId"].as_str().unwrap().to_owned();
    // A burst of other unread messages: `trim` lets the held one go first.
    {
        let mut inbox = session.inbox();
        for n in 0..KEEP {
            let other = item(&format!("o{n}"), "other", "lane", PromptClass::Fyi, n as u64, "x");
            inbox.items.push(other);
        }
        trim(&mut inbox);
        assert!(inbox.items.iter().all(|i| i.prompt_id != "held"), "evicted");
    }
    assert_eq!(hub.inbox_thread(&session, &thread, false)["messages"], json!([]));
    let whole = hub.inbox_thread_whole(&session, &thread, false).unwrap();
    let messages = whole["messages"].as_array().unwrap();
    assert_eq!(messages.len(), 1, "{whole}");
    assert_eq!(messages[0]["promptId"], "held");
    assert_eq!(messages[0]["text"], body[0]["text"]);
    assert_eq!(messages[0]["surgeHeld"], true);
    // A thread with nothing evicted reads memory alone.
    let other = hub.inbox_thread_whole(&session, "other", false).unwrap();
    assert_eq!(other["messages"].as_array().unwrap().len(), KEEP);
}

#[test]
fn surge_eviction_preserves_unanswered_questions_without_growing_the_removed_id_set() {
    let mut inbox = Inbox::default();
    inbox.items.push(item("question", "question", "owner", PromptClass::Question, 1, "Ready?"));
    for seq in 0..(KEEP + 20) {
        let mut held =
            item(&seq.to_string(), "runner", "watcher", PromptClass::Fyi, seq as u64, "held");
        held.surge_held = true;
        held.noticed = true;
        inbox.items.push(held);
        trim(&mut inbox);
    }
    assert_eq!(inbox.items.len(), KEEP);
    assert_eq!(inbox.items[0].prompt_id, "question");
    assert_eq!(inbox.items.last().unwrap().prompt_id, (KEEP + 19).to_string());
    assert!(inbox.trimmed.is_empty());
}

/// The chat runs another agent's turn (not the person's) that takes steers.
fn running(session: &Session) {
    let turn = TurnInfo::prompted("test", "go", "t-run", "p-run", Control::Local);
    *session.turn.lock().unwrap() = Some(turn);
    session.steering.store(true, Ordering::SeqCst);
}

/// The ids the notice in flight carries, sorted; none when no notice went.
fn carried(session: &Session) -> Option<Vec<String>> {
    let inbox = session.inbox();
    inbox.in_flight.as_ref().map(|(_, ids)| {
        let mut ids = ids.clone();
        ids.sort();
        ids
    })
}

/// FYIs alone never interrupt a running turn: no steer before their flush, only the timer for it
/// (Leo, 2026-11-08, of tool notices sent as FYIs: "Once an hour is extremely infrequent in the
/// grand scheme of things"). Once the oldest is `FLUSH_MS` old they steer in, so none is
/// stranded.
#[tokio::test]
async fn fyis_alone_steer_into_a_running_turn_only_at_their_flush() {
    let (hub, session) = hub_with_chat("fyi-steer");
    running(&session);
    let fresh = item("f1", "t", "ci", PromptClass::Fyi, now_ms(), "CI is slow");
    session.inbox().items.push(fresh);
    hub.inbox_review(&session);
    assert_eq!(carried(&session), None, "no steer before the flush");
    {
        let inbox = session.inbox();
        assert!(inbox.timer.is_some(), "the flush is timed");
        assert!(inbox.items.iter().all(|i| !i.noticed), "it waits, new");
    }

    // The flush's deadline: the timer's review steers it in.
    session.inbox().items[0].at = now_ms().saturating_sub(FLUSH_MS + 1);
    hub.inbox_review(&session);
    assert_eq!(carried(&session), Some(vec!["f1".to_owned()]), "steered in at its flush");
    assert!(session.inbox().timer.is_none(), "the delivery ends the timer");
}

/// A blocker steers into the running turn at once, and carries the FYIs that waited for it in
/// the same notice. A result does too once its coalescing window passed.
#[tokio::test]
async fn a_message_that_is_no_fyi_steers_in_and_carries_the_waiting_fyis() {
    for class in [PromptClass::Result, PromptClass::Question, PromptClass::Block] {
        let (hub, session) = hub_with_chat("fyi-carried");
        running(&session);
        let fyi = item("f1", "t", "ci", PromptClass::Fyi, now_ms(), "CI is slow");
        session.inbox().items.push(fyi);
        hub.inbox_review(&session);
        assert_eq!(carried(&session), None, "the FYI waits ({class:?})");
        let at = match class {
            PromptClass::Result => now_ms().saturating_sub(STEER_COALESCE_MS + 1),
            _ => now_ms(),
        };
        let other = item("r1", "t2", "lane-b", class, at, "done with #9");
        session.inbox().items.push(other);
        hub.inbox_review(&session);
        let both = Some(vec!["f1".to_owned(), "r1".to_owned()]);
        assert_eq!(carried(&session), both, "one steer carries both ({class:?})");
    }
}

/// Results to a running turn coalesce: none steers in before [`STEER_COALESCE_MS`] after the
/// oldest, so a burst goes in as ONE steer (one prompt-hook run, not one each). A blocker that
/// comes meanwhile brings the whole batch at once.
#[tokio::test]
async fn results_to_a_running_turn_coalesce_into_one_steer_and_a_blocker_brings_them() {
    let (hub, session) = hub_with_chat("coalesce");
    running(&session);
    for id in ["r1", "r2", "r3"] {
        let result = item(id, id, "lane-b", PromptClass::Result, now_ms(), "done");
        session.inbox().items.push(result);
        hub.inbox_review(&session);
        assert_eq!(carried(&session), None, "{id} waits for the window");
        assert!(session.inbox().timer.is_some(), "the window is timed");
    }
    // The window's deadline: the timer's review steers all three in as one notice.
    session.inbox().items[0].at = now_ms().saturating_sub(STEER_COALESCE_MS + 1);
    hub.inbox_review(&session);
    let all = Some(vec!["r1".to_owned(), "r2".to_owned(), "r3".to_owned()]);
    assert_eq!(carried(&session), all, "one steer carries the burst");

    for class in [PromptClass::Block, PromptClass::Question] {
        let (hub, session) = hub_with_chat("coalesce-blocker");
        running(&session);
        session.inbox().items.push(item(
            "r1",
            "t",
            "lane-b",
            PromptClass::Result,
            now_ms(),
            "done",
        ));
        hub.inbox_review(&session);
        assert_eq!(carried(&session), None, "the result waits ({class:?})");
        session.inbox().items.push(item("b1", "t2", "lane-c", class, now_ms(), "stuck"));
        hub.inbox_review(&session);
        let both = Some(vec!["b1".to_owned(), "r1".to_owned()]);
        assert_eq!(carried(&session), both, "the blocker brings it at once ({class:?})");
    }
}

/// No notice steers into a Codex turn whose model has not answered its prompt yet: codex-acp
/// takes that steer as a new prompt and cancels the running one, so the chat's task was lost
/// to an "expired undelivered" FYI three times in one chat (acp-chief-issues 2026-11-27). No
/// timer polls it: the model's first sign looks again (`model_answered`), and the notice steers
/// in as before. A Claude chat's turn takes it at once.
#[tokio::test]
async fn no_notice_steers_into_a_codex_turn_before_its_model_answers() {
    let (hub, session) = hub_with_chat("codex-steer");
    session.meta.lock().unwrap().family = Some("codex".to_owned());
    running(&session);
    session.inbox().items.push(item("b1", "t", "lane-b", PromptClass::Block, now_ms(), "stuck"));
    hub.inbox_review(&session);
    assert_eq!(carried(&session), None, "held while the model has not answered");
    assert!(session.inbox().timer.is_none(), "no timer: the model's first sign looks again");

    session.heard.fetch_add(1, Ordering::SeqCst);
    hub.inbox_review(&session);
    assert_eq!(carried(&session), Some(vec!["b1".to_owned()]), "steered in once it answered");

    let (hub, claude) = hub_with_chat("claude-steer");
    running(&claude);
    claude.inbox().items.push(item("b1", "t", "lane-b", PromptClass::Block, now_ms(), "stuck"));
    hub.inbox_review(&claude);
    assert_eq!(carried(&claude), Some(vec!["b1".to_owned()]), "a Claude turn takes it at once");
}

/// What steers into a running turn at once: blockers, and a result from the chat's parent or
/// delegator. Other results (reports included) and FYIs wait.
#[test]
fn blockers_and_the_chats_parent_or_delegator_steer_at_once() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "lane", "harness": "fake",
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 1, "turnCount": 3,
    }))
    .unwrap();
    let from = |class, session: Option<&str>| {
        let mut i = item("p", "t", "x", class, 0, "");
        i.from_session = session.map(str::to_owned);
        i
    };
    assert!(steers_at_once(&meta, &from(PromptClass::Block, None)));
    assert!(steers_at_once(&meta, &from(PromptClass::Question, None)));
    assert!(!steers_at_once(&meta, &from(PromptClass::Fyi, Some("coord"))));
    let mut report = from(PromptClass::Result, Some("child"));
    report.report = true;
    assert!(!steers_at_once(&meta, &report), "a report waits for the window");
    assert!(!steers_at_once(&meta, &from(PromptClass::Result, Some("coord"))));
    meta.delegator = Some("coord".into());
    assert!(steers_at_once(&meta, &from(PromptClass::Result, Some("coord"))), "its delegator");
}

/// FYIs alone that the person's own turn held back start no turn of their own when it ends, not
/// even past the 15-minute flush: in an idle chat they wait for its next real turn or their
/// 60-minute deadline. Anything else it held back is due at once, as before.
#[tokio::test]
async fn fyis_alone_the_persons_turn_held_back_wait_for_the_next_turn() {
    let (hub, session) = hub_with_chat("fyi-held");
    {
        let mut inbox = session.inbox();
        inbox.items.push(item("f1", "t", "ci", PromptClass::Fyi, now_ms(), "CI is slow"));
        inbox.held_by_person = true;
    }
    hub.inbox_review(&session);
    assert_eq!(carried(&session), None, "no turn of its own before the flush");
    {
        let inbox = session.inbox();
        assert!(inbox.timer.is_some(), "only its 60-minute deadline is timed");
        assert!(!inbox.held_by_person, "the hold lets go of FYIs alone");
    }
    assert!(!turn_coming(&session), "no turn comes for FYIs alone");
    session.inbox().items[0].at = now_ms().saturating_sub(FLUSH_MS + 1);
    hub.inbox_review(&session);
    assert_eq!(carried(&session), None, "no cold turn past the flush either");

    // A result the person's turn held back (it wakes no one here) is due at once, as before.
    let (hub, session) = hub_with_chat("result-held");
    {
        let mut inbox = session.inbox();
        inbox.items.push(item("r1", "t", "lane-b", PromptClass::Result, now_ms(), "done"));
        inbox.held_by_person = true;
    }
    hub.inbox_review(&session);
    assert_eq!(carried(&session), Some(vec!["r1".to_owned()]), "due at once");
}

/// A waiting send of an FYI is refused at once (`not_woken`) wherever only FYIs are new: it would
/// wait for the flush in a running turn too. Any other class, or an FYI behind a message that is
/// no FYI, is not.
#[tokio::test]
async fn a_waiting_fyi_strands_in_a_running_turn_unless_a_notice_comes() {
    let (_hub, session) = hub_with_chat("fyi-strand");
    running(&session);
    let meta = session.meta();
    let strands = |class| would_strand(&session, &session.inbox(), &meta, class);
    assert!(strands(PromptClass::Fyi), "an FYI alone waits for the flush");
    assert!(!strands(PromptClass::Result), "a result steers in");
    let other = item("r1", "t", "lane-b", PromptClass::Result, now_ms(), "done");
    session.inbox().items.push(other);
    assert!(!strands(PromptClass::Fyi), "it goes with the result's notice");

    // A first work's hold brings no notice sooner for FYIs alone (router review of #38603, F1).
    let (_hub, session) = hub_with_chat("fyi-first");
    session.inbox().first = Some("p-first".to_owned());
    let meta = session.meta();
    let strands = |class| would_strand(&session, &session.inbox(), &meta, class);
    assert!(strands(PromptClass::Fyi), "an FYI waits past the first work too");
    assert!(!strands(PromptClass::Result), "the first work's turn brings a result");
}

/// Whether a notice's reader can open a thread comes from what its agent was given and what its
/// next spawn gets, both from memory: an agent a restart adopted (launch unknown here) that its
/// last daemon started with no `acpmux` server reads previews it cannot follow, whatever its
/// profile says now (router review of #28707).
#[tokio::test]
async fn a_notice_reader_has_tools_only_by_its_last_launch_and_its_next_spawn() {
    let row = |enabled: bool| {
        json!({"id": "mcp:acpmux", "name": "acpmux", "kind": "cmux", "source": "cmux",
            "enabled": enabled, "canToggle": true})
    };
    let cases = [
        ("launched with it", json!([row(true)]), json!({}), json!({}), true),
        ("launched without tools", json!([]), json!({}), json!({}), false),
        ("its server turned off", json!([row(false)]), json!({}), json!({}), false),
        (
            "spawns without tools",
            json!([row(true)]),
            json!({"ACPMUX_AGENT_TOOLS": "0"}),
            json!({}),
            false,
        ),
        (
            "spawns without its server",
            json!([row(true)]),
            json!({}),
            json!({"ACPMUX_AGENT_TOOL_SERVERS": "cmux,cmux-forum"}),
            false,
        ),
        // `${model}` is the chat's model, `0` (`modelRequest`), once the spawn expands it.
        (
            "its switch is a placeholder the spawn expands",
            json!([row(true)]),
            json!({"ACPMUX_AGENT_TOOLS": "${model}"}),
            json!({}),
            false,
        ),
        // No catalog profile: a folder profile, whose file a notice does not read.
        ("a folder profile", json!([row(true)]), json!({}), json!({}), false),
    ];
    for (case, rows, profile_env, session_env, has) in cases {
        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let profile = json!({"argv": ["true"], "env": profile_env});
        cfg.harnesses.insert("fake".into(), serde_json::from_value(profile).unwrap());
        let harness = if case == "a folder profile" { "folder-fake" } else { "fake" };
        let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        let meta = json!({"schema": crate::store::META_SCHEMA, "id": "inbox-reader",
            "name": "inbox-reader", "harness": harness, "cwd": "/tmp", "status": "idle",
            "createdAt": 1, "updatedAt": 2, "tools": {"rows": rows}, "sessionEnv": session_env,
            "modelRequest": "0"});
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        let hub = Hub::new(cfg, store);
        hub.set_surge_inbox(Some(true));
        hub.begin_startup(false);
        let session = hub.resolve("inbox-reader").unwrap();
        assert_eq!(hub.notice_reader_has_tools(&session).await, has, "{case}");
    }
}

/// Only the person's own prompt makes a turn theirs (`persons_prompt`): never another agent's
/// message, nor acpmux's own prompts (a notice, a digest, the turn cap's notice, a subagent's
/// retry, a cut turn's continuation), whose turns take notices as before.
#[test]
fn only_the_persons_own_prompt_makes_a_turn_theirs() {
    assert!(persons_prompt(None, None));
    assert!(persons_prompt(None, Some(&json!({"kind": "something_else"}))));
    assert!(!persons_prompt(Some("lane-a"), None));
    let retry = super::super::subagent_retry::PROVENANCE_KIND;
    let resume = super::super::subagent_resume::PROVENANCE_KIND;
    for kind in [NOTICE_KIND, "inbox_digest", "auto_resume", retry, resume] {
        assert!(!persons_prompt(None, Some(&json!({"kind": kind}))), "{kind}");
    }
    let cap = json!({"kind": super::super::turn_cap::NOTICE_KIND});
    assert!(!persons_prompt(None, Some(&cap)), "{cap}");
}

/// The lane-gh broker's label around a lane VM's message, as `send_label` writes it.
fn relayed_text(nonce: &str, sender: &str, body: &str) -> String {
    format!(
        "[message {nonce} from {sender} (an agent, not Leo), relayed by the lane-gh broker; its text \
         ends at \"[end of message {nonce}]\"]\n\n{body}\n\n[end of message {nonce}]"
    )
}

#[test]
fn a_relay_label_is_left_out_of_a_preview_and_nothing_else_is() {
    let text =
        relayed_text("7f70dca3", "gcp-agent-lane-2/lock-proof-routes", "fm2-r3 status: done\nmore");
    assert_eq!(relay_body(&text), "fm2-r3 status: done\nmore");
    assert_eq!(preview(&text), "fm2-r3 status: done");
    // No closing line of its own, a closing line for another nonce, or a typed look-alike head
    // are the text as written.
    let inline = text.replace("\n\n[end of message 7f70dca3]", " [end of message 7f70dca3]");
    assert_eq!(relay_body(&inline), inline);
    let other = text.replace("[end of message 7f70dca3]", "[end of message 00000000]");
    assert_eq!(relay_body(&other), other);
    assert_eq!(relay_body("[message hi from me]\nbody"), "[message hi from me]\nbody");
    assert_eq!(relay_body("plain words"), "plain words");
}

/// Leo, 2026-11-07, on "Received 4 messages" (three of them "NAME (self-declared,
/// unauthenticated)" with the broker's label as their text): "Why does it say it's self-declared
/// if we can just detect the thing?" A relayed sender reads as the relay vouched for it, the
/// transcript's parts name any sender without the agent's words for a declared one, and a
/// thread's preview is the message, not the label. The agent's own text keeps both.
#[test]
fn a_relayed_sender_is_named_plainly_and_its_preview_is_the_message() {
    let relay =
        json!({"by": "lane-gh", "machine": "gcp-agent-lane-2", "session": "lock-proof-routes"});
    let relayed = crate::prompt_provenance::stamp_sender(
        crate::prompt_provenance::stamp_declared(
            crate::prompt_provenance::named_sender("gcp-agent-lane-2/lock-proof-routes", "target"),
            Some("gcp-agent-lane-2/lock-proof-routes"),
        ),
        Some(&crate::prompt_provenance::BoundSender {
            session_id: None,
            harness: Some("claude".into()),
            relay: Some(crate::prompt_provenance::RelaySender {
                by: "lane-gh".into(),
                machine: "gcp-agent-lane-2".into(),
                session: Some("lock-proof-routes".into()),
            }),
            display_name: None,
        }),
    );
    let verified = crate::prompt_provenance::sender_record(Some(&relayed), None, None);
    assert_eq!((&verified["authenticated"], &verified["relay"]), (&json!(true), &relay));
    let name = "gcp-agent-lane-2/lock-proof-routes";
    assert_eq!(display_sender(&verified, name), name);
    assert_eq!(thread_sender(Some(&relayed), name), name);

    let declared = crate::prompt_provenance::sender_record(
        Some(&crate::prompt_provenance::named_sender("gcp-codex-swarm-05/cloud-start-matrix", "t")),
        None,
        None,
    );
    let long = "x".repeat(WHOLE_BYTES);
    let mut a = item(
        "p1",
        &format!("from:{name}"),
        name,
        PromptClass::Result,
        1,
        &relayed_text("7f70dca3", name, &long),
    );
    a.sender = verified.into();
    let mut b = item(
        "p2",
        "declared:gcp-codex-swarm-05/cloud-start-matrix",
        "gcp-codex-swarm-05/cloud-start-matrix",
        PromptClass::Result,
        2,
        &relayed_text("56d7d1c5", "gcp-codex-swarm-05/cloud-start-matrix", "matrix green"),
    );
    b.sender = declared.into();
    let (text, parts) = render(&[&a, &b]);
    // What the agent reads: the label in a message's text, and a declared sender said so.
    assert!(
        text.contains(
            "from gcp-codex-swarm-05/cloud-start-matrix (self-declared, unauthenticated)"
        ),
        "{text}"
    );
    // What the transcript draws: names and labels alone, previews of the messages.
    let shown = parts.to_string();
    assert!(!shown.contains("self-declared") && !shown.contains("unauthenticated"), "{shown}");
    let part = |id: &str| {
        parts.as_array().unwrap().iter().find(|p| p["promptIds"][0] == id).unwrap().clone()
    };
    assert_eq!(part("p1")["from"], json!([name]));
    assert_eq!(part("p1")["preview"], json!(format!("{}…", "x".repeat(PREVIEW_CHARS))));
    assert_eq!(part("p1")["sender"]["verification"], "verified");
    assert_eq!(part("p2")["from"], json!(["gcp-codex-swarm-05/cloud-start-matrix"]));
    assert_eq!(part("p2")["label"], "messages");
    assert_eq!(part("p2")["preview"], "matrix green");
    assert_eq!(part("p2")["sender"]["verification"], "declared");
}

mod agent_messaging {
    use super::*;

    /// The session that started a chat or first gave it work controls it: its message is the next
    /// step of that work, a prompt (`inbox_route`), and it wakes the chat; nobody else's result does.
    #[test]
    fn the_chats_parent_or_delegator_controls_it_and_no_one_else() {
        let mut meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "s", "name": "lane", "harness": "fake",
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
        }))
        .unwrap();
        meta.turn_count = 3;
        meta.delegator = Some("s-coord".into());
        assert!(controls(&meta, Some("s-coord")));
        assert!(!controls(&meta, Some("s-other")));
        assert!(!controls(&meta, None), "a sender with no session controls nothing");
        assert!(wakes_as(&meta, PromptClass::Result, false, false, Some("s-coord")));
        assert!(!wakes_as(&meta, PromptClass::Result, false, false, Some("s-other")));
        assert!(
            wakes_as(&meta, PromptClass::Question, false, false, Some("s-other")),
            "a question wakes"
        );
        assert!(
            !wakes_as(&meta, PromptClass::Fyi, false, false, Some("s-coord")),
            "an fyi does not"
        );
        assert!(
            wakes_as(&meta, PromptClass::Fyi, false, true, Some("s-other")),
            "an fyi that waited for this machine does"
        );
        assert!(
            wakes_as(&meta, PromptClass::Result, true, false, Some("s-other")),
            "a report of its work"
        );
    }

    /// A Claude Code subagent's message names the subagent beside its lead's session, and the notice
    /// says how each sender gets an answer: the one that waits gets this turn's reply, another
    /// session `inbox_reply` or the `send` tool, and a subagent only the reply to its own send.
    #[test]
    fn a_notice_names_a_subagent_and_says_how_each_sender_gets_its_answer() {
        let sub = json!({"id": "a0a68e7af3df5967e", "type": "general-purpose"});
        let provenance = crate::prompt_provenance::with_subagent(
            crate::prompt_provenance::session_message("s-lead", "claude-17", "s-alpha"),
            &json!({"_meta": {"acpmux": {"callerSubagent": sub}}}),
        );
        assert_eq!(provenance[crate::prompt_provenance::FROM_SUBAGENT], sub);
        assert_eq!(provenance["verified"], true, "still the session its caller token proved");
        let sender = crate::prompt_provenance::sender_record(Some(&provenance), None, None);
        assert_eq!(sender["subagent"], sub);
        assert_eq!(
            display_sender(&sender, "claude-17"),
            "claude-17's general-purpose subagent a0a68e7a"
        );

        // Waiting on its send: this turn's reply goes back to it.
        let mut asked = item("p1", "from:claude-17", "claude-17", PromptClass::Question, 1, "2+2?");
        asked.from_session = Some("s-lead".into());
        asked.sender = sender.clone().into();
        let (tx, _rx) = tokio::sync::watch::channel(None);
        asked.answer = Some(tx);
        // Its caller reads the reply (`send --wait`) and is still connected.
        let (_left, reader) = tokio::sync::watch::channel(false);
        asked.reader = Some(reader);
        let hint = reply_hint(&[&asked]).expect("a hint");
        assert!(
            hint.starts_with("Reply with acpmux, not your harness's own messaging: "),
            "{hint}"
        );
        assert!(
            hint.contains("goes back to claude-17's general-purpose subagent a0a68e7a, waiting"),
            "{hint}"
        );
        assert!(
            hint.contains("the send tool (to: \"claude-17\") reaches claude-17 itself"),
            "{hint}"
        );

        // Another session that no longer waits: the commands that reach it.
        let mut lane = item("p2", "from:lane-b", "lane-b", PromptClass::Result, 2, "merged");
        lane.from_session = Some("s-b".into());
        let hint = reply_hint(&[&lane]).unwrap();
        assert!(
            hint.contains("To answer lane-b, inbox_reply or the send tool (to: \"lane-b\")"),
            "{hint}"
        );
        assert!(!hint.contains("goes back"), "nobody waits: {hint}");

        // A sender with no session that does not wait can be answered by nobody: no hint.
        let declared = item("p3", "declared:x", "x", PromptClass::Result, 3, "hi");
        assert_eq!(reply_hint(&[&declared]), None);
        // A session message with no subagent says nothing of one.
        let plain = crate::prompt_provenance::with_subagent(
            crate::prompt_provenance::session_message("s-lead", "claude-17", "s-alpha"),
            &json!({"_meta": {"acpmux": {"callerSubagent": {"id": "a b", "type": "x"}}}}),
        );
        assert!(plain.get(crate::prompt_provenance::FROM_SUBAGENT).is_none(), "{plain}");
        let named = crate::prompt_provenance::with_subagent(
            crate::prompt_provenance::named_sender("dot", "s-alpha"),
            &json!({"_meta": {"acpmux": {"callerSubagent": sub}}}),
        );
        assert!(
            named.get(crate::prompt_provenance::FROM_SUBAGENT).is_none(),
            "only a proven session"
        );
    }
}

/// An inbox notice past `WHOLE_BYTES` opens its thread with `_acpmux/inbox_thread` (review of
/// #37652, F2): the transcript draws each message's `fromName`, the name alone, as a notice's parts
/// do. `from` stays the agent's words (`inbox_read`, `acpmux session inbox`, the team read), and
/// `sender` keeps the whole record, its verification included.
#[tokio::test]
async fn an_opened_thread_names_its_senders_plainly_for_the_transcript() {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "inbox-open",
        "name": "inbox-open", "harness": "claude", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.set_surge_inbox(Some(true));
    hub.begin_startup(false);
    let session = hub.resolve("inbox-open").unwrap();
    let declared = crate::prompt_provenance::named_sender("dot", "inbox-open");
    let mut message = item("p1", "declared:dot", "dot", PromptClass::Result, 1, "hello");
    message.sender = crate::prompt_provenance::sender_record(Some(&declared), None, None).into();
    session.inbox().items.push(message);
    let thread = hub.inbox_thread(&session, "declared:dot", false);
    let m = &thread["messages"][0];
    assert_eq!(m["fromName"], "dot", "{thread}");
    assert_eq!(m["from"], "dot (self-declared, unauthenticated)", "{thread}");
    assert_eq!(
        (&m["sender"]["verification"], &m["sender"]["label"]),
        (&json!("declared"), &json!("dot"))
    );
}

/// The lane-gh broker's relay of a lane VM's message, as a chat on another machine logged it
/// (2026-11-21): a peer daemon's forward of an agent's message with no class. It woke the idle chat
/// as a turn of its own, which ended with no tool call (cmuxterm-hq#15820); about 84 of 482
/// no-op wake turns in 48 h were such forwards. Now the inbox takes it and, unclassified, it is
/// an FYI: it waits for the next notice and wakes no one.
#[test]
fn a_peers_forward_of_an_unclassified_relay_message_goes_to_the_inbox_and_wakes_no_one() {
    let provenance = json!({
        "kind": "agent_message", "from": "fromAgent",
        "fromName": "gcp-agent-lane-9/civ2-bench-labels", "fromHarness": "claude",
        "fromRelay": {"by": "lane-gh", "machine": "gcp-agent-lane-9", "session": "civ2-bench-labels"},
        "forwardedBy": {"actor": "peer"}, "transport": "peer", "verified": false,
    });
    let text = [
        json!({"type": "text", "text": "[message 29188b72f511 from gcp-agent-lane-9/civ2-bench-labels (an agent, not Leo), relayed by the lane-gh broker; its text ends at \"[end of message 29188b72f511]\"]\n\nno merge SHA yet\n\n[end of message 29188b72f511]"}),
    ];
    // `server/requests.rs` gives a peer's forward the inbox as it gives a local send.
    assert!(plain_send(false, false, false, false, false));
    assert!(plain_kind(Some(&provenance)));
    assert_eq!(
        super::super::digest::agent_sender(Some(&provenance), None).as_deref(),
        Some("gcp-agent-lane-9/civ2-bench-labels")
    );
    assert!(takes(true, false, Control::Peer, &text, Some(&provenance)));
    // A relay names no session of this daemon's: it is no chat's parent or delegator.
    assert_eq!(sender_session(Some(&provenance)), None);
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "coord", "name": "coord", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    meta.turn_count = 40;
    meta.delegator = Some("s-leo".into());
    let class = default_notice_class(None);
    assert_eq!(class, PromptClass::Fyi);
    assert!(
        !wakes_as(&meta, class, is_report(Some(&provenance)), false, None),
        "an idle chat sleeps on"
    );
    // A block or a question from the same relay still wakes it at once.
    for urgent in [PromptClass::Block, PromptClass::Question] {
        assert!(wakes_as(&meta, urgent, false, false, None), "{urgent:?}");
    }
}

/// The `[inbox]` notice the agent reads names a sender with a given name by it first, with the
/// HOST/NAME it was known by; one with none reads as before (Leo, 2026-11-23: "the send/recieve
/// messages are still only the older names").
#[test]
fn an_inbox_line_names_a_sender_by_its_given_name() {
    let stamped = crate::prompt_provenance::stamp_sender(
        crate::prompt_provenance::session_message(
            "coord-old-id",
            "studio-mac/claude-sr2-coord-old",
            "target",
        ),
        Some(&crate::prompt_provenance::BoundSender {
            session_id: Some("coord-old-id".into()),
            harness: Some("claude".into()),
            relay: None,
            display_name: Some("Mango".into()),
        }),
    );
    let sender = crate::prompt_provenance::sender_record(Some(&stamped), None, None);
    let from = "studio-mac/claude-sr2-coord-old";
    assert_eq!(display_sender(&sender, from), "Mango · studio-mac/claude-sr2-coord-old");
    let mut mango = item("p1", "from:coord-old-id", from, PromptClass::Fyi, 1, "PR is green");
    mango.sender = sender.into();
    let (text, _) = render(&[&mango]);
    assert!(text.contains("from Mango · studio-mac/claude-sr2-coord-old"), "{text}");
    // No given name: the old line.
    let plain = item("p2", "from:lane-a", "lane-a", PromptClass::Fyi, 2, "PR is green");
    let (text, _) = render(&[&plain]);
    assert!(text.contains("from lane-a") && !text.contains(" · "), "{text}");
}

/// The row's held count is the messages still held: a triage record that decides one (digested,
/// owner-bound or dropped) lowers it by that many, and a restart reads the lower count back.
#[tokio::test]
async fn a_triage_record_lowers_the_held_count_by_the_messages_it_decides() {
    let (hub, session) = hub_with_chat("held-count");
    for (seq, at, kind) in [(1, 10_000, "turn_started"), (2, 40_000, "turn_result")] {
        let msg = json!({"turnSeq":1,"turnId":"finished","status":"completed"});
        session.time_breakdown.lock().unwrap().record(&EventRecord {
            seq,
            at,
            kind: kind.into(),
            dir: "mux".into(),
            msg,
            host_seq: None,
        });
    }
    let opts = PromptOptions {
        agent: Some("runner".into()),
        class: Some(PromptClass::Fyi),
        ..Default::default()
    };
    let body = [json!({"type":"text","text":"runner queued"})];
    assert!(hub.hold_surge_message(&session, "first", "cli", &body, &opts).unwrap().is_none());
    for id in ["m1", "m2", "m3"] {
        assert!(hub.hold_surge_message(&session, id, "cli", &body, &opts).unwrap().is_some());
    }
    assert_eq!(hub.inbox_threads(&session)["surge"]["held"], 3);
    let record = json!({"batchId":"b1","items":[{"promptId":"m1"},{"promptId":"m2"}]});
    hub.persist_surge_triage(&session, record, 1).unwrap();
    assert_eq!(hub.inbox_threads(&session)["surge"], json!({"held":1,"needYou":1}));
    // A delivery marker decides nothing.
    hub.persist_surge_triage(&session, json!({"digestDelivered":"d","items":[]}), 1).unwrap();
    assert_eq!(hub.inbox_threads(&session)["surge"]["held"], 1);
    *session.inbox() = Default::default();
    hub.restore_inbox(&session);
    assert_eq!(hub.inbox_threads(&session)["surge"], json!({"held":1,"needYou":1}));
    hub.persist_surge_triage(&session, json!({"batchId":"b2","items":[{"promptId":"m3"}]}), 0)
        .unwrap();
    assert_eq!(hub.inbox_threads(&session)["surge"], json!({"held":0,"needYou":0}));
}

/// The listing's held count is the journal's undecided messages, not the running counter: a
/// record the counter missed still lowers it, and the bar's snapshot follows (Leo, 2026-11-22:
/// "not only do you allegedly have 100 held messages").
#[tokio::test]
async fn the_held_count_is_the_journals_undecided_messages_not_a_drifted_counter() {
    let (hub, session) = hub_with_chat("held-drift");
    for (seq, at, kind) in [(1, 10_000, "turn_started"), (2, 40_000, "turn_result")] {
        let msg = json!({"turnSeq":1,"turnId":"finished","status":"completed"});
        session.time_breakdown.lock().unwrap().record(&EventRecord {
            seq,
            at,
            kind: kind.into(),
            dir: "mux".into(),
            msg,
            host_seq: None,
        });
    }
    let opts = PromptOptions {
        agent: Some("runner".into()),
        class: Some(PromptClass::Fyi),
        ..Default::default()
    };
    let body = [json!({"type":"text","text":"runner queued"})];
    assert!(hub.hold_surge_message(&session, "first", "cli", &body, &opts).unwrap().is_none());
    for id in ["m1", "m2", "m3"] {
        assert!(hub.hold_surge_message(&session, id, "cli", &body, &opts).unwrap().is_some());
    }
    // A record written past the counter (as an older daemon, or a fork's copy, leaves it).
    hub.append(
        &session,
        "mux",
        "inbox_triaged",
        json!({"items":[{"promptId":"m1"},{"promptId":"m2"}]}),
    );
    assert_eq!(hub.inbox_threads(&session)["surge"]["held"], 1);
    // The settled count is the one the next snapshot builds on.
    assert!(hub.hold_surge_message(&session, "m4", "cli", &body, &opts).unwrap().is_some());
    assert_eq!(hub.inbox_threads(&session)["surge"]["held"], 2);
}

/// With the surge preview on, a FYI tool notice of severity `fire` wakes an idle chat outside any surge once the wake
/// debounce has passed, while an ordinary FYI of the same age waits for the chat's next turn.
#[tokio::test]
async fn a_fire_notice_wakes_an_idle_chat_outside_a_surge_and_an_ordinary_fyi_does_not() {
    for (severity, wakes_now) in [("fire", true), ("warn", false)] {
        let (hub, session) = hub_with_chat(&format!("fire-{severity}"));
        hub.set_surge_inbox(Some(true));
        // Past the wake debounce, well inside the flush.
        let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
        let mut fyi = item("n1", "t", "watcher", PromptClass::Fyi, at, "runner down");
        fyi.tool_notice = tool_notice_of(Some(&crate::prompt_provenance::notice(
            &json!({"sender":"watcher","severity":severity,"title":"Runner"}),
            &session.id,
        )));
        fyi.fire = fire_notice(fyi.tool_notice.as_ref());
        assert!(!fyi.surge_held);
        session.inbox().items.push(fyi);
        hub.inbox_review(&session);
        let inbox = session.inbox();
        // A notice went in, or was tried: a hub with no agent refuses it at once, so `in_flight`
        // alone may come and go (`notice_done`).
        let tried = inbox.in_flight.is_some()
            || inbox.refused_at != 0
            || inbox.items.iter().any(|i| i.noticed || i.answered.is_some());
        assert_eq!(tried, wakes_now, "{severity}");
        if !wakes_now {
            assert!(inbox.timer.is_some(), "an ordinary FYI waits for its 60-minute deadline");
        }
    }
}

/// The one-pass [`trim`] lets go of what the loop of `position` and `Vec::remove` it replaced
/// let go of, in the same order, over inboxes of every mix of kept and trimmable messages.
#[test]
fn the_one_pass_trim_lets_go_of_what_the_removing_loop_did() {
    fn reference(inbox: &mut Inbox) {
        let carried: std::collections::HashSet<String> = inbox
            .in_flight
            .iter()
            .map(|(_, ids)| ids)
            .chain(inbox.carrying.iter().map(|c| &c.ids))
            .flat_map(|ids| ids.iter().cloned())
            .collect();
        while inbox.items.len() > KEEP {
            let gone = |i: &Item| {
                i.surge_held
                    || (i.read
                        && i.noticed
                        && i.answered.is_some()
                        && !carried.contains(&i.prompt_id))
            };
            match inbox.items.iter().position(gone) {
                Some(i) => {
                    let item = inbox.items.remove(i);
                    if item.surge_held {
                        inbox.held_evicted.insert(item.thread);
                    } else {
                        inbox.trimmed.insert(item.prompt_id);
                    }
                }
                None => break,
            }
        }
    }
    for (len, stride) in [(KEEP, 1), (KEEP + 1, 1), (KEEP + 40, 3), (3 * KEEP, 2), (3 * KEEP, 7)] {
        let make = || {
            let mut inbox = Inbox {
                in_flight: Some(("notice".into(), vec!["m-5".into(), "m-6".into()])),
                ..Inbox::default()
            };
            for n in 0..len {
                let thread = format!("t-{}", n % 5);
                let mut i = item(&format!("m-{n}"), &thread, "a", PromptClass::Fyi, n as u64, "x");
                match n % stride {
                    0 => {
                        (i.noticed, i.read) = (true, true);
                        i.answered = Some(Ok(Value::Null).into());
                    }
                    1 => i.surge_held = n % 2 == 0,
                    _ => i.read = true,
                }
                inbox.items.push(i);
            }
            inbox
        };
        let (mut want, mut got) = (make(), make());
        reference(&mut want);
        trim(&mut got);
        let ids =
            |inbox: &Inbox| inbox.items.iter().map(|i| i.prompt_id.clone()).collect::<Vec<_>>();
        assert_eq!(ids(&got), ids(&want), "{len} messages, stride {stride}");
        assert_eq!(got.trimmed, want.trimmed, "{len} messages, stride {stride}");
        assert_eq!(got.held_evicted, want.held_evicted, "{len} messages, stride {stride}");
    }
}

/// A restore that drops each withdrawn message as it reads the withdrawal restores what one
/// that held every message to the end did: the messages never withdrawn, in log order, and
/// every withdrawn id marked removed (one sent again after its withdrawal too).
#[tokio::test]
async fn a_restore_drops_withdrawn_messages_as_it_reads_and_restores_the_rest_in_order() {
    let (hub, session) = hub_with_chat("long-inbox");
    let message = |n: usize| {
        json!({"promptId": format!("m-{n}"), "threadId": format!("th-{}", n % 3),
               "from": "other agent", "text": format!("message {n}")})
    };
    let mut want = Vec::new();
    for n in 0..2 * KEEP {
        hub.append(&session, "mux", "inbox", message(n));
        // Most are withdrawn soon after they come; every seventh stays.
        if n % 7 != 0 {
            hub.append(&session, "mux", "inbox_removed", json!({"promptId": format!("m-{n}")}));
        } else {
            want.push(format!("m-{n}"));
        }
    }
    // One withdrawn and sent again stays out.
    hub.append(&session, "mux", "inbox", message(1));
    *session.inbox() = Default::default();
    hub.restore_inbox(&session);
    let inbox = session.inbox();
    let got: Vec<String> = inbox.items.iter().map(|i| i.prompt_id.clone()).collect();
    assert_eq!(got, want);
    for n in (0..2 * KEEP).filter(|n| n % 7 != 0) {
        assert!(inbox.removed.contains(&format!("m-{n}")), "m-{n} is marked removed");
    }
    assert!(!inbox.removed.contains("m-0"));
}

/// Leo, 2026-11-24: "not just batching, but intervals to assist in batching". 50 messages to an
/// idle chat at 200K of context whose prompt cache lapsed 40 minutes ago start no turn inside its
/// cold batch (`cold_wake.rs`), and go in as one notice at the batch's deadline; a warm chat and
/// a question still wake after the burst window.
#[tokio::test]
async fn fifty_messages_to_a_cold_large_idle_chat_go_in_as_one_notice_at_its_batch() {
    // Batching is off by default; this chat's person turned it on (compacting first stays off).
    let knobs = super::cold_wake::Knobs {
        enabled: true,
        compact: false,
        compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
    };
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(Some(knobs)));
    let now = now_ms();
    let cold = |session: &Session, expires: u64| {
        let mut m = session.meta.lock().unwrap();
        m.usage = Some(json!({"sessionUpdate": "usage_update", "used": 200_000, "size": 1_000_000,
            "_meta": {"acpmux": {"cacheExpiresAt": expires}}}));
        m.last_turn = Some(json!({"turnId": "t0", "endedAt": expires.saturating_sub(300_000)}));
    };
    // Past the burst window: today each review would wake the chat.
    let at = now.saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let (hub, session) = hub_with_chat("cold-50");
    cold(&session, now - 40 * 60_000);
    for n in 0..50 {
        let mut it =
            item(&format!("m{n}"), &format!("t{n}"), "lane", PromptClass::Result, at, "done");
        it.report = true;
        session.inbox().items.push(it);
        hub.inbox_review(&session);
        assert!(!tried(&session), "message {n} started a turn inside the cold batch");
    }
    let due = session.cold_batch.lock().unwrap().expect("a cold batch is open").due;
    assert!(
        due >= now + super::cold_wake::MAX_WINDOW_MS,
        "200K and 40 min cold: the longest window"
    );
    assert!(session.inbox().timer.is_some(), "it looks again at the deadline");
    // The deadline passes (event-ordered: the batch's own deadline moves, no sleep).
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = now_ms().saturating_sub(1);
    hub.inbox_review(&session);
    assert_eq!(carried(&session).map(|ids| ids.len()), Some(50), "one notice carries all 50");

    // Warm: no cold batch; a report waits its warm hold (`WARM_HOLD_MS`), then wakes the chat.
    let (hub, session) = hub_with_chat("warm-1");
    cold(&session, now + 60 * 60_000);
    let mut it = item("w1", "t", "lane", PromptClass::Result, at, "done");
    it.report = true;
    session.inbox().items.push(it);
    hub.inbox_review(&session);
    assert!(!tried(&session), "a warm chat holds a report for company");
    session.inbox().items[0].at = now_ms().saturating_sub(WARM_HOLD_MS + 1);
    hub.inbox_review(&session);
    assert!(tried(&session), "a warm chat wakes once the hold is over");
    assert!(session.cold_batch.lock().unwrap().is_none());

    // A question to a cold chat: at once.
    let (hub, session) = hub_with_chat("cold-q");
    cold(&session, now - 40 * 60_000);
    session.inbox().items.push(item("q1", "t", "lane", PromptClass::Question, at, "which?"));
    hub.inbox_review(&session);
    assert!(tried(&session), "a question wakes a cold chat at once");

    // A time watch's wake to a cold chat (`cold_wake.rs` `due_wake`): it was due when it came,
    // so it waits no cold batch and opens none. Before, it waited the whole 5-minute window
    // (lane VM, 2026-11-29: watch due 09:00:07Z, `cold wake batch opened window_ms=300000`,
    // its turn at 09:05:11Z).
    let (hub, session) = hub_with_chat("cold-due");
    cold(&session, now - 40 * 60_000);
    let mut it = item("d1", "t", "timer-watch", PromptClass::Result, at, "due");
    it.report = true;
    it.watch_due = true;
    session.inbox().items.push(it);
    hub.inbox_review(&session);
    assert!(tried(&session), "a due watch wake wakes a cold chat after the burst window");
    assert!(session.cold_batch.lock().unwrap().is_none(), "and opens no cold batch");
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

// The page rule (`inbox_page_rule.rs`, RFD 0041 slice 1): in a chat on the coordinator list only
// a page starts a turn.

fn page_msg<'a>(
    class: PromptClass,
    from: &'a str,
    session: bool,
    text: &'a str,
) -> page_rule::Message<'a> {
    page_rule::Message {
        class,
        from,
        has_session: session,
        human: false,
        fire: false,
        title: None,
        condition: None,
        severity: None,
        text,
    }
}

/// A notice went in, or was tried: a hub with no agent refuses it at once (`notice_done`).
fn tried(session: &Session) -> bool {
    let inbox = session.inbox();
    inbox.in_flight.is_some()
        || inbox.refused_at != 0
        || inbox.items.iter().any(|i| i.noticed || i.answered.is_some())
}

fn judged(mut item: Item, folds: &page_rule::Folds, session: bool) -> Item {
    let m = page_msg(item.class, &item.from, session, &item.text);
    item.verdict = page_rule::judge(folds, &m, item.at);
    item
}

#[test]
fn the_coordinator_list_is_the_page_rule_config_by_name_or_host_slash_name() {
    assert!(page_rule::session_names(None).is_empty());
    let rule = crate::config::PageRuleConfig {
        sessions: vec![
            " cosmic-gray/claude-sr2-coord ".into(),
            "interim-coord-2".into(),
            " ".into(),
        ],
    };
    let names = page_rule::session_names(Some(&rule));
    assert!(names.contains("cosmic-gray/claude-sr2-coord"));
    assert!(names.contains("claude-sr2-coord"));
    assert!(names.contains("interim-coord-2"));
    assert!(!names.contains("claude-sr2-coord-old"));
    assert!(!names.contains(""));
}

#[test]
fn a_page_is_a_sessions_block_or_question_or_the_persons_message_and_the_rest_is_held() {
    use page_rule::Verdict::*;
    let folds = page_rule::Folds::default();
    let at = 1_000;
    for class in [PromptClass::Block, PromptClass::Question] {
        let m = page_msg(class, "lane-a", true, "blocked on review of #12");
        assert_eq!(page_rule::judge(&folds, &m, at), Some(Page), "{class:?}");
    }
    for class in [PromptClass::Result, PromptClass::Fyi] {
        let m = page_msg(class, "lane-a", true, "merged #12");
        assert_eq!(page_rule::judge(&folds, &m, at), Some(Hold), "{class:?}");
        let tagged = page_msg(class, "lane-a", true, "[taste] which icon?");
        assert_eq!(page_rule::judge(&folds, &tagged, at), Some(Page), "tagged for Leo");
        let mut human = page_msg(class, "leo", false, "status?");
        human.human = true;
        assert_eq!(page_rule::judge(&folds, &human, at), Some(Page), "from Leo");
    }
    let mut fire = page_msg(PromptClass::Fyi, "now", false, "runner label stalled");
    fire.fire = true;
    assert_eq!(page_rule::judge(&folds, &fire, at), Some(Page), "a first-seen FIRE");
    assert!(page_rule::fire_text("FIRE: base red"));
    assert!(page_rule::fire_text("[FIRE] base red"));
    assert!(!page_rule::fire_text("no fire here"));
}

/// A lane's block wakes the idle coordinator after the debounce.
#[tokio::test]
async fn a_lanes_block_wakes_a_coordinator() {
    let (hub, session) = hub_with_chat("coord-block");
    let folds = page_rule::Folds::default();
    let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let block = item("b1", "t", "lane-a", PromptClass::Block, at, "blocked on #12");
    let block = judged(block, &folds, true);
    assert_eq!(block.verdict, Some(page_rule::Verdict::Page));
    session.inbox().items.push(block);
    hub.inbox_review(&session);
    assert!(tried(&session), "the block woke it");
}

/// A status is held: no turn, only the flush timer. It goes in with the next notice (a page's),
/// one line with its thread id.
#[tokio::test]
async fn a_status_is_held_and_then_delivered_on_the_next_turn() {
    let (hub, session) = hub_with_chat("coord-status");
    let folds = page_rule::Folds::default();
    let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    // A report from a lane, which wakes a chat without the rule.
    let mut status =
        item("s1", "from:lane-a/pr:9", "lane-a", PromptClass::Result, at, "PR #9 is green");
    status.report = true;
    assert!(wakes(&session.meta(), &status), "it wakes without the rule");
    let status = judged(status, &folds, true);
    assert_eq!(status.verdict, Some(page_rule::Verdict::Hold));
    session.inbox().items.push(status);
    hub.inbox_review(&session);
    assert!(!tried(&session), "held: no turn");
    assert!(session.inbox().timer.is_some(), "the flush is timed");

    let block =
        judged(item("b1", "t2", "lane-b", PromptClass::Block, at, "need a merge"), &folds, true);
    session.inbox().items.push(block);
    {
        let inbox = session.inbox();
        let new: Vec<&Item> = inbox.items.iter().filter(|i| !i.noticed).collect();
        let (text, _) = render(&new);
        assert!(
            text.contains("PR #9 is green (thread from:lane-a/pr:9)"),
            "the held status leads the next notice as one line with its thread id: {text}"
        );
    }
    hub.inbox_review(&session);
    assert!(tried(&session), "the page brings the next turn");
}

/// A held status wakes the chat by itself at the flush, under the 20-minute ceiling.
#[tokio::test]
async fn a_held_status_wakes_the_chat_by_itself_within_twenty_minutes() {
    const { assert!(FLUSH_MS <= 20 * 60 * 1000) };
    let (hub, session) = hub_with_chat("coord-ceiling");
    let folds = page_rule::Folds::default();
    let at = now_ms().saturating_sub(FLUSH_MS + 1);
    let status =
        judged(item("s1", "t", "lane-a", PromptClass::Fyi, at, "still building"), &folds, true);
    assert_eq!(status.verdict, Some(page_rule::Verdict::Hold));
    session.inbox().items.push(status);
    hub.inbox_review(&session);
    assert!(tried(&session), "the ceiling woke it");
}

/// A program's identical FIRE folds: the first pages, repeats fold and count (and start no
/// flush of their own), an hour after the last page it pages again, and changed text is a new
/// page. Six hours unseen, it is forgotten.
#[tokio::test]
async fn an_identical_program_fire_folds_and_repages_after_an_hour() {
    use page_rule::{REPAGE_MS, Verdict::*};
    let mut folds = page_rule::Folds::default();
    let mut fire = page_msg(PromptClass::Block, "lane-cap-watch", false, "FIRE: lane cap reached");
    fire.fire = true;
    let t0 = 10_000_000;
    let at = |t: u64, folds: &mut page_rule::Folds, m: &page_rule::Message<'_>| {
        let v = page_rule::judge(folds, m, t).unwrap();
        page_rule::record(folds, m, v, t);
        v
    };
    assert_eq!(at(t0, &mut folds, &fire), Page, "first seen");
    assert_eq!(at(t0 + 5 * 60_000, &mut folds, &fire), Fold);
    assert_eq!(at(t0 + 30 * 60_000, &mut folds, &fire), Fold);
    assert_eq!(folds.folded(&fire), 2, "repeats count");
    let mut changed =
        page_msg(PromptClass::Block, "lane-cap-watch", false, "FIRE: lane cap reached (12/12)");
    changed.fire = true;
    assert_eq!(at(t0 + 31 * 60_000, &mut folds, &changed), Page, "changed text is a new page");
    assert_eq!(at(t0 + REPAGE_MS, &mut folds, &fire), Page, "hourly repage while it stands");
    assert_eq!(at(t0 + REPAGE_MS + 60_000, &mut folds, &fire), Fold);
    let later = t0 + REPAGE_MS + 60_000 + page_rule::FOLD_MS;
    assert_eq!(at(later, &mut folds, &fire), Page, "six hours unseen: forgotten");
    // A lane's identical block never folds.
    let lane = page_msg(PromptClass::Block, "lane-a", true, "blocked");
    assert_eq!(at(t0, &mut folds, &lane), Page);
    assert_eq!(at(t0 + 1, &mut folds, &lane), Page);

    // In an idle chat, folded repeats alone start no turn and no flush: they go with the next
    // notice.
    let (hub, session) = hub_with_chat("coord-fold");
    let old = now_ms().saturating_sub(FLUSH_MS + 1);
    let mut repeat = item("f2", "now", "now", PromptClass::Block, old, "FIRE: lane cap reached");
    repeat.verdict = Some(Fold);
    session.inbox().items.push(repeat);
    hub.inbox_review(&session);
    assert!(!tried(&session), "a folded repeat wakes no one");
    assert!(session.inbox().timer.is_none(), "nor starts a flush");
    let inbox = session.inbox();
    let new: Vec<&Item> = inbox.items.iter().collect();
    assert!(!render(&new).0.contains("[blocker]"), "a fold is no blocker again");
}

#[test]
fn runner_var_fires_fold_by_condition_and_humans_always_page() {
    use page_rule::Verdict::*;

    let mut folds = page_rule::Folds::default();
    let mut notices = Vec::new();
    for (n, body) in [
        "FIRE: runner cmux-linux-1 is offline",
        "FIRE: runner cmux-linux-2 is offline",
        "FIRE: runner cmux-linux-3 is offline",
        "FIRE: runner cmux-linux-1 still offline (12m)",
        "FIRE: runner cmux-linux-2 still offline (13m)",
    ]
    .into_iter()
    .enumerate()
    {
        let mut message = page_msg(PromptClass::Block, "now_runner_vars", false, body);
        message.fire = true;
        message.title = Some("Dead CI runners");
        message.condition = Some("cmux-linux-1, cmux-linux-2, cmux-linux-3");
        message.severity = Some("fire");
        notices.push(message);
        let message = notices.last().unwrap();
        let verdict = page_rule::judge(&folds, message, 10_000 + n as u64);
        assert_eq!(verdict, Some(if n == 0 { Page } else { Fold }), "{body}");
        page_rule::record(&mut folds, message, verdict.unwrap(), 10_000 + n as u64);
    }

    let mut leo =
        page_msg(PromptClass::Block, "Leo", false, "FIRE: runner cmux-linux-1 is offline");
    leo.fire = true;
    leo.human = true;
    leo.title = Some("Dead CI runners");
    leo.condition = Some("cmux-linux-1, cmux-linux-2, cmux-linux-3");
    leo.severity = Some("fire");
    assert_eq!(page_rule::judge(&folds, &leo, 20_000), Some(Page));
    assert_eq!(page_rule::judge(&folds, &leo, 20_001), Some(Page));
}

#[test]
fn acknowledged_condition_stays_quiet_until_clear_and_return_or_new_cause() {
    use page_rule::Verdict::*;

    let mut fire = page_msg(PromptClass::Block, "now_runner_vars", false, "FIRE: runners offline");
    fire.fire = true;
    fire.title = Some("Dead CI runners");
    fire.condition = Some("cmux-linux-1, cmux-linux-2");
    fire.severity = Some("fire");
    let ack = InboxAck {
        condition: page_rule::condition_key(&fire),
        actor: "coord".into(),
        why: Some("seen and owned".into()),
        at: 1,
        severity: page_rule::severity_rank(&fire),
        causes: page_rule::causes(&fire),
    };

    let (verdict, clear) = page_rule::apply_ack(&ack, &fire, Some(Page));
    assert_eq!(verdict, Some(Fold), "an acknowledged FIRE stays quiet");
    assert!(!clear);

    let mut clear_notice = fire;
    clear_notice.fire = false;
    clear_notice.severity = Some("info");
    let (verdict, clear) = page_rule::apply_ack(&ack, &clear_notice, Some(Hold));
    assert_eq!(verdict, Some(Hold));
    assert!(clear, "a clear removes the acknowledgement");
    assert_eq!(page_rule::judge(&page_rule::Folds::default(), &fire, 10), Some(Page));

    let mut new_cause = fire;
    new_cause.condition = Some("cmux-linux-1, cmux-linux-2, cmux-linux-3");
    let (verdict, clear) = page_rule::apply_ack(&ack, &new_cause, Some(Page));
    assert_eq!(verdict, Some(Page));
    assert!(!clear, "a new dead runner is a new cause");

    let mut raised = fire;
    let warn_ack = InboxAck { severity: 1, ..ack };
    raised.severity = Some("fire");
    let (verdict, clear) = page_rule::apply_ack(&warn_ack, &raised, Some(Page));
    assert_eq!(verdict, Some(Page));
    assert!(!clear, "a severity rise pages again");
}

/// Fail open: what the rule cannot read has no verdict, and wakes as before the rule.
#[tokio::test]
async fn an_unreadable_message_fails_open() {
    let folds = page_rule::Folds::default();
    for (from, text) in [("", "blocked"), ("lane-a", "   ")] {
        let m = page_msg(PromptClass::Block, from, true, text);
        assert_eq!(page_rule::judge(&folds, &m, 1), None, "{from:?} {text:?}");
    }
    let (hub, session) = hub_with_chat("coord-unreadable");
    let at = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let block = judged(item("b1", "t", "", PromptClass::Block, at, "blocked"), &folds, true);
    assert_eq!(block.verdict, None);
    session.inbox().items.push(block);
    hub.inbox_review(&session);
    assert!(tried(&session), "delivered as today");
}

/// Deadlines (`hub/inbox.rs` module docs): an idle chat is not woken before a held message's
/// deadline, only by it. A result from a session that neither started it nor gave it work, and
/// an FYI, both 10 minutes old, wait (a timer armed, no turn); once the result is 15 minutes old
/// one notice brings both. Leo, 2026-11-25: "is there a timeout where it can always check again
/// at some point".
#[tokio::test]
async fn an_idle_chat_is_woken_by_a_held_messages_deadline_and_not_before() {
    use crate::prompt_class::{FYI_DEADLINE_MS, RESULT_DEADLINE_MS};
    let (hub, session) = hub_with_chat("lane-deadline");
    let ten = now_ms().saturating_sub(10 * 60 * 1000);
    session.inbox().items.push(item("f1", "t", "tool", PromptClass::Fyi, ten, "fyi"));
    session.inbox().items.push(item("r1", "t", "other", PromptClass::Result, ten, "done"));
    hub.inbox_review(&session);
    assert!(!tried(&session), "before the deadline: no turn");
    assert!(session.inbox().timer.is_some(), "the deadline is timed");
    session.inbox().items[1].at = now_ms().saturating_sub(RESULT_DEADLINE_MS + 1);
    hub.inbox_review(&session);
    assert_eq!(
        carried(&session),
        Some(vec!["f1".to_owned(), "r1".to_owned()]),
        "the result's deadline wakes it, and one notice brings both"
    );

    // An FYI alone waits its 60 minutes, and `--within` tightens that.
    let (hub, session) = hub_with_chat("lane-deadline-fyi");
    let mut fyi =
        item("f2", "t", "tool", PromptClass::Fyi, now_ms().saturating_sub(FLUSH_MS + 1), "fyi");
    session.inbox().items.push(item(
        "f3",
        "t",
        "tool",
        PromptClass::Fyi,
        now_ms().saturating_sub(FYI_DEADLINE_MS - 60_000),
        "fyi",
    ));
    hub.inbox_review(&session);
    assert!(!tried(&session), "59 minutes is inside an FYI's deadline");
    fyi.within = Some(5 * 60 * 1000);
    session.inbox().items.push(fyi);
    hub.inbox_review(&session);
    assert!(tried(&session), "a --within 5m FYI 15 minutes old is past its deadline");
}

/// The receiver sits idle on a background wait that never ends (a hung CI wait, nothing to end
/// its turn or start one): the held result is still delivered by the timer the inbox armed for
/// its deadline, with no review, send or turn to prompt it.
#[tokio::test]
async fn a_held_result_is_delivered_at_its_deadline_while_the_receivers_wait_hangs() {
    use crate::prompt_class::RESULT_DEADLINE_MS;
    let (hub, session) = hub_with_chat("lane-hung-wait");
    // Due 300 ms from now.
    let at = now_ms().saturating_sub(RESULT_DEADLINE_MS - 300);
    session.inbox().items.push(item("r1", "t", "other", PromptClass::Result, at, "PR #1 green"));
    session.inbox().items.push(item("f1", "t", "tool", PromptClass::Fyi, now_ms(), "fyi"));
    hub.inbox_review(&session);
    assert!(!tried(&session), "not yet due");
    let hung_wait = std::future::pending::<()>();
    let delivered = async {
        loop {
            if let Some(ids) = carried(&session) {
                assert_eq!(ids, ["f1", "r1"], "one notice carries both");
                break;
            }
            if tried(&session) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    };
    tokio::select! {
        () = hung_wait => unreachable!(),
        () = delivered => {}
        () = tokio::time::sleep(std::time::Duration::from_secs(5)) => {
            panic!("the deadline timer never delivered the held result")
        }
    }
}

// ---- inbox_fold.rs: the fold, the archive, and a thread read at 10k threads ----

fn notice_text(src: &str, level: &str, body: &str) -> String {
    format!("[notice from {src} on cmux16 \u{b7} {level}] {body}")
}

/// One `ws-check-coverage` FIRE names eight PRs; it opened a thread per first PR it named.
/// Same source and kind is one thread now, whichever PR leads its first line.
#[test]
fn a_notice_of_one_source_and_kind_is_one_thread_whatever_pull_request_it_names() {
    let a =
        notice_text("ws-check-coverage", "FIRE", "8 open PR head(s): #9423 7ace (62 min), #10349");
    let b = notice_text("ws-check-coverage", "FIRE", "8 open PR head(s): #9898 ca09 (60 min)");
    let warn = notice_text("ws-check-coverage", "WARN", "#9898 slow");
    let key = |t: &str| thread_key(None, "cmux16/ws-check-coverage", t);
    assert_eq!(key(&a), "from:cmux16/ws-check-coverage/fire");
    assert_eq!(key(&a), key(&b));
    assert_ne!(key(&a), key(&warn), "another kind is another thread");
    // A message that is no notice keeps its pull request thread.
    assert_eq!(key("merged #27133"), "from:cmux16/ws-check-coverage/pr:27133");
    // A thread journaled before the fold reads as the new one.
    assert_eq!(
        fold::refolded("from:cmux16/ws-check-coverage/pr:9423".into(), &a),
        "from:cmux16/ws-check-coverage/fire"
    );
    assert_eq!(fold::refolded("pr:7".into(), &a), "pr:7");
    assert_eq!(fold::refolded("from:lane-a/pr:7".into(), "plain words #7"), "from:lane-a/pr:7");
}

#[test]
fn a_new_notice_folds_the_older_ones_of_its_thread_and_the_thread_counts_them() {
    let thread = "from:src/fire";
    let mut inbox = Inbox::default();
    for n in 0..6u64 {
        inbox.items.push(item(
            &format!("n-{n}"),
            thread,
            "src",
            PromptClass::Fyi,
            100 + n,
            &notice_text("src", "FIRE", &format!("state {n}")),
        ));
    }
    // A person's message, a carried notice and a waited-on notice in the same thread stay.
    inbox.items.push(item("person", thread, "leo", PromptClass::Result, 50, "do this"));
    inbox.items[1].asker = Some("someone".into());
    inbox.in_flight = Some(("notice".into(), vec!["n-2".into()]));
    inbox.items.push(item("other", "from:x", "x", PromptClass::Fyi, 1, "keep"));
    let gone = fold::fold_thread(&mut inbox, thread);
    let left: Vec<&str> = inbox.items.iter().map(|i| i.prompt_id.as_str()).collect();
    assert_eq!(left, ["n-1", "n-2", "n-5", "person", "other"]);
    assert_eq!(gone, 3);
    assert_eq!(inbox.folded.get(thread), Some(&3));
    assert!(inbox.trimmed.contains("n-0"), "a resend of a folded one answers from the log");
    // The restore's pass folds the same.
    let mut again = Inbox::default();
    for n in 0..6u64 {
        again.items.push(item(
            &format!("n-{n}"),
            thread,
            "src",
            PromptClass::Fyi,
            100 + n,
            &notice_text("src", "FIRE", "s"),
        ));
    }
    assert_eq!(fold::fold_all(&mut again), 5);
    assert_eq!(again.items.len(), 1);
    assert_eq!(again.items[0].prompt_id, "n-5");
}

#[test]
fn a_read_message_past_the_cutoff_goes_to_the_archive_and_a_thread_read_finds_it() {
    let dir = tempfile::tempdir().unwrap();
    let day = 24 * 60 * 60 * 1000u64;
    let now = 100 * day;
    let mut inbox = Inbox::default();
    let mut old_read = item("old-read", "t-old", "a", PromptClass::Fyi, now - 10 * day, "old");
    (old_read.read, old_read.noticed) = (true, true);
    let mut old_unread =
        item("old-unread", "t-old", "a", PromptClass::Fyi, now - 10 * day, "unread");
    old_unread.noticed = true;
    let mut old_person =
        item("old-fire", "t-fire", "a", PromptClass::Block, now - 10 * day, "your call");
    (old_person.read, old_person.noticed) = (true, true);
    let mut young = item("young", "t-old", "a", PromptClass::Fyi, now - day, "young");
    (young.read, young.noticed) = (true, true);
    inbox.items = vec![old_read, old_unread, old_person, young];
    let n = fold::age_out(&mut inbox, now, fold::ARCHIVE_AGE_MS);
    let left: Vec<&str> = inbox.items.iter().map(|i| i.prompt_id.as_str()).collect();
    assert_eq!(n, 1, "only the read, aged one with no person behind it");
    assert!(left.contains(&"old-unread") && left.contains(&"young") && left.contains(&"old-fire"));
    assert!(inbox.archived_threads.contains("t-old"));
    let lines = std::mem::take(&mut inbox.archive_pending);
    fold::append_archive(dir.path(), &lines).unwrap();
    fold::append_archive(dir.path(), &lines).unwrap(); // idempotent by prompt id
    let read = fold::archived_thread(dir.path(), "t-old");
    assert_eq!(read.len(), 1);
    assert_eq!(read[0]["promptId"], "old-read");
    assert_eq!(read[0]["text"], "old");
    assert!(fold::archived_thread(dir.path(), "t-none").is_empty());
}

/// A coordinator's inbox at 10k threads: the list and one thread read stay under 200 ms.
#[tokio::test]
async fn a_thread_read_at_ten_thousand_threads_takes_under_200_ms() {
    let (hub, session) = hub_with_chat("ten-k");
    {
        let mut inbox = session.inbox();
        for n in 0..10_000u64 {
            for m in 0..2u64 {
                let mut i = item(
                    &format!("m-{n}-{m}"),
                    &format!("from:src-{n}/pr:{n}"),
                    "src",
                    PromptClass::Fyi,
                    1_000 + n * 2 + m,
                    &format!("message {n} {m}"),
                );
                (i.noticed, i.read) = (true, m == 0);
                inbox.items.push(i);
            }
        }
    }
    let t = std::time::Instant::now();
    let thread = hub.inbox_thread_whole(&session, "from:src-777/pr:777", false).unwrap();
    let read_ms = t.elapsed().as_millis();
    assert_eq!(thread["messages"].as_array().unwrap().len(), 2);
    let t = std::time::Instant::now();
    let whole = hub.inbox_threads(&session);
    let whole_ms = t.elapsed().as_millis();
    assert_eq!(whole["threads"].as_array().unwrap().len(), 10_000);
    let t = std::time::Instant::now();
    let list = hub.inbox_threads_page(&session, Some(50), None);
    let list_ms = t.elapsed().as_millis();
    assert_eq!(list["threads"].as_array().unwrap().len(), 50);
    assert_eq!(list["total"], 10_000);
    let cursor = list["more"].as_u64().expect("a full page names the next");
    let next = hub.inbox_threads_page(&session, Some(50), Some(cursor));
    assert_eq!(next["threads"].as_array().unwrap().len(), 50);
    assert!(next["threads"][0]["newestAt"].as_u64().unwrap() < cursor);
    eprintln!(
        "INBOX10K after: thread read {read_ms} ms, whole list {whole_ms} ms, list page {list_ms} ms"
    );
    assert!(read_ms < 200, "thread read {read_ms} ms");
    assert!(list_ms < 200, "list page {list_ms} ms");
}

/// A notice relayed as text (the lane-gh broker, no notice provenance) is read in Rust
/// (`notice_read.rs`): its thread part names the detector, its severity and its title, and
/// counts the repeats of its condition, "×2, last …" (Leo, 2026-11-25: "how can we improve this?").
#[test]
fn a_relayed_notice_reads_as_its_detector_and_counts_its_condition() {
    let relayed = |n: &str, queued: u32| {
        format!(
            "[message {n}x from cmux-cp-1/now (an agent, not Leo), relayed by the lane-gh broker; its text ends at \"[end of message {n}x]\"]\n\
             [notice from now on cmux-cp-1 · FIRE] Runner label stalled: trusted xcode-26.6, {queued} queued\n\
             [end of message {n}x]"
        )
    };
    let notice = |id: &str, at: u64, text: &str| {
        let mut i = item(id, "topic:host/cmux-cp-1", "cmux-cp-1", PromptClass::Result, at, text);
        i.tool_notice = notice_of(None, text);
        i
    };
    let other = "[notice from now on cmux-cp-1 · WARN] Disk 91% on vm-3";
    let items = [
        notice("a", 1_000, &relayed("aaaa", 9)),
        notice("b", 2_000, other),
        notice("c", 3_000, &relayed("cccc", 12)),
    ];
    assert_eq!(items[0].tool_notice.as_ref().unwrap()["severity"], "fire");
    let refs: Vec<&Item> = items.iter().collect();
    let (_, parts) = render(&refs);
    let part = &parts[0];
    assert_eq!(part["notice"]["sender"], "now", "{part}");
    assert_eq!(part["notice"]["severity"], "fire");
    assert_eq!(part["notice"]["title"], "Runner label stalled: trusted xcode-26.6, 12 queued");
    assert_eq!(part["notice"]["host"], "cmux-cp-1");
    assert_eq!(part["notice"]["repeats"], 2, "the disk notice is another condition");
    assert_eq!(part["notice"]["lastAt"], 3_000);
    // A plain message reads no notice.
    assert_eq!(notice_of(None, "merged #12"), None);
    let plain = item("m", "from:lane-a", "lane-a", PromptClass::Result, 1, "merged");
    let (_, parts) = render(&[&plain]);
    assert!(parts[0].get("notice").is_none());
}

/// A repeat of one condition folds whatever its counts say now; another condition pages.
#[test]
fn a_notice_repeat_folds_by_its_condition() {
    use page_rule::Verdict::*;
    let mut folds = page_rule::Folds::default();
    let msg = |title: &'static str| {
        let mut m = page_msg(PromptClass::Result, "cmux-cp-1", false, title);
        m.fire = true;
        m.title = Some(title);
        m
    };
    let t0 = 10_000_000;
    let mut at = |t: u64, m: &page_rule::Message<'_>| {
        let v = page_rule::judge(&folds, m, t).unwrap();
        page_rule::record(&mut folds, m, v, t);
        v
    };
    assert_eq!(at(t0, &msg("Runner label stalled: trusted xcode-26.6, 9 queued")), Page);
    assert_eq!(at(t0 + 60_000, &msg("Runner label stalled: trusted xcode-26.6, 12 queued")), Fold);
    assert_eq!(at(t0 + 120_000, &msg("Runner label stalled: trusted linux-x64, 3 queued")), Page);
}

#[test]
fn the_ls_row_counts_new_messages_past_their_deadline_and_names_the_soonest() {
    let min = 60 * 1000;
    let fyi = item("p1", "t", "a", PromptClass::Fyi, 0, "x");
    let mut seen = item("p2", "t", "a", PromptClass::Result, 0, "x");
    seen.noticed = true;
    let result = item("p3", "t", "a", PromptClass::Result, 50 * min, "x");
    let soonest = fyi.due().min(result.due());
    let items = vec![fyi, seen, result];
    // At 61 min: the fyi (60 min) is past due, the result sent at 50 min (15 min) is not, and
    // the noticed one counts for neither.
    let (overdue, due_at) = deadline_counts(&items, 61 * min, |_| false);
    assert_eq!(overdue, 1);
    assert_eq!(due_at, Some(soonest));
    assert_eq!(deadline_counts(&[], 61 * min, |_| false), (0, None));
}

/// A warm idle chat holds a report for [`WARM_HOLD_MS`] so what else comes goes in with it as one
/// turn; a blocker, a fire notice and a message from its delegator still wake after the 2 s
/// burst window, and a held report wakes the chat once it is [`WARM_HOLD_MS`] old. Leo,
/// 2026-11-26: "us not getting swamped by our own wake-ups, our own tool calls".
#[tokio::test]
async fn a_warm_idle_chat_holds_a_report_for_company_and_blockers_still_wake() {
    let burst = now_ms().saturating_sub(WAKE_DEBOUNCE_MS + 1);
    let (hub, session) = hub_with_chat("lane-warm-hold");
    let mut report = item("r1", "pr:9", "lane-a", PromptClass::Result, burst, "PR #9 merged");
    report.report = true;
    report.from_session = Some("lane-a".into());
    assert!(wakes(&session.meta(), &report) && holds_wake(&session.meta(), &report));
    session.inbox().items.push(report);
    hub.inbox_review(&session);
    assert!(!tried(&session), "a report past the burst window waits for company");
    assert!(session.inbox().timer.is_some(), "its hold is timed");
    // A second report meanwhile joins it; once the oldest is WARM_HOLD_MS old one notice brings both.
    let mut second = item("r2", "pr:10", "lane-b", PromptClass::Result, now_ms(), "PR #10 merged");
    second.report = true;
    session.inbox().items.push(second);
    session.inbox().items[0].at = now_ms().saturating_sub(WARM_HOLD_MS + 1);
    hub.inbox_review(&session);
    assert_eq!(
        carried(&session),
        Some(vec!["r1".to_owned(), "r2".to_owned()]),
        "one turn for both"
    );

    // A blocker beside a held report brings it after the burst window.
    let (hub, session) = hub_with_chat("lane-warm-hold-blocker");
    let mut report = item("r3", "pr:11", "lane-a", PromptClass::Result, burst, "PR #11 merged");
    report.report = true;
    session.inbox().items.push(report);
    session.inbox().items.push(item("b1", "t", "lane-c", PromptClass::Block, burst, "blocked"));
    hub.inbox_review(&session);
    assert!(tried(&session), "a blocker wakes at once, the report with it");

    // The hold ends by the prompt cache's expiry: a small chat whose cache already lapsed (no
    // cold batch under `MIN_BATCH_TOKENS`) wakes after the burst window, as before.
    let (hub, session) = hub_with_chat("lane-warm-hold-expired");
    session.meta.lock().unwrap().usage = Some(
        json!({"sessionUpdate": "usage_update", "used": 1_000,
        "size": 1_000_000, "_meta": {"acpmux": {"cacheExpiresAt": now_ms().saturating_sub(1_000)}}}),
    );
    let mut report = item("r4", "pr:12", "lane-a", PromptClass::Result, burst, "PR #12 merged");
    report.report = true;
    session.inbox().items.push(report);
    hub.inbox_review(&session);
    assert!(tried(&session), "no hold past the cache's expiry");

    // The delegator's message is the chat's next step: no hold.
    let (hub, session) = hub_with_chat("lane-warm-hold-delegator");
    session.meta.lock().unwrap().delegator = Some("coord".into());
    let mut next = item("d1", "t", "coord", PromptClass::Result, burst, "do this next");
    next.from_session = Some("coord".into());
    assert!(!holds_wake(&session.meta(), &next));
    session.inbox().items.push(next);
    hub.inbox_review(&session);
    assert!(tried(&session), "the delegator's message wakes after the burst window");
}

#[test]
fn only_a_result_that_is_no_next_step_holds() {
    let mut meta: SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "lane", "harness": "fake",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    meta.turn_count = 3;
    let report_item = || {
        let mut r = item("p", "t", "x", PromptClass::Result, 0, "");
        r.report = true;
        r
    };
    let report = report_item();
    assert!(holds_wake(&meta, &report), "a report");
    let mut fire = report_item();
    fire.fire = true;
    assert!(!holds_wake(&meta, &fire), "a fire notice");
    let mut waited = report_item();
    waited.waited = true;
    assert!(!holds_wake(&meta, &waited), "a message that waited for this machine");
    let mut paged = report_item();
    paged.verdict = Some(page_rule::Verdict::Page);
    assert!(!holds_wake(&meta, &paged), "a coordinator's page");
    for class in [PromptClass::Block, PromptClass::Question, PromptClass::Fyi] {
        let mut other = report_item();
        other.class = class;
        assert!(!holds_wake(&meta, &other), "{class:?}");
    }
    meta.turn_count = 0;
    assert!(!holds_wake(&meta, &report), "a chat's first work");
}

#[tokio::test]
async fn explicit_gather_fyi_preserves_off_warm_ordinary_and_urgent_handling() {
    let now = now_ms();
    for (name, enabled, warm, gather) in [
        ("gather-off", false, false, true),
        ("gather-warm", true, true, true),
        ("ordinary-fyi", true, false, false),
        ("gather-urgent", true, false, true),
    ] {
        super::cold_wake::KNOBS_FOR_TEST.with(|k| {
            k.set(Some(super::cold_wake::Knobs {
                enabled,
                compact: false,
                compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
            }))
        });
        let (hub, session) = hub_with_chat(name);
        {
            let mut meta = session.meta.lock().unwrap();
            let expires = if warm { now + 60 * 60_000 } else { now - 40 * 60_000 };
            meta.usage = Some(json!({"used": 200_000,
                "_meta": {"acpmux": {"cacheExpiresAt": expires}}}));
            meta.last_turn = Some(json!({"turnId": "previous", "endedAt": expires - 300_000}));
        }
        let mut fyi = item("fyi", "bridge", "slack-listen", PromptClass::Fyi, now, "update");
        fyi.gather = gather;
        session.inbox().items.push(fyi);
        hub.inbox_review(&session);
        assert!(!tried(&session));
        if name == "gather-urgent" {
            assert!(session.cold_batch.lock().unwrap().is_some());
            session.inbox().items.push(item(
                "urgent",
                "bridge",
                "agent-forum",
                PromptClass::Question,
                now.saturating_sub(WAKE_DEBOUNCE_MS + 1),
                "which?",
            ));
            hub.inbox_review(&session);
            assert_eq!(carried(&session), Some(vec!["fyi".into(), "urgent".into()]));
        } else {
            assert!(session.cold_batch.lock().unwrap().is_none(), "{name}");
            assert!(session.inbox().timer.is_some(), "ordinary deadline remains armed: {name}");
        }
    }
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

#[tokio::test]
async fn gathered_fyi_keeps_open_deadline_after_compaction_warms_metadata() {
    super::cold_wake::KNOBS_FOR_TEST.with(|k| {
        k.set(Some(super::cold_wake::Knobs {
            enabled: true,
            compact: false,
            compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
        }))
    });
    let (hub, session) = hub_with_chat("gather-compacted");
    let now = now_ms();
    {
        let mut meta = session.meta.lock().unwrap();
        meta.usage = Some(json!({"used": 200_000,
            "_meta": {"acpmux": {"cacheExpiresAt": now - 40 * 60_000}}}));
        meta.last_turn = Some(json!({"endedAt": now - 45 * 60_000}));
    }
    let mut fyi = item("gather", "bridge", "slack-listen", PromptClass::Fyi, now, "update");
    fyi.gather = true;
    session.inbox().items.push(fyi);
    hub.inbox_review(&session);
    let due = session.cold_batch.lock().unwrap().expect("open batch").due;
    // Even at the deadline, no notice may steer into the batch's own compaction.
    let compact_prompt = format!("{}test", super::cold_wake::COMPACT_ID_PREFIX);
    *session.turn.lock().unwrap() = Some(TurnInfo::prompted(
        "test",
        "/compact",
        "compact-turn",
        &compact_prompt,
        Control::Local,
    ));
    session.steering.store(true, Ordering::SeqCst);
    hub.cold_batch_turn_started(&session);
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = now_ms().saturating_sub(1);
    hub.inbox_review(&session);
    assert!(!tried(&session), "the compaction must complete before gathered delivery");
    assert!(session.cold_batch.lock().unwrap().is_some(), "compaction retains the batch");
    *session.turn.lock().unwrap() = None;
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = due;
    // Completing compaction updates last_turn and makes cache_expires_at warm.
    session.meta.lock().unwrap().last_turn = Some(json!({"endedAt": now_ms()}));
    assert!(super::cold_wake::coldness(&session.meta(), now_ms()).is_none());
    hub.inbox_review(&session);
    assert_eq!(session.cold_batch.lock().unwrap().unwrap().due, due);
    assert!(!tried(&session), "compaction cannot flush the pending FYI early");
    session.cold_batch.lock().unwrap().as_mut().unwrap().due = now_ms().saturating_sub(1);
    hub.inbox_review(&session);
    assert_eq!(
        carried(&session),
        Some(vec!["gather".into()]),
        "newly warm metadata cannot strand an open batch at the ordinary FYI deadline"
    );
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

#[tokio::test]
async fn gathered_fyi_keeps_page_and_surge_holds() {
    super::cold_wake::KNOBS_FOR_TEST.with(|k| {
        k.set(Some(super::cold_wake::Knobs {
            enabled: true,
            compact: false,
            compact_above: super::cold_wake::DEFAULT_COMPACT_ABOVE_TOKENS,
        }))
    });
    for (name, verdict, surge) in [
        ("gather-page-hold", Some(page_rule::Verdict::Hold), false),
        ("gather-page-fold", Some(page_rule::Verdict::Fold), false),
        ("gather-surge-hold", None, true),
    ] {
        let (hub, session) = hub_with_chat(name);
        let now = now_ms();
        {
            let mut meta = session.meta.lock().unwrap();
            meta.usage = Some(json!({"used": 200_000,
                "_meta": {"acpmux": {"cacheExpiresAt": now - 40 * 60_000}}}));
            meta.last_turn = Some(json!({"endedAt": now - 45 * 60_000}));
        }
        let mut fyi = item("held", "bridge", "agent-forum", PromptClass::Fyi, now, "update");
        fyi.gather = true;
        fyi.verdict = verdict;
        fyi.surge_held = surge;
        session.inbox().items.push(fyi);
        hub.inbox_review(&session);
        assert!(session.cold_batch.lock().unwrap().is_none(), "{name}");
        assert!(!tried(&session), "{name}");
    }
    super::cold_wake::KNOBS_FOR_TEST.with(|k| k.set(None));
}

/// An FYI its sender named (`--class fyi`) wakes nobody even when a peer's outbox resent it or
/// an ssh carry brought it (`notice_waited`): before, every such resend was marked waited and
/// woke the idle chat, 124 of 252 co-owner notes a day on one lane host. An unclassed message
/// that waited still wakes (#55196).
#[tokio::test]
async fn a_named_fyi_that_waited_does_not_wake_an_idle_chat() {
    let (hub, session) = hub_with_chat("fyi-waited");
    for (id, given, wakes_expected) in [("named-fyi", true, false), ("unclassed", false, true)] {
        let blocks = [json!({"type": "text", "text": id})];
        let mut provenance = crate::prompt_provenance::named_sender("lane-co-owner", &session.id);
        provenance.set(crate::prompt_provenance::WAITED, json!(true));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut accept = |notice| tx.send(notice).unwrap();
        let prompt = hub.inbox_accept(
            &session,
            &blocks,
            "test",
            id,
            "lane-co-owner",
            PromptClass::Fyi,
            given,
            None,
            None,
            Some(&provenance),
            false,
            false,
            None,
            &mut accept,
        );
        tokio::pin!(prompt);
        tokio::select! {
            result = &mut prompt => { result.expect("delivered"); }
            ack = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv()) => {
                assert_eq!(ack.expect("bounded acceptance").expect("accepted")["promptId"], id);
            }
        }
        let meta = session.meta();
        let inbox = session.inbox();
        let item = inbox.items.iter().find(|i| i.prompt_id == id).expect("in the inbox");
        assert_eq!(item.waited, wakes_expected, "{id}: waited");
        assert_eq!(wakes(&meta, item), wakes_expected, "{id}: wakes");
    }
    assert!(!notice_waited(PromptClass::Fyi, true, Some(&json!({"waited": true}))));
    assert!(notice_waited(PromptClass::Fyi, false, Some(&json!({"waited": true}))));
    assert!(notice_waited(PromptClass::Question, true, Some(&json!({"waited": true}))));
    assert!(!notice_waited(PromptClass::Fyi, false, None));
}

/// A program's FYI the lane-gh broker relayed with no class rides along even when a peer's
/// outbox resent it (`ride_along::program_fyi_waits_quiet`): before, `notice_waited` took the
/// resend for a possible question and woke the idle chat at once, 120 of 224 program FYIs in a
/// day on one lane VM. An agent's unclassed message that waited still wakes (#55196), and so does
/// a program's question.
#[tokio::test]
async fn a_programs_unclassed_fyi_that_waited_rides_along() {
    let (hub, session) = hub_with_chat("program-waited");
    for (id, from_name, class, wakes_expected) in [
        ("program-fyi", "coord-host/coord-successor", PromptClass::Fyi, false),
        ("agent-fyi", "vm-5/desk-b", PromptClass::Fyi, true),
        ("program-question", "coord-host/coord-successor", PromptClass::Question, true),
    ] {
        let blocks = [json!({"type": "text", "text": id})];
        let mut provenance = crate::prompt_provenance::named_sender(from_name, &session.id);
        provenance
            .set("fromRelay", json!({"by": "lane-gh", "machine": "vm-5", "session": "desk-b"}));
        provenance.set(crate::prompt_provenance::WAITED, json!(true));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let mut accept = |notice| tx.send(notice).unwrap();
        let given = class != PromptClass::Fyi;
        let prompt = hub.inbox_accept(
            &session,
            &blocks,
            "test",
            id,
            from_name,
            class,
            given,
            None,
            None,
            Some(&provenance),
            false,
            false,
            None,
            &mut accept,
        );
        tokio::pin!(prompt);
        tokio::select! {
            result = &mut prompt => { result.expect("delivered"); }
            ack = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv()) => {
                assert_eq!(ack.expect("bounded acceptance").expect("accepted")["promptId"], id);
            }
        }
        let meta = session.meta();
        let inbox = session.inbox();
        let item = inbox.items.iter().find(|i| i.prompt_id == id).expect("in the inbox");
        assert_eq!(wakes(&meta, item), wakes_expected, "{id}: wakes");
        if id == "program-fyi" {
            assert!(item.rides_along(), "a program's waited FYI rides along");
        }
    }
}

#[path = "inbox_cold_restart_tests.rs"]
mod cold_restart;

/// Notices refused in a row wait longer each time: 30 s, 60 s, 120 s ... up to an hour, and none
/// waits once one went in. A lane VM, 2026-11-29: a chat whose agent could not start took
/// a failed notice turn every 30 s, 1,066 in all.
#[test]
fn notices_refused_in_a_row_back_off_to_an_hour() {
    let mut inbox = Inbox::default();
    assert_eq!(admit::refused_retry_at(&inbox), 0, "nothing refused: no wait");
    inbox.refused_at = 1_000;
    let mut waits = Vec::new();
    for refusals in 1..=10 {
        inbox.refusals = refusals;
        waits.push(admit::refused_retry_at(&inbox) - 1_000);
    }
    assert_eq!(&waits[..4], &[30_000, 60_000, 120_000, 240_000]);
    assert_eq!(waits[9], admit::REFUSED_RETRY_MAX_MS, "{waits:?}");
    inbox.refusals = u32::MAX;
    assert_eq!(admit::refused_retry_at(&inbox), 1_000 + admit::REFUSED_RETRY_MAX_MS);
}

/// A notice its agent answers `unknown session` (the agent lost the chat's conversation) is not
/// answered: its messages wait again on the refused backoff. Any other error still answers them.
#[tokio::test]
async fn a_notice_the_agent_lost_its_conversation_for_waits_again() {
    for (error, lost) in [
        (RpcError::new(-32602, "unknown session 01a25234-3441"), true),
        (RpcError::internal("the agent died"), false),
    ] {
        let (hub, session) = hub_with_chat(if lost { "lost-conv" } else { "died-conv" });
        let notice = "inbox-notice-lost";
        {
            let mut inbox = session.inbox();
            let mut it = item("p1", "t", "other", PromptClass::Result, now_ms(), "please review");
            it.noticed = true;
            inbox.items.push(it);
            inbox.written.push(notice.to_owned());
        }
        assert_eq!(agent_lost_conversation(&Err(error.clone())), lost);
        hub.notice_done(&session, notice, &["p1".to_owned()], Err(error));
        let inbox = session.inbox();
        let p1 = inbox.items.iter().find(|i| i.prompt_id == "p1").expect("kept");
        assert_eq!(p1.answered.is_none(), lost, "lost: {lost}");
        assert_eq!(!p1.noticed, lost, "lost: {lost}");
        assert_eq!(inbox.refusals, u32::from(lost));
    }
}
