//! The circuit against a scripted machine: order, bounds and refusals. The real machine end (acpmux's
//! hub carrier over cmux's relay) is in acpmux `tests/hub_carrier_web_client.rs`.

use super::super::*;
use super::*;

const HELLO: &str = r#"{"service":"cmux-tui","target":"session"}"#;

/// The machine's end of the wire, by hand.
struct Machine {
    secure: SecureState,
}

impl Machine {
    fn says(&mut self, client: &mut RemoteWebClient, bytes: &[u8]) -> Result<(), RemoteWebError> {
        let record = encrypt_record(&mut self.secure, bytes).unwrap();
        client.receive(&record)
    }

    fn hears(&mut self, client: &mut RemoteWebClient) -> Option<Vec<u8>> {
        let record = client.next_outbound()?;
        Some(decrypt_record(&mut self.secure, &record).unwrap())
    }
}

fn keys(seed: u8) -> ([u8; 32], [u8; 32]) {
    let params: NoiseParams = NOISE_PATTERN.parse().unwrap();
    let private = [seed; 32];
    // An initiator's first XX message is only its ephemeral key, so ask the DH for the static one.
    let mut dh =
        snow::resolvers::CryptoResolver::resolve_dh(&snow::resolvers::DefaultResolver, &params.dh)
            .unwrap();
    dh.set(&private);
    (private, dh.pubkey().try_into().unwrap())
}

fn agreed(private: [u8; 32], peer: [u8; 32]) -> [u8; 32] {
    let params: NoiseParams = NOISE_PATTERN.parse().unwrap();
    let mut dh =
        snow::resolvers::CryptoResolver::resolve_dh(&snow::resolvers::DefaultResolver, &params.dh)
            .unwrap();
    dh.set(&private);
    let mut shared = [0; 32];
    dh.dh(&peer, &mut shared).unwrap();
    shared
}

fn dialed(pinned: [u8; 32]) -> (RemoteWebClient, Result<Machine, RemoteWebError>) {
    let (browser, browser_public) = keys(1);
    let (own, _) = keys(2);
    let session = SessionId([3; 16]);
    let mut client =
        RemoteWebClient::for_circuit(browser_public, pinned, session, "Browser").unwrap();
    assert!(client.agree([1; 32]).is_err(), "agreed before the machine spoke");
    client.start().unwrap();
    let prelude = client.next_outbound().unwrap();
    let said: serde_json::Value = serde_json::from_slice(&prelude).unwrap();
    assert_eq!((&said["auth"], &said["lanes"]), (&"enrolled".into(), &vec!["interactive"].into()));
    let mut machine = snow::Builder::new(NOISE_PATTERN.parse().unwrap())
        .prologue(&prelude)
        .unwrap()
        .local_private_key(&own)
        .unwrap()
        .build_responder()
        .unwrap();
    read_handshake(&mut machine, &client.next_outbound().unwrap()).unwrap();
    let answer = write_handshake(&mut machine, &[]).unwrap();
    if let Err(error) = client.receive(&answer) {
        return (client, Err(error));
    }
    assert_eq!(client.state(), ClientState::AwaitingKey);
    assert_eq!(client.next_outbound(), None, "the browser introduced itself without its key");
    let ephemeral = client.machine_ephemeral().unwrap();
    client.agree(agreed(browser, ephemeral)).unwrap();
    let hello = read_handshake(&mut machine, &client.next_outbound().unwrap()).unwrap();
    assert_eq!(machine.get_remote_static(), Some(&browser_public[..]));
    let hello: serde_json::Value = serde_json::from_slice(&hello).unwrap();
    assert_eq!(hello, serde_json::json!({"device_name": "Browser", "resume": {}}));
    let transport = machine.into_stateless_transport_mode().unwrap();
    (client, Ok(Machine { secure: SecureState { transport, send_nonce: 0, receive_nonce: 0 } }))
}

fn welcomed() -> (RemoteWebClient, Machine) {
    let (mut client, machine) = dialed(keys(2).1);
    let mut machine = machine.unwrap();
    machine.says(&mut client, br#"{"accepted":true}"#).unwrap();
    assert_eq!(client.state(), ClientState::Circuit);
    (client, machine)
}

fn open() -> (RemoteWebClient, Machine) {
    let (mut client, mut machine) = welcomed();
    client.open_service(HELLO).unwrap();
    let asked = machine.hears(&mut client).unwrap();
    assert_eq!(asked, [HELLO_MAGIC, HELLO.as_bytes()].concat());
    machine.says(&mut client, br#"{"ok":true}"#).unwrap();
    assert!(client.service_open());
    (client, machine)
}

#[test]
fn bytes_go_both_ways_once_the_service_is_open() {
    let (mut client, mut machine) = open();
    let long = vec![7u8; RECORD_BYTES * 2 + 1];
    client.send_bytes(&long).unwrap();
    let records: Vec<_> = std::iter::from_fn(|| machine.hears(&mut client)).collect();
    assert_eq!(records.iter().map(Vec::len).collect::<Vec<_>>(), [RECORD_BYTES, RECORD_BYTES, 1]);
    assert_eq!(records.concat(), long);
    machine.says(&mut client, b"{\"a\":").unwrap();
    machine.says(&mut client, b"").unwrap();
    machine.says(&mut client, b"1}\n").unwrap();
    assert_eq!(client.next_bytes().unwrap(), b"{\"a\":");
    assert_eq!(client.next_bytes().unwrap(), b"1}\n");
    assert_eq!(client.next_bytes(), None);
}

#[test]
fn a_machine_with_another_key_is_never_told_who_calls() {
    let (mut client, machine) = dialed([9; 32]);
    assert!(matches!(machine.err(), Some(RemoteWebError::DaemonKeyMismatch)));
    assert_eq!(client.state(), ClientState::Closed);
    assert_eq!(client.next_outbound(), None, "the browser's key went out");
}

#[test]
fn a_wrong_agreement_is_not_this_browser() {
    let (_, browser_public) = keys(1);
    let (own, own_public) = keys(2);
    let session = SessionId([3; 16]);
    let mut client =
        RemoteWebClient::for_circuit(browser_public, own_public, session, "Browser").unwrap();
    client.start().unwrap();
    let prelude = client.next_outbound().unwrap();
    let mut machine = snow::Builder::new(NOISE_PATTERN.parse().unwrap())
        .prologue(&prelude)
        .unwrap()
        .local_private_key(&own)
        .unwrap()
        .build_responder()
        .unwrap();
    read_handshake(&mut machine, &client.next_outbound().unwrap()).unwrap();
    client.receive(&write_handshake(&mut machine, &[]).unwrap()).unwrap();
    client.agree([5; 32]).unwrap();
    assert!(read_handshake(&mut machine, &client.next_outbound().unwrap()).is_err());
}

#[test]
fn a_refused_service_says_why_and_ends_the_circuit() {
    let (mut client, mut machine) = welcomed();
    client.open_service(HELLO).unwrap();
    machine
        .says(&mut client, br#"{"ok":false,"reason":"consent_required","error":"turn it on"}"#)
        .unwrap();
    assert_eq!(client.service_refused(), Some("consent_required: turn it on"));
    assert_eq!(client.state(), ClientState::Closed);
    assert!(client.send_bytes(b"x").is_err());
    assert!(client.open_service(HELLO).is_err());
}

#[test]
fn nothing_is_sent_or_taken_out_of_order() {
    let (mut client, mut machine) = welcomed();
    assert!(client.send_bytes(b"x").is_err(), "bytes before the service was named");
    assert!(client.open_service("[]").is_err());
    assert!(client.open_service("{}\n{}").is_err());
    client.open_service(HELLO).unwrap();
    assert!(client.send_bytes(b"x").is_err(), "bytes before the machine answered");
    assert!(client.open_service(HELLO).is_err(), "two services on one circuit");
    assert!(machine.says(&mut client, b"not json").is_err());
    assert_eq!(client.state(), ClientState::Closed);

    let (mut client, mut machine) = welcomed();
    assert!(machine.says(&mut client, b"hello?").is_err(), "it spoke before it was asked");

    let (mut client, mut machine) = open();
    machine.secure.send_nonce += 1;
    assert!(machine.says(&mut client, b"x").is_err(), "a record went missing");
}

#[test]
fn a_circuit_is_no_session_and_a_session_is_no_circuit() {
    let (mut client, _machine) = open();
    assert!(client.begin_reconnect().is_err());
    assert!(client.open_control().is_err());
    assert!(client.open_acpmux().is_err());
    assert!(client.send_heartbeat().is_err());
    let config = RemoteWebConfig::new([1; 32], [2; 32], SessionId([3; 16]), "Browser");
    let mut session = RemoteWebClient::from_config(config).unwrap();
    assert!(session.open_service(HELLO).is_err());
    assert!(session.send_bytes(b"x").is_err());
    assert_eq!(session.next_bytes(), None);
}

#[test]
fn a_full_queue_refuses_the_whole_message() {
    let (mut client, mut machine) = open();
    let record = vec![0; RECORD_BYTES];
    for _ in 0..MAX_WAITING_RECORDS {
        client.send_bytes(&record).unwrap();
    }
    assert!(matches!(client.send_bytes(b"x"), Err(RemoteWebError::Backpressure)));
    machine.hears(&mut client).unwrap();
    client.send_bytes(b"x").unwrap();
}
