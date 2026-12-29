use super::{ID_KEYS, chat, rename_ids, string_end};
use crate::inputs::{ChatRecord, PtyChunk, printable_words};
use crate::link::Link;
use cmux_fault::Rng;
use serde::Serialize;
use serde_json::value::RawValue;

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

/// Reference 18-pass implementation of `rename_ids` for differential parity checks.
fn ref_rename_ids(msg: &str, suffix: &str) -> String {
    let mut out = msg.to_owned();
    for key in ID_KEYS {
        let needle = format!("\"{key}\":\"");
        if !out.contains(&needle) {
            continue;
        }
        let mut next = String::with_capacity(out.len() + 64);
        let mut rest = out.as_str();
        while let Some(found) = rest.find(&needle) {
            let (head, tail) = rest.split_at(found + needle.len());
            next.push_str(head);
            let (value, after) = tail.split_at(string_end(tail));
            let dot = if *key == "segment" { value.rfind('.') } else { None };
            match dot.map(|dot| value.split_at(dot)) {
                Some((stem, last)) => {
                    next.push_str(stem);
                    next.push_str(suffix);
                    next.push_str(last);
                }
                None => {
                    next.push_str(value);
                    next.push_str(suffix);
                }
            }
            rest = after;
        }
        next.push_str(rest);
        out = next;
    }
    out
}

/// Reference `printable_words` for differential parity checks.
fn ref_printable_words(chunks: &[PtyChunk]) -> Vec<String> {
    let mut text = String::new();
    for chunk in chunks {
        let decoded = String::from_utf8_lossy(&chunk.bytes);
        let mut iter = decoded.chars().peekable();
        while let Some(c) = iter.next() {
            match c {
                '\u{1b}' => match iter.next() {
                    Some('[') => {
                        let mut last = ' ';
                        for c in iter.by_ref() {
                            last = c;
                            if ('@'..='~').contains(&c) {
                                break;
                            }
                        }
                        if matches!(last, 'G' | 'C' | 'D' | 'A' | 'B' | 'H') {
                            text.push(' ');
                        }
                    }
                    Some(']') => {
                        while let Some(c) = iter.next() {
                            if c == '\u{7}' || (c == '\u{1b}' && iter.next_if_eq(&'\\').is_some()) {
                                break;
                            }
                        }
                    }
                    _ => {}
                },
                c if c.is_control() => text.push(' '),
                c => text.push(c),
            }
        }
        text.push(' ');
    }
    let mut seen = std::collections::BTreeSet::new();
    let mut words = Vec::new();
    for word in text.split_whitespace() {
        let useful = (2..=24).contains(&word.chars().count())
            && word.chars().any(char::is_alphabetic)
            && !word.contains('\u{fffd}');
        if useful && seen.insert(word) {
            words.push(word.to_owned());
        }
    }
    words
}

#[test]
fn ids_get_the_suffix_and_nothing_else_moves() {
    let msg = r#"{"a":"id","toolCallId":"toolu_1","text":"say \"id\":\"x\"","_meta":{"segment":"turn.4"},"id":7}"#;
    assert_eq!(
        rename_ids(msg, "-d2"),
        r#"{"a":"id","toolCallId":"toolu_1-d2","text":"say \"id\":\"x\"","_meta":{"segment":"turn-d2.4"},"id":7}"#
    );
}

#[test]
fn rename_ids_differential_parity_all_keys_and_edge_cases() {
    let mut cases: Vec<String> = vec![
        String::new(),
        "{}".into(),
        r#"{"plain":"no-id-here","sessionId":"keep","session_id":"keep2"}"#.into(),
        r#"{"id":"","segment":"nodot","nested":{"segment":"a.b.12"}}"#.into(),
        r#"{"id":"esc\"quote","uuid":"u1","id":"dup"}"#.into(),
        r#"{"text":"literal \"toolCallId\":\"nope\"","subagentSessionId":"sub_9","origin":"mac"}"#
            .into(),
        r#"{"a":"日本語","parent_task_id":"pt_1","request_id":"req_2","bgTaskId":"bg_3"}"#.into(),
        r#"{"not_an_id":"x","id":123,"toolUseId":"tu_1"}"#.into(),
    ];
    for key in ID_KEYS {
        cases.push(format!(r#"{{"{key}":"val_1","other":"{key}","{key}":"val.2"}}"#));
    }
    let mut hash_opt = 0u64;
    let mut hash_ref = 0u64;
    for msg in &cases {
        for suffix in ["-d1", "-d42", ""] {
            let got = rename_ids(msg, suffix);
            let want = ref_rename_ids(msg, suffix);
            assert_eq!(got, want, "mismatch on msg={msg:?} suffix={suffix:?}");
            hash_opt ^= fnv1a(got.as_bytes());
            hash_ref ^= fnv1a(want.as_bytes());
        }
    }
    assert_eq!(hash_opt, hash_ref);
}

#[test]
fn chat_differential_parity_with_serde_line() {
    #[derive(Serialize)]
    struct RefLine<'a> {
        #[serde(rename = "sessionId")]
        session_id: &'a str,
        seq: u64,
        at: u64,
        dir: &'a str,
        kind: &'a str,
        msg: &'a RawValue,
    }

    let recorded = vec![
        ChatRecord {
            session_id: "sess\"1\\a".into(),
            at: 100,
            dir: "in".into(),
            kind: "event".into(),
            msg: r#"  {"id":"m1","toolCallId":"t1","segment":"turn.0"}  "#.into(),
        },
        ChatRecord {
            session_id: "sess2".into(),
            at: 250,
            dir: "out".into(),
            kind: "delta".into(),
            msg: r#"{"text":"hello world","count":42}"#.into(),
        },
        ChatRecord {
            session_id: "sess3".into(),
            at: 260,
            dir: "in".into(),
            kind: "done".into(),
            msg: r#"{"subagentSessionId":"s1","uuid":"u9","parent_task_id":"p1"}"#.into(),
        },
    ];
    let profile = cmux_fault::shaper::ProfileFile::builtin().get("lte").cloned();
    let mut link_opt = Link::new(profile.clone(), Rng::new(77));
    let mut link_ref = Link::new(profile, Rng::new(77));
    let got = chat(&recorded, 14, 40, &mut link_opt).unwrap();

    // Reference generation
    let gaps = super::scaled_gaps(&recorded, 40);
    let mut want = Vec::new();
    let mut sent_us = 0u64;
    for seq in 1..=14u64 {
        let index = ((seq - 1) % recorded.len() as u64) as usize;
        let replay = (seq - 1) / recorded.len() as u64;
        let rec = &recorded[index];
        let msg = if replay == 0 {
            rec.msg.clone()
        } else {
            ref_rename_ids(&rec.msg, &format!("-d{replay}"))
        };
        let raw = RawValue::from_string(msg).unwrap();
        let mut line = RefLine {
            session_id: &rec.session_id,
            seq,
            at: sent_us / 1000,
            dir: &rec.dir,
            kind: &rec.kind,
            msg: &raw,
        };
        let bytes = serde_json::to_string(&line).unwrap().len() + 1;
        line.at = link_ref.deliver(sent_us, bytes) / 1000;
        want.push(serde_json::to_string(&line).unwrap());
        sent_us += gaps[index];
    }
    assert_eq!(got, want);
}

#[test]
fn printable_words_differential_parity() {
    let chunks = vec![
        PtyChunk {
            t_ms: 0,
            bytes: b"\x1b[38;5;231mhello\x1b[0mworld \x1b[12Gsplit\x1b[2Cwords".to_vec(),
        },
        PtyChunk {
            t_ms: 10,
            bytes: b"\x1b]0;title\x07ok_word \x1b]2;st\x1b\\after_st 12345 x".to_vec(),
        },
        PtyChunk {
            t_ms: 20,
            bytes: vec![
                b'b', b'a', b'd', 0xff, b'w', b'o', b'r', b'd', b' ', b'g', b'o', b'o', b'd',
            ],
        },
        PtyChunk {
            t_ms: 30,
            bytes: "日本語単語 αβγ hello\x08back\ttab\x1bXesc".as_bytes().to_vec(),
        },
    ];
    assert_eq!(printable_words(&chunks), ref_printable_words(&chunks));
}
