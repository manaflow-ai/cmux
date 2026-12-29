use super::*;

#[test]
fn catalog_matches_slice_one() {
    assert_eq!(catalog().len(), 6);
    assert_eq!(catalog()[1].default_url, Some("https://api.openai.com/v1"));
    assert_eq!(catalog()[4].wire, Wire::WhisperCpp);
}

#[test]
fn resolves_default_hosted_provider() {
    let resolved = ProviderConfig {
        id: ProviderId::OpenAi,
        url_override: None,
        model_override: None,
        has_key: true,
    }
    .resolve()
    .expect("default OpenAI endpoint resolves");
    assert_eq!(resolved.endpoint.as_ref().map(Url::as_str), Some("https://api.openai.com/v1"));
    assert_eq!(resolved.model.as_deref(), Some("gpt-4o-mini-transcribe"));
}

#[test]
fn refuses_key_on_remote_http() {
    let result = ProviderConfig {
        id: ProviderId::Custom,
        url_override: Some("http://voice.example.test/v1".into()),
        model_override: None,
        has_key: true,
    }
    .resolve();
    assert_eq!(result, Err(ResolveError::InsecureRemoteUrl));
}

#[test]
fn allows_keyless_private_http() {
    let resolved = ProviderConfig {
        id: ProviderId::Custom,
        url_override: Some("http://192.168.1.9:8000/v1".into()),
        model_override: None,
        has_key: false,
    }
    .resolve()
    .expect("keyless private server is allowed");
    assert_eq!(resolved.endpoint.as_ref().map(Url::as_str), Some("http://192.168.1.9:8000/v1"));
    assert!(build_request(&resolved, None, "clip.wav", b"RIFF").is_ok());
    assert_eq!(
        build_request(&resolved, Some("secret"), "clip.wav", b"RIFF").err(),
        Some(TranscriptionError::InvalidProvider(ResolveError::InsecureRemoteUrl))
    );
}

#[test]
fn refuses_keyless_remote_http() {
    let result = ProviderConfig {
        id: ProviderId::Custom,
        url_override: Some("http://voice.example.test/v1".into()),
        model_override: None,
        has_key: false,
    }
    .resolve();
    assert_eq!(result, Err(ResolveError::InsecureRemoteUrl));
}

#[test]
fn refuses_keyless_link_local_http() {
    for url in ["http://169.254.1.1/v1", "http://[fe80::1]/v1"] {
        let result = ProviderConfig {
            id: ProviderId::Custom,
            url_override: Some(url.into()),
            model_override: None,
            has_key: false,
        }
        .resolve();
        assert_eq!(result, Err(ResolveError::InsecureRemoteUrl), "{url}");
    }
}

#[test]
fn builds_openai_style_request_and_parses_text() {
    let resolved = ProviderConfig {
        id: ProviderId::OpenAi,
        url_override: None,
        model_override: None,
        has_key: true,
    }
    .resolve()
    .expect("provider resolves");
    assert_eq!(
        build_request(&resolved, None, "clip.wav", b"RIFF").err(),
        Some(TranscriptionError::InvalidProvider(ResolveError::MissingKey))
    );
    let request =
        build_request(&resolved, Some("secret"), "clip.wav", b"RIFF").expect("request builds");
    assert_eq!(request.url.as_str(), "https://api.openai.com/v1/audio/transcriptions");
    assert_eq!(request.model.as_deref(), Some("gpt-4o-mini-transcribe"));
    assert_eq!(parse_response(br#"{"text":"hello"}"#).expect("response parses").text, "hello");
    assert_eq!(parse_response(br#"{"text":"   "}"#), Err(TranscriptionError::BadResponse));
    assert_eq!(
        resolved.endpoint.as_ref().map(|endpoint| keychain_account(ProviderId::OpenAi, endpoint)),
        Some("openai@https://api.openai.com".to_owned())
    );
}

#[test]
fn maps_provider_failures_to_closed_set() {
    assert_eq!(
        classify_status(401),
        Err(TranscriptionError::Provider(ProviderStatus::Unauthorized))
    );
    assert_eq!(
        classify_status(429),
        Err(TranscriptionError::Provider(ProviderStatus::RateLimited))
    );
    assert_eq!(
        classify_status(503),
        Err(TranscriptionError::Provider(ProviderStatus::ProviderError))
    );
}

#[test]
fn discovery_404_and_405_are_optional_unsupported() {
    assert_eq!(classify_discovery_status(404), Err(DiscoveryStatus::Unsupported));
    assert_eq!(classify_discovery_status(405), Err(DiscoveryStatus::Unsupported));
}

#[test]
fn discovery_success_accepts_successful_responses() {
    assert_eq!(classify_discovery_status(200), Ok(()));
    assert_eq!(classify_discovery_status(204), Ok(()));
}

#[test]
fn discovery_failures_preserve_provider_categories() {
    assert_eq!(
        classify_discovery_status(401),
        Err(DiscoveryStatus::Provider(ProviderStatus::Unauthorized))
    );
    assert_eq!(
        classify_discovery_status(429),
        Err(DiscoveryStatus::Provider(ProviderStatus::RateLimited))
    );
    assert_eq!(
        classify_discovery_status(503),
        Err(DiscoveryStatus::Provider(ProviderStatus::ProviderError))
    );
}

#[test]
fn transcription_404_and_405_remain_bad_endpoint() {
    assert_eq!(
        classify_status(404),
        Err(TranscriptionError::Provider(ProviderStatus::BadEndpoint))
    );
    assert_eq!(
        classify_status(405),
        Err(TranscriptionError::Provider(ProviderStatus::BadEndpoint))
    );
}

#[test]
fn keychain_account_matches_origin_serialization_across_url_shapes() {
    let urls = [
        "https://api.openai.com/v1/audio",
        "https://api.openai.com:443/v1",
        "https://api.openai.com:8443/v1",
        "http://127.0.0.1:80/v1",
        "http://127.0.0.1:8000/v1",
        "http://[::1]:8080/inference",
        "http://[::1]:80/inference",
        "https://[::1]:443/v1",
        "https://[::1]:9443/v1",
        "ws://localhost:9000/stream",
        "wss://voice.example.test:443/stream",
        "ftp://files.example.test:21/dir",
        "ftp://files.example.test:2121/dir",
        "file:///tmp/local.wav",
        "data:text/plain,hello",
        "custom+scheme://host.example/path",
    ];
    for provider in [
        ProviderId::OnDevice,
        ProviderId::OpenAi,
        ProviderId::Groq,
        ProviderId::LocalServer,
        ProviderId::WhisperCpp,
        ProviderId::Custom,
    ] {
        for raw in urls {
            let url = Url::parse(raw).expect("valid test url");
            let expected = format!("{}@{}", provider.as_str(), url.origin().ascii_serialization());
            assert_eq!(keychain_account(provider, &url), expected, "{provider:?} {raw}");
        }
    }
}

#[test]
fn parse_response_matches_serde_json_on_edge_cases() {
    let cases: &[&[u8]] = &[
        br#"{"text":"hello world"}"#,
        br#"  { "text" : "trimmed json" }  "#,
        br#"{"text":"   "}"#,
        br#"{"text":""}"#,
        br#"{"text":"hello\nworld"}"#,
        br#"{"text":"\u0020\u00a0"}"#,
        br#"{"text":"caf\u00e9"}"#,
        "{\"text\":\"café 日本語\"}".as_bytes(),
        "{\"text\":\"\u{2003}\u{00a0}\"}".as_bytes(),
        br#"{"text":"hi","duration":1.5,"language":"en"}"#,
        br#"{"duration":1.5,"text":"hi"}"#,
        br#"{"text":"a","text":"b"}"#,
        br#"{"text":"bad\n"#,
        b"{\"text\":\"raw\nnewline\"}",
        b"{\"text\":\"\xff\xfe\"}",
        br#"{"other":"hi"}"#,
        br#"not json"#,
        br#"{"text":123}"#,
        br#"{"text":"ok"} trailing"#,
    ];
    for &body in cases {
        let reference = serde_json::from_slice::<TranscriptionResponse>(body)
            .map_err(|_| TranscriptionError::InvalidJson)
            .and_then(|resp| {
                if resp.text.trim().is_empty() {
                    Err(TranscriptionError::BadResponse)
                } else {
                    Ok(resp)
                }
            });
        assert_eq!(parse_response(body), reference, "body={:?}", String::from_utf8_lossy(body));
    }
}

#[test]
fn build_request_handles_long_paths_above_stack_cap() {
    let long_seg = "a".repeat(300);
    let resolved = ProviderConfig {
        id: ProviderId::Custom,
        url_override: Some(format!("https://voice.example.test/{long_seg}/")),
        model_override: Some("m".into()),
        has_key: true,
    }
    .resolve()
    .expect("long url resolves");
    let req = build_request(&resolved, Some("tok"), "a.wav", b"RIFF").expect("builds");
    assert_eq!(
        req.url.as_str(),
        format!("https://voice.example.test/{long_seg}/audio/transcriptions")
    );
}

#[test]
fn keychain_account_matches_origin_ascii_serialization_across_schemes_ports_and_hosts() {
    for raw in [
        "https://api.openai.com/v1",
        "https://api.openai.com:443/v1",
        "https://api.openai.com:8443/v1",
        "http://127.0.0.1:8000/v1",
        "http://127.0.0.1:80/v1",
        "http://[::1]:8080/inference",
        "data:text/plain,opaque",
    ] {
        let url = Url::parse(raw).expect("valid test url");
        let expected = format!("openai@{}", url.origin().ascii_serialization());
        assert_eq!(keychain_account(ProviderId::OpenAi, &url), expected, "{raw}");
    }
}
