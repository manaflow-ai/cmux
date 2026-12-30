use super::*;

const NOW: u64 = 1_800_000_000_000;

#[test]
fn a_grant_names_the_registrable_domain() {
    assert_eq!(grant_site("github.com").unwrap(), "github.com");
    assert_eq!(grant_site("https://www.GitHub.com/login?x=1").unwrap(), "github.com");
    assert_eq!(grant_site("user@gist.github.com:443").unwrap(), "github.com");
    assert_eq!(grant_site("bbc.co.uk.").unwrap(), "bbc.co.uk");
    assert_eq!(grant_site("me.github.io").unwrap(), "me.github.io");
    assert_eq!(grant_site("localhost:3000").unwrap(), "localhost");
    assert_eq!(grant_site("127.0.0.1").unwrap(), "127.0.0.1");
    for bad in ["", "  ", "*.github.com", "com", "co.uk", "github.io", "https:///x", ".com"] {
        assert!(grant_site(bad).is_err(), "{bad:?} should be refused");
    }
}

#[test]
fn commit_is_never_remembered() {
    assert!(check_scope(AgentScope::Session, Tier::Commit).is_ok());
    assert!(check_scope(AgentScope::Workspace, Tier::Commit).is_err());
    assert!(check_scope(AgentScope::Agent, Tier::Commit).is_err());
    for tier in [Tier::Read, Tier::Act] {
        for scope in [AgentScope::Session, AgentScope::Agent, AgentScope::Workspace] {
            assert!(check_scope(scope, tier).is_ok());
        }
    }
}

#[test]
fn a_lease_lasts_eight_hours_by_default() {
    assert_eq!(AgentScope::default(), AgentScope::Session);
    assert_eq!(expiry(AgentScope::Session, Tier::Read, NOW, None).unwrap(), NOW + DEFAULT_LEASE_MS);
    assert_eq!(expiry(AgentScope::Session, Tier::Act, NOW, Some(NOW + 1)).unwrap(), NOW + 1);
    assert!(expiry(AgentScope::Session, Tier::Act, NOW, Some(NOW)).is_err());
    assert!(
        expiry(AgentScope::Session, Tier::Read, NOW, Some(NOW + DEFAULT_LEASE_MS + 1)).is_err()
    );
    assert!(
        expiry(AgentScope::Workspace, Tier::Act, NOW, Some(NOW + DEFAULT_LEASE_MS * 30)).is_ok()
    );
}

#[test]
fn leases_cover_only_live_leased_sites() {
    let leases = Leases(vec![
        Lease { site: "github.com".into(), tier: Tier::Read, expires_at_ms: NOW + 10 },
        Lease { site: "github.com".into(), tier: Tier::Act, expires_at_ms: NOW + 5 },
        Lease { site: "linear.app".into(), tier: Tier::Read, expires_at_ms: NOW - 1 },
    ]);
    assert_eq!(leases.lease_for("api.github.com", NOW).map(|l| l.tier), Some(Tier::Act));
    assert_eq!(leases.lease_for("github.com", NOW + 7).map(|l| l.tier), Some(Tier::Read));
    assert!(leases.refusal("github.com", NOW + 10).is_some(), "expired at its expiry");
    assert!(leases.refusal("linear.app", NOW).is_some(), "an expired lease reaches nothing");
    assert!(leases.refusal("evil.com", NOW).is_some());
    assert!(leases.refusal("github.com.evil.com", NOW).is_some());
    assert_eq!(leases.live_sites(NOW), ["github.com"]);
}

#[test]
fn tiers_and_scopes_round_trip() {
    for tier in [Tier::Read, Tier::Act, Tier::Commit] {
        assert_eq!(Tier::parse(tier.as_str()).unwrap(), tier);
    }
    for scope in [AgentScope::Session, AgentScope::Agent, AgentScope::Workspace] {
        assert_eq!(AgentScope::parse(scope.as_str()).unwrap(), scope);
    }
    assert!(Tier::parse("admin").is_err());
    assert!(AgentScope::parse("global").is_err());
}

#[test]
fn agent_tabs_follow_the_workspace_profile_unless_switched_on() {
    assert_eq!(agent_tab_profile(false, "work"), "work");
    assert_eq!(agent_tab_profile(true, "work"), AGENTS_PROFILE);
}

#[test]
fn the_full_public_suffix_list_keeps_sites_apart() {
    // co.ke is a public suffix the old compact list did not name.
    assert_eq!(grant_site("alice.co.ke").unwrap(), "alice.co.ke");
    assert_ne!(site_of("alice.co.ke"), site_of("bob.co.ke"));
    assert!(grant_site("co.ke").is_err());
    assert_eq!(site_of("www.bbc.co.uk"), "bbc.co.uk");
    assert_eq!(site_of("a.b.github.io"), "b.github.io");
    // A suffix the list does not know: the host is its own site.
    assert_eq!(site_of("a.corp.unknowntld-xyz"), "a.corp.unknowntld-xyz");
    assert_ne!(site_of("a.corp.unknowntld-xyz"), site_of("b.corp.unknowntld-xyz"));
    let leases =
        Leases(vec![Lease { site: "alice.co.ke".into(), tier: Tier::Act, expires_at_ms: NOW + 1 }]);
    assert!(leases.refusal("www.alice.co.ke", NOW).is_none());
    assert!(leases.refusal("bob.co.ke", NOW).is_some(), "another owner under the same suffix");
}

#[test]
fn hosts_match_in_one_spelling() {
    let site = grant_site("https://münchen.de/").unwrap();
    assert_eq!(site, "xn--mnchen-3ya.de");
    assert_eq!(normalize_host("[::1]").as_deref(), Some("::1"));
    assert_eq!(normalize_host("::1").as_deref(), Some("::1"));
    let v6 = grant_site("http://[::1]:8080/").unwrap();
    assert_eq!(v6, "::1");
    let leases = Leases(vec![
        Lease { site, tier: Tier::Read, expires_at_ms: NOW + 1 },
        Lease { site: v6, tier: Tier::Read, expires_at_ms: NOW + 1 },
        // A row stored in its Unicode spelling still matches.
        Lease { site: "bücher.de".into(), tier: Tier::Read, expires_at_ms: NOW + 1 },
    ]);
    // Navigation sees the punycode host; the brackets go either way.
    assert!(leases.refusal("www.xn--mnchen-3ya.de", NOW).is_none());
    assert!(leases.refusal("münchen.de", NOW).is_none());
    assert!(leases.refusal("[::1]", NOW).is_none());
    assert!(leases.refusal("::1", NOW).is_none());
    assert!(leases.refusal("xn--bcher-kva.de", NOW).is_none());
}

#[test]
fn a_tier_bounds_what_a_lease_allows() {
    let mut leases = Leases(vec![
        Lease { site: "github.com".into(), tier: Tier::Read, expires_at_ms: NOW + 10 },
        Lease { site: "linear.app".into(), tier: Tier::Act, expires_at_ms: NOW + 10 },
    ]);
    assert!(leases.refusal_for("github.com", Tier::Read, NOW).is_none());
    let refused = leases.refusal_for("github.com", Tier::Act, NOW).unwrap();
    assert!(refused.contains("for read only"), "{refused}");
    assert!(leases.authorize("github.com", Tier::Act, NOW).is_err(), "a read lease never acts");
    assert_eq!(leases.authorize("linear.app", Tier::Act, NOW), Ok(None));
    assert_eq!(leases.authorize("linear.app", Tier::Act, NOW), Ok(None), "act lasts");
}

#[test]
fn a_commit_lease_is_spent_by_one_action() {
    let mut leases = Leases(vec![Lease {
        site: "shop.example.com".into(),
        tier: Tier::Commit,
        expires_at_ms: NOW + 10,
    }]);
    // Reading does not spend it.
    assert_eq!(leases.authorize("shop.example.com", Tier::Read, NOW), Ok(None));
    let spent = leases.authorize("www.shop.example.com", Tier::Act, NOW).unwrap();
    assert_eq!(spent.map(|lease| lease.tier), Some(Tier::Commit));
    assert!(leases.authorize("shop.example.com", Tier::Act, NOW).is_err(), "never a second action");
    assert!(leases.refusal("shop.example.com", NOW).is_some());
    // An act lease beside it covers acts without spending the commit.
    let mut leases = Leases(vec![
        Lease { site: "shop.example.com".into(), tier: Tier::Commit, expires_at_ms: NOW + 10 },
        Lease { site: "shop.example.com".into(), tier: Tier::Act, expires_at_ms: NOW + 10 },
    ]);
    assert_eq!(leases.authorize("shop.example.com", Tier::Act, NOW), Ok(None));
    assert_eq!(leases.0.len(), 2);
}

// ── Differential parity & interleaved release benchmarks ────────────────────

mod perf_parity {
    use super::*;
    use std::net::{Ipv4Addr, Ipv6Addr};

    fn before_normalize_host(host: &str) -> Option<String> {
        let h = host.trim().trim_end_matches('.');
        if h.is_empty() {
            return None;
        }
        let bare = h.strip_prefix('[').and_then(|rest| rest.strip_suffix(']')).unwrap_or(h);
        if let Ok(ip) = bare.parse::<Ipv6Addr>() {
            return Some(ip.to_string());
        }
        if bare.len() != h.len() {
            return None;
        }
        match url::Host::parse(h).ok()? {
            url::Host::Domain(domain) => Some(domain),
            url::Host::Ipv4(ip) => Some(ip.to_string()),
            url::Host::Ipv6(ip) => Some(ip.to_string()),
        }
    }

    fn before_is_ip(host: &str) -> bool {
        host.parse::<Ipv4Addr>().is_ok() || host.parse::<Ipv6Addr>().is_ok()
    }

    fn before_site_of(host: &str) -> String {
        let Some(h) = before_normalize_host(host) else {
            return host.trim().to_ascii_lowercase();
        };
        if before_is_ip(&h) || !h.contains('.') {
            return h;
        }
        let known = psl::suffix(h.as_bytes()).is_some_and(|suffix| suffix.is_known());
        if !known {
            return h;
        }
        match psl::domain(h.as_bytes())
            .and_then(|domain| std::str::from_utf8(domain.as_bytes()).ok())
        {
            Some(domain) => domain.to_owned(),
            None => h,
        }
    }

    fn before_grant_site(input: &str) -> Result<String, GrantError> {
        let refuse =
            || GrantError(format!("site: expected a domain such as github.com, got {input:?}"));
        let text = input.trim();
        let rest = text.split_once("://").map_or(text, |(_, rest)| rest);
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        let host_port = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
        let host = if host_port.starts_with('[') {
            host_port.split_inclusive(']').next().unwrap_or("")
        } else {
            host_port.split(':').next().unwrap_or("")
        };
        if host.is_empty()
            || host.contains('*')
            || host.chars().any(|c| c.is_whitespace() || c.is_control())
            || host.starts_with('.')
        {
            return Err(refuse());
        }
        let host = before_normalize_host(host).ok_or_else(refuse)?;
        let ip = host.parse::<std::net::IpAddr>().is_ok();
        if !ip && host != "localhost" && (!host.contains('.') || site::is_public_suffix(&host)) {
            return Err(GrantError(format!("site: {host:?} is a public suffix, not one site")));
        }
        let site = before_site_of(&host);
        if !ip && site::is_public_suffix(&site) {
            return Err(GrantError(format!("site: {site:?} is a public suffix, not one site")));
        }
        Ok(site)
    }

    fn before_lease_for<'a>(leases: &'a Leases, host: &str, now_ms: u64) -> Option<&'a Lease> {
        let site = before_site_of(host);
        leases
            .0
            .iter()
            .filter(move |lease| lease.live_at(now_ms) && before_site_of(&lease.site) == site)
            .max_by_key(|lease| lease.tier)
    }

    fn before_sign_in_wall(signal: WallSignal<'_>) -> Option<String> {
        const SEGMENTS: &[&str] = &[
            "login",
            "log-in",
            "signin",
            "sign-in",
            "sign_in",
            "auth",
            "authorize",
            "oauth",
            "oauth2",
            "sso",
            "saml",
            "session",
            "sessions",
            "challenge",
        ];
        const HOST_LABELS: &[&str] = &["accounts", "login", "signin", "auth", "sso", "id", "idp"];
        let names_sign_in = |url: &str| {
            let Ok(parsed) = url::Url::parse(url) else { return false };
            let host = parsed.host_str().unwrap_or("").to_ascii_lowercase();
            let first_label = host.split('.').next().unwrap_or("");
            if host.contains('.') && HOST_LABELS.contains(&first_label) {
                return true;
            }
            parsed.path_segments().is_some_and(|segments| {
                segments.enumerate().any(|(index, segment)| {
                    let lower = segment.to_ascii_lowercase();
                    SEGMENTS.contains(&lower.as_str()) && (index == 0 || lower == segment)
                })
            })
        };
        let (url, is_wall) = match signal {
            WallSignal::LeaseRefused { url } => (url, true),
            WallSignal::Page { url, password_field } => (url, password_field || names_sign_in(url)),
        };
        if !is_wall {
            return None;
        }
        let parsed = url::Url::parse(url).ok()?;
        if !matches!(parsed.scheme(), "http" | "https") {
            return None;
        }
        before_grant_site(parsed.host_str()?).ok()
    }

    #[test]
    fn differential_parity_hosts_sites_grants_and_walls() {
        let hosts = [
            "",
            "   ",
            ".",
            "..",
            "github.com",
            "www.GitHub.com.",
            "api.sub.bbc.co.uk",
            "alice.co.ke",
            "co.ke",
            "com",
            "github.io",
            "a.b.github.io",
            "localhost",
            "LOCALHOST.",
            "127.0.0.1",
            "127.0.0.1.",
            "0177.0.0.1",
            "127.1",
            "2130706433",
            "0x7f.1",
            "::1",
            "[::1]",
            "[::1",
            "::1]",
            "[2001:db8::1]",
            "münchen.de",
            "bücher.de",
            "xn--mnchen-3ya.de",
            "XN--MNCHEN-3YA.DE",
            "xn--invalid---punycode.com",
            "a.corp.unknowntld-xyz",
            "a..b.com",
            ".leading.com",
            "-dash.com",
            "dash-.com",
            "ab--cd.example.com",
            "has space.com",
            "bad%20host.com",
            "*.github.com",
            "https://www.GitHub.com/login?x=1",
            "user@gist.github.com:443",
            "http://[::1]:8080/path",
            "https://münchen.de/path",
            "a_b.example.com",
            "123.example.com",
            "example.123",
        ];

        let mut fnv_before = 0xcbf2_9ce4_8422_2325_u64;
        let mut fnv_after = 0xcbf2_9ce4_8422_2325_u64;
        let mix = |mut h: u64, s: &str| {
            for &b in s.as_bytes() {
                h ^= u64::from(b);
                h = h.wrapping_mul(0x0000_0100_0000_01b3);
            }
            h ^ 0x55
        };

        for h in hosts {
            let nb = before_normalize_host(h);
            let na = normalize_host(h);
            assert_eq!(na, nb, "normalize_host mismatch for {h:?}");

            let sb = before_site_of(h);
            let sa = site_of(h);
            assert_eq!(sa, sb, "site_of mismatch for {h:?}");
            fnv_before = mix(fnv_before, &sb);
            fnv_after = mix(fnv_after, &sa);

            let gb = before_grant_site(h);
            let ga = grant_site(h);
            assert_eq!(ga, gb, "grant_site mismatch for {h:?}");
        }
        assert_eq!(fnv_before, fnv_after);

        let urls = [
            "https://github.com/manaflow-ai/cmux",
            "https://github.com/login",
            "https://github.com/Login",
            "https://en.wikipedia.org/wiki/Login",
            "https://en.wikipedia.org/wiki/login",
            "https://accounts.google.com/v3/signin/identifier",
            "https://ACCOUNTS.Google.com/x",
            "https://example.com:8443/oauth/authorize?client_id=x#frag",
            "https://example.com/a/../login",
            "https://example.com/login/..",
            "https://münchen.de/login",
            "http://[::1]:8080/login",
            "https://user:pass@github.com/login",
            "https://github.com\\login",
            "https://github.com/%6login",
            "  https://github.com/login  ",
            "about:blank",
            "file:///Users/x/login.html",
            "https://com/login",
            "not a url",
            "https://example.com:99999/login",
        ];
        for url in urls {
            for sig in [
                WallSignal::LeaseRefused { url },
                WallSignal::Page { url, password_field: false },
                WallSignal::Page { url, password_field: true },
            ] {
                assert_eq!(
                    sign_in_wall(sig),
                    before_sign_in_wall(sig),
                    "sign_in_wall mismatch for {sig:?}"
                );
            }
        }

        // Tie-break parity on Leases::lease_for with equal tiers & Unicode/uppercase stored rows.
        let leases = Leases(vec![
            Lease { site: "github.com".into(), tier: Tier::Read, expires_at_ms: NOW + 10 },
            Lease { site: "WWW.GITHUB.COM".into(), tier: Tier::Read, expires_at_ms: NOW + 99 },
            Lease { site: "bücher.de".into(), tier: Tier::Act, expires_at_ms: NOW + 50 },
            Lease { site: "alice.co.ke".into(), tier: Tier::Act, expires_at_ms: NOW + 50 },
            Lease { site: "linear.app".into(), tier: Tier::Commit, expires_at_ms: NOW - 1 },
        ]);
        for host in [
            "api.github.com",
            "github.com",
            "xn--bcher-kva.de",
            "sub.bücher.de",
            "bob.co.ke",
            "www.alice.co.ke",
            "linear.app",
            "evil.com",
        ] {
            assert_eq!(
                leases.lease_for(host, NOW),
                before_lease_for(&leases, host, NOW),
                "lease_for mismatch for {host:?}"
            );
        }
    }

    #[test]
    #[ignore]
    fn bench_browser_grants_interleaved() {
        use std::hint::black_box;
        use std::time::Instant;

        let leases = Leases(vec![
            Lease { site: "linear.app".into(), tier: Tier::Act, expires_at_ms: NOW + 1000 },
            Lease { site: "figma.com".into(), tier: Tier::Read, expires_at_ms: NOW + 1000 },
            Lease { site: "notion.so".into(), tier: Tier::Act, expires_at_ms: NOW + 1000 },
            Lease { site: "slack.com".into(), tier: Tier::Read, expires_at_ms: NOW + 1000 },
            Lease { site: "vercel.com".into(), tier: Tier::Act, expires_at_ms: NOW + 1000 },
            Lease { site: "stripe.com".into(), tier: Tier::Read, expires_at_ms: NOW + 1000 },
            Lease { site: "cloudflare.com".into(), tier: Tier::Act, expires_at_ms: NOW + 1000 },
            Lease { site: "datadoghq.com".into(), tier: Tier::Read, expires_at_ms: NOW + 1000 },
            Lease { site: "sentry.io".into(), tier: Tier::Read, expires_at_ms: NOW + 1000 },
            Lease { site: "github.com".into(), tier: Tier::Act, expires_at_ms: NOW + 1000 },
        ]);
        let test_hosts = [
            "api.github.com",
            "www.bbc.co.uk",
            "app.linear.app",
            "docs.rs",
            "sub.alice.co.ke",
            "127.0.0.1",
        ];
        let test_urls = [
            "https://github.com/manaflow-ai/cmux/pull/12345",
            "https://docs.rs/serde_json/latest/serde_json/",
            "https://news.ycombinator.com/item?id=42",
            "https://accounts.google.com/v3/signin/identifier",
            "https://app.slack.com/sign-in",
            "https://en.wikipedia.org/wiki/Login",
        ];

        let run_interleaved =
            |name: &str, iters: usize, before: &dyn Fn() -> u64, after: &dyn Fn() -> u64| {
                for _ in 0..500 {
                    black_box(before());
                    black_box(after());
                }
                let rounds = 9;
                let mut b_ns = Vec::with_capacity(rounds);
                let mut a_ns = Vec::with_capacity(rounds);
                for r in 0..rounds {
                    if r % 2 == 0 {
                        let t0 = Instant::now();
                        let mut acc = 0_u64;
                        for _ in 0..iters {
                            acc ^= black_box(before());
                        }
                        black_box(acc);
                        b_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);

                        let t1 = Instant::now();
                        let mut acc2 = 0_u64;
                        for _ in 0..iters {
                            acc2 ^= black_box(after());
                        }
                        black_box(acc2);
                        a_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);
                    } else {
                        let t1 = Instant::now();
                        let mut acc2 = 0_u64;
                        for _ in 0..iters {
                            acc2 ^= black_box(after());
                        }
                        black_box(acc2);
                        a_ns.push(t1.elapsed().as_nanos() as f64 / iters as f64);

                        let t0 = Instant::now();
                        let mut acc = 0_u64;
                        for _ in 0..iters {
                            acc ^= black_box(before());
                        }
                        black_box(acc);
                        b_ns.push(t0.elapsed().as_nanos() as f64 / iters as f64);
                    }
                }
                b_ns.sort_by(f64::total_cmp);
                a_ns.sort_by(f64::total_cmp);
                let bm = b_ns[rounds / 2];
                let am = a_ns[rounds / 2];
                println!("BENCH {name}: before={bm:.1}ns after={am:.1}ns speedup={:.2}x", bm / am);
            };

        run_interleaved(
            "browser_grants::site_of(6_hosts)",
            20_000,
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += before_site_of(h).len() as u64;
                }
                s
            },
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += site_of(h).len() as u64;
                }
                s
            },
        );
        run_interleaved(
            "browser_grants::grant_site(6_hosts)",
            20_000,
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += before_grant_site(h).map_or(0, |v| v.len() as u64);
                }
                s
            },
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += grant_site(h).map_or(0, |v| v.len() as u64);
                }
                s
            },
        );
        run_interleaved(
            "browser_grants::Leases::lease_for(10_leases)",
            10_000,
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += u64::from(before_lease_for(black_box(&leases), h, NOW).is_some());
                }
                s
            },
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += u64::from(black_box(&leases).lease_for(h, NOW).is_some());
                }
                s
            },
        );
        run_interleaved(
            "browser_grants::Leases::refusal_for(10_leases)",
            10_000,
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    let site = before_site_of(h);
                    let r = match before_lease_for(black_box(&leases), h, NOW) {
                        None => Some(format!(
                            "{site} is not lent to this session (no live browser grant on the person's profile)"
                        )),
                        Some(lease) if lease.tier < Tier::Act => Some(format!(
                            "{site} is lent to this session for {} only; this needs a {} grant",
                            lease.tier.as_str(),
                            Tier::Act.as_str()
                        )),
                        Some(_) => None,
                    };
                    s += u64::from(r.is_none());
                }
                s
            },
            &|| {
                let mut s = 0_u64;
                for h in black_box(&test_hosts) {
                    s += u64::from(black_box(&leases).refusal_for(h, Tier::Act, NOW).is_none());
                }
                s
            },
        );
        run_interleaved(
            "browser_grants::sign_in_wall(6_urls)",
            15_000,
            &|| {
                let mut s = 0_u64;
                for url in black_box(&test_urls) {
                    s += before_sign_in_wall(WallSignal::Page { url, password_field: false })
                        .map_or(0, |v| v.len() as u64);
                }
                s
            },
            &|| {
                let mut s = 0_u64;
                for url in black_box(&test_urls) {
                    s += sign_in_wall(WallSignal::Page { url, password_field: false })
                        .map_or(0, |v| v.len() as u64);
                }
                s
            },
        );
    }
}

#[test]
fn live_sites_dedups_and_site_handles_empty_utf8_and_punycode() {
    let leases = Leases(vec![
        Lease { site: "github.com".into(), tier: Tier::Read, expires_at_ms: 100 },
        Lease { site: "github.com".into(), tier: Tier::Act, expires_at_ms: 200 },
        Lease { site: "linear.app".into(), tier: Tier::Read, expires_at_ms: 50 },
        Lease { site: "docs.rs".into(), tier: Tier::Read, expires_at_ms: 200 },
    ]);
    assert_eq!(leases.live_sites(75), vec!["docs.rs", "github.com"]);
    assert!(leases.live_sites(200).is_empty());

    assert!(grant_site("").is_err());
    assert!(grant_site("   ").is_err());
    assert_eq!(grant_site("XN--BCHER-KVA.example.com").unwrap(), "example.com");
    assert_eq!(grant_site("café.example.com").unwrap(), "example.com");
}
