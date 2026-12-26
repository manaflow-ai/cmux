//! The web page's own client (`cmux-remote-web`, compiled to wasm for the page) over a real relay
//! circuit to this machine's real carrier: the two ends of the wire that ship, with no copy of
//! either. Only the platform's answers and the session daemon are stand-ins.

use cmux_remote_web::{ClientState, RemoteWebClient, RemoteWebError};

use super::*;

const HELLO: &str = r#"{"service":"cmux-tui","target":"session"}"#;

/// What the page holds: its client, and the socket the gateway joined to the circuit.
struct Page {
    client: RemoteWebClient,
    /// The device key, which the page keeps out of its client.
    key: [u8; 32],
    socket: Box<dyn FrameLink>,
}

impl Page {
    async fn dial(mac: &Mac, browser: [u8; 32], pinned: [u8; 32]) -> Self {
        let deadline = Instant::now() + WAIT;
        let socket = loop {
            match mac.circuit().await {
                Ok(socket) => break socket,
                Err(e) => assert!(Instant::now() < deadline, "the machine never served: {e}"),
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        };
        let session = SessionId([1; 16]);
        let mut client =
            RemoteWebClient::for_circuit(public_bytes(&browser), pinned, session, "Browser")
                .unwrap();
        client.start().unwrap();
        Self { client, key: browser, socket }
    }

    async fn flush(&mut self) {
        while let Some(record) = self.client.next_outbound() {
            // The machine may have ended the circuit: the next receive says so.
            let _ = self.socket.send(record.into()).await;
        }
    }

    /// One record from the machine, or None when it ended the circuit.
    async fn step(&mut self) -> Result<Option<()>, RemoteWebError> {
        self.flush().await;
        let got = tokio::time::timeout(WAIT, self.socket.receive()).await.expect("silence");
        let Ok(Some(record)) = got else { return Ok(None) };
        self.client.receive(&record)?;
        if let Some(ephemeral) = self.client.machine_ephemeral() {
            self.client.agree(x25519(self.key, ephemeral))?;
        }
        self.flush().await;
        Ok(Some(()))
    }

    async fn welcome(&mut self) -> Result<(), RemoteWebError> {
        while self.client.state() != ClientState::Circuit {
            assert!(self.step().await?.is_some(), "the circuit ended before its welcome");
        }
        Ok(())
    }

    /// The machine's answer to `hello`.
    async fn ask(&mut self, hello: &str) -> Result<(), String> {
        self.client.open_service(hello).unwrap();
        loop {
            self.step().await.unwrap().expect("the circuit ended before its answer");
            if self.client.service_open() {
                return Ok(());
            }
            if let Some(why) = self.client.service_refused() {
                return Err(why.to_owned());
            }
        }
    }

    async fn line(&mut self) -> String {
        let mut got = Vec::new();
        loop {
            while let Some(bytes) = self.client.next_bytes() {
                got.extend_from_slice(&bytes);
            }
            if got.ends_with(b"\n") {
                return String::from_utf8(got).unwrap();
            }
            self.step().await.unwrap().expect("the circuit ended");
        }
    }

    async fn ended(&mut self) {
        let closed = async { while matches!(self.step().await, Ok(Some(()))) {} };
        tokio::time::timeout(WAIT, closed).await.expect("the circuit is still live");
    }

    /// A page with the session open and a line carried each way.
    async fn live(mac: &Mac) -> Self {
        let mut page = Self::dial(mac, mac.browser, public_bytes(&mac.key)).await;
        page.welcome().await.unwrap();
        page.ask(HELLO).await.unwrap();
        page.client.send_bytes(b"ls\n").unwrap();
        assert_eq!(page.line().await, "tui: ls\n");
        page
    }
}

/// What WebCrypto does for the page.
fn x25519(private: [u8; 32], peer: [u8; 32]) -> [u8; 32] {
    use snow::resolvers::{CryptoResolver as _, DefaultResolver};
    let mut dh = DefaultResolver.resolve_dh(&snow::params::DHChoice::Curve25519).unwrap();
    dh.set(&private);
    let mut shared = [0; 32];
    dh.dh(&peer, &mut shared).unwrap();
    shared
}

fn public_bytes(key: &[u8; 32]) -> [u8; 32] {
    StaticIdentity::from_private(*key).public_key()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_page_reaches_the_session_and_a_long_line_arrives_whole() {
    let mac = mac(Daemon::Marks, quick()).await;
    let mut page = Page::live(&mac).await;
    let long = format!("{}\n", "x".repeat(100_000));
    page.client.send_bytes(long.as_bytes()).unwrap();
    assert_eq!(page.line().await, format!("tui: {long}"));
    assert_eq!(*mac.listener.lock().unwrap(), 0, "the page touched the acpmux listener");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_page_hears_that_browsers_are_off() {
    let mac = mac(Daemon::Marks, quick()).await;
    mac.gate.granted.store(false, Ordering::SeqCst);
    let mut page = Page::dial(&mac, mac.browser, public_bytes(&mac.key)).await;
    page.welcome().await.unwrap();
    let why = page.ask(HELLO).await.unwrap_err();
    assert!(why.starts_with("consent_required: "), "{why}");
    page.ended().await;
    assert!(mac.session.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_page_reaches_no_other_service() {
    let mac = mac(Daemon::Marks, quick()).await;
    let mut page = Page::dial(&mac, mac.browser, public_bytes(&mac.key)).await;
    page.welcome().await.unwrap();
    let why = page.ask(r#"{"service":"acpmux"}"#).await.unwrap_err();
    assert!(why.starts_with("service.unknown"), "{why}");
    page.ended().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_machine_that_is_not_the_pinned_one_is_told_nothing() {
    let mac = mac(Daemon::Marks, quick()).await;
    let mut page = Page::dial(&mac, mac.browser, public_bytes(&key())).await;
    assert!(matches!(page.welcome().await, Err(RemoteWebError::DaemonKeyMismatch)));
    assert_eq!(page.client.next_outbound(), None);
    assert!(mac.session.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_browser_the_platform_does_not_name_hears_the_machines_refusal() {
    let mac = mac(Daemon::Marks, quick()).await;
    let mut page = Page::dial(&mac, key(), public_bytes(&mac.key)).await;
    let why = page.welcome().await.unwrap_err().to_string();
    assert!(why.contains("not one of this person's machines"), "{why}");
    assert!(mac.session.lock().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn revoking_the_browser_or_turning_browsers_off_ends_the_live_page() {
    let mac = mac(Daemon::Marks, quick()).await;
    let mut page = Page::live(&mac).await;
    mac.gate.granted.store(false, Ordering::SeqCst);
    page.ended().await;
    mac.gate.granted.store(true, Ordering::SeqCst);
    let mut page = Page::live(&mac).await;
    *mac.platform.web_peers.lock().unwrap() = Some(Vec::new());
    page.ended().await;
}
