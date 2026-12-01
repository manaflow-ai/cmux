//! Handshake refusals (crypto_refusal.rs): the reason reaches the client, an old peer on either
//! side behaves as before, and a refusal frame is never a Noise message.

use super::*;
use crate::connection::ConnectionError;
use tokio::sync::{Mutex, mpsc};

/// An in-memory link; closing it (or dropping it) ends the peer's stream.
struct Channel {
    out: StdMutex<Option<mpsc::UnboundedSender<Bytes>>>,
    inc: Mutex<mpsc::UnboundedReceiver<Bytes>>,
}

type StdMutex<T> = std::sync::Mutex<T>;

fn channel_pair() -> (Channel, Channel) {
    let (a_out, b_in) = mpsc::unbounded_channel();
    let (b_out, a_in) = mpsc::unbounded_channel();
    (
        Channel { out: StdMutex::new(Some(a_out)), inc: Mutex::new(a_in) },
        Channel { out: StdMutex::new(Some(b_out)), inc: Mutex::new(b_in) },
    )
}

#[async_trait]
impl FrameLink for Channel {
    fn description(&self) -> &str {
        "channel"
    }

    fn maximum_frame_bytes(&self) -> usize {
        NOISE_MAX_MESSAGE
    }

    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        // Like a socket, a send to a peer that already went away is buffered and lost, not an
        // error; only sending on a closed link fails.
        let out = self.out.lock().unwrap().clone().ok_or(LinkError::Closed)?;
        let _ = out.send(frame);
        Ok(())
    }

    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        Ok(self.inc.lock().await.recv().await)
    }

    async fn close(&self) -> Result<(), LinkError> {
        self.out.lock().unwrap().take();
        Ok(())
    }
}

/// Admits every device; knows no invitation, and with `lookup_fails` cannot look one up.
struct Auth {
    lookup_fails: bool,
}

#[async_trait]
impl ServerAuthenticator for Auth {
    async fn invitation_secret(&self, _id: &str) -> Result<Option<[u8; 32]>, CryptoError> {
        if self.lookup_fails {
            Err(CryptoError::Link("the invitation store is unavailable".into()))
        } else {
            Ok(None)
        }
    }

    async fn authorize(&self, _request: AuthRequest) -> Result<AuthGrant, String> {
        Ok(AuthGrant { device_id: "device".into(), ..Default::default() })
    }
}

// Kept on rustfmt's skip list so the gate's opt-out stays on the literal's first line.
#[rustfmt::skip]
fn client(
    identity: &StaticIdentity,
    expected: Option<[u8; 32]>,
    auth: ClientAuthMode,
) -> ClientHandshake {
    ClientHandshake { // struct-literal-ok: StaticIdentity has no default to derive one from
        identity: identity.clone(),
        expected_daemon: expected,
        auth,
        device_name: "client".into(),
        session: SessionId([7; 16]),
        lane: Lane::Control,
        lanes: vec![Lane::Control],
        generation: 1,
        connection_attempt: ConnectionAttemptId([3; 16]),
        resume: BTreeMap::new(),
        daemon_takes_ik: expected.is_some(),
        early: Vec::new(),
        handshake_timeout: Duration::from_secs(5),
    }
}

fn invitation() -> ClientAuthMode {
    ClientAuthMode::Invitation { id: "inv".into(), secret: Zeroizing::new([9; 32]) }
}

/// Runs one handshake against `daemon`; the client's result and the daemon's.
async fn dial(
    daemon: &StaticIdentity,
    auth: Auth,
    config: ClientHandshake,
) -> (Result<SecureLink, CryptoError>, Result<AcceptedSecureLink, CryptoError>) {
    let (near, far) = channel_pair();
    let server = tokio::spawn({
        let daemon = daemon.clone();
        async move {
            accept_secure_link(
                Box::new(far),
                &daemon,
                &auth,
                InboundAuthEvidence::Network(NetworkPeer::Relay),
            )
            .await
        }
    });
    let client = initiate_secure_link(Box::new(near), config).await;
    (client, server.await.unwrap())
}

fn refusal_of(result: Result<SecureLink, CryptoError>) -> HandshakeRefusal {
    match result {
        Err(CryptoError::Refused(refusal)) => refusal,
        Err(error) => panic!("expected a refusal, got {error:?}"),
        Ok(_) => panic!("expected a refusal, the handshake completed"),
    }
}

#[test]
fn a_refusal_frame_round_trips_and_cuts_its_reason_on_a_character() {
    let refusal = HandshakeRefusal::retryable("busy");
    assert_eq!(HandshakeRefusal::decode(&refusal.encode()), Some(refusal));
    let terminal = HandshakeRefusal::terminal("é".repeat(1000));
    let decoded = HandshakeRefusal::decode(&terminal.encode()).unwrap();
    assert!(!decoded.retryable);
    assert_eq!(decoded.reason.len(), 1024);
    assert!(decoded.reason.chars().all(|c| c == 'é'));
    // The header alone, or anything without it, is not a refusal.
    assert_eq!(HandshakeRefusal::decode(&refusal::REFUSAL_HEADER), None);
    assert_eq!(HandshakeRefusal::decode(b"cmux-remote-handshake-refused"), None);
}

#[test]
fn no_noise_message_2_reads_as_a_refusal() {
    // Message 2 of every pattern opens with the responder's ephemeral key, whose byte 31 has its
    // top bit clear; the refusal header's is set.
    assert_eq!(refusal::REFUSAL_HEADER[31] & 0x80, 0x80);
    for pattern in [Pattern::Xx, Pattern::Ik] {
        for _ in 0..64 {
            let daemon = StaticIdentity::generate().unwrap();
            let client = StaticIdentity::generate().unwrap();
            let params: NoiseParams = pattern.noise_name().parse().unwrap();
            let daemon_public = daemon.public_key();
            let mut initiator =
                snow::Builder::new(params.clone()).local_private_key(client.private_key()).unwrap();
            if pattern == Pattern::Ik {
                initiator = initiator.remote_public_key(&daemon_public).unwrap();
            }
            let mut initiator = initiator.build_initiator().unwrap();
            let mut responder = snow::Builder::new(params)
                .local_private_key(daemon.private_key())
                .unwrap()
                .build_responder()
                .unwrap();
            let mut one = vec![0_u8; NOISE_MAX_MESSAGE];
            let size = initiator.write_message(&[], &mut one).unwrap();
            responder.read_message(&one[..size], &mut vec![0_u8; NOISE_MAX_MESSAGE]).unwrap();
            let mut two = vec![0_u8; NOISE_MAX_MESSAGE];
            let size = responder.write_message(&[], &mut two).unwrap();
            assert_eq!(two[31] & 0x80, 0, "{pattern:?}");
            assert_eq!(HandshakeRefusal::decode(&two[..size]), None, "{pattern:?}");
        }
    }
}

#[tokio::test]
async fn an_unknown_invitation_is_refused_with_its_reason_and_not_retried() {
    let daemon = StaticIdentity::generate().unwrap();
    let device = StaticIdentity::generate().unwrap();
    let (client, server) =
        dial(&daemon, Auth { lookup_fails: false }, client(&device, None, invitation())).await;
    let refusal = refusal_of(client);
    assert!(!refusal.retryable);
    assert!(refusal.reason.contains("unknown or expired invitation"), "{}", refusal.reason);
    let error = CryptoError::Refused(refusal);
    assert!(error.to_string().starts_with("the target refused the handshake: "), "{error}");
    assert!(!ConnectionError::Crypto(error).is_retryable_carrier_failure());
    // The daemon keeps its own typed error.
    assert!(matches!(server, Err(CryptoError::Unauthorized(_))), "{:?}", server.err());
}

#[tokio::test]
async fn a_failed_invitation_lookup_is_a_retryable_refusal() {
    let daemon = StaticIdentity::generate().unwrap();
    let device = StaticIdentity::generate().unwrap();
    let (client, _) =
        dial(&daemon, Auth { lookup_fails: true }, client(&device, None, invitation())).await;
    let refusal = refusal_of(client);
    assert!(refusal.retryable);
    assert!(refusal.reason.contains("invitation store is unavailable"), "{}", refusal.reason);
    assert!(ConnectionError::Crypto(CryptoError::Refused(refusal)).is_retryable_carrier_failure());
}

#[tokio::test]
async fn an_ik_link_to_a_stale_pinned_key_is_refused_naming_the_daemon_key() {
    let daemon = StaticIdentity::generate().unwrap();
    let device = StaticIdentity::generate().unwrap();
    let stale = StaticIdentity::generate().unwrap().public_key();
    let (client, server) = dial(
        &daemon,
        Auth { lookup_fails: false },
        client(&device, Some(stale), ClientAuthMode::Carrier),
    )
    .await;
    let refusal = refusal_of(client);
    assert!(!refusal.retryable);
    let fingerprint = public_key_fingerprint(&daemon.public_key());
    assert!(refusal.reason.contains(&fingerprint), "{}", refusal.reason);
    assert!(refusal.reason.contains("pinned"), "{}", refusal.reason);
    assert!(matches!(server, Err(CryptoError::Noise(_))), "{:?}", server.err());
}

#[tokio::test]
async fn a_busy_refusal_reaches_the_client_as_retryable() {
    let device = StaticIdentity::generate().unwrap();
    let (near, far) = channel_pair();
    let busy = HandshakeRefusal::retryable("too many concurrent remote handshakes");
    tokio::spawn({
        let busy = busy.clone();
        async move { refusal::refuse_handshake(Box::new(far), &busy, "busy", false).await }
    });
    let config = client(&device, None, ClientAuthMode::Carrier);
    let refusal = refusal_of(initiate_secure_link(Box::new(near), config).await);
    assert_eq!(refusal, busy);
}

#[tokio::test]
async fn the_happy_path_is_unchanged_on_xx_and_ik() {
    let daemon = StaticIdentity::generate().unwrap();
    let device = StaticIdentity::generate().unwrap();
    for expected in [None, Some(daemon.public_key())] {
        let (client, server) = dial(
            &daemon,
            Auth { lookup_fails: false },
            client(&device, expected, ClientAuthMode::Carrier),
        )
        .await;
        let pattern = client.expect("the handshake completes").pattern();
        assert_eq!(pattern, if expected.is_some() { Pattern::Ik } else { Pattern::Xx });
        assert_eq!(server.expect("the daemon accepts").link.pattern(), pattern);
    }
}

/// An initiator from before refusals reads the frame as Noise message 2: a Noise error, which it
/// already handled (as it handled the bare close before).
#[tokio::test]
async fn an_old_initiator_reads_a_refusal_as_a_noise_error() {
    let daemon = StaticIdentity::generate().unwrap();
    let device = StaticIdentity::generate().unwrap();
    let (near, far) = channel_pair();
    let server = tokio::spawn({
        let daemon = daemon.clone();
        async move {
            accept_secure_link(
                Box::new(far),
                &daemon,
                &Auth { lookup_fails: false },
                InboundAuthEvidence::Network(NetworkPeer::Relay),
            )
            .await
        }
    });
    // The old initiator: an invitation the daemon does not know, read with the plain Noise read.
    #[rustfmt::skip]
    let prelude = serde_json::to_vec(&ClientPrelude { // struct-literal-ok: an old peer's exact prelude
        name: HANDSHAKE_NAME.into(),
        protocol: REMOTE_PROTOCOL_VERSION,
        protocol_max: None,
        auth: AuthKind::Invitation,
        invitation_id: Some("inv".into()),
        session: SessionId([7; 16]),
        lane: Lane::Control,
        lanes: vec![Lane::Control],
        generation: 0,
        connection_attempt: ConnectionAttemptId([3; 16]),
        pattern: None,
    })
    .unwrap();
    send_bytes(&near, Bytes::from(prelude.clone())).await.unwrap();
    let params: NoiseParams = Pattern::XxPsk3.noise_name().parse().unwrap();
    let mut handshake = snow::Builder::new(params)
        .prologue(&prelude)
        .unwrap()
        .local_private_key(device.private_key())
        .unwrap()
        .psk(3, &[9; 32])
        .unwrap()
        .build_initiator()
        .unwrap();
    write_handshake(&near, &mut handshake, &[]).await.unwrap();
    let error = read_handshake(&near, &mut handshake).await.unwrap_err();
    assert!(matches!(error, CryptoError::Noise(_)), "{error:?}");
    drop(near);
    assert!(matches!(server.await.unwrap(), Err(CryptoError::Unauthorized(_))));
}

/// A responder from before refusals drops the link: this initiator fails as it always did.
#[tokio::test]
async fn a_new_initiator_facing_an_old_responder_sees_the_closed_link() {
    let device = StaticIdentity::generate().unwrap();
    let (near, far) = channel_pair();
    tokio::spawn(async move {
        let _prelude = far.receive().await;
        drop(far);
    });
    let config = client(&device, None, ClientAuthMode::Carrier);
    let error = match initiate_secure_link(Box::new(near), config).await {
        Err(error) => error,
        Ok(_) => panic!("the handshake completed against a closed link"),
    };
    assert!(
        matches!(error, CryptoError::UnexpectedEof { .. } | CryptoError::LinkError(_)),
        "{error:?}"
    );
    assert!(ConnectionError::Crypto(error).is_retryable_carrier_failure());
}
