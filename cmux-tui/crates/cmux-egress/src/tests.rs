use super::*;

#[cfg(feature = "http")]
use std::sync::Arc;

#[cfg(feature = "http")]
use reqwest::dns::{Addrs, Name, Resolve, Resolving};

#[test]
fn the_audit_keeps_allowed_and_refused_connections() {
    set_mode(Mode::Enforce);
    assert!(check("https://cloud-api.cmux.dev/v1", "cmux_egress::tests::audit").is_ok());
    assert!(check("audit-gate-test.org", "cmux_egress::tests::audit").is_err());
    assert!(check("cloud-api.cmux.dev", "cmux_egress::tests::audit").is_ok());
    let mine: Vec<AuditEntry> =
        audit().into_iter().filter(|e| e.site == "cmux_egress::tests::audit").collect();
    assert_eq!(
        mine,
        vec![
            AuditEntry {
                host: "audit-gate-test.org".into(),
                site: "cmux_egress::tests::audit",
                verdict: Verdict::Unlisted,
                refused: true,
            },
            AuditEntry {
                host: "cloud-api.cmux.dev".into(),
                site: "cmux_egress::tests::audit",
                verdict: Verdict::Listed,
                refused: false,
            },
        ]
    );
}

#[test]
fn an_audit_line_is_one_json_object() {
    let entry =
        AuditEntry { host: "a\"b".into(), site: "s", verdict: Verdict::Unlisted, refused: true };
    assert_eq!(
        audit_line(&entry, Mode::Enforce, 7),
        "{\"ts\":7,\"host\":\"a\\\"b\",\"site\":\"s\",\"verdict\":\"unlisted\",\"mode\":\"enforce\",\"refused\":true}\n"
    );
}

#[test]
fn listed_hosts_and_patterns_pass() {
    assert_eq!(verdict("cloud-api.cmux.dev"), Verdict::Listed);
    assert_eq!(verdict("https://Cloud-API.cmux.dev:443/v1/x?y"), Verdict::Listed);
    assert_eq!(verdict("acme.atlassian.net"), Verdict::Listed);
    assert_eq!(verdict("atlassian.net"), Verdict::Unlisted);
    assert_eq!(verdict("a.b.atlassian.net"), Verdict::Unlisted);
    assert_eq!(verdict("cmux-api-preview-42.debussy.workers.dev"), Verdict::Listed);
    assert_eq!(verdict("other-42.debussy.workers.dev"), Verdict::Unlisted);
    assert_eq!(verdict("ts.net.evil-gate-test.org"), Verdict::Unlisted);
}

#[test]
fn local_and_reserved_pass() {
    for host in [
        "127.0.0.1",
        "http://[::1]:8080/",
        "localhost",
        "app.localhost",
        "x.test",
        "example.com",
        "mac-mini",
        "http://devbox:3000/",
        "mac.tail1234.ts.net",
        "git.corp.internal",
        "nas.lan",
    ] {
        assert_eq!(verdict(host), Verdict::Local, "{host}");
    }
}

#[test]
fn named_hosts_pass_and_the_rest_are_refused() {
    set_mode(Mode::Enforce);
    assert_eq!(verdict("git.self-hosted-gate-test.org"), Verdict::Unlisted);
    let refused = check("https://evil-gate-test.org/x", "cmux_egress::tests").unwrap_err();
    assert_eq!(refused.host, "evil-gate-test.org");
    assert!(unlisted().contains(&("evil-gate-test.org".to_owned(), "cmux_egress::tests")));
    allow_named("https://user@git.self-hosted-gate-test.org:8443/repo");
    assert_eq!(verdict("git.self-hosted-gate-test.org"), Verdict::Named);
    set_mode(Mode::Log);
    assert!(check("evil-gate-test.org", "cmux_egress::tests").is_ok());
    set_mode(Mode::Enforce);
}

#[test]
fn star_matches_within_one_label() {
    assert!(label_matches("cmux-api-preview-*", "cmux-api-preview-7"));
    assert!(!label_matches("cmux-api-preview-*", "cmux-api-preview-"));
    assert!(label_matches("*", "anything"));
    assert!(!label_matches("*", ""));
    assert!(label_matches("a*b*c", "a-x-b-y-c"));
    assert!(!label_matches("a*b*c", "a-x-c"));
}

#[cfg(feature = "http")]
#[tokio::test]
async fn a_gated_client_refuses_before_resolving() {
    set_mode(Mode::Enforce);
    let client = client_builder("cmux_egress::tests").build().unwrap();
    let err = client.get("https://refused-gate-test.org/").send().await.unwrap_err();
    let mut source: Option<&(dyn Error + 'static)> = Some(&err);
    let mut found = false;
    while let Some(e) = source {
        found |= e.downcast_ref::<Refused>().is_some();
        source = e.source();
    }
    assert!(found, "{err:?}");
}

#[cfg(feature = "http")]
#[tokio::test]
async fn a_wrapped_resolver_is_asked_only_for_passing_hosts() {
    use std::sync::atomic::AtomicUsize;
    #[derive(Clone)]
    struct Counting(Arc<AtomicUsize>);
    impl Resolve for Counting {
        fn resolve(&self, _: Name) -> Resolving {
            self.0.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { Ok(Box::new(Vec::new().into_iter()) as Addrs) })
        }
    }
    set_mode(Mode::Enforce);
    let asked = Arc::new(AtomicUsize::new(0));
    let client =
        client_builder_with("cmux_egress::tests", Counting(asked.clone())).build().unwrap();
    assert!(client.get("https://refused-wrap-test.org/").send().await.is_err());
    assert_eq!(asked.load(Ordering::SeqCst), 0);
    let _ = client.get("https://cloud-api.cmux.dev/").send().await;
    assert_eq!(asked.load(Ordering::SeqCst), 1);
}

#[cfg(feature = "http")]
fn test_env(pairs: &[(&str, &str)]) -> Env {
    let pairs: Vec<(String, String)> =
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    Arc::new(move |name| pairs.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone()))
}

#[cfg(feature = "http")]
#[test]
fn the_proxy_is_picked_only_for_passing_hosts() {
    set_mode(Mode::Enforce);
    let env = test_env(&[
        ("HTTPS_PROXY", "http://proxy.corp-gate-test.org:3128"),
        ("http_proxy", "proxy.corp-gate-test.org:8080"),
        ("NO_PROXY", "localhost, .cmux.dev ,example.com"),
    ]);
    let site = "cmux_egress::tests";
    let url = |u: &str| reqwest::Url::parse(u).unwrap();
    let refused = gated_proxy(&url("https://refused-proxy-test.org/x"), site, &env).unwrap();
    assert_eq!(refused.host_str(), Some("refused-proxy-test.org.egress-refused.cmux.invalid"));
    let picked = gated_proxy(&url("https://api.github.com/x"), site, &env).unwrap();
    assert_eq!(picked.as_str(), "http://proxy.corp-gate-test.org:3128/");
    let picked = gated_proxy(&url("http://api.github.com/x"), site, &env).unwrap();
    assert_eq!(picked.port(), Some(8080));
    assert_eq!(gated_proxy(&url("https://cloud-api.cmux.dev/"), site, &env), None);
    assert_eq!(gated_proxy(&url("http://example.com/"), site, &env), None);
    assert_eq!(gated_proxy(&url("https://api.github.com/"), site, &test_env(&[])), None);
    // NO_PROXY never sends a refused host direct.
    let star = test_env(&[("NO_PROXY", "*"), ("ALL_PROXY", "socks5://127.0.0.1:1080")]);
    let refused = gated_proxy(&url("https://refused-proxy-test.org/"), site, &star).unwrap();
    assert_eq!(
        refused_by_proxy(refused.host_str().unwrap()).as_deref(),
        Some("refused-proxy-test.org")
    );
}

#[cfg(feature = "http")]
#[tokio::test]
async fn a_proxied_client_never_sends_a_refused_request_to_the_proxy() {
    use std::sync::atomic::AtomicUsize;
    set_mode(Mode::Enforce);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy = format!("http://{}", listener.local_addr().unwrap());
    let accepted = Arc::new(AtomicUsize::new(0));
    let counter = accepted.clone();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            counter.fetch_add(1, Ordering::SeqCst);
            drop(stream);
        }
    });
    let site = "cmux_egress::tests";
    let env = test_env(&[("HTTPS_PROXY", &proxy)]);
    // A proxy the caller adds after the gate's must not see the refused host either.
    // This builds reqwest directly, not through client_builder, so it installs the provider itself
    // (it panicked whenever it ran before any test that had).
    install_crypto_provider();
    let client = reqwest::Client::builder()
        .dns_resolver(Arc::new(Gate::new(site)))
        .proxy(gated_proxy_matcher(site, env.clone()))
        .proxy(reqwest::Proxy::all(&proxy).unwrap())
        .build()
        .unwrap();
    let err = client.get("https://refused-proxied-test.org/").send().await.unwrap_err();
    let mut source: Option<&(dyn Error + 'static)> = Some(&err);
    let mut found = None;
    while let Some(e) = source {
        found = found.or_else(|| e.downcast_ref::<Refused>().map(|r| r.host.clone()));
        source = e.source();
    }
    // The refusal names the refused host, not the proxy it was sent to (2026-11-29 walk 46235855544).
    assert_eq!(found.as_deref(), Some("refused-proxied-test.org"), "{err:?}");
    assert_eq!(accepted.load(Ordering::SeqCst), 0);
    // A listed host does go to the proxy (which hangs up).
    let _ = client.get("https://api.github.com/").send().await;
    assert!(accepted.load(Ordering::SeqCst) >= 1);
}

#[test]
fn a_session_host_passes_only_while_its_guard_lives() {
    let presigned = "https://bucket.minio.session-gate-test.org/obj?X-Amz-Signature=s";
    assert_eq!(verdict(presigned), Verdict::Unlisted);
    let guard = allow_session(presigned, "https://cloud-api.cmux.dev");
    assert!(guard.granted());
    let again = allow_session("bucket.minio.session-gate-test.org", "cloud-api.cmux.dev");
    assert_eq!(verdict(presigned), Verdict::Session);
    drop(guard);
    assert_eq!(verdict(presigned), Verdict::Session);
    drop(again);
    assert_eq!(verdict(presigned), Verdict::Unlisted);
    // An answer from a host the gate refuses grants nothing.
    let forged = allow_session(presigned, "https://evil-session-test.org");
    assert!(!forged.granted());
    assert_eq!(verdict(presigned), Verdict::Unlisted);
}

#[cfg(feature = "ws")]
#[tokio::test]
async fn a_websocket_to_an_unlisted_host_is_refused_before_connecting() {
    set_mode(Mode::Enforce);
    let err = ws::connect_async("wss://refused-ws-test.org/socket", "cmux_egress::tests")
        .await
        .unwrap_err();
    let text = err.to_string();
    assert!(text.contains("refused-ws-test.org"), "{text}");
    assert!(ws::checked("ws://127.0.0.1:9/x", "cmux_egress::tests").is_ok());
}

#[test]
fn the_environments_proxy_passes_and_only_it() {
    set_mode(Mode::Enforce);
    let proxy = "proxy.corp-egress-proxy-test.org";
    assert!(check(proxy, "test").is_err());
    allow_proxies_from(|key| {
        (key == "https_proxy").then(|| format!("http://user:secret@{proxy}:3128"))
    });
    assert_eq!(verdict(proxy), Verdict::Named);
    assert!(check(proxy, "test").is_ok());
    assert!(check("unrelated.corp-egress-proxy-test.org", "test").is_err());
    allow_proxies_from(|_| Some("  ".to_owned()));
    assert!(check("unrelated.corp-egress-proxy-test.org", "test").is_err());
}

/// A github.com release download redirects to GitHub's asset hosts; those hops pass in
/// enforce mode, and another githubusercontent host does not.
#[test]
fn github_download_redirects_pass() {
    set_mode(Mode::Enforce);
    for host in GITHUB_DOWNLOAD_REDIRECTS {
        assert_eq!(verdict(host), Verdict::Listed, "{host}");
        assert!(check(&format!("https://{host}/x"), "cmux_egress::tests").is_ok());
    }
    assert_eq!(verdict("unrelated.githubusercontent.com"), Verdict::Unlisted);
}

/// NIGHTLY, DEV and staging bundles enforce; stable, rc and anything else keep the build default.
#[test]
fn a_bundle_id_names_its_build_channel_mode() {
    for id in [
        "com.cmuxterm.app.nightly",
        "com.cmuxterm.app.nightly.cmux-next",
        "com.cmuxterm.app.debug",
        "com.cmuxterm.app.debug.my-tag",
        "com.cmuxterm.app.staging",
        "com.cmuxterm.app.staging.t1",
        "com.cmuxterm.app.other",
    ] {
        assert_eq!(bundle_mode(id), Some(Mode::Enforce), "{id}");
    }
    for id in [
        "com.cmuxterm.app",
        "com.cmuxterm.app.rc",
        "com.cmuxterm.app.rc.next",
        "com.example.app",
        "",
        "com.cmuxterm.app.",
    ] {
        assert_eq!(bundle_mode(id), None, "{id}");
    }
}

/// A binary in `Foo.app/Contents/Resources/bin` (directly or through a symlink) reads the app's bundle id.
#[test]
fn a_bundled_binary_reads_its_app_bundle_id() {
    let root = std::env::temp_dir().join(format!("cmux-egress-bundle-{}", std::process::id()));
    let bin = root.join("cmux NIGHTLY.app/Contents/Resources/bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(
        root.join("cmux NIGHTLY.app/Contents/Info.plist"),
        "<plist><dict>\n\t<key>CFBundleName</key>\n\t<string>cmux</string>\n\t<key>CFBundleIdentifier</key>\n\t<string>com.cmuxterm.app.nightly</string>\n</dict></plist>",
    )
    .unwrap();
    let exe = bin.join("cmux");
    std::fs::write(&exe, "").unwrap();
    assert_eq!(bundle_id_of_exe(&exe).as_deref(), Some("com.cmuxterm.app.nightly"));
    #[cfg(unix)]
    {
        let link = root.join("cmux-link");
        std::os::unix::fs::symlink(&exe, &link).unwrap();
        assert_eq!(bundle_id_of_exe(&link).as_deref(), Some("com.cmuxterm.app.nightly"));
    }
    let loose = root.join("loose-cmux");
    std::fs::write(&loose, "").unwrap();
    assert_eq!(bundle_id_of_exe(&loose), None);
    std::fs::remove_dir_all(&root).unwrap();
}

#[cfg(feature = "http")]
#[test]
fn a_refused_proxy_name_stands_for_its_host_and_nothing_else() {
    assert_eq!(refused_by_proxy("x.org.egress-refused.cmux.invalid").as_deref(), Some("x.org"));
    assert_eq!(refused_by_proxy(REFUSED_PROXY_HOST).as_deref(), Some(REFUSED_PROXY_HOST));
    assert_eq!(refused_by_proxy("api.github.com"), None);
    assert_eq!(refused_by_proxy("xegress-refused.cmux.invalid"), None);
    let long = format!("{}.org", "a".repeat(240));
    assert_eq!(refused_proxy(&long).unwrap().host_str(), Some(REFUSED_PROXY_HOST));
}

/// `mode_source_for` names the input `mode` reads: a mode word in `CMUX_EGRESS` first, then a
/// debug build, then a NIGHTLY/DEV/staging bundle, else the release default.
#[test]
fn the_mode_source_follows_the_order_mode_reads() {
    let root = std::env::temp_dir().join(format!("cmux-egress-source-{}", std::process::id()));
    let plist = |app: &str, id: &str| {
        let bin = root.join(app).join("Contents/Resources/bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(
            root.join(app).join("Contents/Info.plist"),
            format!(
                "<plist><dict><key>CFBundleIdentifier</key><string>{id}</string></dict></plist>"
            ),
        )
        .unwrap();
        let exe = bin.join("cmux");
        std::fs::write(&exe, "").unwrap();
        exe
    };
    let nightly = plist("cmux NIGHTLY.app", "com.cmuxterm.app.nightly");
    let stable = plist("cmux.app", "com.cmuxterm.app");
    assert_eq!(
        mode_source_for(Some("enforce"), false, Some(&stable)),
        ModeSource::Env("enforce".into())
    );
    assert_eq!(mode_source_for(Some("bogus"), true, None), ModeSource::Debug);
    assert_eq!(
        mode_source_for(None, false, Some(&nightly)),
        ModeSource::Bundle("com.cmuxterm.app.nightly".into())
    );
    assert_eq!(
        mode_source_for(None, false, Some(&stable)),
        ModeSource::Default(Some("com.cmuxterm.app".into()))
    );
    assert_eq!(mode_source_for(None, false, None), ModeSource::Default(None));
    assert_eq!(ModeSource::Bundle(String::new()).kind(), "bundle");
    std::fs::remove_dir_all(&root).unwrap();
}

#[test]
fn http_and_ws_deps_are_gated_behind_features() {
    let manifest = include_str!("../Cargo.toml");
    let deps = manifest.split_once("[dependencies]").expect("Cargo.toml missing [dependencies]").1;
    for dep in ["reqwest", "rustls", "tokio", "tokio-tungstenite"] {
        let needle = format!("\"dep:{dep}\"");
        assert!(manifest.contains(&needle), "Cargo.toml must gate {dep} via {needle}");
        let dep_line = deps
            .lines()
            .find(|line| line.trim().starts_with(&format!("{dep} =")))
            .unwrap_or_else(|| panic!("Cargo.toml missing {dep}"));
        assert!(
            dep_line.contains("optional = true"),
            "Cargo.toml {dep} must be optional = true so lean callers skip it: {dep_line}"
        );
    }
}

#[test]
fn label_matches_matches_recursive_reference_exhaustively() {
    fn ref_glob(pattern: &[u8], label: &[u8]) -> bool {
        match pattern.split_first() {
            None => label.is_empty(),
            Some((b'*', rest)) => {
                (1..=label.len()).any(|at| label.get(at..).is_some_and(|tail| ref_glob(rest, tail)))
            }
            Some((c, rest)) => {
                label.split_first().is_some_and(|(first, tail)| first == c && ref_glob(rest, tail))
            }
        }
    }

    let patterns = [
        "", "a", "abc", "*", "**", "***", "a*", "*a", "a*b", "*a*b", "*a*b*", "a*b*c", "*ab*c",
        "a**b",
    ];
    let alphabet = [b'a', b'b', b'c', b'x'];
    let mut labels = vec![String::new()];
    let mut cur = vec![String::new()];
    for _ in 0..5 {
        let mut next = Vec::with_capacity(cur.len() * alphabet.len());
        for s in &cur {
            for &ch in &alphabet {
                let mut t = s.clone();
                t.push(char::from(ch));
                next.push(t);
            }
        }
        labels.extend(next.iter().cloned());
        cur = next;
    }

    for pat in patterns {
        for label in &labels {
            assert_eq!(
                label_matches(pat, label),
                ref_glob(pat.as_bytes(), label.as_bytes()),
                "mismatch for pattern={pat:?} label={label:?}"
            );
        }
    }
}

#[test]
fn host_of_cow_is_local_mode_parse_and_audit_line_edge_cases() {
    // Borrowed fast path on lowercase hosts; owned only when uppercase is present.
    assert!(matches!(
        host_of_cow("https://api.github.com:443/repos/manaflow-ai/cmux?x=1#top"),
        Cow::Borrowed("api.github.com")
    ));
    assert!(matches!(
        host_of_cow("https://user@API.GitHub.COM:443/x"),
        Cow::Owned(ref s) if s == "api.github.com"
    ));
    assert!(matches!(host_of_cow("http://[::1]:8080/health"), Cow::Borrowed("::1")));
    assert!(matches!(host_of_cow("api.github.com..."), Cow::Borrowed("api.github.com")));

    // is_local boundaries: digit-prefixed non-IPs and partial suffixes must not match.
    assert!(is_local("127.0.0.1"));
    assert!(is_local("::1"));
    assert!(is_local("localhost"));
    assert!(is_local("devbox"));
    assert!(is_local("box.tail123.ts.net"));
    assert!(is_local("router.home.arpa"));
    assert!(is_local("example.com"));
    assert!(is_local("sub.example.com"));
    assert!(!is_local(""));
    assert!(!is_local("123.example.org"));
    assert!(!is_local("ts.net"));
    assert!(!is_local("home.arpa"));
    assert!(!is_local("notexample.com"));
    assert!(!is_local("api.github.com"));

    // Mode::parse case-insensitivity and whitespace handling.
    assert_eq!(Mode::parse("  EnFoRcE \n"), Some(Mode::Enforce));
    assert_eq!(Mode::parse("ON"), Some(Mode::Enforce));
    assert_eq!(Mode::parse(" 1 "), Some(Mode::Enforce));
    assert_eq!(Mode::parse("LoG"), Some(Mode::Log));
    assert_eq!(Mode::parse("OfF"), Some(Mode::Off));
    assert_eq!(Mode::parse("0"), Some(Mode::Off));
    assert_eq!(Mode::parse("strict"), None);

    // audit_line escapes quotes, backslashes, and all control bytes 0x00..0x20.
    let mut host = String::from("a\"b\\c");
    for b in 0u8..0x20 {
        host.push(char::from(b));
    }
    host.push_str("é");
    let entry = AuditEntry { host, site: "site\"\\1\n", verdict: Verdict::Unlisted, refused: true };
    let line = audit_line(&entry, Mode::Enforce, 42);
    assert!(line.ends_with('\n'));
    assert!(line.contains("\\\""));
    assert!(line.contains("\\\\"));
    assert!(line.contains("\\u0000"));
    assert!(line.contains("\\u000a"));
    assert!(line.contains("\\u001f"));
    assert!(line.contains("é"));
}

#[cfg(feature = "http")]
#[test]
fn no_proxy_covers_respects_dot_boundaries_and_case() {
    let env: Env = Arc::new(|key| match key {
        "NO_PROXY" => Some(" .Example.COM , CORP.LOCAL:8080 , internal.net ".to_owned()),
        _ => None,
    });
    assert!(http::no_proxy_covers("example.com", &env));
    assert!(http::no_proxy_covers("api.example.com", &env));
    assert!(!http::no_proxy_covers("notexample.com", &env));
    assert!(http::no_proxy_covers("corp.local", &env));
    assert!(http::no_proxy_covers("sub.corp.local", &env));
    assert!(http::no_proxy_covers("a.b.internal.net", &env));
    assert!(!http::no_proxy_covers("other.net", &env));
}
