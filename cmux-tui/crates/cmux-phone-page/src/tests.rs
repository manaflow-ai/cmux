use super::*;

fn phone(id: &str, name: &str) -> Linked {
    Linked { device_id: id.into(), name: name.into() }
}

#[test]
fn a_phone_tab_address_names_the_tab_and_the_device() {
    assert_eq!(
        Address::parse("tab_ab12@phone"),
        Some(Address { tab: "tab_ab12".into(), device: None })
    );
    assert_eq!(
        Address::parse("tab_ab12@5F2C-11"),
        Some(Address { tab: "tab_ab12".into(), device: Some("5F2C-11".into()) })
    );
    // A plain tab stays the Mac's; anything else is not a phone tab.
    for target in [
        "tab_ab12",
        "page",
        "tab_@phone",
        "ws_1@phone",
        "tab_a@",
        "tab_a@my phone",
        "tab_a b@phone",
    ] {
        assert_eq!(Address::parse(target), None, "{target}");
    }
}

#[test]
fn the_one_linked_phone_answers_at_phone_and_none_is_refused_not_queued() {
    assert_eq!(pick(&[], None).unwrap_err().code, NOT_LINKED);
    assert_eq!(pick(&[], Some("dev-1")).unwrap_err().code, NOT_LINKED);
    let one = [phone("dev-1", "Leo's iPhone")];
    assert_eq!(pick(&one, None).unwrap().device_id, "dev-1");
    assert_eq!(pick(&one, Some("dev-1")).unwrap().device_id, "dev-1");
    assert_eq!(pick(&one, Some("leo's iphone")).unwrap().device_id, "dev-1");
    assert_eq!(pick(&one, Some("dev-2")).unwrap_err().code, NOT_LINKED);
}

#[test]
fn several_phones_need_a_name_and_a_shared_name_needs_an_id() {
    let two = [phone("dev-1", "iPhone"), phone("dev-2", "iPhone")];
    let refusal = pick(&two, None).unwrap_err();
    assert_eq!(refusal.code, AMBIGUOUS);
    assert!(refusal.message.contains("dev-1") && refusal.message.contains("dev-2"));
    assert_eq!(pick(&two, Some("iphone")).unwrap_err().code, AMBIGUOUS);
    assert_eq!(pick(&two, Some("dev-2")).unwrap().device_id, "dev-2");
}

#[test]
fn only_the_shared_verbs_go_to_a_phone_with_their_tab() {
    let params = json!({"tab": "tab_1", "script": "1+1"});
    assert!(check("browser.page.eval", &params).is_ok());
    let refusal = check("browser.page.cookies.get", &params).unwrap_err();
    assert_eq!(refusal.code, UNSUPPORTED);
    assert!(refusal.message.contains("eval") && refusal.message.contains("screenshot"));
    assert_eq!(check("browser.page.eval", &json!({"script": "1"})).unwrap_err().code, BAD_REQUEST);
    assert_eq!(check("browser.page.eval", &json!("x")).unwrap_err().code, BAD_REQUEST);
}

#[test]
fn a_request_round_trips_and_its_answer_matches_by_id() {
    let params =
        check("browser.page.navigate", &json!({"tab": "tab_9", "url": "http://localhost:3000/"}))
            .unwrap();
    let line = request_line(7, "browser.page.navigate", &params);
    assert_eq!(line.last(), Some(&b'\n'));
    let request = parse_request(&line[..line.len() - 1]).unwrap();
    assert_eq!(
        (request.id, request.method.as_str(), request.tab.as_str()),
        (7, "browser.page.navigate", "tab_9")
    );
    assert_eq!(request.params["url"], "http://localhost:3000/");

    let ok = answer_line(7, Ok(json!({"value": 2})));
    assert_eq!(parse_answer(&ok), Some((7, Ok(json!({"value": 2})))));
    let refused = answer_line(8, Err((NOT_ON_PHONE, "mirrored")));
    assert_eq!(
        parse_answer(&refused),
        Some((8, Err(json!({"code": NOT_ON_PHONE, "message": "mirrored"}))))
    );
    assert_eq!(parse_answer(b"{\"ok\":true}"), None);
    assert_eq!(parse_answer(b"not json"), None);
}

#[test]
fn a_bad_request_is_answered_with_its_id_when_it_has_one() {
    for params in [json!({}), json!({"tab": null}), json!({"tab": 7})] {
        let line = serde_json::to_vec(&json!({
            "id": 9, "method": "browser.page.state", "params": params,
        }))
        .unwrap();
        let (id, refusal) = parse_request(&line).unwrap_err();
        assert_eq!((id, refusal.code), (Some(9), BAD_REQUEST));
    }
    let (id, refusal) =
        parse_request(br#"{"id":3,"method":"browser.page.upload","params":{"tab":"tab_1"}}"#)
            .unwrap_err();
    assert_eq!((id, refusal.code), (Some(3), UNSUPPORTED));
    let (id, refusal) = parse_request(b"{}").unwrap_err();
    assert_eq!((id, refusal.code), (None, BAD_REQUEST));
}

#[test]
fn every_verb_has_a_bounded_wait() {
    for verb in VERBS {
        let wait = timeout(verb);
        assert!(wait >= Duration::from_secs(15) && wait <= Duration::from_secs(35), "{verb}");
    }
}

#[test]
fn verb_names_and_supports_match_verbs_table() {
    let expected =
        VERBS.iter().map(|v| v.trim_start_matches("browser.page.")).collect::<Vec<_>>().join(", ");
    assert_eq!(VERB_NAMES, expected);
    for verb in VERBS {
        assert!(supports(verb), "{verb}");
    }
    for bad in ["", "browser.page.", "browser.page.cookies", "navigate", "browser.page.eval "] {
        assert!(!supports(bad), "{bad}");
    }
}

#[test]
fn address_parse_whitespace_parity_across_all_ascii_and_unicode() {
    for b in 0u8..=127u8 {
        let ch = b as char;
        if ch == '@' {
            continue;
        }
        let target = format!("tab_1@dev{ch}x");
        let parsed = Address::parse(&target);
        assert_eq!(
            parsed.is_none(),
            ch.is_whitespace(),
            "byte {b:#04x} ({ch:?}) whitespace parity mismatch"
        );
    }
    // Non-ASCII Unicode whitespace must also be rejected, while non-whitespace Unicode passes.
    assert_eq!(Address::parse("tab_1@dev\u{00a0}x"), None);
    assert_eq!(Address::parse("tab_1@dev\u{2003}x"), None);
    assert_eq!(
        Address::parse("tab_1@Léo"),
        Some(Address { tab: "tab_1".into(), device: Some("Léo".into()) })
    );
}

#[test]
fn wire_lines_match_serde_json_dom_byte_for_byte_with_escaping() {
    let mut params = Map::new();
    params.insert("tab".into(), json!("tab_1"));
    params.insert("script".into(), json!("return \"a\\b\nc\t\x00\u{1f600}\";"));
    for id in [0u64, 1, 9, 10, 42, u64::MAX] {
        for method in ["browser.page.eval", "method\"with\\quote\n"] {
            let mut expected =
                json!({"id": id, "method": method, "params": &params}).to_string().into_bytes();
            expected.push(b'\n');
            assert_eq!(request_line(id, method, &params), expected);
        }
        let val = json!({"value": "ok\"\\\n", "n": [1, 2, 3]});
        let mut expected_ok = json!({"id": id, "ok": true, "value": &val}).to_string().into_bytes();
        expected_ok.push(b'\n');
        assert_eq!(answer_line(id, Ok(val)), expected_ok);

        let mut expected_err =
            json!({"id": id, "error": {"code": "err\"1", "message": "line1\nline2\\x"}})
                .to_string()
                .into_bytes();
        expected_err.push(b'\n');
        assert_eq!(answer_line(id, Err(("err\"1", "line1\nline2\\x"))), expected_err);
    }
}

#[test]
fn parse_request_and_answer_edge_cases() {
    // Non-object JSON inputs
    for raw in [b"42".as_slice(), b"[]", b"\"hi\"", b"null"] {
        let (id, refusal) = parse_request(raw).unwrap_err();
        assert_eq!((id, refusal.code), (None, BAD_REQUEST));
        assert_eq!(parse_answer(raw), None);
    }
    // Unsupported method takes precedence over missing/invalid params
    let (id, refusal) =
        parse_request(br#"{"id":5,"method":"browser.page.nope","params":7}"#).unwrap_err();
    assert_eq!((id, refusal.code), (Some(5), UNSUPPORTED));
    // Missing value on ok:true yields Value::Null
    assert_eq!(parse_answer(br#"{"id":11,"ok":true}"#), Some((11, Ok(Value::Null))));
    // Non-object error falls back to default code and empty message
    assert_eq!(
        parse_answer(br#"{"id":12,"error":"boom"}"#),
        Some((12, Err(json!({"code": "operation.failed", "message": ""}))))
    );
    // Listing phones with empty names omits parentheses
    let phones = [phone("dev-1", ""), phone("dev-2", "Leo")];
    let refusal = pick(&phones, None).unwrap_err();
    assert_eq!(refusal.code, AMBIGUOUS);
    assert!(refusal.message.contains("dev-1, Leo (dev-2)"), "{}", refusal.message);
}
