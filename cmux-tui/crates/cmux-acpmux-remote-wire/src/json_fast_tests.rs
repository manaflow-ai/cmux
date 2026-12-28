#![cfg(test)]

use super::*;
use crate::json_emit::{
    serialize_effects_json, serialize_single_notify_ffi_json, serialize_step_json,
};
use crate::wire::{Effect, Step};
use serde_json::json;

fn fnv1a_update(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn ref_is_structured(raw: &str) -> bool {
    serde_json::from_str::<Value>(raw).ok().is_some_and(|v| v.is_object() || v.is_array())
}

fn ref_with_more(raw: &str) -> String {
    let Some(Value::Object(mut object)) =
        serde_json::from_str::<Value>(raw).ok().filter(|v| v.is_object() || v.is_array())
    else {
        return raw.to_owned();
    };
    if object.contains_key("more") {
        return raw.to_owned();
    }
    let more = object.get("hasMore").cloned().unwrap_or(json!(false));
    object.insert("more".to_owned(), more);
    Value::Object(object).to_string()
}

#[test]
fn is_structured_matches_serde_json_edge_cases_and_depths() {
    let cases = [
        "",
        "   ",
        "null",
        "true",
        "false",
        "0",
        "42",
        "\"hello\"",
        "{}",
        "[]",
        " { \t\r\n } ",
        " [ 1 , 2 , 3 ] ",
        r#"{"a":1,"b":[true,false,null,-0,0,123,1.5,1e10,1E-5,-3.14e+2]}"#,
        r#"{"s":"plain long string without any escapes at all 0123456789abcdef 0123456789abcdef"}"#,
        r#"{"esc":"\"\\\/\b\f\n\r\t\u0000\u001f\u00e9\uD83D\uDE00"}"#,
        r#"{"bad_surrogate_hi":"\uD800"}"#,
        r#"{"bad_surrogate_lo":"\uDC00"}"#,
        r#"{"bad_surrogate_pair":"\uD800\u0041"}"#,
        r#"{"bad_surrogate_rev":"\uDC00\uD800"}"#,
        r#"{"bad_esc":"\x20"}"#,
        r#"{"bad_hex":"\u123G"}"#,
        "{\"ctrl\":\"\x01\"}",
        "{\"ctrl\":\"\n\"}",
        "{\"ctrl\":\"\t\"}",
        r#"{"lead_zero":01}"#,
        r#"{"neg_lead_zero":-01}"#,
        r#"{"dot":1.}"#,
        r#"{"dot2":.1}"#,
        r#"{"plus":+1}"#,
        r#"{"exp":1e}"#,
        r#"{"exp2":1e+}"#,
        r#"{"big_ok":1e308}"#,
        r#"{"big_ok2":1.7976931348623157e308}"#,
        r#"{"big_overflow":1e309}"#,
        r#"{"big_overflow2":1.7976931348623159e308}"#,
        r#"{"trail_comma":1,}"#,
        r#"[1,2,]"#,
        r#"{"a":1} extra"#,
        r#"{"a":1"#,
        r#"[1,2"#,
        r#"{1:2}"#,
        "{\x0b\"a\":1}",
        "{\x0c\"a\":1}",
        "{\u{00a0}\"a\":1}",
        r#"{"u64max":18446744073709551615,"huge":99999999999999999999999999}"#,
    ];

    for c in cases {
        assert_eq!(is_structured_json(c), ref_is_structured(c), "mismatch for case: {c:?}");
    }

    for offset in 0..=40usize {
        for special in [r#"\""#, r#"\\"#, r#"\n"#, "\x01"] {
            let s = format!(r#"{{"k":"{}{}{}"}}"#, "a".repeat(offset), special, "b".repeat(40));
            assert_eq!(
                is_structured_json(&s),
                ref_is_structured(&s),
                "swar offset={offset} special={special:?}"
            );
        }
    }

    for digits in [299usize, 300, 308, 309, 315] {
        let s = format!(r#"{{"n":1{}}}"#, "0".repeat(digits));
        assert_eq!(is_structured_json(&s), ref_is_structured(&s), "digits={digits}");
    }
    let exp_combo = format!(r#"{{"n":1{}e99}}"#, "0".repeat(215));
    assert_eq!(is_structured_json(&exp_combo), ref_is_structured(&exp_combo));

    for depth in 1..=135usize {
        let arr = format!("{}{}", "[".repeat(depth), "]".repeat(depth));
        assert_eq!(is_structured_json(&arr), ref_is_structured(&arr), "array depth={depth}");
        let obj = format!("{}{}", r#"{"a":"#.repeat(depth), "}".repeat(depth));
        assert_eq!(is_structured_json(&obj), ref_is_structured(&obj), "object depth={depth}");
    }
}

#[test]
fn is_structured_fuzz_fnv_parity() {
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    let mut next = || {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        state
    };
    let alphabet: &[u8] = b"{}[]:,\"'0123456789abcdef\\ntrfu.-+ \t\r\n\x00\x01\x1f";
    let mut h_ref = 0xcbf2_9ce4_8422_2325u64;
    let mut h_fast = 0xcbf2_9ce4_8422_2325u64;

    for idx in 0..2000u32 {
        let s = if idx % 3 == 0 {
            let n_fields = (next() % 6) as usize;
            let mut out = String::from("{");
            for f in 0..n_fields {
                if f > 0 {
                    out.push(',');
                }
                let klen = (next() % 18) as usize;
                out.push('"');
                for _ in 0..klen {
                    let ch = b'a' + (next() % 26) as u8;
                    out.push(char::from(ch));
                }
                out.push_str("\":");
                match next() % 6 {
                    0 => out.push_str("true"),
                    1 => out.push_str("false"),
                    2 => out.push_str("null"),
                    3 => out.push_str(&((next() as i64) % 100_000).to_string()),
                    4 => {
                        out.push('"');
                        let slen = (next() % 80) as usize;
                        for _ in 0..slen {
                            match next() % 10 {
                                0 => out.push_str("\\n"),
                                1 => out.push_str("\\\""),
                                2 => out.push_str("\\u0041"),
                                _ => out.push(char::from(b'a' + (next() % 26) as u8)),
                            }
                        }
                        out.push('"');
                    }
                    _ => out.push_str("[1,{\"x\":\"y\"}]"),
                }
            }
            out.push('}');
            if idx % 6 == 0 && out.len() > 2 {
                let cut = (next() as usize) % out.len();
                if let Some(prefix) = out.get(..cut) { format!("{prefix}!") } else { out }
            } else {
                out
            }
        } else {
            let len = (next() % 48) as usize;
            let mut buf = Vec::with_capacity(len);
            for _ in 0..len {
                let b = *alphabet.get((next() as usize) % alphabet.len()).unwrap_or(&b'{');
                buf.push(b);
            }
            String::from_utf8(buf).unwrap_or_default()
        };

        let r = ref_is_structured(&s);
        let f = is_structured_json(&s);
        assert_eq!(f, r, "fuzz mismatch on idx={idx}: {s:?}");
        h_ref = fnv1a_update(h_ref, &[u8::from(r)]);
        h_fast = fnv1a_update(h_fast, &[u8::from(f)]);
    }
    assert_eq!(h_fast, h_ref);
}

#[test]
fn with_more_fast_matches_reference() {
    let cases = [
        "{}",
        " { } ",
        r#"{"hasMore":true}"#,
        r#"{"hasMore":false}"#,
        r#"{"hasMore":null}"#,
        r#"{"hasMore":[1, 2]}"#,
        r#"{"events":[{"seq":1},{"seq":2}],"hasMore":true}"#,
        r#"{"events":[],"more":false,"hasMore":true}"#,
        r#"{"hasMore":true,"hasMore":false}"#,
        r#"{"\u006dore":true,"hasMore":false}"#,
        r#"{"has\u004dore":true}"#,
        r#"[1,2,3]"#,
        r#"not json"#,
        r#"{"broken":1"#,
        r#"123"#,
    ];
    for c in cases {
        let expected = ref_with_more(c);
        let actual = with_more_fast(c);
        match (serde_json::from_str::<Value>(&expected), serde_json::from_str::<Value>(&actual)) {
            (Ok(ev), Ok(av)) => assert_eq!(av, ev, "semantic JSON mismatch for {c:?}"),
            _ => assert_eq!(actual, expected, "raw fallback mismatch for {c:?}"),
        }
    }
}

#[test]
fn chat_names_from_raw_matches_chat_names() {
    let multi = "😀".repeat(4098);
    let samples = [
        json!({"sessionId":"r1","title":multi,"icon":"HUGE_ICON_BYTES","indicator":"working","unread":true,"formerNames":["a","b","c","d","e","f","g","h","i","j"]}),
        json!({"sessionId":"r2","indicator":"0123456789abcdefX","unread":"yes","formerNames":[1,"ok",null,"ok2"]}),
        json!({"title":"hi\n\"there\"\\u","formerNames":[]}),
        json!({}),
    ];
    for sample in samples {
        let raw = sample.to_string();
        let obj = sample.as_object();
        assert!(obj.is_some());
        if let Some(obj) = obj {
            let expected = crate::wire::chat_names(obj);
            let res = chat_names_from_raw(&raw, None);
            assert!(res.is_some());
            if let Some((actual, uncapped)) = res {
                assert_eq!(actual, expected);
                assert_eq!(uncapped.as_deref(), obj.get("sessionId").and_then(Value::as_str));
            }

            let mut overridden = obj.clone();
            overridden.insert("sessionId".to_owned(), json!("override-id"));
            let expected_ov = crate::wire::chat_names(&overridden);
            let res_ov = chat_names_from_raw(&raw, Some("override-id"));
            assert!(res_ov.is_some());
            if let Some((actual_ov, _)) = res_ov {
                assert_eq!(actual_ov, expected_ov);
            }
        }
    }
}

#[test]
fn fast_ffi_serializers_are_byte_exact_with_serde_json() {
    let mut tricky = String::from("0123456789abcdef0123456789abcdef hello \"world\" \\ \n\r\t");
    for c in 0u8..=0x1f {
        tricky.push(char::from(c));
    }
    tricky.push_str("😀日本語");

    let effects_list = vec![
        Effect::Emit { frame: tricky.clone() },
        Effect::Call { task: 0, verb: "typing", args: json!({}) },
        Effect::Call { task: u64::MAX, verb: "view", args: json!({"visible": true}) },
        Effect::Tell { step: "first token" },
        Effect::CloseClient,
        Effect::ClaudeSignedIn,
        Effect::ClosePage { code: 1012, reason: tricky.clone() },
        Effect::ClosePage { code: i64::MIN, reason: String::new() },
        Effect::HostReply { call_id: 99, code: "agent_session.read_only", message: "no" },
        Effect::Probe { task: 7, owner_cloud: true, login: false, side: true, fork: false },
    ];
    let expected = serde_json::to_string(&effects_list).ok();
    let actual = serialize_effects_json(&effects_list).and_then(|b| String::from_utf8(b).ok());
    assert!(expected.is_some());
    assert_eq!(actual, expected);

    for step in [
        Step::default(),
        Step { accepted: true, effects: Vec::new() },
        Step { accepted: true, effects: effects_list },
    ] {
        let expected = serde_json::to_string(&step).ok();
        let actual = serialize_step_json(&step).and_then(|b| String::from_utf8(b).ok());
        assert!(expected.is_some());
        assert_eq!(actual, expected);
    }

    let params = r#"{"seq":1,"text":"a\"b\\c\nd 0123456789abcdef0123456789abcdef"}"#;
    let expected_notify = serde_json::to_string(&[Effect::Emit {
        frame: format!(r#"{{"jsonrpc":"2.0","method":"_acpmux/event","params":{params}}}"#),
    }])
    .ok();
    let actual_notify =
        String::from_utf8(serialize_single_notify_ffi_json("_acpmux/event", params)).ok();
    assert!(expected_notify.is_some());
    assert_eq!(actual_notify, expected_notify);
}
