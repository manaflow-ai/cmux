use super::*;
use cmux_terminal_projection::sync::{ScreenState, SyncReceiver, parse_diff_datagram};

/// A fake link port: every datagram sent is kept; no ack ever comes.
#[derive(Default)]
struct FakeDatagrams {
    sent: Arc<Mutex<Vec<Vec<u8>>>>,
    held: Mutex<Vec<mpsc::Sender<Addressed>>>,
}

struct FakeIo {
    sent: Arc<Mutex<Vec<Vec<u8>>>>,
    inbound: mpsc::Receiver<Addressed>,
}

impl DatagramIo for FakeIo {
    fn max_datagram(&self) -> usize {
        viewport_sync::UDP_MAX_DATAGRAM
    }

    fn send_to(&self, payload: &[u8], _peer: SocketAddr) -> impl Future<Output = io::Result<()>> + Send {
        self.sent.lock().unwrap().push(payload.to_vec());
        std::future::ready(Ok(()))
    }

    async fn recv_from(&mut self) -> io::Result<Addressed> {
        self.inbound.recv().await.ok_or_else(|| io::Error::from(io::ErrorKind::BrokenPipe))
    }
}

impl Datagrams for FakeDatagrams {
    type Io = FakeIo;

    async fn open(&self) -> Option<(usize, SocketAddr)> {
        Some((viewport_sync::UDP_MAX_DATAGRAM, SocketAddr::from(([127, 0, 0, 1], viewport_sync::PORT))))
    }

    fn register(&self, _epoch: u32) -> Option<FakeIo> {
        let (inbox, inbound) = mpsc::channel(8);
        self.held.lock().unwrap().push(inbox);
        Some(FakeIo { sent: Arc::clone(&self.sent), inbound })
    }
}

#[test]
fn a_switch_to_the_datagrams_drops_the_stream_batches_queued_before_it() {
    let batch = |n: u64, rows: Option<&[u8]>| StreamOut::Output {
        batch: n,
        bytes: vec![b'x'; 8],
        rows: rows.map(<[u8]>::to_vec),
    };
    let mut ahead: VecDeque<StreamOut> = VecDeque::from(vec![
        batch(1, Some(b"")),
        batch(2, Some(b"row\r\n")),
        batch(3, None),
        StreamOut::Switched(Path::Datagram),
        StreamOut::History(b"later\r\n".to_vec()),
    ]);
    drop_superseded(&mut ahead);
    assert_eq!(
        Vec::from(ahead),
        vec![
            StreamOut::History(b"row\r\n".to_vec()),
            batch(3, None),
            StreamOut::Switched(Path::Datagram),
            StreamOut::History(b"later\r\n".to_vec()),
        ]
    );
    // Batches after the last switch, or with no switch queued, stay.
    let mut ahead: VecDeque<StreamOut> =
        VecDeque::from(vec![StreamOut::Switched(Path::Stream), batch(4, Some(b""))]);
    drop_superseded(&mut ahead);
    assert_eq!(ahead.len(), 2);
}

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn vt_state(surface: u64, cols: u16, rows: u16, data: &[u8], pending: &[u8]) -> Vec<u8> {
    let pending =
        if pending.is_empty() { String::new() } else { format!(",\"pending\":\"{}\"", b64(pending)) };
    format!(
        "{{\"event\":\"vt-state\",\"surface\":{surface},\"cols\":{cols},\"rows\":{rows},\"data\":\"{}\"{pending}}}\n",
        b64(data)
    )
    .into_bytes()
}

fn output(surface: u64, bytes: &[u8]) -> Vec<u8> {
    format!("{{\"event\":\"output\",\"surface\":{surface},\"data\":\"{}\"}}\n", b64(bytes)).into_bytes()
}

fn rig(
    selector: SelectorConfig,
    pseq: bool,
) -> (ViewportLink<FakeDatagrams>, Arc<FakeDatagrams>, mpsc::Receiver<Vec<u8>>) {
    let datagrams = Arc::new(FakeDatagrams::default());
    let (lines, received) = mpsc::channel(4096);
    (ViewportLink::new(Arc::clone(&datagrams), selector, pseq, lines), datagrams, received)
}

fn drain(received: &mut mpsc::Receiver<Vec<u8>>) -> Vec<serde_json::Value> {
    let mut out = Vec::new();
    while let Ok(line) = received.try_recv() {
        assert_eq!(line.last(), Some(&b'\n'), "a whole line");
        out.push(serde_json::from_slice(&line).unwrap());
    }
    out
}

fn events(lines: &[serde_json::Value]) -> Vec<String> {
    lines.iter().map(|line| line["event"].as_str().unwrap_or("-").to_owned()).collect()
}

fn decoded(line: &serde_json::Value) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD.decode(line["data"].as_str().unwrap()).unwrap()
}

fn screen_text(screen: &ScreenState) -> String {
    (0..screen.rows)
        .map(|row| screen.row(row).iter().map(|cell| cell.text.as_str()).collect::<String>())
        .collect::<Vec<_>>()
        .join("\n")
}

/// Gives the surface's driver time to take what was sent it and pace out its datagrams.
async fn settle() {
    tokio::time::sleep(Duration::from_millis(200)).await;
}

#[tokio::test]
async fn viewport_link_vt_state_primes_and_announces_the_epoch() {
    let (mut link, datagrams, mut received) = rig(SelectorConfig::datagram_first(), false);
    link.on_line(vt_state(3, 20, 4, b"hello", b" world")).await.unwrap();
    assert!(link.syncing(3));
    settle().await;
    let lines = drain(&mut received);
    assert_eq!(events(&lines)[..3], ["vt-state", "viewport-sync", "viewport-path"]);
    assert_eq!(lines[1]["surface"], 3);
    assert_eq!(lines[2]["path"], "datagram");
    let epoch = lines[1]["epoch"].as_u64().unwrap();
    let sent = datagrams.sent.lock().unwrap().clone();
    assert!(!sent.is_empty(), "the primed screen goes as datagrams");
    let (header, _) = parse_diff_datagram(&sent[0]).unwrap();
    assert_eq!(u64::from(header.epoch), epoch);
    // The phone's receiver rebuilds the primed screen from them: data, then pending.
    let mut phone = SyncReceiver::new();
    for datagram in &sent {
        let _ = phone.on_datagram(datagram);
    }
    assert!(screen_text(phone.screen().unwrap()).starts_with("hello world"));
}

#[tokio::test]
async fn viewport_link_outputs_go_as_datagrams_and_rows_as_history() {
    let (mut link, datagrams, mut received) = rig(SelectorConfig::datagram_first(), false);
    link.on_line(vt_state(1, 20, 4, b"", b"")).await.unwrap();
    for i in 0..12 {
        link.on_line(output(1, format!("row {i}\r\n").as_bytes())).await.unwrap();
    }
    settle().await;
    let lines = drain(&mut received);
    let kinds = events(&lines);
    assert!(!kinds.contains(&"output".to_owned()), "no output line forwarded: {kinds:?}");
    let history: Vec<u8> =
        lines.iter().filter(|line| line["event"] == "viewport-history").flat_map(decoded).collect();
    let history = String::from_utf8_lossy(&history);
    assert!(history.contains("row 0") && history.contains("row 8"), "{history:?}");
    assert!(!history.contains("row 11"), "row 11 is still on the screen: {history:?}");
    let mut phone = SyncReceiver::new();
    for datagram in datagrams.sent.lock().unwrap().iter() {
        let _ = phone.on_datagram(datagram);
    }
    assert!(screen_text(phone.screen().unwrap()).contains("row 11"));
}

#[tokio::test]
async fn viewport_link_a_resize_ends_then_restarts_in_order() {
    let (mut link, _datagrams, mut received) = rig(SelectorConfig::datagram_first(), false);
    link.on_line(vt_state(1, 20, 4, b"one", b"")).await.unwrap();
    link.on_line(output(1, b" two")).await.unwrap();
    let resized = format!(
        "{{\"event\":\"resized\",\"surface\":1,\"cols\":30,\"rows\":5,\"replay\":\"{}\"}}\n",
        b64(b"one two")
    );
    link.on_line(resized.into_bytes()).await.unwrap();
    assert!(link.syncing(1));
    settle().await;
    let lines = drain(&mut received);
    let kinds = events(&lines);
    let at = |name: &str, from: usize| kinds.iter().skip(from).position(|k| k == name).map(|i| i + from);
    let end = at("viewport-sync-end", 0).expect("an end");
    // The datagram path's last screen in full, then the end, the resize, the new epoch.
    assert_eq!(kinds[end - 1], "output");
    assert!(String::from_utf8_lossy(&decoded(&lines[end - 1])).contains("one two"));
    assert_eq!(kinds[end + 1], "resized");
    assert_eq!(kinds[end + 2], "viewport-sync");
    assert_ne!(lines[end + 2]["epoch"], lines[1]["epoch"], "a new epoch");
    // A line without a replay ends it for good.
    link.on_line(b"{\"event\":\"resized\",\"surface\":1,\"cols\":30,\"rows\":6}\n".to_vec()).await.unwrap();
    assert!(!link.syncing(1));
}

#[tokio::test]
async fn viewport_link_colors_end_and_restart_from_the_model() {
    let (mut link, _datagrams, mut received) = rig(SelectorConfig::datagram_first(), false);
    link.on_line(vt_state(1, 20, 4, b"abc", b"")).await.unwrap();
    link.on_line(b"{\"event\":\"colors-changed\",\"surface\":1,\"foreground\":\"#ffffff\"}\n".to_vec())
        .await
        .unwrap();
    assert!(link.syncing(1));
    settle().await;
    let kinds = events(&drain(&mut received));
    let end = kinds.iter().position(|k| k == "viewport-sync-end").unwrap();
    assert_eq!(kinds[end + 1..end + 3], ["colors-changed", "viewport-sync"]);
    // Detached: ended, not restarted.
    link.on_line(b"{\"event\":\"detached\",\"surface\":1}\n".to_vec()).await.unwrap();
    assert!(!link.syncing(1));
}

#[tokio::test]
async fn viewport_link_agent_cli_and_hybrid_surfaces_never_sync() {
    let (mut link, datagrams, mut received) = rig(SelectorConfig::datagram_first(), false);
    link.on_line(b"{\"event\":\"agent-cli-frame\",\"surface\":5,\"frame\":1}\n".to_vec()).await.unwrap();
    link.on_line(vt_state(5, 20, 4, b"x", b"")).await.unwrap();
    link.hybrid_marks().observe(br#"{"cmd":"attach-surface","id":1,"surface":6,"hybrid_stream":"s"}"#);
    link.on_line(vt_state(6, 20, 4, b"y", b"")).await.unwrap();
    link.on_line(output(5, b"plain")).await.unwrap();
    assert!(!link.syncing(5) && !link.syncing(6));
    let kinds = events(&drain(&mut received));
    assert_eq!(kinds, ["agent-cli-frame", "vt-state", "vt-state", "output"]);
    assert!(datagrams.sent.lock().unwrap().is_empty());
}

#[tokio::test]
async fn viewport_link_stream_path_forwards_batches_and_stamps_only_when_asked() {
    // The default selector starts on the stream: every batch goes on, in order.
    for pseq in [false, true] {
        let (mut link, _datagrams, mut received) = rig(SelectorConfig::default(), pseq);
        link.on_line(vt_state(2, 20, 4, b"", b"")).await.unwrap();
        link.on_line(output(2, b"a")).await.unwrap();
        link.on_line(output(2, b"b")).await.unwrap();
        link.on_line(b"{\"id\":1,\"ok\":true}\n".to_vec()).await.unwrap();
        link.finish().await.unwrap();
        let lines = drain(&mut received);
        let outputs: Vec<&serde_json::Value> = lines.iter().filter(|l| l["event"] == "output").collect();
        assert_eq!(outputs.iter().map(|l| decoded(l)).collect::<Vec<_>>(), [b"a".to_vec(), b"b".to_vec()]);
        assert!(outputs.iter().all(|l| l.get("pseq").is_some() == pseq), "{outputs:?}");
        assert_eq!(events(&lines).last().map(String::as_str), Some("viewport-sync-end"));
    }
}

#[test]
fn viewport_link_hybrid_marks_read_only_hybrid_attaches() {
    let marks = HybridMarks::default();
    marks.observe(br#"{"cmd":"attach-surface","id":1,"surface":7}"#);
    marks.observe(br#"{"cmd":"send","id":2,"surface":8,"bytes":"aHlicmlkXw=="}"#);
    marks.observe(br#"{"cmd":"attach-surface","id":3,"surface":9,"hybrid_frame":4}"#);
    assert!(!marks.contains(7) && !marks.contains(8) && marks.contains(9));
}
