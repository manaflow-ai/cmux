use super::*;

fn url(text: &str) -> Url {
    Url::parse(text).unwrap()
}

fn layer(allowed: Option<&[&str]>, prohibited: &[&str]) -> Layer {
    let parse =
        |list: &[&str]| list.iter().map(|p| DomainPattern::parse(p).unwrap()).collect::<Vec<_>>();
    Layer { allowed: allowed.map(parse), prohibited: parse(prohibited), block_ips: false }
}

#[test]
fn patterns_parse_like_the_runtime() {
    let p = DomainPattern::parse("HTTPS://*.Example.com:8443/path").unwrap();
    assert_eq!(
        (p.scheme.as_deref(), p.host.as_str(), p.port.as_deref()),
        (Some("https"), "*.example.com", Some("8443"))
    );
    assert_eq!(DomainPattern::parse("example.com:*").unwrap().port, None);
    for bad in ["", "  ", "a.*", "*.*.com", "ex*ample.com", "exa mple.com"] {
        assert!(DomainPattern::parse(bad).is_err(), "{bad:?} should be refused");
    }
    assert!(DomainPattern::parse("*").is_ok());
}

#[test]
fn matching_follows_scheme_port_wildcard_and_www_rules() {
    let p = DomainPattern::parse("example.com").unwrap();
    assert!(p.matches(&url("https://example.com/a"), false));
    assert!(p.matches(&url("http://www.example.com/"), false));
    assert!(!p.matches(&url("https://evil-example.com/"), false));
    assert!(!p.matches(&url("ftp://example.com/"), false));
    assert!(!p.matches(&url("http://example.com/"), true), "secure matching needs https");
    assert!(
        DomainPattern::parse("localhost").unwrap().matches(&url("http://localhost:3000/"), true)
    );

    let wild = DomainPattern::parse("*.example.com").unwrap();
    assert!(wild.matches(&url("https://a.b.example.com/"), false));
    assert!(wild.matches(&url("https://example.com/"), false));
    assert!(!wild.matches(&url("https://example.com.evil.test/"), false));

    let ported = DomainPattern::parse("example.com:443").unwrap();
    assert!(ported.matches(&url("https://example.com/"), false));
    assert!(!ported.matches(&url("https://example.com:8443/"), false));
    assert!(
        DomainPattern::parse("ws*://example.com")
            .unwrap()
            .matches(&url("wss://example.com/"), false)
    );
}

#[test]
fn agents_never_open_local_or_internal_schemes() {
    let policy = Policy::default();
    for refused in [
        "file:///etc/passwd",
        "chrome://settings",
        "devtools://x",
        "view-source:https://a.test",
        "javascript:alert(1)",
        "about:config",
    ] {
        assert!(policy.navigation_refusal(refused).is_some(), "{refused} must be refused");
    }
    for allowed in ["https://a.test/", "about:blank", "data:text/html,hi", "example.com"] {
        assert_eq!(policy.navigation_refusal(allowed), None, "{allowed}");
    }
}

#[test]
fn the_agent_layer_only_narrows_the_base_layer() {
    let mut policy = Policy::default();
    policy.set(Writer::Owner, layer(Some(&["example.com", "docs.test"]), &[]), true).unwrap();
    assert!(policy.locked());
    assert!(policy.navigation_refusal("https://other.test/").is_some());

    // The agent tries to widen: the base layer still refuses.
    policy.set(Writer::Agent, layer(Some(&["other.test", "example.com"]), &[]), false).unwrap();
    assert!(policy.navigation_refusal("https://other.test/").is_some());
    assert_eq!(policy.navigation_refusal("https://example.com/"), None);
    // The agent narrows: docs.test is now refused by its own layer.
    assert!(
        policy.navigation_refusal("https://docs.test/").unwrap().contains("session.allowedDomains")
    );

    assert!(policy.set(Writer::Owner, Layer::default(), false).is_err(), "locked");
    policy.set(Writer::Agent, Layer::default(), false).unwrap();
    assert!(
        policy.navigation_refusal("https://other.test/").is_some(),
        "clearing the agent layer keeps the base"
    );
    policy.set(Writer::Agent, Layer::default(), true).unwrap();
    assert!(
        policy.set(Writer::Agent, Layer::default(), false).is_err(),
        "a session lock holds against later VM code"
    );
}

#[test]
fn prohibited_domains_and_ip_blocking_apply_to_subresources() {
    let mut policy = Policy::default();
    let mut base = layer(None, &["ads.test"]);
    base.block_ips = true;
    policy.set(Writer::Owner, base, false).unwrap();
    assert!(
        policy.subresource_refusal(&url("https://cdn.ads.test/x.js")).is_none(),
        "ads.test has no wildcard"
    );
    assert_eq!(
        policy.subresource_refusal(&url("https://ads.test/x.js")).unwrap(),
        "prohibited by ads.test (session.prohibitedDomains)"
    );
    assert_eq!(
        policy.subresource_refusal(&url("http://10.0.0.1/")).unwrap(),
        "IP addresses are blocked (session.blockIPAddresses)"
    );
    assert!(policy.subresource_refusal(&url("http://10.0.0.1/")).is_some());
    assert!(policy.subresource_refusal(&url("http://[::1]/")).is_some());
    assert!(policy.subresource_refusal(&url("data:image/png;base64,AA")).is_none());
}

#[test]
fn a_trailing_dot_does_not_escape_prohibited_domains() {
    let mut policy = Policy::default();
    policy.set(Writer::Owner, layer(None, &["evil.com"]), false).unwrap();
    assert!(policy.navigation_refusal("https://evil.com./x").is_some());
    assert!(policy.navigation_refusal("https://sub.evil.com./").is_none(), "no wildcard");
}

/// The same rule as the app's AgentURLPolicy (CmuxNextBrowser/Core) and the
/// shim's AgentRefusesURL (CEFShim/src/agent_url_policy.h). Their tests read
/// the same file, so the three copies cannot drift.
#[test]
fn browser_pages_follow_the_shared_agent_url_vectors() {
    let doc: serde_json::Value =
        serde_json::from_str(include_str!("../../../../schemas/agent-url-policy/vectors.json"))
            .unwrap();
    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 20);
    for case in cases {
        let url = case["url"].as_str().unwrap();
        let refused = case["refused"].as_bool().unwrap();
        assert_eq!(is_browser_page(url), refused, "{url:?}");
    }
}

#[test]
fn patterns_compare_host_names_as_urls_do() {
    // A trailing dot names the same host, in the pattern and in the URL.
    let dotted = DomainPattern::parse("example.com.").unwrap();
    assert!(dotted.matches(&url("https://example.com/"), false));
    assert!(dotted.matches(&url("https://www.example.com./"), false));
    // Internationalized labels compare in Punycode, as the URL parser stores them.
    let idn = DomainPattern::parse("Bücher.example").unwrap();
    assert!(idn.matches(&url("https://xn--bcher-kva.example/"), false));
    assert!(idn.matches(&url("https://BÜCHER.example/"), false));
    let wild = DomainPattern::parse("*.bücher.example").unwrap();
    assert!(wild.matches(&url("https://shop.xn--bcher-kva.example/"), false));
    assert!(!idn.matches(&url("https://bucher.example/"), false));
}

#[test]
fn domain_pattern_matches_ports_wildcards_www_case_and_leading_zeros() {
    let wild = DomainPattern::parse("*.example.com:8443").unwrap();
    assert!(wild.matches(&url("https://API.Sub.Example.COM:8443/v1"), false));
    assert!(wild.matches(&url("https://example.com:8443/"), false));
    assert!(!wild.matches(&url("https://api.example.com/"), false));
    assert!(!wild.matches(&url("https://notexample.com:8443/"), false));

    let root = DomainPattern::parse("example.com").unwrap();
    assert!(root.matches(&url("https://WWW.Example.COM/"), false));
    assert!(root.matches(&url("https://example.com./"), false));
    assert!(!root.matches(&url("https://sub.example.com/"), false));
    assert!(!root.matches(&url("https://myexample.com/"), false));

    let deep = DomainPattern::parse("a.b.example").unwrap();
    assert!(deep.matches(&url("https://a.b.example/"), false));
    assert!(!deep.matches(&url("https://www.a.b.example/"), false));

    let default_port = DomainPattern::parse("example.com:443").unwrap();
    assert!(default_port.matches(&url("https://example.com/"), false));
    assert!(!default_port.matches(&url("http://example.com/"), false));

    // Leading-zero and out-of-range ports preserve exact string-comparison semantics.
    let leading_zero = DomainPattern::parse("example.com:08443").unwrap();
    assert!(!leading_zero.matches(&url("https://example.com:8443/"), false));
    let leading_zero_default = DomainPattern::parse("example.com:0443").unwrap();
    assert!(!leading_zero_default.matches(&url("https://example.com/"), false));
    let overflow_port = DomainPattern::parse("example.com:99999").unwrap();
    assert!(!overflow_port.matches(&url("https://example.com/"), false));
}
