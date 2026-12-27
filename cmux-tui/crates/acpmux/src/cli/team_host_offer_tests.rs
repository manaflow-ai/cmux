//! `team_host_offer.rs`'s tests.
use super::*;
use crate::cloud_join::save_at;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;

const CREDENTIAL: &str = "cmm_team_host_test";
/// The platform's one-time key pair.
const SERVER: [u8; 32] = [2; 32];

fn public(private: [u8; 32]) -> [u8; 32] {
    crate::mesh_node_key::NodeKeypair::of(&private).public_key
}

fn record(machine: &str, team: &str, hub: &str) -> MachineCredential {
    MachineCredential {
        credential: CREDENTIAL.into(),
        machine_id: machine.into(),
        team_id: team.into(),
        name: "box".into(),
        hub_origin: hub.into(),
        credential_generation: 1,
        ..Default::default()
    }
}

/// Whether the platform takes `proof` for `machine` of `team` with the key `public`.
fn taken(proof: &str, machine: &str, team: &str, public: [u8; 32]) -> bool {
    let prologue = format!("team host offer\n{machine}\n{team}\n{}", STANDARD.encode(public));
    let mut platform = snow::Builder::new(NOISE.parse().unwrap())
        .prologue(prologue.as_bytes())
        .unwrap()
        .local_private_key(&SERVER)
        .unwrap()
        .remote_public_key(&public)
        .unwrap()
        .build_responder()
        .unwrap();
    platform.read_message(&STANDARD.decode(proof).unwrap(), &mut [0; 64]) == Ok(0)
}

/// A platform on loopback: each answer in turn, and what it was asked.
fn platform(answers: Vec<(u16, Value)>) -> (String, std::thread::JoinHandle<Vec<(String, Value)>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let thread = std::thread::spawn(move || {
        let mut seen = Vec::new();
        for (status, body) in answers {
            let (mut socket, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(socket.try_clone().unwrap());
            let mut request = String::new();
            reader.read_line(&mut request).unwrap();
            let (mut length, mut bearer) = (0_usize, false);
            loop {
                let mut line = String::new();
                assert!(reader.read_line(&mut line).unwrap() > 0, "truncated headers");
                if line == "\r\n" {
                    break;
                }
                let line = line.trim().to_ascii_lowercase();
                bearer |= line == format!("authorization: bearer {CREDENTIAL}");
                if let Some(value) = line.strip_prefix("content-length:") {
                    length = value.trim().parse().unwrap();
                }
            }
            assert!(bearer, "its own credential");
            let mut bytes = vec![0; length];
            reader.read_exact(&mut bytes).unwrap();
            seen.push((request, serde_json::from_slice(&bytes).unwrap()));
            let text = body.to_string();
            write!(
                socket,
                "HTTP/1.1 {status} answer\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}",
                text.len()
            )
            .unwrap();
        }
        seen
    });
    (origin, thread)
}

fn challenge(more: Value) -> (u16, Value) {
    let mut body = json!({"serverPublicKey": STANDARD.encode(public(SERVER)), "expiresAt": "2026-01-01T00:01:00.000Z"});
    body.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    (200, body)
}

fn answer(offered: bool, key: &str) -> (u16, Value) {
    (
        200,
        json!({"machineId": "machine_1", "teamId": "team_1", "wgPublicKey": key, "offered": offered}),
    )
}

/// The same message is in the platform's tests: both sides agree on every byte.
#[test]
fn the_proof_is_this_noise_message() {
    let machine = [1; 32];
    let key = STANDARD.encode(public(machine));
    let prologue = prologue(&record("machine_01", "team_01", ""), &key);
    let server = public(SERVER);
    let fixed = [4; 32];
    let builder =
        builder(&prologue, &machine, &server).unwrap().fixed_ephemeral_key_for_testing_only(&fixed);
    let proof = message(builder).unwrap();
    assert_eq!(proof, "rAGyIJ6GNU+4UyN7XeD0+rE8f8v0M6YcAZNpYX/s8QvZaGT1zlHX/JQXsOKeT4f4");
    assert!(taken(&proof, "machine_01", "team_01", public(machine)));
    for (machine_id, team) in [("machine_02", "team_01"), ("machine_01", "team_02")] {
        assert!(!taken(&proof, machine_id, team, public(machine)), "{machine_id} {team}");
    }
    assert!(!taken(&proof, "machine_01", "team_01", public([3; 32])));
}

/// The node key stays under one hash in every protocol (`hub_carrier.rs`, condition 1).
#[test]
fn the_proof_hashes_with_blake2s() {
    assert_eq!(NOISE.rsplit('_').next(), Some("BLAKE2s"));
}

#[tokio::test]
async fn an_offer_proves_the_node_key_and_a_withdrawal_needs_no_proof() {
    let home = tempfile::tempdir().unwrap();
    let node = crate::mesh_node_key::load_or_create_at(home.path()).unwrap();
    let key = node.public_key_base64();
    let (hub, thread) =
        platform(vec![challenge(json!({})), answer(true, &key), answer(false, &key)]);
    save_at(home.path(), &record("machine_1", "team_1", &hub)).unwrap();
    let offered = offer_at(home.path(), None, false).await.unwrap();
    assert_eq!((offered.offered, offered.wg_public_key), (true, key));
    assert!(!offer_at(home.path(), None, true).await.unwrap().offered);
    let seen = thread.join().unwrap();
    let lines: Vec<&str> = seen.iter().map(|(line, _)| line.trim()).collect();
    assert_eq!(
        lines,
        [
            "POST /v1/machines/credentials/self/team-host HTTP/1.1",
            "PUT /v1/machines/credentials/self/team-host HTTP/1.1",
            "PUT /v1/machines/credentials/self/team-host HTTP/1.1",
        ]
    );
    let proof = seen[1].1["proof"].as_str().unwrap();
    assert!(taken(proof, "machine_1", "team_1", node.public_key));
    assert_eq!(seen[2].1, json!({"offered": false}));
}

/// Somebody joined their own machine under this machine's public key, and passes their challenge
/// on, with their ids beside it: the proof still names this machine and its team.
#[tokio::test]
async fn a_relayed_challenge_gets_no_proof_for_another_machine() {
    let home = tempfile::tempdir().unwrap();
    let node = crate::mesh_node_key::load_or_create_at(home.path()).unwrap();
    let theirs = json!({"machineId": "machine_thief", "teamId": "team_thief"});
    let refusal = json!({"code": "machine.team_host_unproven", "message": "no"});
    let (hub, thread) = platform(vec![challenge(theirs), (403, refusal)]);
    save_at(home.path(), &record("machine_1", "team_1", &hub)).unwrap();
    let error = offer_at(home.path(), None, false).await.unwrap_err();
    assert!(error.to_string().contains("did not take the proof"), "{error:#}");
    let seen = thread.join().unwrap();
    let proof = seen[1].1["proof"].as_str().unwrap();
    assert!(!taken(proof, "machine_thief", "team_thief", node.public_key));
    assert!(taken(proof, "machine_1", "team_1", node.public_key));
}

#[tokio::test]
async fn no_join_a_revoked_one_and_a_copied_one_ask_nothing() {
    let home = tempfile::tempdir().unwrap();
    assert!(offer_at(home.path(), None, false).await.is_err());
    // Nothing listens there: a request would say the platform did not answer.
    let mut own = record("machine_1", "team_1", "http://127.0.0.1:9");
    own.revoked = true;
    save_at(home.path(), &own).unwrap();
    let error = offer_at(home.path(), None, false).await.unwrap_err();
    assert!(error.to_string().contains("not joined"), "{error:#}");
    own.revoked = false;
    own.host_fingerprint = Some("another box".into());
    save_at(home.path(), &own).unwrap();
    let error = offer_at(home.path(), Some("this box"), false).await.unwrap_err();
    assert!(error.to_string().contains("copied"), "{error:#}");
}
