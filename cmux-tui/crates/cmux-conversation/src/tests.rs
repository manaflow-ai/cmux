use serde_json::json;

use super::*;

const ALICE: &str = "user_local";

/// An in-memory host: the head plus every message by seq.
struct Host {
    head: ConversationHead,
    messages: Vec<Message>,
    next_id: u64,
    now: &'static str,
}

impl Host {
    fn new() -> Self {
        Self { head: new_head(), messages: Vec::new(), next_id: 1, now: NOW }
    }

    fn find(&self, id: &str) -> Option<&Message> {
        self.messages.iter().find(|message| message.id == id)
    }

    fn run(&mut self, actor: &str, key: &str, op: Op) -> Result<Commit, Reject> {
        let new_message_id = format!("msg_{:026}", self.next_id);
        let target = op.target_message_id().and_then(|id| self.find(id));
        let reply_target = op.reply_to().and_then(|reply| self.find(&reply.message_id));
        let request = OpRequest {
            actor,
            idempotency_key: key,
            op: &op,
            now: self.now,
            new_message_id: &new_message_id,
            target,
            reply_target,
            thread_target: op.thread_root().and_then(|root| self.find(root)),
            last_message: self.messages.last(),
        };
        let commit = apply(&self.head, &request)?;
        if op.is_send() {
            self.next_id += 1;
        }
        self.head = commit.head.clone();
        if let Some(message) = &commit.message {
            match self.messages.iter_mut().find(|stored| stored.id == message.id) {
                Some(stored) => *stored = message.clone(),
                None => self.messages.push(message.clone()),
            }
        }
        Ok(commit)
    }

    fn send(&mut self, actor: &str, key: &str, body: &str) -> Message {
        let op = Op::MessageSend {
            client_msg_id: key.to_string(),
            parts: vec![text(body)],
            reply_to: None,
            answers: Vec::new(),
            answers_pending: Vec::new(),
            thread_root: None,
        };
        self.run(actor, key, op).unwrap().message.unwrap()
    }
}

#[test]
fn conversation_wire_shapes_match_the_contract() {
    let op: Op = serde_json::from_value(json!({
        "kind": "reaction.add", "message_id": "msg_1", "part_index": 0,
        "reaction": {"tapback": "love"}
    }))
    .unwrap();
    assert_eq!(
        op,
        Op::ReactionAdd {
            message_id: "msg_1".to_string(),
            part_index: 0,
            reaction: ReactionKind::Tapback(Tapback::Love),
        }
    );
    let op: Op = serde_json::from_value(json!({
        "kind": "message.send", "client_msg_id": "c1",
        "parts": [{"type": "text", "text": "hi"},
                  {"type": "work", "session": "s1", "status": "running"}]
    }))
    .unwrap();
    assert!(op.is_send());
    let change = Change::ReadCursor { participant: ALICE.to_string(), seq: 3 };
    assert_eq!(
        serde_json::to_value(change).unwrap(),
        json!({"kind": "read-cursor", "participant": ALICE, "seq": 3})
    );
    let mut host = Host::new();
    let message = host.send(ALICE, "c1", "hi");
    let value = serde_json::to_value(Change::MessageUpdated { message }).unwrap();
    assert_eq!(value["kind"], "message-updated");
    assert_eq!(value["message"]["parts"], json!([{"type": "text", "text": "hi"}]));
    assert_eq!(value["message"]["reactions"], json!([]));
    assert!(value["message"].get("edited_at").is_none());
    let codes = Reject::ALL.iter().map(|reject| reject.code()).collect::<Vec<_>>();
    for code in [
        "not_participant",
        "not_author",
        "unknown_message",
        "invalid_parts",
        "idempotency_conflict",
        "cursor_regression",
        "unknown_conversation",
    ] {
        assert!(codes.contains(&code), "{code}");
    }
}

const NOW: &str = "2026-10-01T12:00:00.000Z";

fn text(value: &str) -> Part {
    Part::Text { text: value.to_string(), runs: None }
}

fn new_head() -> ConversationHead {
    create(&CreateRequest {
        id: "conv_TEST",
        actor: ALICE,
        title: "mux",
        participants: &[human(ALICE), agent(MUX)],
        now: NOW,
    })
    .unwrap()
}

const MUX: &str = "agent_mux";

fn human(id: &str) -> Participant {
    Participant {
        id: id.to_string(),
        kind: ParticipantKind::Human,
        display_name: "Alice".to_string(),
        agent_class: None,
        acp_session: None,
        person: None,
    }
}

fn agent(id: &str) -> Participant {
    Participant {
        id: id.to_string(),
        kind: ParticipantKind::Agent,
        display_name: "mux".to_string(),
        agent_class: Some(AgentClass::Mux),
        acp_session: Some("mux".to_string()),
        person: None,
    }
}

// Widget parts. cmux ships no widgets of its own: the hardcoded ones
// 4f3b29a4073 removed stay removed (user, Nov 9: "remove widgets
// completely"). Leo, 2026-11-14: "it was about the hardcoded widgets. thats
// it. we want them to be super supported but not necessarily ship built
// versions outselevs (yet)". So an extension's widget part is accepted, and
// one naming a first-party (built-in) app is refused.

fn widget_part(app: &str) -> serde_json::Value {
    json!({
        "type": "widget", "app": app, "widget": "cmux.chat.widget/1",
        "props": {"repo": "manaflow-ai/cmux", "number": 38629},
        "fallback": "PR #38629: Model picker finds any model",
        "url": "https://github.com/manaflow-ai/cmux/pull/38629"
    })
}

fn send_parts(host: &mut Host, actor: &str, key: &str, parts: Vec<Part>) -> Result<Commit, Reject> {
    let op = Op::MessageSend {
        client_msg_id: key.to_string(),
        parts,
        reply_to: None,
        answers: Vec::new(),
        answers_pending: Vec::new(),
        thread_root: None,
    };
    host.run(actor, key, op)
}

#[test]
fn a_built_in_widget_part_is_refused() {
    for app in ["cmux/pr-card", "manaflow-ai/pr-card"] {
        let part: Part = serde_json::from_value(widget_part(app)).unwrap();
        assert!(matches!(part, Part::Widget(_)), "{app}: {part:?}");
        let mut host = Host::new();
        assert_eq!(
            send_parts(&mut host, MUX, "w1", vec![part]).unwrap_err(),
            Reject::InvalidParts,
            "{app}"
        );
    }
}

#[test]
fn an_extension_widget_part_is_accepted_round_trips_and_is_searchable() {
    let raw = widget_part("octo/pr-card");
    let part: Part = serde_json::from_value(raw.clone()).unwrap();
    let Part::Widget(widget) = &part else { panic!("not a widget part: {part:?}") };
    assert_eq!(widget.app, "octo/pr-card");
    assert_eq!(serde_json::to_value(&part).unwrap(), raw);
    let mut host = Host::new();
    let commit = send_parts(&mut host, MUX, "w1", vec![part]).unwrap();
    let message = commit.message.unwrap();
    assert!(message_text(&message).contains("Model picker finds any model"));
}

#[test]
fn a_person_cannot_send_a_widget() {
    let part: Part = serde_json::from_value(widget_part("local/pr-card")).unwrap();
    let mut host = Host::new();
    assert_eq!(send_parts(&mut host, ALICE, "w1", vec![part]).unwrap_err(), Reject::InvalidParts);
}

#[test]
fn malformed_widgets_are_refused() {
    let big = "x".repeat(MAX_WIDGET_PROPS_BYTES);
    let cases = [
        ("/props", json!(["not", "an", "object"])),
        ("/props", json!({"blob": big})),
        ("/fallback", json!("")),
        ("/fallback", json!("a\u{0007}b")),
        ("/url", json!("http://example.com/x")),
        ("/app", json!("no-slash")),
        ("/app", json!("octo/Bad Name")),
        ("/widget", json!("")),
    ];
    for (pointer, value) in cases {
        let mut raw = widget_part("octo/pr-card");
        *raw.pointer_mut(pointer).unwrap() = value;
        let part: Part = serde_json::from_value(raw).unwrap();
        let mut host = Host::new();
        assert_eq!(
            send_parts(&mut host, MUX, "w1", vec![part]).unwrap_err(),
            Reject::InvalidParts,
            "{pointer}"
        );
    }
}

/// Reference oracle matching the original per-code-point lowercasing + full-sort semantics.
fn reference_search(
    actor: &str,
    input: &SearchInput,
    sources: &[SearchSource],
) -> Result<Vec<SearchHit>, SearchReject> {
    let query = validate_search(input)?;
    let needle: Vec<String> = query.chars().map(|ch| ch.to_lowercase().collect()).collect();
    let mut hits = Vec::new();
    for source in sources {
        if source.head.participant(actor).is_none() {
            continue;
        }
        for message in &source.messages {
            if message.conversation != source.head.id || message.retracted_at.is_some() {
                continue;
            }
            let joined = message
                .parts
                .iter()
                .filter_map(|part| match part {
                    Part::Text { text, .. } => Some(text.as_str()),
                    Part::LinkPreview { title, .. } => title.as_deref(),
                    Part::Question(q) => q.items.first().map(|item| item.prompt.as_str()),
                    Part::Widget(w) => Some(w.fallback.as_str()),
                    Part::Work { .. } | Part::Attachment { .. } | Part::Unknown(_) => None,
                })
                .collect::<Vec<_>>()
                .join(" ");
            let text = joined.split_whitespace().collect::<Vec<_>>().join(" ");
            let folded: Vec<String> = text.chars().map(|ch| ch.to_lowercase().collect()).collect();
            let Some(at) = (0..folded.len()).find(|&start| {
                start + needle.len() <= folded.len()
                    && needle.iter().enumerate().all(|(o, c)| &folded[start + o] == c)
            }) else {
                continue;
            };
            let chars: Vec<char> = text.chars().collect();
            let snippet = if chars.len() <= SNIPPET_CHARS {
                text
            } else {
                let centered =
                    at as i64 - ((SNIPPET_CHARS as i64 - needle.len() as i64).div_euclid(2));
                let start = centered.clamp(0, (chars.len() - SNIPPET_CHARS) as i64) as usize;
                let end = (start + SNIPPET_CHARS).min(chars.len());
                let mut out = String::new();
                if start > 0 {
                    out.push('…');
                }
                out.extend(&chars[start..end]);
                if end < chars.len() {
                    out.push('…');
                }
                out
            };
            hits.push(SearchHit {
                conversation: source.head.id.clone(),
                title: source.head.title.clone(),
                seq: message.seq,
                message_id: message.id.clone(),
                author: message.author.clone(),
                created_at: message.created_at.clone(),
                snippet,
            });
        }
    }
    sort_hits(&mut hits);
    hits.truncate(input.limit as usize);
    Ok(hits)
}

#[test]
fn compiled_search_and_top_k_match_reference_across_unicode_and_ties() {
    let mut head_a = create(&CreateRequest {
        id: "conv_A",
        actor: ALICE,
        title: "Alpha",
        participants: &[human(ALICE)],
        now: "2026-10-02T12:00:00.000Z",
    })
    .unwrap();
    head_a.rev = 1;
    let mut head_b = create(&CreateRequest {
        id: "conv_B",
        actor: ALICE,
        title: "Beta",
        participants: &[human(ALICE)],
        now: "2026-10-02T12:00:00.000Z",
    })
    .unwrap();
    head_b.rev = 1;

    let msg = |conv: &str, id: &str, seq: u64, ts: &str, texts: &[&str]| Message {
        id: id.to_owned(),
        conversation: conv.to_owned(),
        seq,
        client_msg_id: id.to_owned(),
        author: ALICE.to_owned(),
        parts: texts.iter().map(|t| Part::Text { text: (*t).to_owned(), runs: None }).collect(),
        created_at: ts.to_owned(),
        edited_at: None,
        retracted_at: None,
        reactions: Vec::new(),
        reply_to: None,
        answers: Vec::new(),
        answers_pending: Vec::new(),
        origin: None,
        thread: None,
        thread_root: None,
    };

    let long_uni = format!("{}MATCH_HERE{}", "é".repeat(90), "🎉".repeat(90));
    let long_adv = format!("{}b", "a".repeat(200));
    let sources = vec![
        SearchSource {
            head: head_a,
            messages: vec![
                msg("conv_A", "m1", 1, "2026-10-02T12:00:00.000Z", &["Kelvin \u{212A}elvin"]),
                msg("conv_A", "m2", 2, "2026-10-02T12:00:00.000Z", &["Turkish \u{0130}stanbul"]),
                msg(
                    "conv_A",
                    "m3",
                    3,
                    "2026-10-02T12:00:00.000Z",
                    &["hello\x0bworld\t\nfoo", "bar baz"],
                ),
                msg("conv_A", "m4a", 4, "2026-10-02T12:00:00.000Z", &["tie value first"]),
                msg("conv_A", "m4b", 4, "2026-10-02T12:00:00.000Z", &["tie value second"]),
                msg("conv_A", "m5", 5, "2026-10-02T12:00:01.000Z", &[&long_uni]),
                msg("conv_A", "m6", 6, "2026-10-02T12:00:02.000Z", &["Straße and CAFÉ"]),
                msg("conv_A", "m7", 7, "2026-10-02T12:00:03.000Z", &[&long_adv]),
            ],
        },
        SearchSource {
            head: head_b,
            messages: vec![
                msg("conv_B", "mb1", 1, "2026-10-02T12:00:00.000Z", &["hello", "world"]),
                msg("conv_B", "mb2", 2, "2026-10-02T12:00:05.000Z", &["tie value newer"]),
            ],
        },
    ];

    let adv_query = format!("{}b", "a".repeat(60));
    let adv_miss = format!("{}c", "a".repeat(60));
    for &(query, limit) in &[
        ("kelvin", 10u32),
        ("\u{212A}", 10),
        ("\u{0130}stanbul", 10),
        ("istanbul", 10),
        ("hello world", 10),
        ("foo bar", 10),
        ("tie value", 1),
        ("tie value", 2),
        ("tie value", 3),
        ("match_here", 10),
        ("café", 10),
        ("straße", 10),
        (adv_query.as_str(), 10),
        (adv_miss.as_str(), 10),
    ] {
        let input = SearchInput { query: query.to_owned(), limit };
        let expected = reference_search(ALICE, &input, &sources);
        let actual = search_conversations(ALICE, &input, &sources);
        assert_eq!(actual, expected, "query={query:?} limit={limit}");
        // Also verify `search_hit` (legacy slice API) agrees with `CompiledQuery::search_hit`.
        let folded = fold_query(query);
        let compiled = CompiledQuery::new(query);
        for s in &sources {
            for m in &s.messages {
                assert_eq!(search_hit(&s.head, m, &folded), compiled.search_hit(&s.head, m));
            }
        }
    }
}

#[test]
fn swar_search_alignment_and_non_ascii_gap_oracle() {
    use std::collections::BTreeMap;
    let conv_id = "conv_swar";
    let head = ConversationHead {
        id: conv_id.to_owned(),
        title: "SWAR Oracle".to_owned(),
        participants: vec![Participant {
            id: ALICE.to_owned(),
            kind: ParticipantKind::Human,
            display_name: "Alice".to_owned(),
            agent_class: None,
            acp_session: None,
            person: None,
        }],
        last_seq: 1,
        rev: 1,
        created_at: "2026-12-01T00:00:00.000Z".to_owned(),
        updated_at: "2026-12-01T00:00:00.000Z".to_owned(),
        read_cursors: BTreeMap::new(),
        agent_text_streak: 0,
        last_agent_text_at: None,
        thread_agent_streaks: BTreeMap::new(),
    };
    let make_msg = |seq: u64, text: String| Message {
        id: format!("ms_{seq}"),
        conversation: conv_id.to_owned(),
        seq,
        client_msg_id: format!("cs_{seq}"),
        author: ALICE.to_owned(),
        parts: vec![Part::Text { text, runs: None }],
        reply_to: None,
        answers: Vec::new(),
        answers_pending: Vec::new(),
        thread_root: None,
        thread: None,
        created_at: format!("2026-12-01T00:00:{:02}.000Z", seq % 60),
        edited_at: None,
        retracted_at: None,
        reactions: Vec::new(),
        origin: None,
    };

    let mut messages = Vec::new();
    let mut seq = 1u64;
    // Test every alignment 0..24 across 8-byte SWAR chunk boundaries for single-byte,
    // short, medium, and long needles, plus mixed case and punctuation.
    for pad in 0..24usize {
        let prefix = "x".repeat(pad);
        messages.push(make_msg(seq, format!("{prefix}Z")));
        seq += 1;
        messages.push(make_msg(seq, format!("{prefix}Ab-Cd_Ef1234567890 tail")));
        seq += 1;
        // Middle gap where needle.len() > search_len and Kelvin sign U+212A sits in the gap!
        messages.push(make_msg(seq, format!("{prefix}0123456\u{212A}89abcdef0123456789")));
        seq += 1;
        // Whitespace collapsing vs already-collapsed ASCII.
        messages.push(make_msg(seq, format!("  {prefix}   hello\t\nworld  ")));
        seq += 1;
    }
    let sources = vec![SearchSource { head, messages }];
    for query in [
        "z",
        "ab",
        "ab-cd_ef1234567890",
        "0123456k89abcdef0123456789",
        "hello world",
        "missing-needle-longer-than-chunk",
        "x",
    ] {
        let input = SearchInput { query: query.to_owned(), limit: 50 };
        let expected = reference_search(ALICE, &input, &sources);
        let actual = search_conversations(ALICE, &input, &sources);
        assert_eq!(actual, expected, "swar oracle mismatch for query={query:?}");
    }
}
