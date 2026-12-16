use super::*;

#[test]
fn a_malformed_hello_is_not_a_version_refusal() {
    let frame = serde_json::to_vec(&ResponseEnvelope::success(
        id("cmux-1"),
        serde_json::json!({"negotiated_version": protocol::PROTOCOL_VERSION}),
    ))
    .expect("encode incomplete hello");
    let error = serde_json::from_slice::<ResponseEnvelope<HelloResult>>(&frame)
        .expect_err("hello requires a provider identity");
    assert!(matches!(
        ProviderClientError::from_hello_decode(&frame, error),
        ProviderClientError::Json(_)
    ));
}

/// hq RFD 0224: a provider that refuses the hello for its version is the typed refusal, from a
/// provider from before the range (`unsupported_version`) and from one after it.
#[test]
fn hello_refused_for_its_version_is_a_typed_version_incompatible() {
    for code in [ProviderErrorCode::UnsupportedVersion, ProviderErrorCode::VersionIncompatible] {
        let socket = TestSocket::bind();
        let listener = socket.listener();
        let sent_code = code.clone();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept control socket");
            let mut reader = BufReader::new(stream.try_clone().expect("clone control socket"));
            let request: RequestEnvelope = read_test_frame(&mut reader);
            let ProviderRequest::Hello(params) = &request.request else {
                panic!("first request was not hello");
            };
            assert!(params.client.supported_versions.contains(&protocol::PROTOCOL_VERSION));
            write_test_frame(
                &mut stream,
                &ResponseEnvelope::<HelloResult>::failure(
                    request.id,
                    ProviderError {
                        code: sent_code,
                        message: "provider speaks 7..=8".to_string(),
                        retryable: false,
                    },
                ),
            );
        });
        let Err(error) = ProviderClient::connect_authenticated(
            &socket.path,
            token("provider-secret"),
            client_descriptor(),
        ) else {
            panic!("a version refusal must not authenticate");
        };
        let ProviderClientError::VersionIncompatible(refusal, Some(message)) = &error else {
            panic!("expected the typed refusal for {code:?}, got {error:?}");
        };
        assert_eq!(refusal.ours, protocol::ProtocolRange::OURS);
        assert_eq!(message, "provider speaks 7..=8");
        let shown = error.to_string();
        assert!(shown.contains("update cmux or machine provider"), "{shown}");
        server.join().expect("join fake provider");
    }
}

/// hq RFD 0224: a response from outside this build's range fails the request with the typed
/// refusal naming the side to update, not a JSON decode error.
#[test]
fn a_response_from_outside_the_range_is_a_typed_version_incompatible() {
    let newer = protocol::PROTOCOL_MAX + 1;
    assert_incompatible_hello(newer, newer, protocol::UpdateSide::This, "update cmux");
}

#[test]
fn an_unsupported_negotiated_version_is_a_typed_version_incompatible() {
    assert_incompatible_hello(
        protocol::PROTOCOL_VERSION,
        protocol::PROTOCOL_MAX + 1,
        protocol::UpdateSide::This,
        "update cmux",
    );
    assert_incompatible_hello(
        protocol::PROTOCOL_VERSION,
        0,
        protocol::UpdateSide::Peer,
        "update machine provider",
    );
}

fn assert_incompatible_hello(
    version: u16,
    negotiated_version: u16,
    side: protocol::UpdateSide,
    action: &str,
) {
    let socket = TestSocket::bind();
    let listener = socket.listener();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().expect("accept control socket");
        let mut reader = BufReader::new(stream.try_clone().expect("clone control socket"));
        let request: RequestEnvelope = read_test_frame(&mut reader);
        write_test_frame(
            &mut stream,
            &serde_json::json!({
                "protocol": "cmux.machine-provider",
                "version": version,
                "id": request.id,
                "result": {
                    "provider_id": "p",
                    "provider_name": "P",
                    "negotiated_version": negotiated_version,
                },
            }),
        );
    });
    let Err(error) = ProviderClient::connect_authenticated(
        &socket.path,
        token("provider-secret"),
        client_descriptor(),
    ) else {
        panic!("a frame from outside the range must not authenticate");
    };
    let ProviderClientError::VersionIncompatible(refusal, None) = &error else {
        panic!("expected the typed refusal, got {error:?}");
    };
    assert_eq!(refusal.update(), side);
    assert_eq!(refusal.action(), action);
    server.join().expect("join fake provider");
}
