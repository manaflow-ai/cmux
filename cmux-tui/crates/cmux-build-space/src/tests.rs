use super::*;

fn env(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
    let pairs: Vec<(String, String)> =
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    move |name| pairs.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone())
}

fn dev(value: &str) -> Resolved {
    Ok(Some(BuildSpace::parse(value).expect("valid")))
}

#[test]
fn a_dev_value_is_the_space() {
    assert_eq!(resolve(env(&[(ENV, "dev:my-tag-2")])), dev("dev:my-tag-2"));
    assert_eq!(resolve(env(&[(MOBILE_ENV, "dev:a")])), dev("dev:a"));
    assert_eq!(resolve(env(&[(ENV, "dev:a"), (MOBILE_ENV, "dev:a")])), dev("dev:a"));
}

#[test]
fn unset_is_no_space_for_nightly_stable_and_standalone() {
    assert_eq!(resolve(env(&[])), Ok(None));
    for bundle in [
        "com.cmuxterm.app",
        "com.cmuxterm.app.nightly",
        "com.cmuxterm.app.nightly.cmux-next",
        "com.cmuxterm.app.rc",
        "com.cmuxterm.app.debug",
    ] {
        assert_eq!(resolve(env(&[("CMUX_BUNDLE_ID", bundle)])), Ok(None), "{bundle}");
    }
    // NIGHTLY's terminals carry CMUX_TAG=cmux-next: still no space.
    let nightly =
        env(&[("CMUX_BUNDLE_ID", "com.cmuxterm.app.nightly.cmux-next"), ("CMUX_TAG", "cmux-next")]);
    assert_eq!(resolve(nightly), Ok(None));
}

#[test]
fn unset_under_a_tagged_dev_launcher_is_refused() {
    for pairs in [
        vec![("CMUX_BUNDLE_ID", "com.cmuxterm.app.debug.my-tag")],
        vec![("CMUX_BUNDLE_ID", "com.cmuxterm.app.debug"), ("CMUX_TAG", "my-tag")],
        vec![("CMUX_BUNDLE_ID", "com.cmuxterm.app.staging.x")],
    ] {
        let error = resolve(env(&pairs)).expect_err("a dev launcher without a space");
        assert!(error.to_string().contains(ENV), "{error}");
    }
}

#[test]
fn a_malformed_or_blank_value_is_refused_never_dropped() {
    for value in ["", " ", "dev:", "dev:UPPER", "dev:-a", "dev:a-", "prod", "dev:a b", "nightly"] {
        let error = resolve(env(&[(ENV, value)])).expect_err(value);
        assert!(error.to_string().contains("refusing to call cmux Cloud"), "{error}");
        assert!(resolve(env(&[(MOBILE_ENV, value)])).is_err(), "{value:?}");
    }
    let too_long = format!("dev:{}", "a".repeat(65));
    assert!(resolve(env(&[(ENV, &too_long)])).is_err());
    assert!(resolve(env(&[(ENV, &format!("dev:{}", "a".repeat(64)))])).is_ok());
}

#[test]
fn two_names_that_disagree_are_refused() {
    assert!(resolve(env(&[(ENV, "dev:a"), (MOBILE_ENV, "dev:b")])).is_err());
}

#[test]
fn headers_carry_the_space_only_for_a_dev_build() {
    let space = BuildSpace::parse("dev:x-1").expect("valid");
    let map = headers_for(Some(&space));
    assert_eq!(map.get(HEADER).and_then(|v| v.to_str().ok()), Some("dev:x-1"));
    assert!(headers_for(None).is_empty());
    let mut stale = headers_for(Some(&space));
    insert_space(&mut stale, None);
    assert!(stale.get(HEADER).is_none());
}

#[test]
fn parse_optional_drops_what_resolve_refuses() {
    assert_eq!(
        BuildSpace::parse_optional(Some(" dev:a ")).map(|s| s.to_string()),
        Some("dev:a".into())
    );
    assert_eq!(BuildSpace::parse_optional(Some("bad")), None);
    assert_eq!(BuildSpace::parse_optional(None), None);
}

#[test]
fn an_untagged_dev_builds_child_refusal_names_the_tagging_command() {
    // The untagged DEV app gives its children `unusable` (CMUXBuildSpaceState.unusableChildValue).
    let refusal = resolve(env(&[(ENV, "unusable")])).unwrap_err().to_string();
    assert!(refusal.contains("./scripts/reload.sh --tag <name>"), "{refusal}");
    assert!(refusal.contains("cmux-ci build cmux --ref <sha> --tag <name>"), "{refusal}");
}

#[test]
fn parse_matches_reference_rules_across_all_ascii_bytes_and_lengths() {
    let ref_parse = |value: &str| -> bool {
        let Some(slug) = value.strip_prefix("dev:") else { return false };
        let bytes = slug.as_bytes();
        let edge = |b: &u8| b.is_ascii_lowercase() || b.is_ascii_digit();
        !bytes.is_empty()
            && bytes.len() <= MAX_SLUG
            && bytes.first().is_some_and(edge)
            && bytes.last().is_some_and(edge)
            && bytes.iter().all(|b| edge(b) || *b == b'-')
    };

    for byte in 0u8..=127u8 {
        let ch = byte as char;
        for candidate in
            [format!("dev:{ch}"), format!("dev:{ch}a"), format!("dev:a{ch}"), format!("dev:a{ch}b")]
        {
            let parsed = BuildSpace::parse(&candidate);
            assert_eq!(parsed.is_some(), ref_parse(&candidate), "mismatch for {candidate:?}");
            if let Some(space) = parsed {
                assert_eq!(space.as_str(), candidate);
                assert_eq!(space.to_string(), candidate);
                assert_eq!(format!("{space:?}"), format!("BuildSpace({candidate:?})"));
                assert_eq!(space.header_value().as_bytes(), candidate.as_bytes());
            }
        }
    }

    for len in [0usize, 1, 2, 63, 64, 65] {
        let candidate = format!("dev:{}", "a".repeat(len));
        assert_eq!(BuildSpace::parse(&candidate).is_some(), ref_parse(&candidate), "len={len}");
    }
    assert!(BuildSpace::parse("dev:a\u{00e9}b").is_none());
}

#[cfg(feature = "testing")]
#[test]
fn testing_helpers_handle_split_headers_and_space_extraction() {
    assert_eq!(testing::find_header_end(b"GET / HTTP/1.1\r\n\r\nbody", 0), Some(18));
    // Boundary split: \r\n\r arrived in chunk 1 (len 17), \n arrived in chunk 2.
    assert_eq!(testing::find_header_end(b"GET / HTTP/1.1\r\n\r\nbody", 14), Some(18));
    assert_eq!(testing::find_header_end(b"GET / HTTP/1.1\r\n\r", 0), None);

    let s = testing::space("alpha-1");
    assert_eq!(s.as_str(), "dev:alpha-1");
    assert_eq!(s.header_value().as_bytes(), b"dev:alpha-1");
    assert_eq!(
        testing::extract_space(
            "post /v1 http/1.1\r\nhost: x\r\nx-cmux-build-space:  dev:alpha-1 \r\n\r\n"
        ),
        Some("dev:alpha-1".to_owned())
    );
    assert_eq!(testing::extract_space("get / http/1.1\r\nhost: x\r\n\r\n"), None);
    assert_eq!(testing::http_to_ws("http://127.0.0.1:4321"), "ws://127.0.0.1:4321");
    assert_eq!(testing::http_to_ws("https://example.com"), "https://example.com");
}
