use super::*;

#[test]
fn destinations_a_value_may_reach() {
    let at = |a: &str, intercept| reachable(&a.parse().unwrap(), intercept);
    for never in [
        "127.0.0.1:443",
        "169.254.169.254:80",
        "0.0.0.0:443",
        "[::1]:443",
        "[::ffff:127.0.0.1]:443",
        "224.0.0.1:443",
        "[fe80::1]:443",
    ] {
        assert!(!at(never, false) && !at(never, true), "{never}");
    }
    // Inside the machine's network: a blind tunnel may go there, a value never.
    for internal in [
        "10.0.0.5:443",
        "172.16.4.1:443",
        "192.168.1.1:443",
        "100.64.0.1:443",
        "100.127.255.254:443",
        "198.18.0.1:443",
        "192.0.0.8:443",
        "240.0.0.1:443",
        "[fc00::1]:443",
        "[fd12:3456::1]:443",
        "[::ffff:10.0.0.5]:443",
        "168.63.129.16:80",
        "[64:ff9b::a00:5]:443",
        "[2002:c0a8:101::1]:443",
    ] {
        assert!(at(internal, false) && !at(internal, true), "{internal}");
    }
    // NAT64 and 6to4 forms of loopback are never reached, tunnel or not.
    assert!(!at("[64:ff9b::7f00:1]:443", false) && !at("[2002:7f00:1::1]:443", false));
    for public in
        ["140.82.112.6:443", "100.128.0.1:443", "[2606:4700::1111]:443", "[64:ff9b::8c52:7006]:443"]
    {
        assert!(at(public, false) && at(public, true), "{public}");
    }
}

#[test]
fn authority_match_is_host_and_port() {
    assert!(same_authority("api.github.com", "api.github.com", 443));
    assert!(same_authority("API.GitHub.com:443", "api.github.com", 443));
    assert!(!same_authority("api.github.com:8443", "api.github.com", 443));
    assert!(!same_authority("evil.test", "api.github.com", 443));
    assert!(!same_authority("evil.test@api.github.com", "api.github.com", 443));
}

#[test]
fn same_authority_matches_http_authority_parser_across_edge_cases() {
    fn ref_same_authority(text: &str, host: &str, port: u16) -> bool {
        if text.contains('@') {
            return false;
        }
        let Ok(authority) = text.parse::<http::uri::Authority>() else { return false };
        authority.host().eq_ignore_ascii_case(host) && authority.port_u16().unwrap_or(443) == port
    }

    for (text, host, port) in [
        ("api.github.com", "api.github.com", 443),
        ("API.GITHUB.COM:443", "api.github.com", 443),
        ("api.github.com:8443", "api.github.com", 8443),
        ("api.github.com:8443", "api.github.com", 443),
        ("api.github.com:0443", "api.github.com", 443),
        ("api.github.com:", "api.github.com", 443),
        ("api.github.com:65536", "api.github.com", 443),
        ("api.github.com:abc", "api.github.com", 443),
        ("evil@api.github.com", "api.github.com", 443),
        ("[::1]:443", "[::1]", 443),
        ("[2001:db8::1]:8443", "[2001:db8::1]", 8443),
        ("", "api.github.com", 443),
        ("api.github.com/path", "api.github.com", 443),
    ] {
        assert_eq!(
            same_authority(text, host, port),
            ref_same_authority(text, host, port),
            "same_authority parity mismatch for ({text:?}, {host:?}, {port})"
        );
    }
}

#[test]
fn fill_rewrites_repeated_headers_in_place_and_skips_host() {
    use crate::substitute::{HostPattern, Secret};
    use zeroize::Zeroizing;

    let policy = Policy::new(vec![Secret::new(
        "TOK",
        Zeroizing::new("secret-val".into()),
        vec![HostPattern::parse("api.github.com").unwrap()],
    )]);
    let mut headers = http::HeaderMap::new();
    headers.insert(header::HOST, HeaderValue::from_static("cmux-secret://TOK"));
    headers.append("x-custom", HeaderValue::from_static("a=cmux-secret://TOK"));
    headers.append("x-custom", HeaderValue::from_static("b=cmux-secret://TOK"));
    headers.insert("x-plain", HeaderValue::from_static("unchanged"));

    let used = fill(&mut headers, &policy, "api.github.com", 443).unwrap();
    assert_eq!(used, ["TOK"]);
    assert_eq!(headers.get(header::HOST).unwrap(), "cmux-secret://TOK");
    let custom: Vec<&str> =
        headers.get_all("x-custom").iter().map(|v| v.to_str().unwrap()).collect();
    assert_eq!(custom, ["a=secret-val", "b=secret-val"]);
    assert!(headers.get_all("x-custom").iter().all(HeaderValue::is_sensitive));
    assert_eq!(headers.get("x-plain").unwrap(), "unchanged");
}
