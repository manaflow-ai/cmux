use super::*;
use serde_json::json;

#[test]
fn truncation_counts_swift_characters_without_splitting_graphemes() {
    assert_eq!(cut("hello", 0), "");
    assert_eq!(cut("hello", 1), "…");
    for grapheme in ["e\u{301}", "👩🏽‍💻", "🇺🇸", "\r\n"] {
        assert_eq!(cut(&grapheme.repeat(3), 3), grapheme.repeat(3));
        assert_eq!(cut(&grapheme.repeat(4), 3), format!("{}…", grapheme.repeat(2)));
        assert_eq!(scrub(&grapheme.repeat(SCRUB_WINDOW + 1), true), grapheme.repeat(SCRUB_WINDOW));
    }
    // Combining accents stay invisible to the character budget in both field names and values.
    let key = "e\u{301}".repeat(40);
    let value = "e\u{301}".repeat(200);
    let input = Map::from_iter([(key.clone(), Value::String(value.clone()))]);
    assert_eq!(input_summary(&input), Some(json!({"fields": {key: value}, "truncated": false})));
}

#[test]
fn scrubs_secret_shapes_and_limits_prefix() {
    assert_eq!(scrub("token: abcdefghijklmnop", false), "token: [redacted]");
    assert_eq!(scrub("Bearer abcdef", false), "Bearer [redacted]");
    assert_eq!(scrub("x\u{200b}y", false), "x\u{200b}y");
    assert_eq!(scrub(&"a".repeat(SCRUB_WINDOW + 4), true).chars().count(), SCRUB_WINDOW);
}

#[test]
fn scrubs_each_existing_secret_shape_and_preserves_public_text() {
    for secret in [
        "-----BEGIN PRIVATE KEY-----\nsecret\n-----END PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----\nunfinished",
        "eyJabcdefgh.abcdEFGH1234.abcdEFGH1234",
        "sk-abcdefghijklmnop",
        "pk-abcdefghijklmnop",
        "rk-abcdefghijklmnop",
        "ghp_abcdefghijklmnopqrst",
        "github_pat_abcdefghijklmnopqrst",
        "glpat-abcdefghijklmnop",
        "xoxb-1234567890",
        "AKIA0123456789ABCDEF",
        "AIzaabcdefghijklmnopqrstuvwxyz1234",
        "npm_abcdefghijklmnopqrstuvwxyz1234",
        "https://name:password@",
    ] {
        assert_eq!(scrub(secret, false), REDACTED, "{secret}");
    }
    for text in ["api_key = abcdef", "password: abcdef", "Authorization: Bearer abcdef"] {
        let shown = scrub(text, false);
        assert!(shown.contains(REDACTED), "{text}");
        assert!(!shown.contains("abcdef"), "{text}");
    }
    assert_eq!(scrub("echo 'hello world' /tmp/readme", false), "echo 'hello world' /tmp/readme");
}

#[test]
fn renders_commands_and_invisible_scalars() {
    assert_eq!(
        shown_command(Some(&json!(["bash", "-lc", "rm -rf ~"]))),
        Some("bash -lc 'rm -rf ~'".into())
    );
    assert_eq!(shown_command(Some(&json!(["bash", 1]))), Some("[\"bash\",1]".into()));
    assert_eq!(visible("a\u{200b}\u{202e}b"), "a<U+200B><U+202E>b");
}

#[test]
fn input_summary_hides_env_and_marks_redaction_or_overflow() {
    let input =
        json!({"env": {"TOKEN": "secret"}, "cwd": "/tmp", "pattern": "token: abcdefghijklmnop"});
    let summary = input_summary(input.as_object().unwrap()).unwrap();
    assert_eq!(summary["truncated"], true);
    assert_eq!(summary["fields"]["pattern"], "token: [redacted]");
    assert!(summary["fields"].get("env").is_none());
}

#[test]
fn input_summary_matches_swift_env_cast_semantics() {
    for env in [Value::Null, json!("hidden"), json!(["hidden"])] {
        let input = Map::from_iter([(String::from("env"), env)]);
        assert_eq!(input_summary(&input), Some(json!({"fields": {}, "truncated": true})));
    }
    assert_eq!(input_summary(&Map::from_iter([(String::from("env"), json!({}))])), None);
    let input = Map::from_iter([(String::from("env"), json!({"TOKEN": "hidden"}))]);
    assert_eq!(input_summary(&input), Some(json!({"fields": {}, "truncated": true})));
}

#[test]
fn option_and_request_read_are_fail_closed() {
    let offered = vec![
        json!({"kind": "allow_once", "optionId": "a"}),
        json!({"kind": "reject_once", "optionId": "d"}),
    ];
    assert_eq!(option(true, &offered).as_deref(), Some("a"));
    assert_eq!(option(false, &offered).as_deref(), Some("d"));
    let request = json!({"toolCall": {"title": "Run", "rawInput": {"command": ["echo", "hi"]}, "_meta": {}}, "options": offered});
    let read = read(&request).unwrap();
    assert_eq!(read["is_question"], false);
    assert_eq!(read["is_tool_permission"], true);
    assert_eq!(read["summary"], "Run\necho hi");
}

#[test]
fn options_preserve_uniqueness_and_never_recover_a_malformed_list() {
    assert_eq!(option(true, &[]), None);
    assert_eq!(option(false, &[]), None);
    let allow = json!({"kind": "allow_once", "optionId": "allow"});
    let deny = json!({"kind": "reject_once", "optionId": "deny"});
    assert_eq!(option(true, &[allow.clone(), allow.clone()]), None);
    assert_eq!(option(true, &[allow.clone(), Value::Null]), None);
    assert_eq!(
        always_option(&[json!({"kind": "allow_always", "optionId": "always"}), json!(1)]),
        None
    );
    let malformed = json!({"options": [allow, deny, null]});
    assert!(!is_tool_permission(malformed.as_object().unwrap()));
    let denied =
        [json!({"kind": "reject_once"}), json!({"kind": "reject_always", "optionId": "never"})];
    assert_eq!(option(false, &denied).as_deref(), Some("never"));
    assert_eq!(once_option(false, &denied), None);
    assert_eq!(option(true, &[json!({"kind": "allow_always", "optionId": "always"})]), None);
}

#[test]
fn summary_handles_empty_single_and_equal_scrubbed_lines() {
    for (call, expected) in [
        (json!({}), ""),
        (json!({"title": "  "}), ""),
        (json!({"title": "Run"}), "Run"),
        (json!({"rawInput": {"command": "echo hi"}}), "echo hi"),
        (json!({"title": "echo hi", "rawInput": {"command": "echo hi"}}), "echo hi"),
        (json!({"title": "Run", "rawInput": {"command": "echo hi"}}), "Run\necho hi"),
        (
            json!({"title": "token: abcdef", "rawInput": {"command": "token: ghijkl"}}),
            "token: [redacted]",
        ),
    ] {
        let request = Map::from_iter([(String::from("toolCall"), call)]);
        assert_eq!(summary(&request), expected);
    }
}

#[test]
fn explicit_null_command_is_shown_and_missing_command_is_absent() {
    assert_eq!(shown_command(None), None);
    assert_eq!(shown_command(Some(&Value::Null)).as_deref(), Some("null"));
    for marker in [Value::Null, json!(false), json!("question"), json!({})] {
        let request = json!({"toolCall": {"_meta": {"acpmux": {"question": marker}}}});
        assert!(is_question(request.as_object().unwrap()));
        assert!(!is_tool_permission(request.as_object().unwrap()));
    }
}

#[test]
fn canonical_digest_matches_reference_sha256_across_buffer_boundaries() {
    use serde_json::json;
    use sha2::{Digest, Sha256};

    fn ref_sha256_hex(bytes: &[u8]) -> String {
        let mut s = String::with_capacity(64);
        for b in Sha256::digest(bytes) {
            use std::fmt::Write as _;
            let _ = write!(s, "{b:02x}");
        }
        s
    }

    let cases = [
        json!({}),
        json!({"a": ""}),
        // Exact 512-byte StackSha256 boundary ({"a":"..."} -> 8 + 504 = 512 bytes)
        json!({"a": "x".repeat(504)}),
        // Just over 512 bytes and multi-flush > 2048 bytes
        json!({"a": "y".repeat(505)}),
        json!({"z": "m".repeat(1400), "a": [1, 2.0, true, null, "line1\nline2\t\"\\\u{0001}\u{0008}\u{000c}\r"]}),
        // Unicode keys & values
        json!({"café": "日本語🚀", "α": "β"}),
    ];
    for value in &cases {
        let canonical = crate::canonical::canonical_json(value).expect("canonical json");
        let digest = crate::canonical::canonical_digest(value).expect("canonical digest");
        assert_eq!(digest, ref_sha256_hex(canonical.as_bytes()));
    }
    // Non-integral float has no canonical form.
    assert_eq!(crate::canonical::canonical_json(&json!({"n": 1.5})), None);
    assert_eq!(crate::canonical::canonical_digest(&json!({"n": 1.5})), None);
}

#[test]
fn json_keys_verdict_covers_small_large_escaped_and_nfc_objects() {
    use crate::json_keys::{Verdict, verdict};

    // > 12 keys triggers SmallObject -> LargeObject (HashSet) promotion.
    let mut big = String::from("{");
    for i in 0..20 {
        if i > 0 {
            big.push(',');
        }
        big.push_str(&format!("\"k{i}\":{i}"));
    }
    big.push('}');
    assert_eq!(verdict(&big), Verdict::Clean);

    let big_dup = big.replacen("\"k19\":19", "\"k0\":19", 1);
    assert_eq!(verdict(&big_dup), Verdict::Duplicate);

    // NFC canonical equivalence duplicate (precomposed é vs e + combining acute).
    assert_eq!(verdict("{\"caf\u{00e9}\":1,\"cafe\u{0301}\":2}"), Verdict::Duplicate);
    // Escaped duplicate key.
    assert_eq!(verdict(r#"{"\u0061":1,"a":2}"#), Verdict::Duplicate);
    // Surrogate pair in string value and key.
    assert_eq!(verdict(r#"{"k":"\uD83D\uDE80"}"#), Verdict::Clean);
    // Unescaped control byte rejected.
    assert_eq!(verdict("{\"k\":\"a\x01b\"}"), Verdict::Malformed);
}

#[test]
fn refusal_frame_raw_id_and_traceparent_parity() {
    use crate::error::Refusal;
    use crate::frame::{RefusalNote, raw_id, refusal_frame_noted};
    use serde_json::json;

    let frame = refusal_frame_noted(
        "\"a/b\"",
        Refusal::MethodRefused,
        Some("session/prompt"),
        true,
        RefusalNote { detail: Some("bad\n\"detail\""), reason: Some("rule") },
    );
    let parsed: Value = serde_json::from_str(&frame).expect("valid refusal json");
    assert_eq!(parsed["id"], "a/b");
    assert_eq!(parsed["error"]["code"], -32601);
    assert_eq!(parsed["error"]["data"]["origin"], "native");
    assert_eq!(parsed["error"]["data"]["method"], "session/prompt");
    assert_eq!(parsed["error"]["data"]["detail"], "bad\n\"detail\"");
    assert_eq!(parsed["error"]["data"]["reason"], "rule");
    assert_eq!(parsed["error"]["data"]["rootRequested"], true);

    assert_eq!(raw_id(&json!("a/b\\c")), Some(r#""a\/b\\c""#.into()));
    assert!(crate::params::is_traceparent(&json!(
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    )));
    assert!(!crate::params::is_traceparent(&json!(
        "00-4BF92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    )));
}
