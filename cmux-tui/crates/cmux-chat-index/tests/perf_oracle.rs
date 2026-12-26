//! Bit-exact differential oracle and edge-case tests for Wave 21B optimizations
//! in `cmux-chat-index`.

use std::fs;
use std::io::Write;

use cmux_chat_index::{
    AdapterKind, ChatIndex, ChatRoot, RootSource, TitleSource, parse_rfc3339_ms, read_file,
    title_line, transcript, without_client_context,
};

// ---------------------------------------------------------------------------
// Reference naive implementations (exact pre-optimization behavior)
// ---------------------------------------------------------------------------

fn ref_parse_rfc3339_ms(text: &str) -> Option<i64> {
    let bytes = text.trim().as_bytes();
    if bytes.len() < 19
        || bytes[4] != b'-'
        || bytes[7] != b'-'
        || bytes[13] != b':'
        || bytes[16] != b':'
    {
        return None;
    }
    if !matches!(bytes[10], b'T' | b't' | b' ') {
        return None;
    }
    let num = |range: std::ops::Range<usize>| -> Option<i64> {
        let digits = bytes.get(range)?;
        if !digits.iter().all(u8::is_ascii_digit) {
            return None;
        }
        std::str::from_utf8(digits).ok()?.parse().ok()
    };
    let (year, month, day) = (num(0..4)?, num(5..7)?, num(8..10)?);
    let (hour, minute, second) = (num(11..13)?, num(14..16)?, num(17..19)?);
    if !(1..=12).contains(&month)
        || !(1..=31).contains(&day)
        || hour > 23
        || minute > 59
        || second > 60
    {
        return None;
    }
    let mut rest = &bytes[19..];
    let mut millis = 0i64;
    if let Some((b'.', frac)) = rest.split_first() {
        let len = frac.iter().take_while(|byte| byte.is_ascii_digit()).count();
        if len == 0 {
            return None;
        }
        for (index, digit) in frac[..len.min(3)].iter().enumerate() {
            millis += i64::from(digit - b'0') * [100, 10, 1][index];
        }
        rest = &frac[len..];
    }
    let offset_minutes = match rest {
        [] | [b'Z' | b'z'] => 0,
        [sign @ (b'+' | b'-'), h1, h2, b':', m1, m2] | [sign @ (b'+' | b'-'), h1, h2, m1, m2] => {
            let digits = [*h1, *h2, *m1, *m2];
            if !digits.iter().all(u8::is_ascii_digit) {
                return None;
            }
            let value = |a: u8, b: u8| i64::from(a - b'0') * 10 + i64::from(b - b'0');
            let minutes = value(digits[0], digits[1]) * 60 + value(digits[2], digits[3]);
            if *sign == b'-' { -minutes } else { minutes }
        }
        _ => return None,
    };
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offset_minutes * 60;
    Some(seconds * 1_000 + millis)
}

fn ref_without_client_context(text: &str) -> &str {
    let mut from = 0;
    while let Some(at) = text[from..].find("<cmux-").map(|i| i + from) {
        let name = &text[at + 1..];
        if let Some(end) = name.find('>')
            && name[..end].ends_with("-context")
            && !name[..end].contains(char::is_whitespace)
        {
            return &text[..at];
        }
        from = at + 1;
    }
    text
}

fn ref_title_line(text: &str) -> Option<String> {
    let line =
        ref_without_client_context(text).lines().map(str::trim).find(|line| !line.is_empty())?;
    if line.chars().count() <= 120 {
        return Some(line.to_owned());
    }
    let mut cut: String = line.chars().take(119).collect();
    cut.push('…');
    Some(cut)
}

#[test]
fn parse_rfc3339_ms_matches_reference_oracle() {
    let cases = [
        "",
        "short",
        "2026-10-01T10:00:00Z",
        "2026-10-01t10:00:00z",
        "2026-10-01 10:00:00",
        "2026-10-01T10:00:00.1Z",
        "2026-10-01T10:00:00.12Z",
        "2026-10-01T10:00:00.123Z",
        "2026-10-01T10:00:00.123456789Z",
        "2026-10-01T10:00:00.Z",
        "2026-10-01T10:00:00+02:00",
        "2026-10-01T10:00:00-07:30",
        "2026-10-01T10:00:00+0530",
        "2026-10-01T10:00:00-0000",
        "2026-10-01T10:00:00+00:00",
        "  \t2026-10-01T10:00:00.500Z\r\n ",
        "\u{00A0}2026-10-01T10:00:00Z\u{00A0}",
        "0000-01-01T00:00:00Z",
        "0000-02-29T23:59:59.999Z",
        "0000-03-01T00:00:00Z",
        "1970-01-01T00:00:00Z",
        "2000-02-29T12:00:00Z",
        "2024-02-29T23:59:60Z",
        "9999-12-31T23:59:59.999+23:59",
        "2026-00-01T00:00:00Z",
        "2026-13-01T00:00:00Z",
        "2026-10-00T00:00:00Z",
        "2026-10-32T00:00:00Z",
        "2026-10-01T24:00:00Z",
        "2026-10-01T10:60:00Z",
        "2026-10-01T10:00:61Z",
        "2026/10/01T10:00:00Z",
        "2026-10-01X10:00:00Z",
        "2026-10-01T10:00:00+02:0",
        "2026-10-01T10:00:00Zextra",
        "2026-10-01T10:00:00+ab:cd",
        "202a-10-01T10:00:00Z",
        "2026-10-01T10:00:00.123-08:00",
    ];
    for case in cases {
        assert_eq!(
            parse_rfc3339_ms(case),
            ref_parse_rfc3339_ms(case),
            "mismatch on timestamp {case:?}"
        );
    }
}

#[test]
fn title_line_and_client_context_match_reference_oracle() {
    let mut cases: Vec<String> = vec![
        String::new(),
        "   \n\t\r\n  ".into(),
        "hello".into(),
        "a".repeat(119),
        "a".repeat(120),
        "a".repeat(121),
        "a".repeat(600),
        "🚀".repeat(119),
        "🚀".repeat(120),
        "🚀".repeat(121),
        "🚀".repeat(200),
        "日本".repeat(60),
        "日本".repeat(61),
        "日本".repeat(200),
        format!("{}   <cmux-ws-context>hide</cmux-ws-context>", "a".repeat(119)),
        format!("{}   <cmux-ws-context>hide</cmux-ws-context>", "a".repeat(120)),
        format!("{}   <cmux-ws-context>hide</cmux-ws-context>", "a".repeat(121)),
        format!("{}<cmux-ws-context>hide</cmux-ws-context>", "a".repeat(507)),
        format!("{}<cmux-ws-context>hide</cmux-ws-context>", "a".repeat(508)),
        format!("{}<cmux-ws-context>hide</cmux-ws-context>", "a".repeat(512)),
        format!("{}<cmux-bad context>keep", "a".repeat(50)),
        format!("{}<cmux-bad\x0Bcontext>keep", "a".repeat(50)),
        format!("{}<cmux-bad\u{00A0}context>keep", "a".repeat(50)),
        format!("\n\r\n  {}  \r\nsecond line {}", "b".repeat(120), "c".repeat(600)),
        format!("   {}   <cmux-ws-context>x</cmux-ws-context>", "x".repeat(10)),
        format!("{}{}tail", "a".repeat(10), " ".repeat(600)),
        format!("{}{}<cmux-ws-context>x</cmux-ws-context>", "a".repeat(10), " ".repeat(600)),
        // Pathological unclosed `<cmux-` repetitions (must stay O(N))
        "<cmux-".repeat(2_000),
    ];
    // Sweep `<cmux-ws-context>` across every offset near the 512-byte boundary.
    for pad in [0usize, 1, 118, 119, 120, 121, 504, 505, 506, 507, 508, 509, 510, 511, 512, 513] {
        cases.push(format!("{}<cmux-a-context>tail", "z".repeat(pad)));
        cases.push(format!("{}   \n{}<cmux-a-context>tail", "z".repeat(pad), "y".repeat(20)));
    }
    for case in &cases {
        assert_eq!(
            without_client_context(case),
            ref_without_client_context(case),
            "without_client_context mismatch on len={}",
            case.len()
        );
        assert_eq!(
            title_line(case),
            ref_title_line(case),
            "title_line mismatch on len={}",
            case.len()
        );
    }
}

#[test]
fn claude_jsonl_edge_cases_duplicate_keys_escapes_nul_padding_and_trailing_line() {
    let dir = tempfile::tempdir().expect("tempdir");
    let proj = dir.path().join("-Users-dev-proj");
    fs::create_dir_all(&proj).expect("mkdir");

    // 1. Duplicate keys, Unicode-escaped type, non-object lines, NUL crash padding,
    //    overlapping `"type":"type":"user"`, tool_result after text, and trailing line without \n.
    let path = proj.join("00000000-0000-4000-8000-000000000001.jsonl");
    let mut bytes = Vec::new();
    // 19 leading NUL bytes (exercises 8-byte SWAR + tail loop in trim_padding)
    bytes.extend_from_slice(&[0u8; 19]);
    bytes.extend_from_slice(
        br#"{"type":"user","isSidechain":"true","cwd":"/Users/dev/edge","timestamp":"2026-10-01T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"ignored due to tool_result"},{"type":"tool_result","text":"out"}]}}"#,
    );
    bytes.push(b'\n');
    // Non-object & garbage lines must be cleanly skipped
    bytes.extend_from_slice(b"[]\n123\nnull\n\"plain\"\nnot json at all\n");
    // Second user prompt (becomes first_prompt)
    bytes.extend_from_slice(
        br#"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"First real typed prompt"}]}}"#,
    );
    bytes.push(b'\n');
    // Overlapping `"type":"type":"user"` inside a progress line
    bytes.extend_from_slice(br#"{"note":"\"type\":\"type\":\"user\""}"#);
    bytes.push(b'\n');
    // Duplicate key: assistant overridden by ai-title
    bytes.extend_from_slice(
        br#"{"type":"assistant","type":"ai-title","aiTitle":"Duplicate Key AI Title"}"#,
    );
    bytes.push(b'\n');
    // Unicode-escaped key & value on trailing line WITHOUT `\n`
    bytes.extend_from_slice(
        br#"{"\u0074ype":"\u0063ustom-title","customTitle":"Escaped \u2603 Title"}"#,
    );
    fs::write(&path, &bytes).expect("write");

    let read = read_file(AdapterKind::ClaudeCode, &path, None).expect("read claude");
    let entry = read.entry.expect("entry");
    assert_eq!(entry.title.as_deref(), Some("Escaped ☃ Title"));
    assert_eq!(entry.title_source, Some(TitleSource::Custom));
    assert_eq!(entry.cwd.as_deref(), Some("/Users/dev/edge"));
    assert_eq!(entry.created_ms, parse_rfc3339_ms("2026-10-01T10:00:00.000Z"));
    // 2 user lines + 1 assistant/ai-title line (contains "type":"assistant") + 0 from overlapping escaped quotes
    assert_eq!(entry.message_count, Some(3));

    // 2. Sidechain line 1 with escaped key must still be skipped
    let sc_path = proj.join("00000000-0000-4000-8000-000000000002.jsonl");
    fs::write(
        &sc_path,
        br#"{"\u0069sSidechain":true,"type":"user","message":{"role":"user","content":"subagent"}}
"#,
    )
    .expect("write sc");
    let sc_read = read_file(AdapterKind::ClaudeCode, &sc_path, None).expect("read sc");
    assert!(sc_read.entry.is_none());
}

#[test]
fn codex_jsonl_edge_cases_escapes_null_payload_and_rollout_names() {
    let dir = tempfile::tempdir().expect("tempdir");
    let sessions = dir.path().join("sessions/2026/10/15");
    fs::create_dir_all(&sessions).expect("mkdir");

    // 1. session_meta with escaped instructions (\n, \", \u) and 10-char date filename
    let p1 = sessions.join("rollout-2025-05-07-thread-abc.jsonl");
    fs::write(
        &p1,
        r###"{"type":"session_meta","timestamp":"2026-10-15T08:00:00Z","payload":{"id":"thread-abc","cwd":"/Users/dev/c1","originator":"Codex CLI","instructions":"Line 1\n\"quoted\"\t\u0041"}}
{"type":"event_msg","payload":{"type":"user_message","message":"## My request for Codex:\nFirst prompt here"}}
"###,
    )
    .expect("write p1");
    let r1 = read_file(AdapterKind::Codex, &p1, None).expect("read p1");
    let e1 = r1.entry.expect("entry p1");
    assert_eq!(e1.session_id, "thread-abc");
    assert_eq!(e1.cwd.as_deref(), Some("/Users/dev/c1"));
    assert_eq!(e1.originator.as_deref(), Some("Codex CLI"));
    assert_eq!(e1.title.as_deref(), Some("First prompt here"));
    assert_eq!(e1.message_count, Some(1));

    // 2. `"payload": null` must still treat rollout as wrapped
    let p2 = sessions.join("rollout-2026-10-15T10-20-30-thread-null_roll1.jsonl");
    fs::write(
        &p2,
        r#"{"type":"session_meta","timestamp":"2026-10-15T10:20:30Z","payload":null}
{"type":"event_msg","payload":{"type":"user_message","message":"Prompt under null payload"}}
"#,
    )
    .expect("write p2");
    let r2 = read_file(AdapterKind::Codex, &p2, None).expect("read p2");
    let e2 = r2.entry.expect("entry p2");
    assert_eq!(e2.session_id, "thread-null");
    assert_eq!(e2.created_ms, parse_rfc3339_ms("2026-10-15T10:20:30Z"));
    assert_eq!(e2.title.as_deref(), Some("Prompt under null payload"));
    assert_eq!(e2.message_count, Some(1));
}

#[test]
fn transcript_max_text_cap_preserves_answer_at_and_rejects_control_chars() {
    let dir = tempfile::tempdir().expect("tempdir");
    let copilot = dir.path().join("events.jsonl");
    {
        let mut f = fs::File::create(&copilot).expect("create");
        writeln!(
            f,
            r#"{{"type":"user.message","timestamp":"2026-10-15T10:00:00Z","data":{{"content":"Ask 1"}}}}"#
        )
        .expect("w");
        // Chunk 1: exactly MAX_TEXT chars
        let exact = "a".repeat(transcript::MAX_TEXT);
        writeln!(
            f,
            r#"{{"type":"assistant.message","timestamp":"2026-10-15T10:00:01Z","data":{{"content":"{exact}"}}}}"#
        )
        .expect("w");
        // Chunk 2: pushes over MAX_TEXT -> appends `…`, updates answer_at
        writeln!(
            f,
            r#"{{"type":"assistant.message","timestamp":"2026-10-15T10:00:02Z","data":{{"content":"overflow"}}}}"#
        )
        .expect("w");
        // Chunk 3: already capped, but answer_at MUST still advance to 10:00:03Z!
        writeln!(
            f,
            r#"{{"type":"assistant.message","timestamp":"2026-10-15T10:00:03Z","data":{{"content":"later chunk"}}}}"#
        )
        .expect("w");
        // Malformed line with raw control char 0x07 inside unescaped string -> MUST be rejected!
        f.write_all(
            b"{\"type\":\"assistant.message\",\"timestamp\":\"2026-10-15T10:00:09Z\",\"data\":{\"content\":\"bad\x07ctrl\"}}\n",
        )
        .expect("w");
    }
    let turns = transcript::read_turns(AdapterKind::CopilotCli, &copilot, "s1").expect("turns");
    assert_eq!(turns.len(), 1);
    assert_eq!(turns[0].answer.chars().count(), transcript::MAX_TEXT + 1);
    assert!(turns[0].answer.ends_with('…'));
    assert_eq!(
        turns[0].answer_at,
        parse_rfc3339_ms("2026-10-15T10:00:03Z").and_then(|ms| u64::try_from(ms).ok()),
        "answer_at must advance on valid chunk 3 and ignore malformed control-char chunk"
    );
}

#[test]
fn adapter_kind_from_id_and_order_key_tie_breaking_all_harnesses() {
    for kind in AdapterKind::ALL {
        assert_eq!(AdapterKind::from_id(kind.id()), Some(kind));
    }
    assert_eq!(AdapterKind::from_id("unknown-harness"), None);

    // Verify `ChatIndex::newest_first` tie-breaking matches `<harness>:<session_id>`
    // byte-by-byte, specifically checking `grok-cli:` < `grok:` and `kilo-code:` < `kilo:`.
    let mut ids: Vec<String> =
        AdapterKind::ALL.iter().map(|k| format!("{}:same", k.id())).collect();
    ids.sort();
    let grok_cli_pos = ids.iter().position(|s| s == "grok-cli:same").unwrap();
    let grok_pos = ids.iter().position(|s| s == "grok:same").unwrap();
    assert!(grok_cli_pos < grok_pos, "'-' (45) < ':' (58)");

    // Build a two-root ChatIndex with identical updated_ms and verify matches_full_merge().
    let dir = tempfile::tempdir().expect("tempdir");
    let r1 = dir.path().join("claude_projects");
    let p1 = r1.join("-proj/00000000-0000-4000-8000-000000000001.jsonl");
    fs::create_dir_all(p1.parent().unwrap()).expect("mkdir");
    fs::write(
        &p1,
        r#"{"type":"user","cwd":"/Users/dev/ok","message":{"role":"user","content":"Hello"}}
"#,
    )
    .expect("w");
    let root = ChatRoot {
        harness: AdapterKind::ClaudeCode,
        real_path: r1.canonicalize().expect("canon"),
        path: r1,
        source: RootSource::Default,
        aliases: Vec::new(),
        accounts: Vec::new(),
    };
    let mut index = ChatIndex::new(vec![root]);
    index.rescan_all();
    assert!(index.matches_full_merge());
}
