use base64::Engine as _;
use cmux_terminal_projection::sync::{HistoryTracker, SyncSender};

use super::*;
use crate::{Link, LinkConfig, Role};

fn feed(term: &mut Terminal, bytes: &[u8]) {
    for &byte in bytes {
        term.advance(byte);
    }
}

fn shown(cols: usize, rows: usize, bytes: &[u8]) -> (Terminal, ScreenState) {
    let mut term = Terminal::new(cols, rows, 100);
    feed(&mut term, bytes);
    let state = ScreenState::capture(&term);
    (term, state)
}

/// A fresh terminal fed `render_screen(None, ..)` shows the host's screen.
fn assert_repaints(cols: usize, rows: usize, host: &[u8]) {
    let (_, next) = shown(cols, rows, host);
    let mut phone = Terminal::new(cols, rows, 100);
    // Something else on the phone first: the repaint owes it nothing.
    feed(&mut phone, b"\x1b[41mjunk\x1b[0m\r\n\xe4\xb8\xad\xe6\x96\x87 \x1b[?2004h\x1b[5 q");
    feed(&mut phone, &render_screen(None, &next));
    assert_eq!(ScreenState::capture(&phone), next, "repaint of {host:?}");
    assert!(phone.history.is_empty(), "a repaint keeps out of the scrollback");
}

/// A terminal showing `before` fed `render_screen(Some(before), after)` shows `after`.
fn assert_diffs(cols: usize, rows: usize, before: &[u8], after: &[u8]) {
    let (_, prev) = shown(cols, rows, before);
    let (_, next) = shown(cols, rows, &[before, after].concat());
    // The phone drew `prev` from the program's bytes, or from a repaint.
    let mut phone = Terminal::new(cols, rows, 100);
    feed(&mut phone, before);
    feed(&mut phone, &render_screen(Some(&prev), &next));
    assert_eq!(ScreenState::capture(&phone), next, "diff {before:?} -> {after:?}");
    let mut phone = Terminal::new(cols, rows, 100);
    feed(&mut phone, &render_screen(None, &prev));
    feed(&mut phone, &render_screen(Some(&prev), &next));
    assert_eq!(ScreenState::capture(&phone), next, "diff after a repaint {before:?} -> {after:?}");
}

#[test]
fn a_repaint_shows_the_screen() {
    // Styles, an erase in a background, a link.
    assert_repaints(
        20,
        4,
        b"\x1b[1;31mred\x1b[0m \x1b[3;4:3;58;2;1;2;3mcurl\x1b[0m\r\n\x1b[48;5;21mbg\x1b[K\x1b[0m\r\n\
              \x1b]8;id=1;https://example.com\x1b\\link\x1b]8;;\x1b\\ \x1b[7mrev",
    );
    // Wide glyphs, one wrapping from the last column of a middle row and of the last row.
    assert_repaints(9, 3, "ab\u{4e2d}\u{6587}x\r\n12345678\u{4e2d}\u{6587}".as_bytes());
    assert_repaints(9, 3, "\x1b[3;1H12345678\u{4e2d}".as_bytes());
    assert_repaints(9, 3, "\x1b[1;2r\x1b[3;1H12345678\u{4e2d}\x1b[r".as_bytes());
    assert_repaints(9, 3, "\x1b[44m\x1b[1;2r\x1b[3;1H12345678\u{4e2d}\x1b[r\x1b[0m".as_bytes());
    // A wide glyph's other half overwritten: a blank in its full style.
    assert_repaints(10, 2, "\x1b[31;1m\u{4e2d}\u{6587}\x1b[0m\x1b[1;2Hx\x1b[1;3Hy".as_bytes());
    // Clusters, combining marks.
    assert_repaints(10, 2, "e\u{301}\u{1f44d}\u{1f3fd}\u{2764}\u{fe0f}!".as_bytes());
    // The cursor: hidden, a shape, a place.
    assert_repaints(10, 3, b"abc\x1b[?25l\x1b[5 q\x1b[2;7H");
    // Modes.
    assert_repaints(10, 2, b"\x1b[?1h\x1b=\x1b[?2004h\x1b[?1000h\x1b[?1006h\x1b[=5u\x1b[?12h\x1b[?2027l");
    // The alternate screen.
    assert_repaints(10, 3, b"primary\x1b[?1049h\x1b[2;3Halt\x1b[?1004h");
    // A blank screen.
    assert_repaints(5, 2, b"");
}

#[test]
fn a_diff_from_the_previous_screen_shows_the_next() {
    assert_diffs(12, 3, b"hello\r\nworld", b"\x1b[1;3HLL\x1b[33m!\x1b[0m");
    assert_diffs(12, 3, b"hello\r\nworld", "\x1b[2;2H\u{4e2d}".as_bytes());
    assert_diffs(12, 3, "ab\u{4e2d}cd".as_bytes(), b"\x1b[1;4Hx");
    assert_diffs(9, 3, b"one\r\ntwo", "\x1b[1;1H12345678\u{4e2d}".as_bytes());
    assert_diffs(9, 3, b"one", "\x1b[3;1H12345678\u{4e2d}".as_bytes());
    assert_diffs(9, 3, b"one", "\x1b[1;2r\x1b[3;1H12345678\u{4e2d}\x1b[r".as_bytes());
    assert_diffs(12, 3, b"shell $ ", b"\x1b[?1049h\x1b[Hvim\x1b[?1h\x1b=");
    assert_diffs(12, 3, b"\x1b[?1049h\x1b[Hvim", b"\x1b[?1049l");
    assert_diffs(12, 3, b"a\r\nb\r\nc", b"\r\nd\r\ne");
    assert_diffs(12, 3, b"x\x1b[?2004h", b"\x1b[?2004l\x1b[?25l\x1b[2 q\x1b[=1u");
    assert_diffs(12, 3, b"x\x1b[42m\x1b[K", b"\x1b[0m\x1b[1;5H\x1b[44m\x1b[2X");
}

#[test]
fn the_same_screen_renders_nothing() {
    let (_, state) = shown(8, 2, b"same");
    assert!(render_screen(Some(&state), &state).is_empty());
}

#[test]
fn history_goes_to_the_scrollback_and_the_screen_is_repainted() {
    let (cols, rows) = (10, 3);
    let mut host = Terminal::new(cols, rows, 100);
    let mut tracker = HistoryTracker::new();
    let mut phone = Terminal::new(cols, rows, 100);
    feed(&mut host, b"1\r\n2\r\n3");
    feed(&mut phone, b"1\r\n2\r\n3");
    assert!(tracker.take_new_rows(&host).is_empty());
    // Two rows scroll off, then five more (more than the screen holds).
    for more in [&b"\r\n4\r\n5"[..], b"\r\n6\r\n7\r\n8\r\n9\r\n10"] {
        feed(&mut host, more);
        let new_rows = tracker.take_new_rows(&host);
        assert!(!new_rows.is_empty());
        let screen = ScreenState::capture(&host);
        feed(&mut phone, &render_history(&new_rows, &screen));
        assert_eq!(phone.history, host.history);
        assert_eq!(ScreenState::capture(&phone), screen);
    }
    // A cleared scrollback starts over.
    feed(&mut host, b"\x1b[3J\r\n11");
    let new_rows = tracker.take_new_rows(&host);
    let screen = ScreenState::capture(&host);
    feed(&mut phone, &render_history(&new_rows, &screen));
    assert_eq!(phone.history, host.history);
    assert_eq!(ScreenState::capture(&phone), screen);
}

#[test]
fn rows_alone_go_to_the_scrollback() {
    let mut host = Terminal::new(10, 3, 100);
    feed(&mut host, b"1\r\n2\r\n3\r\n4");
    let rows = HistoryTracker::new().take_new_rows(&host);
    let mut phone = Terminal::new(10, 3, 100);
    feed(&mut phone, &push_history(&rows, 10, 3));
    assert_eq!(phone.history, host.history);
    assert_eq!(ScreenState::capture(&phone), ScreenState::blank(10, 3));
}

fn pair() -> (Link, Link) {
    let (a, b) = tokio::io::duplex(1 << 20);
    (
        Link::new(a, Role::Phone, LinkConfig::default(), None),
        Link::new(b, Role::Mac, LinkConfig::default(), None),
    )
}

async fn next_data(receiver: &mut ViewportReceiver) -> Vec<u8> {
    let event = tokio::time::timeout(std::time::Duration::from_secs(5), receiver.recv()).await;
    match event.expect("an event in time") {
        Some(ChannelEvent::Data(bytes)) => bytes.to_vec(),
        other => panic!("unexpected {other:?}"),
    }
}

fn output_data(line: &[u8]) -> Vec<u8> {
    let value: Value = serde_json::from_slice(line).expect("json");
    assert_eq!(value["event"], "output");
    assert_eq!(value["surface"], 7);
    assert!(line.ends_with(b"\n"));
    base64::engine::general_purpose::STANDARD.decode(value["data"].as_str().unwrap()).unwrap()
}

#[test]
fn daemon_args_ask_for_pseq_and_only_with_an_overlay_for_sync() {
    let hub = PhoneViewport::new(None, true);
    assert!(!hub.requests_sync());
    let mut args = serde_json::json!({ "session": "s" });
    hub.merge_daemon_args(&mut args);
    assert_eq!(args, serde_json::json!({ "session": "s", "pseq": true }));
}

#[tokio::test]
async fn the_wrapper_swallows_viewport_lines_and_injects_synced_screens() {
    let (phone, mac) = pair();
    let host = tokio::spawn(async move {
        let incoming = mac.accept().await.expect("incoming");
        (mac, incoming.channel)
    });
    let channel = phone.open("daemon", serde_json::json!({})).await.unwrap();
    let (mac, mac_channel) = host.await.unwrap();
    let hub = PhoneViewport::new(None, true);
    let (_sender, receiver) = channel.split();
    let mut receiver = hub.wrap(receiver);
    let send = |line: String| {
        let bytes = Bytes::from(format!("{line}\n"));
        let channel = &mac_channel;
        async move { channel.send(bytes).await.unwrap() }
    };

    // Lines that are not viewport lines pass unchanged, partial lines too.
    send(r#"{"event":"hello","surface":7}"#.into()).await;
    assert_eq!(next_data(&mut receiver).await, b"{\"event\":\"hello\",\"surface\":7}\n");
    mac_channel.send(Bytes::from_static(b"{\"event\":\"vt-state\",\"surface\":7,")).await.unwrap();
    mac_channel.send(Bytes::from_static(b"\"data\":\"\",\"cols\":10,\"rows\":3}\nraw")).await.unwrap();
    assert_eq!(
        next_data(&mut receiver).await,
        b"{\"event\":\"vt-state\",\"surface\":7,\"data\":\"\",\"cols\":10,\"rows\":3}\n"
    );

    // `raw` was the start of the marker's line.
    send(r#"{"event":"marker"}"#.into()).await;
    assert_eq!(next_data(&mut receiver).await, b"raw{\"event\":\"marker\"}\n");

    // The host's screen, as the host's sync sender has it.
    let (_, screen) = shown(10, 3, "synced \u{4e2d}\r\n\x1b[32mgreen".as_bytes());
    let mut sender = SyncSender::new(1200);
    sender.update(screen.clone());
    send(format!(r#"{{"event":"viewport-sync","surface":7,"epoch":{}}}"#, sender.epoch())).await;
    send(r#"{"event":"marker2"}"#.into()).await;
    assert_eq!(next_data(&mut receiver).await, b"{\"event\":\"marker2\"}\n");
    for datagram in sender.datagrams() {
        if let Some(ack) = hub.on_datagram(&datagram) {
            sender.on_ack(&ack);
        }
    }
    assert_eq!(sender.acked_seq(), 1);
    // On the stream path nothing is rendered; the switch renders the held screen.
    send(r#"{"event":"viewport-path","surface":7,"path":"datagram"}"#.into()).await;
    let mut phone_term = Terminal::new(10, 3, 100);
    feed(&mut phone_term, &output_data(&next_data(&mut receiver).await));
    assert_eq!(ScreenState::capture(&phone_term), screen);

    // A datagram while the receiver waits wakes it.
    let (_, screen2) = shown(10, 3, "synced \u{4e2d}\r\n\x1b[32mgreen\x1b[0m!".as_bytes());
    sender.update(screen2.clone());
    let datagrams = sender.datagrams();
    let feeder = {
        let hub = hub.clone();
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            datagrams.iter().fold(None, |last, d| hub.on_datagram(d).or(last))
        })
    };
    let line = next_data(&mut receiver).await;
    sender.on_ack(&feeder.await.unwrap().expect("an ack"));
    assert_eq!(sender.acked_seq(), 2);
    let diff = output_data(&line);
    assert!(diff.len() < 64, "a diff, not a repaint: {diff:?}");
    feed(&mut phone_term, &diff);
    assert_eq!(ScreenState::capture(&phone_term), screen2);

    // History rows, then the screen repainted.
    let mut rows = Vec::new();
    rows.extend_from_slice(b"old\r\n");
    let data = base64::engine::general_purpose::STANDARD.encode(&rows);
    send(format!(r#"{{"event":"viewport-history","surface":7,"data":"{data}"}}"#)).await;
    feed(&mut phone_term, &output_data(&next_data(&mut receiver).await));
    assert_eq!(phone_term.history.len(), 1);
    assert_eq!(ScreenState::capture(&phone_term), screen2);

    // The end: unregistered, swallowed.
    send(r#"{"event":"viewport-sync-end","surface":7}"#.into()).await;
    send(r#"{"event":"after"}"#.into()).await;
    assert_eq!(next_data(&mut receiver).await, b"{\"event\":\"after\"}\n");
    sender.update(ScreenState::blank(10, 3));
    assert!(sender.datagrams().iter().all(|d| hub.on_datagram(d).is_none()));

    mac_channel.close("done", "").await;
    match receiver.recv().await {
        Some(ChannelEvent::Closed(info)) => assert_eq!(info.code, "done"),
        other => panic!("unexpected {other:?}"),
    }
    assert!(receiver.recv().await.is_none());
    drop(mac);
}

#[tokio::test]
async fn without_a_hub_everything_passes() {
    let (phone, mac) = pair();
    let host = tokio::spawn(async move {
        let incoming = mac.accept().await.expect("incoming");
        (mac, incoming.channel)
    });
    let channel = phone.open("daemon", serde_json::json!({})).await.unwrap();
    let (_mac, mac_channel) = host.await.unwrap();
    let (_sender, receiver) = channel.split();
    let mut receiver = ViewportReceiver::new(receiver, None);
    let line = b"{\"event\":\"viewport-sync\",\"surface\":1,\"epoch\":5}\n";
    mac_channel.send(Bytes::from_static(line)).await.unwrap();
    assert_eq!(next_data(&mut receiver).await, line);
}
