//! `passkey-approval` over a real link (src/passkey.rs): what a paired phone sees of the Mac's
//! passkey requests, and which answers reach the Mac app. The desk is one per process, so the
//! cases take turns.

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use cmux_mobile_host::passkey::{self, FromApp, Kind, Outcome, Reason};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};

use super::*;

static DESK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

const CHALLENGE: &[u8] = b"one challenge of the page";
const CREDENTIAL: &[u8] = b"the phone's credential";

fn b64(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// A sign-in on login.example.com for example.com that wants a verified person.
fn sign_in(request: u64) -> FromApp {
    FromApp {
        request,
        kind: Kind::Get,
        origin: "https://login.example.com".into(),
        rp_id: "example.com".into(),
        cross_origin: false,
        options: json!({
            "challenge": b64(CHALLENGE),
            "rpId": "example.com",
            "allowCredentials": [{"type": "public-key", "id": b64(CREDENTIAL)}],
            "userVerification": "required",
            "extensions": {"prf": {"eval": {"first": "c2VjcmV0"}}},
        }),
        timeout_ms: None,
    }
}

/// The answer an honest phone gives, before a case bends it.
struct Answer {
    origin: String,
    kind: &'static str,
    challenge: Vec<u8>,
    rp_id: String,
    flags: u8,
    credential: Vec<u8>,
}

impl Default for Answer {
    fn default() -> Self {
        Self {
            origin: "https://login.example.com".into(),
            kind: "webauthn.get",
            challenge: CHALLENGE.to_vec(),
            rp_id: "example.com".into(),
            flags: 0x05,
            credential: CREDENTIAL.to_vec(),
        }
    }
}

impl Answer {
    fn message(&self, id: &Value) -> Bytes {
        let client_data = json!({"type": self.kind, "challenge": b64(&self.challenge),
                                 "origin": self.origin, "crossOrigin": false});
        let mut authenticator = digest(&SHA256, self.rp_id.as_bytes()).as_ref().to_vec();
        authenticator.push(self.flags);
        authenticator.extend([0; 4]);
        let response = json!({
            "id": b64(&self.credential),
            "rawId": b64(&self.credential),
            "type": "public-key",
            "clientExtensionResults": {"prf": {"results": {"first": "c2VjcmV0"}}},
            "response": {
                "clientDataJSON": b64(client_data.to_string().as_bytes()),
                "authenticatorData": b64(&authenticator),
                "signature": b64(b"a signature"),
            },
        });
        Bytes::from(json!({"t": "answer", "id": id, "response": response}).to_string())
    }
}

/// A paired phone on `fixture`'s link, listening.
struct Phone {
    connected: Connected,
    channel: Channel,
    heard: Vec<u8>,
}

impl Phone {
    async fn listening(fixture: &Fixture) -> Self {
        let keys = phone_keys();
        fixture.trust.as_ref().unwrap().send_replace(Some(trusting(fixture, &keys)));
        let connected = connect(fixture, TransportKind::WireGuard).await.expect("dial");
        let mut auth = auth(&connected.link, fixture, &keys, &keys.identity, "pair").await;
        assert_eq!(json_frame(auth.recv().await), json!({"ok": true}));
        let channel = connected.link.open(passkey::SERVICE, json!({})).await.unwrap();
        listeners(1).await;
        Self { connected, channel, heard: Vec::new() }
    }

    /// The next message: one line, however many frames the link split it into.
    async fn hears(&mut self) -> Value {
        while !self.heard.contains(&b'\n') {
            let event = tokio::time::timeout(Duration::from_secs(10), self.channel.recv()).await;
            let Some(ChannelEvent::Data(data)) = event.expect("a message") else {
                panic!("the channel closed")
            };
            self.heard.extend_from_slice(&data);
        }
        let end = self.heard.iter().position(|byte| *byte == b'\n').unwrap();
        let line: Vec<u8> = self.heard.drain(..=end).collect();
        serde_json::from_slice(&line).unwrap()
    }

    async fn says(&mut self, message: Bytes) {
        self.channel.send([&message[..], b"\n"].concat()).await.unwrap();
    }
}

/// Waits until `count` phones listen.
async fn listeners(count: usize) {
    let mut phones = passkey::phones();
    tokio::time::timeout(Duration::from_secs(10), phones.wait_for(|phones| phones.len() == count))
        .await
        .expect("the phones that listen")
        .unwrap();
}

async fn ends(ended: tokio::task::JoinHandle<Outcome>) -> Outcome {
    tokio::time::timeout(Duration::from_secs(10), ended).await.expect("the request ends").unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_paired_phone_answers_one_passkey_request_once() {
    let _turn = DESK.lock().await;
    let fixture = fixture_with(FakeOptions::default(), true).await;
    passkey::set_enabled(true);
    assert_eq!(passkey::ask(sign_in(1)).await, Outcome::Failed(Reason::NoPhone));
    let mut phone = Phone::listening(&fixture).await;
    assert_eq!(*passkey::phones().borrow(), vec![fixture.phone_id.clone()]);

    let ended = tokio::spawn(passkey::ask(sign_in(2)));
    let shown = phone.hears().await;
    assert_eq!(shown["t"], "request");
    assert_eq!(shown["kind"], "get");
    assert_eq!(shown["origin"], "https://login.example.com");
    assert_eq!(shown["rp_id"], "example.com");
    assert_eq!(shown["options"]["challenge"], b64(CHALLENGE));
    assert!(shown["options"].get("extensions").is_none(), "no extension goes to the phone: {shown}");
    // Another tab's request meanwhile is told so; the first stands.
    assert_eq!(passkey::ask(sign_in(3)).await, Outcome::Failed(Reason::Busy));
    // A guessed id, words that are no message, and another request's cancel change nothing.
    phone.says(Answer::default().message(&json!("guess"))).await;
    phone.says(Bytes::from_static(b"\xff not json")).await;
    passkey::cancel(3);
    phone.says(Answer::default().message(&shown["id"])).await;
    let Outcome::Answer { phone_device_id, response } = ends(ended).await else { panic!("no answer") };
    assert_eq!(phone_device_id, fixture.phone_id);
    assert_eq!(response["rawId"], b64(CREDENTIAL));
    assert_eq!(response["clientExtensionResults"], json!({}), "no extension result comes back");
    assert_eq!(phone.hears().await, json!({"t": "accepted", "id": shown["id"]}));

    // The same answer again, after a second request with the same challenge, is not an answer.
    let ended = tokio::spawn(passkey::ask(sign_in(4)));
    let next = phone.hears().await;
    assert_ne!(next["id"], shown["id"]);
    phone.says(Answer::default().message(&shown["id"])).await;
    phone.says(Bytes::from(json!({"t": "decline", "id": next["id"]}).to_string())).await;
    assert_eq!(ends(ended).await, Outcome::Failed(Reason::Declined));
    passkey::set_enabled(false);
}

/// A site may name hundreds of credentials: the request and its answer are longer than one frame of
/// the link (16 KiB) and still arrive whole. A message without an end closes the phone's channel.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_long_passkey_request_and_its_answer_arrive_whole() {
    let _turn = DESK.lock().await;
    let fixture = fixture_with(FakeOptions::default(), true).await;
    passkey::set_enabled(true);
    let mut phone = Phone::listening(&fixture).await;
    let long = vec![7; 20 * 1024];
    let mut request = sign_in(1);
    let allowed = request.options["allowCredentials"].as_array_mut().unwrap();
    allowed.push(json!({"type": "public-key", "id": b64(&long)}));
    let ended = tokio::spawn(passkey::ask(request));
    let shown = phone.hears().await;
    assert_eq!(shown["options"]["allowCredentials"][1]["id"], b64(&long));
    phone.says(Answer { credential: long.clone(), ..Answer::default() }.message(&shown["id"])).await;
    let Outcome::Answer { response, .. } = ends(ended).await else { panic!("no answer") };
    assert_eq!(response["rawId"], b64(&long));
    assert_eq!(phone.hears().await["t"], "accepted");

    // A challenge near the limit is longer still in the answer.
    let challenge = vec![9; 45 * 1024];
    let mut request = sign_in(2);
    request.options["challenge"] = json!(b64(&challenge));
    let ended = tokio::spawn(passkey::ask(request));
    let shown = phone.hears().await;
    phone.says(Answer { challenge, ..Answer::default() }.message(&shown["id"])).await;
    assert!(matches!(ends(ended).await, Outcome::Answer { .. }));
    assert_eq!(phone.hears().await["t"], "accepted");

    phone.channel.send(vec![b'x'; passkey::MAX_ANSWER_BYTES + 1]).await.unwrap();
    assert_eq!(drain(&mut phone.channel).await.1, "too_large");
    passkey::set_enabled(false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_answer_that_does_not_match_its_passkey_request_ends_it() {
    let _turn = DESK.lock().await;
    let fixture = fixture_with(FakeOptions::default(), true).await;
    passkey::set_enabled(true);
    let mut phone = Phone::listening(&fixture).await;
    let wrong = [
        ("origin", Answer { origin: "https://example.com.evil.test".into(), ..Answer::default() }),
        ("type", Answer { kind: "webauthn.create", ..Answer::default() }),
        ("challenge", Answer { challenge: b"another".to_vec(), ..Answer::default() }),
        ("RP ID", Answer { rp_id: "evil.test".into(), ..Answer::default() }),
        ("presence", Answer { flags: 0x04, ..Answer::default() }),
        ("verification", Answer { flags: 0x01, ..Answer::default() }),
        ("credential", Answer { credential: b"another".to_vec(), ..Answer::default() }),
    ];
    for (what, answer) in wrong {
        let ended = tokio::spawn(passkey::ask(sign_in(1)));
        let shown = phone.hears().await;
        phone.says(answer.message(&shown["id"])).await;
        assert_eq!(ends(ended).await, Outcome::Failed(Reason::BadAnswer), "{what}");
        assert_eq!(
            phone.hears().await,
            json!({"t": "cancel", "id": shown["id"], "reason": "bad_answer"}),
            "{what}"
        );
        // It is over: a true answer now reaches nobody (the next case would fail on it).
        phone.says(Answer::default().message(&shown["id"])).await;
    }
    passkey::set_enabled(false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_passkey_request_no_phone_may_answer_is_never_shown() {
    let _turn = DESK.lock().await;
    let fixture = fixture_with(FakeOptions::default(), true).await;
    passkey::set_enabled(true);
    let mut phone = Phone::listening(&fixture).await;
    let named = |origin: &str, rp_id: &str| {
        let mut request = sign_in(1);
        request.origin = origin.into();
        request.rp_id = rp_id.into();
        request.options["rpId"] = json!(rp_id);
        request
    };
    let mut framed = sign_in(1);
    framed.cross_origin = true;
    let mut two_names = sign_in(1);
    two_names.options["rpId"] = json!("bank.test");
    let mut no_challenge = sign_in(1);
    no_challenge.options["challenge"] = json!("");
    let mut huge = sign_in(1);
    huge.options["user"] = json!("x".repeat(passkey::MAX_BYTES));
    for (what, request) in [
        ("another site's RP ID", named("https://evil.test", "example.com")),
        ("a look-alike host", named("https://notexample.com", "example.com")),
        ("a shared suffix", named("https://evil.co.uk", "co.uk")),
        ("a top-level domain", named("https://example.com", "com")),
        ("plain http", named("http://example.com", "example.com")),
        ("a path in the origin", named("https://example.com/x", "example.com")),
        ("an address", named("https://10.0.0.1", "0.0.1")),
        ("a cross-origin frame", framed),
        ("options that name another RP ID", two_names),
        ("no challenge", no_challenge),
        ("options too large", huge),
    ] {
        assert_eq!(passkey::ask(request).await, Outcome::Failed(Reason::BadRequest), "{what}");
    }
    // The phone saw none of them: its first message is the one good request.
    let ended = tokio::spawn(passkey::ask(named("http://localhost:3000", "localhost")));
    assert_eq!(phone.hears().await["origin"], "http://localhost:3000");
    passkey::cancel(1);
    assert_eq!(ends(ended).await, Outcome::Failed(Reason::Cancelled));
    passkey::set_enabled(false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_passkey_request_never_outlives_its_tab_its_phone_or_its_time() {
    let _turn = DESK.lock().await;
    let fixture = fixture_with(FakeOptions::default(), true).await;
    passkey::set_enabled(true);
    let mut phone = Phone::listening(&fixture).await;

    // The tab navigates: the phone's sheet closes, and its late answer is nobody's.
    let ended = tokio::spawn(passkey::ask(sign_in(1)));
    let shown = phone.hears().await;
    passkey::cancel(1);
    assert_eq!(ends(ended).await, Outcome::Failed(Reason::Cancelled));
    assert_eq!(phone.hears().await, json!({"t": "cancel", "id": shown["id"], "reason": "cancelled"}));
    phone.says(Answer::default().message(&shown["id"])).await;

    // A cancel right behind its request still ends it.
    let ended = passkey::ask(sign_in(2));
    passkey::cancel(2);
    assert_eq!(ended.await, Outcome::Failed(Reason::Cancelled));
    assert_eq!(phone.hears().await["t"], "request");
    assert_eq!(phone.hears().await["reason"], "cancelled");

    // Nobody answers.
    let ended = passkey::ask(FromApp { timeout_ms: Some(50), ..sign_in(3) });
    assert_eq!(ended.await, Outcome::Failed(Reason::Expired));
    assert_eq!(phone.hears().await["t"], "request");
    assert_eq!(phone.hears().await["reason"], "expired");

    // The phone goes away with the request on its screen.
    let ended = tokio::spawn(passkey::ask(sign_in(4)));
    assert_eq!(phone.hears().await["t"], "request");
    phone.connected.link.close("gone");
    assert_eq!(ends(ended).await, Outcome::Failed(Reason::PhoneGone));
    listeners(0).await;

    // The person turns it off: the live request and the phone's channel end.
    let mut phone = Phone::listening(&fixture).await;
    let ended = tokio::spawn(passkey::ask(sign_in(5)));
    assert_eq!(phone.hears().await["t"], "request");
    passkey::set_enabled(false);
    assert_eq!(ends(ended).await, Outcome::Failed(Reason::Off));
    assert_eq!(drain(&mut phone.channel).await.1, "off");
    let mut again = phone.connected.link.open(passkey::SERVICE, json!({})).await.unwrap();
    assert_eq!(drain(&mut again).await.1, "off");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn neither_an_unpaired_phone_nor_a_machine_hears_a_passkey_request() {
    use cmux_mobile_host::peer::{Grant, PeerKind};
    let _turn = DESK.lock().await;
    let fixture = fixture_with(FakeOptions::default(), true).await;
    passkey::set_enabled(true);
    let connected = connect(&fixture, TransportKind::WireGuard).await.expect("dial");
    let mut unpaired = connected.link.open(passkey::SERVICE, json!({})).await.unwrap();
    assert_eq!(drain(&mut unpaired).await.1, "unpaired");

    let keys = PhoneKeys { approval_hex: String::new(), ..phone_keys() };
    fixture.trust.as_ref().unwrap().send_replace(Some(DeviceTrust {
        devices: vec![TrustedDevice {
            id: fixture.phone_id.clone(),
            identity_key: keys.identity_hex.clone(),
            kind: PeerKind::Mac,
            grants: vec![Grant::View, Grant::Control, Grant::Run, Grant::Install, Grant::Move],
            ..Default::default()
        }],
        denied: vec![],
    }));
    let mut paired = auth_as(&connected.link, &fixture, &keys, &keys.identity, "pair", None, "mac").await;
    assert_eq!(json_frame(paired.recv().await), json!({"ok": true}));
    let mut machine = connected.link.open(passkey::SERVICE, json!({})).await.unwrap();
    assert_eq!(drain(&mut machine).await.1, "not_offered");
    assert_eq!(passkey::ask(sign_in(1)).await, Outcome::Failed(Reason::NoPhone));
    passkey::set_enabled(false);
}
