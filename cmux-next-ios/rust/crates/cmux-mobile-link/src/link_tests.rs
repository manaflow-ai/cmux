use super::*;

#[test]
fn probe_timeout_scales_with_the_round_trip() {
    let floor = Duration::from_secs(1);
    assert_eq!(probe_timeout(floor, None), floor, "no pong yet: the floor");
    assert_eq!(probe_timeout(floor, Some(Duration::from_millis(80))), floor, "lte: the floor");
    assert_eq!(
        probe_timeout(floor, Some(Duration::from_secs(1))),
        Duration::from_secs(3),
        "lossy-10's 1 s round trip"
    );
    assert_eq!(probe_timeout(floor, Some(Duration::from_secs(4))), PROBE_TIMEOUT_CAP);
}

#[test]
fn resume_hedge_scales_with_the_round_trip_within_bounds() {
    let ms = Duration::from_millis;
    assert_eq!(resume_hedge_after(None), RESUME_HEDGE_UNKNOWN);
    assert_eq!(resume_hedge_after(Some(ms(2))), RESUME_HEDGE_FLOOR);
    assert_eq!(resume_hedge_after(Some(ms(20))), RESUME_HEDGE_FLOOR);
    assert_eq!(resume_hedge_after(Some(ms(70))), ms(310));
    assert_eq!(resume_hedge_after(Some(ms(300))), ms(1000));
    assert_eq!(resume_hedge_after(Some(Duration::from_secs(2))), RESUME_HEDGE_CAP);
}

#[test]
fn busy_waits_scale_with_the_round_trip_within_the_fixed_waits() {
    let ms = Duration::from_millis;
    let after = SUSPECT_AFTER;
    assert_eq!(busy_waits(None, after), (OUTSTANDING_PROBE, after), "no pong yet: fixed waits");
    assert_eq!(busy_waits(Some(ms(20)), after), (ms(500), ms(1000)), "wifi: the floors");
    assert_eq!(busy_waits(Some(ms(70)), after), (ms(500), ms(1000)), "lte: the floors");
    assert_eq!(busy_waits(Some(ms(400)), after), (ms(1600), ms(1600)), "a slow cell link");
    assert_eq!(busy_waits(Some(ms(650)), after), (OUTSTANDING_PROBE, ms(2600)), "satellite");
    assert_eq!(busy_waits(Some(Duration::from_secs(2)), after), (OUTSTANDING_PROBE, after), "2g: caps");
    // A suspect_after below the floor caps it, without panicking.
    assert_eq!(busy_waits(Some(ms(10)), ms(300)), (ms(500), ms(300)));
}

fn pair() -> (Link, Link) {
    let (a, b) = tokio::io::duplex(64 * 1024);
    (
        Link::new(a, Role::Phone, LinkConfig::default(), None),
        Link::new(b, Role::Mac, LinkConfig::default(), None),
    )
}

/// A carrier the test can cut: two duplexes with a pump between; a cut
/// loses whatever is in flight, as a dropped path does.
fn cuttable() -> (tokio::io::DuplexStream, tokio::io::DuplexStream, Vec<JoinHandle<()>>) {
    let (a, pump_a) = tokio::io::duplex(64 * 1024);
    let (pump_b, b) = tokio::io::duplex(64 * 1024);
    let (ra, wa) = tokio::io::split(pump_a);
    let (rb, wb) = tokio::io::split(pump_b);
    let copy = |mut r: tokio::io::ReadHalf<tokio::io::DuplexStream>,
                mut w: tokio::io::WriteHalf<tokio::io::DuplexStream>| {
        tokio::spawn(async move {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            // About 16 MB/s with a chunk held in the path each
            // millisecond, so a cut always lands mid-stream and loses it.
            let mut buf = vec![0u8; 16 * 1024];
            while let Ok(n) = r.read(&mut buf).await {
                tokio::time::sleep(Duration::from_millis(1)).await;
                if n == 0 || w.write_all(&buf[..n]).await.is_err() {
                    return;
                }
            }
        })
    };
    let pumps = vec![copy(ra, wb), copy(rb, wa)];
    (a, b, pumps)
}

/// The reliable link: a carrier cut mid-stream is resumed over a new one,
/// and the channel sees every byte once, in order, both ways, without a
/// reopen; only what the peer lacked is replayed.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reliable_link_resumes_a_cut_carrier_without_loss_or_duplicates() {
    let registry = Arc::new(rel::ResumeRegistry::default());
    let config = LinkConfig {
        keepalive: None,
        reliable: Some(ReliableConfig { registry: Some(Arc::clone(&registry)), ..ReliableConfig::default() }),
        ..LinkConfig::default()
    };
    let (a, b, pumps) = cuttable();
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac_config = config.clone();
    let (carriers_tx, mut carriers) = mpsc::unbounded_channel::<tokio::io::DuplexStream>();
    let _ = carriers_tx.send(b);
    let server = tokio::spawn(async move {
        let mut served = Vec::new();
        while let Some(stream) = carriers.recv().await {
            match Link::accept_reliable(stream, mac_config.clone(), None).await.unwrap() {
                Accepted::New(mac) => {
                    let mut incoming = mac.accept().await.expect("incoming");
                    served.push(tokio::spawn(async move {
                        // Echo every byte back.
                        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
                            incoming.channel.send(bytes).await.unwrap();
                        }
                        mac
                    }));
                }
                Accepted::Resumed(_) => {}
            }
        }
    });
    let channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    let (sender, mut receiver) = channel.split();
    let total = 4 * 1024 * 1024;
    let data: Vec<u8> = (0..total).map(|i| (i * 7 + i / 251) as u8).collect();
    let expected = data.clone();
    let writer = tokio::spawn(async move {
        for chunk in data.chunks(10_000) {
            sender.send(Bytes::copy_from_slice(chunk)).await.unwrap();
        }
        sender
    });
    let reader = tokio::spawn(async move {
        let mut got = Vec::with_capacity(total);
        while got.len() < total {
            match receiver.recv().await.unwrap() {
                ChannelEvent::Data(bytes) => got.extend_from_slice(&bytes),
                other => panic!("the channel saw {other:?}"),
            }
        }
        got
    });
    // Cut the carrier three times while bytes flow both ways.
    let mut pumps = pumps;
    for _ in 0..3 {
        tokio::time::sleep(Duration::from_millis(40)).await;
        for pump in pumps.drain(..) {
            pump.abort();
        }
        let (a, b, next) = cuttable();
        pumps = next;
        let _ = carriers_tx.send(b);
        let report = phone.resume_carrier(a, None).await.expect("resume");
        assert_eq!(report.round_trips, 1);
    }
    let got = tokio::time::timeout(Duration::from_secs(30), reader).await.expect("all bytes back").unwrap();
    assert!(got == expected, "every byte once, in order");
    let _sender = writer.await.unwrap();
    let stats = phone.reliable_stats().unwrap();
    assert_eq!(stats.resumes, 3);
    assert_eq!(stats.duplicates_dropped, 0, "only what the Mac lacked was replayed to the phone: {stats:?}");
    assert!(stats.replayed_bytes <= stats.unacked_at_drop_bytes, "{stats:?}");
    assert!(stats.unacked_at_drop_bytes > 0, "the cuts came mid-stream: {stats:?}");
    assert!(stats.replayed_bytes > 0, "a cut lost bytes in flight and the resume replayed them: {stats:?}");
    println!("phone {stats:?}");
    for (metric, value) in [
        ("dups", stats.duplicates_dropped as f64),
        ("holes", 0.0),
        ("reattaches", 0.0),
        ("resume_bytes", stats.replayed_bytes as f64),
        ("unacked_at_drop_bytes", stats.unacked_at_drop_bytes as f64),
        ("resume_round_trips", stats.resume_round_trips as f64),
    ] {
        println!(
            "after NETCOND {{\"surface\":\"terminal\",\"profile\":\"cut-40ms@1\",\"phase\":\"reconnect\",\"scale\":\"1x\",\"metric\":\"{metric}\",\"value\":{value},\"run\":0,\"seed\":0}}"
        );
    }
    assert!(!phone.is_closed());
    phone.close("done");
    drop(carriers_tx);
    server.await.unwrap();
}

/// BEFORE (today's link, `reliable: None`), the same cut: the link shuts,
/// the channel closes mid-stream and the bytes in flight are gone, so the
/// phone must redial, reopen and re-fetch.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn before_a_cut_carrier_closes_the_link_and_its_channels() {
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let (a, b, pumps) = cuttable();
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let server = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("incoming");
        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            if incoming.channel.send(bytes).await.is_err() {
                break;
            }
        }
    });
    let channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    let (sender, mut receiver) = channel.split();
    let total = 4 * 1024 * 1024;
    let writer = tokio::spawn(async move {
        let mut sent = 0usize;
        for chunk in vec![1u8; total].chunks(10_000) {
            if sender.send(Bytes::copy_from_slice(chunk)).await.is_err() {
                break;
            }
            sent += chunk.len();
        }
        sent
    });
    tokio::time::sleep(Duration::from_millis(40)).await;
    for pump in pumps {
        pump.abort();
    }
    let mut got = 0usize;
    let closed = loop {
        match tokio::time::timeout(Duration::from_secs(10), receiver.recv()).await {
            Ok(Some(ChannelEvent::Data(bytes))) => got += bytes.len(),
            Ok(_) => break true,
            Err(_) => break false,
        }
    };
    assert!(closed, "today's channel ends with the carrier");
    let sent = writer.await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        while !phone.is_closed() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("today's link shuts with its carrier");
    let lost = sent.saturating_sub(got);
    println!("before: sent {sent} echoed {got} lost {lost}");
    for (metric, value) in
        [("dups", 0.0), ("holes", lost as f64), ("reattaches", 1.0), ("resume_round_trips", f64::NAN)]
    {
        let value = if value.is_nan() { "null".to_string() } else { value.to_string() };
        println!(
            "before NETCOND {{\"surface\":\"terminal\",\"profile\":\"cut-40ms@1\",\"phase\":\"reconnect\",\"scale\":\"1x\",\"metric\":\"{metric}\",\"value\":{value},\"run\":0,\"seed\":0}}"
        );
    }
    assert!(lost > 0);
    server.abort();
}

fn reliable_config() -> LinkConfig {
    LinkConfig {
        keepalive: None,
        reliable: Some(ReliableConfig {
            registry: Some(Arc::new(rel::ResumeRegistry::default())),
            ..ReliableConfig::default()
        }),
        ..LinkConfig::default()
    }
}

/// A reliable link takes the parked Mac's deflated data (wire type 5) as
/// a link without the reliable mode does: bare (as base sends it) or
/// sequenced (as a reliable Mac does), the channel gets the plain bytes.
#[tokio::test]
async fn a_reliable_link_reads_deflated_data_bare_or_sequenced() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let phone = Link::new(a, Role::Phone, reliable_config(), None);
    let (read, write) = tokio::io::split(b);
    let mut from_phone = FramedRead::new(read, FrameCodec);
    let mut to_phone = FramedWrite::new(write, FrameCodec);
    let mut channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    let mut kinds = Vec::new();
    while kinds.len() < 2 {
        let frame = tokio::time::timeout(Duration::from_secs(5), from_phone.next())
            .await
            .expect("the phone's opening frames")
            .expect("open stream")
            .unwrap();
        kinds.push(frame.kind);
    }
    assert_eq!(kinds, [FrameType::Hello, FrameType::Seq], "a reliable phone's hello and sequenced open");

    let plain = Bytes::from("a terminal row / another chat delta\n".repeat(200));
    let mut deflated = Frame::new(channel.id(), FrameType::Data, plain.clone());
    deflated.deflate_if_smaller();
    assert_eq!(deflated.kind, FrameType::DeflatedData);
    to_phone.send(Frame::new(channel.id(), FrameType::DeflatedData, deflated.payload.clone())).await.unwrap();
    let sequenced = rel::seq_payload(1, FrameType::DeflatedData, &deflated.payload);
    to_phone.send(Frame::new(channel.id(), FrameType::Seq, sequenced)).await.unwrap();
    for how in ["bare", "sequenced"] {
        match tokio::time::timeout(Duration::from_secs(5), channel.recv()).await.expect(how) {
            Some(ChannelEvent::Data(bytes)) => assert_eq!(bytes, plain, "{how} deflated data"),
            other => panic!("{how}: unexpected {other:?}"),
        }
    }
    assert!(!phone.is_closed(), "{:?}", phone.closed_state().borrow().clone());
}

/// A reliable link whose Mac no longer has it (the phone heard the Mac
/// on it, then the Mac restarted): the resume is refused and the link
/// closes as today.
#[tokio::test]
async fn a_resume_the_mac_does_not_know_is_refused() {
    let (a, b) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, reliable_config(), None);
    let Accepted::New(mac) = Link::accept_reliable(b, reliable_config(), None).await.unwrap() else {
        panic!("a new link");
    };
    let echo = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("incoming");
        if let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            incoming.channel.send(bytes).await.unwrap();
        }
        mac
    });
    let mut channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    channel.send(Bytes::from_static(b"hi")).await.unwrap();
    assert!(matches!(channel.recv().await, Some(ChannelEvent::Data(_))));
    drop(echo.await.unwrap());
    // A Mac with a new registry: it never had this link.
    let (a, b) = tokio::io::duplex(64 * 1024);
    let mac = tokio::spawn(Link::accept_reliable(b, reliable_config(), None));
    assert!(phone.resume_carrier(a, None).await.is_err());
    assert!(phone.is_closed());
    assert!(mac.await.unwrap().is_err());
}

/// The link's first carrier drops before the Mac reads its `New` (the
/// phone queued it and a channel's data behind it): the phone, which
/// never heard the Mac on the link, reopens it over the next carrier,
/// the Mac opens it then, and every byte arrives once.
#[tokio::test]
async fn a_link_whose_first_carrier_dropped_before_its_hello_reopens() {
    let config = reliable_config();
    let (a, b) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    channel.send(Bytes::from_static(b"before the cut")).await.unwrap();
    // The Mac never reads this carrier.
    drop(b);
    phone.drop_carrier("test cut");
    let (a, b) = tokio::io::duplex(64 * 1024);
    let mac = tokio::spawn(Link::accept_reliable(b, config.clone(), None));
    phone.resume_carrier(a, None).await.expect("reopen");
    let Accepted::New(mac) = mac.await.unwrap().expect("accept") else {
        panic!("the Mac never had the link: a new one");
    };
    let mut incoming = mac.accept().await.expect("incoming");
    assert_eq!(incoming.service, "echo");
    channel.send(Bytes::from_static(b" and after")).await.unwrap();
    let mut got = Vec::new();
    while got.len() < b"before the cut and after".len() {
        match incoming.channel.recv().await {
            Some(ChannelEvent::Data(bytes)) => got.extend_from_slice(&bytes),
            other => panic!("unexpected {other:?}"),
        }
    }
    assert_eq!(&got[..], b"before the cut and after");
    // A late `New` of the first carrier finds the link open: refused.
    let (a, b) = tokio::io::duplex(64 * 1024);
    let mut late = FramedWrite::new(a, FrameCodec);
    late.send(Frame::new(0, FrameType::Hello, phone.inner.hello(HelloKind::New).encode())).await.unwrap();
    assert!(Link::accept_reliable(b, config, None).await.is_err());
    assert!(!phone.is_closed() && !mac.is_closed());
}

/// A writer whose carrier dropped can still be holding a frame it took
/// from the outbox. It must not log it: the next carrier's replay may
/// already have read the log, and the frame would reach the peer on no
/// carrier (seen as "channel 3 skipped from 7271 to 7282" in the host
/// matrix). It is handed back unlogged, first in line for the next one.
#[tokio::test]
async fn a_dropped_carriers_writer_logs_nothing_more() {
    let (a, _b) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, reliable_config(), None);
    let reliable = phone.inner.reliable.as_ref().unwrap();
    let old = *reliable.generation.borrow();
    let frame = Frame::new(1, FrameType::Data, Bytes::from_static(b"late"));
    assert!(matches!(phone.inner.seal(frame.clone(), Some(old)), Sealed::Send(_)));
    let logged = phone.inner.logged_bytes(1);
    assert!(logged > 0);
    phone.drop_carrier("test cut");
    let Sealed::Superseded(back) = phone.inner.seal(frame.clone(), Some(old)) else {
        panic!("the old carrier's writer sealed a frame after the drop");
    };
    assert_eq!(back, frame);
    assert_eq!(phone.inner.logged_bytes(1), logged, "nothing more was logged");
    phone.inner.outboxes[MAIN].unpop(back);
    assert!(matches!(phone.inner.outboxes[MAIN].pop(false), Some(Next::Frame(first)) if first == frame));
}

#[tokio::test]
async fn a_marked_send_is_stamped_when_its_last_byte_is_flushed() {
    let (phone, mac) = pair();
    let server = tokio::spawn(async move {
        let incoming = mac.accept().await.expect("incoming");
        let (sender, _receiver) = incoming.channel.split();
        let mark = crate::frame::FlushMark::new();
        assert_eq!(mark.flushed_us(), None);
        let before = crate::frame::epoch_us();
        // Two chunks: the mark rides the last.
        sender.send_marked(Bytes::from(vec![1u8; DATA_CHUNK + 5]), Some(mark.clone())).await.unwrap();
        (mac, sender, mark, before)
    });
    let mut channel = phone.open("marked", serde_json::json!({})).await.unwrap();
    let mut got = 0;
    while got < DATA_CHUNK + 5 {
        match channel.recv().await.unwrap() {
            ChannelEvent::Data(bytes) => got += bytes.len(),
            other => panic!("unexpected {other:?}"),
        }
    }
    let (_mac, _sender, mark, before) = server.await.unwrap();
    let flushed = mark.flushed_us().expect("stamped once the phone has the bytes");
    assert!(flushed >= before);
    mark.set(flushed + 1_000_000);
    assert_eq!(mark.flushed_us(), Some(flushed), "the first flush wins");
}

#[tokio::test]
async fn open_echo_close_and_ping() {
    let (phone, mac) = pair();
    let server = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("incoming");
        assert_eq!(incoming.service, "echo");
        assert_eq!(incoming.args["x"], 1);
        assert_eq!(incoming.channel.id() % 2, 1);
        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            incoming.channel.send(bytes).await.unwrap();
        }
        mac
    });
    let mut channel = phone.open("echo", serde_json::json!({"x": 1})).await.unwrap();
    let big = Bytes::from(vec![7u8; crate::frame::MAX_PAYLOAD * 2 + 3]);
    channel.send(big.clone()).await.unwrap();
    let mut got = Vec::new();
    while got.len() < big.len() {
        match channel.recv().await.unwrap() {
            ChannelEvent::Data(bytes) => got.extend_from_slice(&bytes),
            other => panic!("unexpected {other:?}"),
        }
    }
    assert_eq!(&got[..], &big[..]);
    assert!(phone.ping().await.unwrap() < Duration::from_secs(1));
    channel.close("done", "").await;
    let mac = server.await.unwrap();
    phone.close("bye");
    assert_eq!(mac.closed().await, "peer closed the link");
}

/// Closing a channel wakes its own send that waits for queue room: a
/// cancelled upload over a stalled link must not keep the phone's file open.
#[tokio::test]
async fn close_wakes_a_send_waiting_for_room() {
    // The peer never reads, so the channel's queue fills and the send waits.
    let (a, _stalled) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
    let channel = phone.open("upload", serde_json::json!({})).await.unwrap();
    let sender = Arc::new(channel.sender);
    let sending = tokio::spawn({
        let sender = Arc::clone(&sender);
        async move { sender.send(Bytes::from(vec![0u8; CHANNEL_QUEUE_BYTES * 8])).await }
    });
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(!sending.is_finished(), "the send waits for room");

    sender.close("cancelled", "").await;
    let sent = tokio::time::timeout(Duration::from_secs(5), sending)
        .await
        .expect("the close wakes the waiting send")
        .unwrap();
    assert!(matches!(sent, Err(LinkError::ChannelClosed)), "{sent:?}");
    drop(phone);
}

/// `sent_bytes` is a write's progress: it stops where a stalled link stops taking bytes and
/// reaches the whole write on a link that drains (iOS `DaemonClient` bounds a send by it).
#[tokio::test]
async fn sent_bytes_moves_only_while_the_link_takes_the_write() {
    let (a, _stalled) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
    let channel = phone.open("daemon", serde_json::json!({})).await.unwrap();
    let sender = Arc::new(channel.sender);
    let total = CHANNEL_QUEUE_BYTES * 8;
    let accepted = Arc::new(AtomicU64::new(0));
    sender.send(Bytes::from_static(b"other")).await.unwrap();
    assert_eq!(accepted.load(Ordering::Relaxed), 0);
    let sending = tokio::spawn({
        let sender = Arc::clone(&sender);
        let accepted = Arc::clone(&accepted);
        async move { sender.send_observed(Bytes::from(vec![0u8; total]), &accepted).await }
    });
    tokio::time::sleep(Duration::from_millis(200)).await;
    let stuck = sender.sent_bytes();
    assert!(stuck > 0 && stuck < total as u64, "part of the write got in: {stuck}");
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(sender.sent_bytes(), stuck, "a stalled link makes no progress");
    assert_eq!(accepted.load(Ordering::Relaxed), stuck - 5, "only the observed write");
    sender.close("cancelled", "").await;
    let _ = sending.await;

    let (phone, mac) = pair();
    let server = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("incoming");
        let mut got = 0;
        while got < total {
            match incoming.channel.recv().await {
                Some(ChannelEvent::Data(bytes)) => got += bytes.len(),
                other => panic!("unexpected {other:?}"),
            }
        }
        mac
    });
    let channel = phone.open("daemon", serde_json::json!({})).await.unwrap();
    channel.send(Bytes::from(vec![1u8; total])).await.unwrap();
    assert_eq!(channel.sender.sent_bytes(), total as u64);
    let _mac = server.await.unwrap();
}

/// The peer's close stops our sends: a Mac that refuses an upload before
/// reading it must not have the phone stream the whole file anyway.
#[tokio::test]
async fn the_peers_close_stops_our_sends() {
    let (phone, mac) = pair();
    let server = tokio::spawn(async move {
        let incoming = mac.accept().await.expect("incoming");
        incoming.channel.send(Bytes::from_static(b"refused")).await.unwrap();
        incoming.channel.close("forbidden", "no").await;
        mac
    });
    let mut channel = phone.open("upload", serde_json::json!({})).await.unwrap();
    assert!(matches!(channel.recv().await, Some(ChannelEvent::Data(_))));
    assert!(matches!(channel.recv().await, Some(ChannelEvent::Closed(_))));
    let sent = channel.send(Bytes::from(vec![0u8; 16])).await;
    assert!(matches!(sent, Err(LinkError::ChannelClosed)), "{sent:?}");
    let _mac = server.await.unwrap();
}

/// A stream that accepts at most `chunk` bytes every `pause`, like a
/// slow relay path.
struct Throttled {
    inner: tokio::io::DuplexStream,
    chunk: usize,
    pause: Duration,
    sleep: Option<std::pin::Pin<Box<tokio::time::Sleep>>>,
}

impl AsyncRead for Throttled {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for Throttled {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        use std::task::Poll;
        if let Some(sleep) = self.sleep.as_mut() {
            if sleep.as_mut().poll(cx).is_pending() {
                return Poll::Pending;
            }
            self.sleep = None;
        }
        let len = buf.len().min(self.chunk);
        let result = std::pin::Pin::new(&mut self.inner).poll_write(cx, &buf[..len]);
        if matches!(result, Poll::Ready(Ok(_))) {
            let pause = self.pause;
            self.sleep = Some(Box::pin(tokio::time::sleep(pause)));
        }
        result
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

use std::future::Future;

/// A ping must not queue behind bulk data: on a slow relay a 10 MiB
/// echo held the keepalive ping for 20 s and closed the link.
#[tokio::test]
async fn ping_overtakes_queued_bulk_data() {
    let (a, b) = tokio::io::duplex(64 * 1024);
    // About 1.6 MB/s from the phone.
    let a = Throttled { inner: a, chunk: 16 * 1024, pause: Duration::from_millis(10), sleep: None };
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let sink = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("incoming");
        let mut total = 0;
        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            total += bytes.len();
        }
        (mac, total)
    });
    let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
    // 4 MiB queued takes about 2.6 s to drain.
    for _ in 0..64 {
        channel.send(Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
    }
    let started = Instant::now();
    let rtt = phone.ping().await.unwrap();
    assert!(rtt < Duration::from_millis(1500), "ping waited {rtt:?} behind queued data");
    assert!(started.elapsed() < Duration::from_millis(1500));
    drop(channel);
    phone.close("done");
    let _ = sink.await;
}

/// The progress clock moves on every write taken and everything heard,
/// so a link that keeps moving never looks stalled however long it runs,
/// and a link that goes silent does, one quiet stretch after its last move.
#[tokio::test(start_paused = true)]
async fn the_progress_clock_follows_the_last_move_not_the_first() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let sink = async {
        let mut incoming = mac.accept().await.expect("incoming");
        while let Some(ChannelEvent::Data(_)) = incoming.channel.recv().await {}
    };
    let moves = async {
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        // A minute of a write every 5 s: far past a 10 s hold from the
        // first write, never 10 s quiet.
        for _ in 0..12 {
            let before = phone.progress_count();
            channel.send(Bytes::from_static(b"chunk")).await.unwrap();
            tokio::time::sleep(Duration::from_millis(10)).await;
            assert!(phone.progress_count() > before, "a write taken is progress");
            assert!(mac.progress_ago() < Duration::from_millis(100), "a frame heard is progress");
            tokio::time::sleep(Duration::from_secs(5)).await;
            assert!(phone.progress_ago() < Duration::from_secs(6), "{:?}", phone.progress_ago());
        }
        // Then silence: the clock runs from the last move.
        let count = phone.progress_count();
        tokio::time::sleep(Duration::from_secs(30)).await;
        assert_eq!(phone.progress_count(), count, "a silent link does not move");
        assert!(phone.progress_ago() >= Duration::from_secs(30), "{:?}", phone.progress_ago());
        drop(channel);
        phone.close("done");
    };
    tokio::join!(sink, moves);
    mac.close("done");
}

/// A Mac that floods one channel through a slow stream and, meanwhile,
/// answers on an input channel and a second bulk channel.
async fn flood_then_measure(lane: bool) -> (Duration, Duration) {
    let (a, b) = tokio::io::duplex(64 * 1024);
    // About 1.6 MB/s from the Mac.
    let b = Throttled { inner: b, chunk: 16 * 1024, pause: Duration::from_millis(10), sleep: None };
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    if lane {
        let (la, lb) = tokio::io::duplex(64 * 1024);
        phone.attach_input_lane(la);
        mac.attach_input_lane(lb);
    }
    let mut flood = phone.open("flood", serde_json::json!({})).await.unwrap();
    let mut other = phone.open("other", serde_json::json!({})).await.unwrap();
    let mut input = phone.open_on("input", serde_json::json!({}), Lane::Input).await.unwrap();
    assert_eq!(input.sender.on_input_stream(), lane);
    let server = tokio::spawn(async move {
        let mut channels = HashMap::new();
        for _ in 0..3 {
            let incoming = mac.accept().await.expect("incoming");
            channels.insert(incoming.service.clone(), incoming);
        }
        let flood = channels.remove("flood").unwrap();
        let mut other = channels.remove("other").unwrap();
        let mut input = channels.remove("input").unwrap();
        assert_eq!(input.lane, Lane::Input);
        let flooder = tokio::spawn(async move {
            // 8 MiB: about 5 s through the throttle.
            for _ in 0..128 {
                if flood.channel.send(Bytes::from(vec![b'y'; 64 * 1024])).await.is_err() {
                    return;
                }
            }
        });
        // Echo input and the other channel.
        loop {
            tokio::select! {
                Some(ChannelEvent::Data(bytes)) = input.channel.recv() => { let _ = input.channel.send(bytes).await; }
                Some(ChannelEvent::Data(bytes)) = other.channel.recv() => { let _ = other.channel.send(bytes).await; }
                else => break,
            }
        }
        flooder.abort();
        mac
    });
    // Let the flood fill the queues.
    let mut received = 0;
    while received < 512 * 1024 {
        if let Some(ChannelEvent::Data(bytes)) = flood.recv().await {
            received += bytes.len();
        }
    }
    let drain = tokio::spawn(async move { while flood.recv().await.is_some() {} });
    let started = Instant::now();
    input.send(Bytes::from_static(b"k")).await.unwrap();
    assert_eq!(input.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"k"))));
    let input_echo = started.elapsed();
    let started = Instant::now();
    other.send(Bytes::from_static(b"o")).await.unwrap();
    assert_eq!(other.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"o"))));
    let other_echo = started.elapsed();
    phone.close("done");
    drain.abort();
    server.abort();
    (input_echo, other_echo)
}

/// Head-of-line blocking: an input-lane reply overtakes a flood queued
/// on the same stream, and another bulk channel waits for at most its
/// round-robin turn, not for the flood's whole backlog.
#[tokio::test]
async fn input_and_other_channels_overtake_a_flood_on_one_stream() {
    let (input, other) = flood_then_measure(false).await;
    eprintln!("one stream: input {input:?}, other {other:?}");
    assert!(input < Duration::from_millis(400), "input echo took {input:?}");
    assert!(other < Duration::from_millis(800), "other channel echo took {other:?}");
}

/// Bulk turns are by bytes: a channel of one-key echo frames sends all
/// it has queued (up to a chunk) in one turn, not one key per chunk of
/// another channel's output (the typing_echo lossy-3 starvation).
#[test]
fn a_bulk_turn_is_a_chunk_of_bytes_not_one_frame() {
    let outbox = Outbox::default();
    for _ in 0..4 {
        outbox.push(Class::Bulk, Frame::new(1, FrameType::Data, vec![b'x'; DATA_CHUNK]));
    }
    for _ in 0..20 {
        outbox.push(Class::Bulk, Frame::new(2, FrameType::Data, vec![b'k'; 8]));
    }
    let order: Vec<u32> = std::iter::from_fn(|| match outbox.pop(false) {
        Some(Next::Frame(frame)) => Some(frame.channel),
        _ => None,
    })
    .collect();
    let mut expected = vec![1];
    expected.extend([2; 20]);
    expected.extend([1, 1, 1]);
    assert_eq!(order, expected);
    // Full chunks still alternate one per turn.
    for channel in [1, 2, 1, 2] {
        outbox.push(Class::Bulk, Frame::new(channel, FrameType::Data, vec![b'x'; DATA_CHUNK]));
    }
    let order: Vec<u32> = std::iter::from_fn(|| match outbox.pop(false) {
        Some(Next::Frame(frame)) => Some(frame.channel),
        _ => None,
    })
    .collect();
    assert_eq!(order, [1, 2, 1, 2]);
}

fn drain_order(outbox: &Outbox) -> Vec<u32> {
    std::iter::from_fn(|| match outbox.pop(false) {
        Some(Next::Frame(frame)) => Some(frame.channel),
        _ => None,
    })
    .collect()
}

/// Class 3 (RFD 0229 "Next 6"): a background frame goes only once no
/// bulk frame waits, in its own round robin.
#[tokio::test(start_paused = true)]
async fn background_frames_wait_behind_every_bulk_frame() {
    let outbox = Outbox::default();
    for channel in [3, 5, 3, 5] {
        outbox.push(Class::Background, Frame::new(channel, FrameType::Data, vec![b'h'; DATA_CHUNK]));
    }
    for channel in [1, 2, 1, 2] {
        outbox.push(Class::Bulk, Frame::new(channel, FrameType::Data, vec![b'x'; DATA_CHUNK]));
    }
    outbox.push(Class::Input, Frame::new(7, FrameType::Data, vec![b'k'; 1]));
    assert_eq!(drain_order(&outbox), [7, 1, 2, 1, 2, 3, 5, 3, 5]);
}

/// A terminal that never stops printing still lets history through:
/// once background has waited [`BACKGROUND_FLOOR`], it gets one frame,
/// and the floor's clock starts again.
#[tokio::test(start_paused = true)]
async fn background_gets_a_turn_per_floor_under_endless_bulk() {
    let outbox = Outbox::default();
    outbox.push(Class::Background, Frame::new(3, FrameType::Data, vec![b'h'; DATA_CHUNK]));
    outbox.push(Class::Background, Frame::new(3, FrameType::Data, vec![b'h'; DATA_CHUNK]));
    for _ in 0..4 {
        outbox.push(Class::Bulk, Frame::new(1, FrameType::Data, vec![b'x'; DATA_CHUNK]));
    }
    let pop = || match outbox.pop(false) {
        Some(Next::Frame(frame)) => frame.channel,
        _ => panic!("a frame"),
    };
    assert_eq!(pop(), 1);
    tokio::time::advance(BACKGROUND_FLOOR).await;
    assert_eq!(pop(), 3, "starved past the floor");
    assert_eq!(pop(), 1, "the floor's clock restarted");
    assert_eq!(pop(), 1);
    tokio::time::advance(BACKGROUND_FLOOR).await;
    assert_eq!(pop(), 3);
    assert_eq!(pop(), 1);
    assert!(outbox.pop(false).is_none());
}

/// The `background` field rides only when set; an old peer's open
/// parses as not background, and an old peer reading ours ignores it.
#[test]
fn open_request_background_on_the_wire() {
    let request = OpenRequest {
        service: "daemon".into(),
        args: serde_json::json!({}),
        lane: Lane::Bulk,
        delivery: None,
        background: true,
    };
    let wire = serde_json::to_value(&request).unwrap();
    assert_eq!(wire["background"], true);
    let back: OpenRequest = serde_json::from_value(wire).unwrap();
    assert!(back.background);
    assert_eq!(Class::of(back.lane, back.background), Class::Background);
    let old: OpenRequest = serde_json::from_str(r#"{"service":"daemon"}"#).unwrap();
    assert!(!old.background);
    assert_eq!(Class::of(old.lane, old.background), Class::Bulk);
    // Input stays input even if a peer also says background.
    assert_eq!(Class::of(Lane::Input, true), Class::Input);
}

/// The Mac sends 8 MiB of history on one channel while a terminal's
/// live output (1 MiB) goes on another, through about 1.6 MB/s. Returns
/// how long the live burst took and the history bytes the phone read
/// meanwhile.
async fn history_then_live(background: bool) -> (Duration, usize) {
    let (a, b) = tokio::io::duplex(64 * 1024);
    let b = Throttled { inner: b, chunk: 16 * 1024, pause: Duration::from_millis(10), sleep: None };
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let mut history = if background {
        phone.open_background("history", serde_json::json!({})).await.unwrap()
    } else {
        phone.open("history", serde_json::json!({})).await.unwrap()
    };
    let mut live = phone.open("live", serde_json::json!({})).await.unwrap();
    let server = tokio::spawn(async move {
        let mut channels = HashMap::new();
        for _ in 0..2 {
            let incoming = mac.accept().await.expect("incoming");
            channels.insert(incoming.service.clone(), incoming);
        }
        let history = channels.remove("history").unwrap();
        let mut live = channels.remove("live").unwrap();
        let flooder = tokio::spawn(async move {
            for _ in 0..128 {
                if history.channel.send(Bytes::from(vec![b'h'; 64 * 1024])).await.is_err() {
                    return;
                }
            }
        });
        if let Some(ChannelEvent::Data(_)) = live.channel.recv().await {
            for _ in 0..16 {
                let _ = live.channel.send(Bytes::from(vec![b'o'; 64 * 1024])).await;
            }
        }
        let _ = live.channel.recv().await;
        flooder.abort();
        mac
    });
    let mut received = 0;
    while received < 512 * 1024 {
        if let Some(ChannelEvent::Data(bytes)) = history.recv().await {
            received += bytes.len();
        }
    }
    let history_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counted = Arc::clone(&history_bytes);
    let drain = tokio::spawn(async move {
        while let Some(event) = history.recv().await {
            if let ChannelEvent::Data(bytes) = event {
                counted.fetch_add(bytes.len(), Ordering::Relaxed);
            }
        }
    });
    let started = Instant::now();
    live.send(Bytes::from_static(b"go")).await.unwrap();
    let mut got = 0;
    while got < 16 * 64 * 1024 {
        if let Some(ChannelEvent::Data(bytes)) = live.recv().await {
            got += bytes.len();
        }
    }
    let took = started.elapsed();
    let meanwhile = history_bytes.load(Ordering::Relaxed);
    phone.close("done");
    drain.abort();
    server.abort();
    (took, meanwhile)
}

/// RFD 0229 "Next 6" before/after: as bulk, history splits the link
/// with live output (round robin); as class 3 it yields, and live
/// output takes the whole link, while history still moves (the floor).
#[tokio::test]
async fn live_output_is_not_slowed_by_a_background_history_replay() {
    let (bulk, bulk_history) = history_then_live(false).await;
    let (background, background_history) = history_then_live(true).await;
    eprintln!(
        "1 MiB live under 8 MiB history: as bulk {bulk:?} ({bulk_history} history bytes meanwhile), \
             as background {background:?} ({background_history} history bytes meanwhile)"
    );
    assert!(background * 3 < bulk * 2, "background {background:?} vs bulk {bulk:?}");
    assert!(background_history > 0, "the floor lets history through");
}

/// With the input lane attached, input does not share the flooded
/// stream at all.
#[tokio::test]
async fn input_lane_stream_bypasses_a_flood() {
    let (input, _) = flood_then_measure(true).await;
    assert!(input < Duration::from_millis(100), "input echo took {input:?}");
}

/// A lane only this side attached (the peer's wait ran out) is never
/// used: input falls back to the main stream instead of vanishing.
#[tokio::test]
async fn a_lane_the_peer_never_attached_is_not_used() {
    let (phone, mac) = pair();
    let (la, _lb_unread) = tokio::io::duplex(64 * 1024);
    phone.expect_input_lane();
    phone.attach_input_lane(la);
    assert_eq!(phone.input_lane(), LaneState::Pending);
    let server = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("incoming");
        assert_eq!(incoming.lane, Lane::Input);
        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            incoming.channel.send(bytes).await.unwrap();
        }
    });
    let mut channel = phone.open_on("input", serde_json::json!({}), Lane::Input).await.unwrap();
    assert!(!channel.sender.on_input_stream());
    channel.send(Bytes::from_static(b"k")).await.unwrap();
    assert_eq!(channel.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"k"))));
    phone.close("done");
    let _ = server.await;
}

/// Writes are split into DATA_CHUNK frames.
#[tokio::test]
async fn large_writes_are_chunked() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
    channel.send(Bytes::from(vec![1u8; DATA_CHUNK * 3 + 1])).await.unwrap();
    let mut incoming = mac.accept().await.unwrap();
    let mut sizes = Vec::new();
    while sizes.iter().sum::<usize>() < DATA_CHUNK * 3 + 1 {
        if let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            sizes.push(bytes.len());
        }
    }
    assert_eq!(sizes, vec![DATA_CHUNK, DATA_CHUNK, DATA_CHUNK, 1]);
}

/// The `open` frame names the lane only for input; older peers ignore it.
#[test]
fn open_request_lane_on_the_wire() {
    let bulk = serde_json::to_value(OpenRequest {
        service: "echo".into(),
        args: serde_json::json!({}),
        lane: Lane::Bulk,
        delivery: None,
        background: false,
    })
    .unwrap();
    assert!(bulk.get("lane").is_none());
    assert!(bulk.get("background").is_none());
    assert!(bulk.get("delivery").is_none());
    let input = serde_json::to_value(OpenRequest {
        service: "daemon".into(),
        args: serde_json::json!({}),
        lane: Lane::Input,
        delivery: Some(Delivery::Ordered),
        background: false,
    })
    .unwrap();
    assert_eq!(input["lane"], "input");
    assert_eq!(input["delivery"], "ordered");
    let old: OpenRequest = serde_json::from_str(r#"{"service":"daemon"}"#).unwrap();
    assert_eq!(old.lane, Lane::Bulk);
}

#[tokio::test]
async fn a_channel_read_slowly_does_not_delay_the_others() {
    // A god session's backlog applied 1 ms per delta: the owner reads, just
    // slowly. Another channel's reply and the link's pong must not wait
    // behind it (they used to: the reader sat on the full channel).
    let (phone, mac) = pair();
    const BACKLOG: usize = CHANNEL_DEPTH * 4;
    let server = tokio::spawn(async move {
        let backlog = mac.accept().await.expect("backlog");
        let mut echo = mac.accept().await.expect("echo");
        let flooder = tokio::spawn(async move {
            let channel = backlog.channel;
            for _ in 0..BACKLOG {
                if channel.send(Bytes::from_static(&[7u8; 256])).await.is_err() {
                    break;
                }
            }
            channel
        });
        while let Some(ChannelEvent::Data(bytes)) = echo.channel.recv().await {
            echo.channel.send(bytes).await.unwrap();
        }
        (mac, flooder.await.unwrap())
    });
    let mut backlog = phone.open("backlog", serde_json::json!({})).await.unwrap();
    let mut echo = phone.open("echo", serde_json::json!({})).await.unwrap();
    let reader = tokio::spawn(async move {
        let mut read = 0usize;
        while read < BACKLOG {
            match backlog.recv().await {
                Some(ChannelEvent::Data(_)) => {
                    read += 1;
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
                _ => break,
            }
        }
        read
    });
    // Let the backlog fill the slow channel's queue first.
    tokio::time::sleep(Duration::from_millis(300)).await;
    let started = Instant::now();
    echo.send(Bytes::from_static(b"still here")).await.unwrap();
    let reply = tokio::time::timeout(Duration::from_secs(5), echo.recv()).await.expect("echo answered");
    assert!(matches!(reply, Some(ChannelEvent::Data(b)) if &b[..] == b"still here"));
    let echoed = started.elapsed();
    let pong = tokio::time::timeout(Duration::from_secs(5), phone.ping()).await.unwrap().unwrap();
    assert!(echoed < Duration::from_millis(500), "echo behind a slow channel took {echoed:?}");
    assert!(pong < Duration::from_millis(500), "pong behind a slow channel took {pong:?}");
    // Nothing lost or reordered on the slow channel, and it was not closed.
    assert_eq!(reader.await.unwrap(), BACKLOG);
    assert!(!phone.is_closed());
    drop(echo);
    phone.close("done");
    let _ = server.await.unwrap();
}

/// A channel its owner never reads (a terminal screen that never got
/// attached) fills up; the link reader must not stall behind it, or
/// pings and every other channel stop and the peer's keepalive closes a
/// healthy link. The stuck channel is closed `overflow` instead.
#[tokio::test]
async fn an_unread_channel_does_not_stall_the_link() {
    let (phone, mac) = pair();
    let server = tokio::spawn(async move {
        // The first channel floods; the second echoes.
        let flood = mac.accept().await.expect("flood");
        let mut echo = mac.accept().await.expect("echo");
        let flooder = tokio::spawn(async move {
            let mut channel = flood.channel;
            let mut sent = 0usize;
            while channel.send(Bytes::from_static(&[9u8; 64])).await.is_ok() {
                sent += 1;
                if sent > CHANNEL_DEPTH * 4 {
                    break;
                }
            }
            // The phone closed it once it stalled the reader.
            loop {
                match channel.recv().await {
                    Some(ChannelEvent::Closed(info)) => return info.code,
                    Some(_) => {}
                    None => return "gone".to_owned(),
                }
            }
        });
        while let Some(ChannelEvent::Data(bytes)) = echo.channel.recv().await {
            echo.channel.send(bytes).await.unwrap();
        }
        (mac, flooder.await.unwrap())
    });
    let _unread = phone.open("flood", serde_json::json!({})).await.unwrap();
    let mut echo = phone.open("echo", serde_json::json!({})).await.unwrap();
    tokio::time::sleep(CHANNEL_STALL + Duration::from_millis(500)).await;
    echo.send(Bytes::from_static(b"still here")).await.unwrap();
    let reply = tokio::time::timeout(Duration::from_secs(5), echo.recv()).await.expect("echo answered");
    assert!(matches!(reply, Some(ChannelEvent::Data(b)) if &b[..] == b"still here"));
    assert!(tokio::time::timeout(Duration::from_secs(2), phone.ping()).await.unwrap().is_ok());
    assert!(!phone.is_closed());
    drop(echo);
    phone.close("done");
    let (_mac, code) = server.await.unwrap();
    assert_eq!(code, "overflow");
}

/// [`CHANNEL_STALL`] is a silence bound on the channel's owner, not a
/// total: each event waits for one free slot in the owner's queue, so an
/// owner that drains a backlog slowly (one event every 2 s for 2 minutes,
/// far past 3 s from the first full queue) keeps its channel, and one that
/// stops reading is closed `overflow` one bound after its last read.
#[tokio::test(start_paused = true)]
async fn a_slowly_draining_channel_is_kept_and_a_stopped_one_closed() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let flood = async {
        let mut incoming = mac.accept().await.expect("incoming");
        for _ in 0..CHANNEL_DEPTH + 100 {
            incoming.channel.send(Bytes::from_static(&[7u8; 64])).await.unwrap();
        }
        loop {
            match incoming.channel.recv().await {
                Some(ChannelEvent::Closed(info)) => return (info.code, tokio::time::Instant::now()),
                Some(_) => {}
                None => return ("gone".to_owned(), tokio::time::Instant::now()),
            }
        }
    };
    let drain = async {
        let mut channel = phone.open("flood", serde_json::json!({})).await.unwrap();
        for read in 0..60 {
            tokio::time::sleep(Duration::from_secs(2)).await;
            let event = channel.recv().await;
            assert!(matches!(event, Some(ChannelEvent::Data(_))), "read {read}: {event:?}");
        }
        let stopped = tokio::time::Instant::now();
        tokio::time::sleep(CHANNEL_STALL * 3).await;
        (channel, stopped)
    };
    let ((code, closed_at), (_channel, stopped)) = tokio::join!(flood, drain);
    assert_eq!(code, "overflow");
    assert!(closed_at >= stopped + CHANNEL_STALL - Duration::from_secs(2), "closed while still read");
    assert!(closed_at <= stopped + CHANNEL_STALL + Duration::from_secs(1), "closed late");
    phone.close("done");
    mac.close("done");
}

/// Any inbound frame proves the peer is alive: a link receiving data
/// stays up even when no pong comes back, and closes once it goes quiet.
#[tokio::test]
async fn keepalive_counts_any_inbound_frame() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let config = LinkConfig {
        keepalive: Some(Duration::from_millis(50)),
        keepalive_timeout: Duration::from_millis(600),
        aligned: false,
        suspect_after: None,
        foreground_probe: false,
        reliable: None,
    };
    let phone = Link::new(a, Role::Phone, config, None);
    // A peer that streams data frames and never answers pings.
    let (_read, write) = tokio::io::split(b);
    let mut peer = FramedWrite::new(write, FrameCodec);
    let started = Instant::now();
    while started.elapsed() < Duration::from_millis(1200) {
        peer.send(Frame::new(2, FrameType::Data, vec![0u8; 16])).await.unwrap();
        tokio::time::sleep(Duration::from_millis(40)).await;
    }
    assert!(
        !phone.is_closed(),
        "closed while data was arriving: {:?}",
        phone.closed_state().borrow().clone()
    );
    let reason =
        tokio::time::timeout(Duration::from_secs(2), phone.closed()).await.expect("closes once quiet");
    assert_eq!(reason, "keepalive timed out");
}

/// Records when the phone writes to its stream (each write is a tunnel
/// datagram's worth of link bytes).
struct WriteTap {
    inner: tokio::io::DuplexStream,
    writes: Arc<Mutex<Vec<Instant>>>,
}

impl AsyncRead for WriteTap {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for WriteTap {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        self.writes.lock().unwrap().push(Instant::now());
        std::pin::Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// The instants an idle phone link writes in one virtual minute.
async fn idle_minute_writes(config: LinkConfig) -> Vec<Instant> {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let writes = Arc::new(Mutex::new(Vec::new()));
    let phone = Link::new(WriteTap { inner: a, writes: Arc::clone(&writes) }, Role::Phone, config, None);
    let mac = Link::new(b, Role::Mac, LinkConfig { keepalive: None, ..LinkConfig::default() }, None);
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert!(!phone.is_closed(), "{:?}", phone.closed_state().borrow().clone());
    assert!(phone.traffic_ago() >= Duration::from_secs(60), "pings and pongs are not traffic");
    // Taken before closing: the close frame is not a keepalive.
    let mut taken = writes.lock().unwrap().clone();
    taken.dedup();
    phone.close("done");
    mac.close("done");
    taken
}

/// Off: a ping 15 s after the last pong, as before. On: a ping on every
/// 10 s beat of the shared keepalive grid, and nothing in between.
#[tokio::test(start_paused = true)]
async fn an_aligned_keepalive_pings_on_every_beat_and_nowhere_else() {
    let today = idle_minute_writes(LinkConfig::default()).await;
    assert!((3..=4).contains(&today.len()), "15 s keepalive over 60 s: {}", today.len());
    let start = Instant::now();
    let aligned = idle_minute_writes(LinkConfig::aligned()).await;
    assert!(
        (5..=6).contains(&aligned.len()),
        "{:?}",
        aligned.iter().map(|at| at.duration_since(start)).collect::<Vec<_>>()
    );
    // On the beat, within the timer wheel's 1 ms resolution.
    for at in &aligned {
        let beat = crate::keepalive::next_beat(*at - Duration::from_millis(1), crate::keepalive::BEAT);
        assert!(
            beat <= *at && at.duration_since(beat) < Duration::from_millis(1),
            "{at:?} is not on {beat:?}"
        );
    }
}

/// Aligned, a peer that stops answering still closes the link
/// [`KEEPALIVE_TIMEOUT`] after the first unanswered ping.
#[tokio::test(start_paused = true)]
async fn an_aligned_keepalive_still_closes_a_silent_link() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let phone = Link::new(a, Role::Phone, LinkConfig::aligned(), None);
    // A peer that reads nothing and sends nothing.
    let _peer = b;
    let opened = Instant::now();
    let reason = tokio::time::timeout(Duration::from_secs(120), phone.closed()).await.expect("closes");
    assert_eq!(reason, "keepalive timed out");
    let after = opened.elapsed();
    let first_ping = crate::keepalive::BEAT;
    assert!(after <= first_ping + KEEPALIVE_TIMEOUT + Duration::from_millis(1), "closed after {after:?}");
    assert!(after >= KEEPALIVE_TIMEOUT, "closed after {after:?}");
}

/// The app's probes (its 15 s heartbeat, a foreground, a presence change)
/// ask whether the link is alive. A pong stuck behind a full transmit
/// queue on a slow relay is not a dead link: any frame from the peer
/// after the probe went out proves it alive, as for the link's own
/// keepalive. Only silence fails it. (Live, 2026-10-23: the phone closed
/// links whose tunnel was delivering, "peer closed the link" 22 to 24 s
/// after link up, with no WireGuard handshake timeout on the Mac.)
#[tokio::test]
async fn a_probe_counts_any_inbound_frame_and_fails_only_on_silence() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config, None);
    // A peer that streams data and never answers pings.
    let (_read, write) = tokio::io::split(b);
    let mut peer = FramedWrite::new(write, FrameCodec);
    let streaming = tokio::spawn(async move {
        for _ in 0..20 {
            if peer.send(Frame::new(2, FrameType::Data, vec![0u8; 16])).await.is_err() {
                return peer;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
        peer
    });
    let alive = phone.probe(Duration::from_millis(400)).await;
    assert!(matches!(alive, Ok(None)), "data arrived, yet the probe said {alive:?}");
    let _peer = streaming.await.unwrap();
    // Now silent: the probe fails at its timeout.
    let silent = phone.probe(Duration::from_millis(300)).await;
    assert!(matches!(silent, Err(LinkError::Timeout)), "{silent:?}");
    // A peer that answers pings: the round trip.
    let (phone, _mac) = pair();
    assert!(matches!(phone.probe(Duration::from_secs(2)).await, Ok(Some(_))));
}

#[tokio::test]
async fn bad_channel_parity_is_refused() {
    let (phone, mac) = pair();
    // The Mac opening an odd id is a protocol error: simulate by having
    // the phone side receive an Open for its own parity.
    let frame = Frame::new(3, FrameType::Open, br#"{"service":"echo"}"#.to_vec());
    mac.inner.push(MAIN, Class::Control, frame).unwrap();
    // The phone answers with close on channel 3; the Mac has no such
    // channel so it is ignored. The link stays up.
    assert!(phone.ping().await.is_ok());
    assert!(!mac.is_closed());
}

/// Link keepalive tight enough to close a silent peer within a second.
fn quick_keepalive() -> LinkConfig {
    LinkConfig {
        keepalive: Some(Duration::from_millis(50)),
        keepalive_timeout: Duration::from_millis(600),
        ..LinkConfig::default()
    }
}

/// The next frame from the Mac that is not one of its keepalive pings.
async fn next_from_mac(
    frames: &mut FramedRead<tokio::io::ReadHalf<tokio::io::DuplexStream>, FrameCodec>,
) -> Option<Frame> {
    loop {
        let frame = tokio::time::timeout(Duration::from_secs(5), frames.next()).await.ok()??.ok()?;
        if frame.kind != FrameType::Ping {
            return Some(frame);
        }
    }
}

/// The partial link (PROTOCOL.md "Parked link"): a Mac whose phone parked
/// the link before the OS suspended it outlives its keepalive timeout,
/// sends the silent phone nothing (no ping, no held channel data), and on
/// the phone's first ping answers and sends what it held. The phone side
/// is raw frames, as a suspended phone sends nothing at all.
#[tokio::test(start_paused = true)]
async fn a_parked_mac_link_waits_silently_for_the_phone() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let mac = Link::new(a, Role::Mac, quick_keepalive(), None);
    let (read, write) = tokio::io::split(b);
    let mut from_mac = FramedRead::new(read, FrameCodec);
    let mut to_mac = FramedWrite::new(write, FrameCodec);
    to_mac.send(Frame::new(1, FrameType::Open, br#"{"service":"echo"}"#.to_vec())).await.unwrap();
    let served = mac.accept().await.expect("the echo channel").channel;
    to_mac
        .send(Frame::new(3, FrameType::Open, br#"{"service":"_link.park","args":{"hold_ms":5000}}"#.to_vec()))
        .await
        .unwrap();
    let answer = next_from_mac(&mut from_mac).await.expect("the Mac answers the park");
    assert_eq!((answer.channel, answer.kind), (3, FrameType::Close));
    let info: CloseInfo = serde_json::from_slice(&answer.payload).unwrap();
    assert_eq!(info.code, "parked");

    // Output for the suspended phone waits on the Mac.
    served.send(Bytes::from_static(b"held")).await.unwrap();
    let quiet = tokio::time::timeout(Duration::from_secs(4), from_mac.next()).await;
    assert!(quiet.is_err(), "a parked Mac sent its silent phone {quiet:?}");
    assert!(!mac.is_closed(), "closed while parked: {:?}", mac.closed_state().borrow().clone());

    // The phone is back: its ping ends the park.
    to_mac.send(Frame::new(0, FrameType::Ping, 7u64.to_be_bytes().to_vec())).await.unwrap();
    // The pong and the held data; the Mac's own keepalive pings, back on,
    // may come between them.
    let pong = (0, FrameType::Pong, Bytes::from(7u64.to_be_bytes().to_vec()));
    let held = (1, FrameType::Data, Bytes::from_static(b"held"));
    let mut got = Vec::new();
    while !(got.contains(&pong) && got.contains(&held)) {
        let frame = next_from_mac(&mut from_mac).await.expect("the Mac answers the returning phone");
        got.push((frame.channel, frame.kind, frame.payload));
        assert!(got.len() <= 4, "unexpected frames from the Mac: {got:?}");
    }
    assert!(!mac.is_closed());
}

/// The connect-time RTT measurement can run after the app parked the
/// link (a late task): it sends nothing then, so no ping reaches the Mac
/// behind the park's open to end its park. Unparked, it is a round trip.
#[tokio::test(start_paused = true)]
async fn a_measurement_after_a_park_sends_the_mac_nothing() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let phone = Link::new(a, Role::Phone, LinkConfig { keepalive: None, ..LinkConfig::default() }, None);
    let (read, write) = tokio::io::split(b);
    let mut from_phone = FramedRead::new(read, FrameCodec);
    let mut to_phone = FramedWrite::new(write, FrameCodec);

    phone.inner.set_parked(Duration::from_secs(600), false);
    assert!(matches!(phone.ping_unless_parked().await, Ok(None)));
    let quiet = tokio::time::timeout(Duration::from_secs(2), from_phone.next()).await;
    assert!(quiet.is_err(), "a parked phone's measurement reached the Mac: {quiet:?}");

    phone.inner.unpark();
    let measured = tokio::spawn({
        let phone = phone.clone();
        async move { phone.ping_unless_parked().await }
    });
    let ping = tokio::time::timeout(Duration::from_secs(5), from_phone.next())
        .await
        .expect("an unparked measurement pings")
        .expect("frame")
        .unwrap();
    assert_eq!(ping.kind, FrameType::Ping);
    to_phone.send(Frame::new(0, FrameType::Pong, ping.payload)).await.unwrap();
    assert!(matches!(measured.await.unwrap(), Ok(Some(_))), "an unparked measurement is a round trip");
}

/// The input lane's hello ping, sent before the park and arriving after
/// it on its own stream, does not end the Mac's park: the Mac answers
/// it and takes the lane, still holding; the phone's next ping on the
/// main stream ends the park.
#[tokio::test(start_paused = true)]
async fn a_late_input_lane_hello_does_not_end_a_mac_park() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let mac = Link::new(a, Role::Mac, quick_keepalive(), None);
    let (read, write) = tokio::io::split(b);
    let mut from_mac = FramedRead::new(read, FrameCodec);
    let mut to_mac = FramedWrite::new(write, FrameCodec);
    to_mac
        .send(Frame::new(1, FrameType::Open, br#"{"service":"_link.park","args":{"hold_ms":5000}}"#.to_vec()))
        .await
        .unwrap();
    let answer = next_from_mac(&mut from_mac).await.expect("the Mac answers the park");
    assert_eq!((answer.channel, answer.kind), (1, FrameType::Close));
    assert!(mac.is_parked());

    // The lane opens late: the Mac attaches it, and the phone's hello
    // (queued before the park) arrives on it now.
    let (la, lb) = tokio::io::duplex(64 * 1024);
    mac.expect_input_lane();
    mac.attach_input_lane(la);
    let (lane_read, lane_write) = tokio::io::split(lb);
    let mut lane_from_mac = FramedRead::new(lane_read, FrameCodec);
    let mut lane_to_mac = FramedWrite::new(lane_write, FrameCodec);
    lane_to_mac.send(Frame::new(0, FrameType::Ping, 0u64.to_be_bytes().to_vec())).await.unwrap();
    // The Mac's own hello, then its answer to the phone's.
    let mut lane_frames = Vec::new();
    while !lane_frames.contains(&FrameType::Pong) {
        let frame = tokio::time::timeout(Duration::from_secs(5), lane_from_mac.next())
            .await
            .expect("the Mac answers the lane's hello")
            .expect("lane frame")
            .unwrap();
        lane_frames.push(frame.kind);
        assert!(lane_frames.len() <= 2, "unexpected lane frames: {lane_frames:?}");
    }
    assert_eq!(mac.input_lane(), LaneState::Ready, "the hello confirms the lane");
    assert!(mac.is_parked(), "the lane's hello ended the Mac's park");
    let quiet = tokio::time::timeout(Duration::from_secs(2), from_mac.next()).await;
    assert!(quiet.is_err(), "a parked Mac sent its silent phone {quiet:?}");

    // The phone is back: its ping on the main stream ends the park.
    to_mac.send(Frame::new(0, FrameType::Ping, 7u64.to_be_bytes().to_vec())).await.unwrap();
    let pong = next_from_mac(&mut from_mac).await.expect("the Mac answers the returning phone");
    assert_eq!((pong.kind, &pong.payload[..]), (FrameType::Pong, &7u64.to_be_bytes()[..]));
    assert!(!mac.is_parked());
}

/// A parked phone that runs a request in the background (a notification
/// action's permission lookup on a channel it has, or a new channel) is
/// awake: the Mac answers it with no ping first, and stays unparked.
#[tokio::test(start_paused = true)]
async fn a_parked_mac_answers_an_app_request_without_a_ping() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let mac = Link::new(a, Role::Mac, quick_keepalive(), None);
    let (read, write) = tokio::io::split(b);
    let mut from_mac = FramedRead::new(read, FrameCodec);
    let mut to_mac = FramedWrite::new(write, FrameCodec);
    to_mac.send(Frame::new(1, FrameType::Open, br#"{"service":"acpmux"}"#.to_vec())).await.unwrap();
    let mut served = mac.accept().await.expect("the acpmux channel").channel;
    to_mac
        .send(Frame::new(
            3,
            FrameType::Open,
            br#"{"service":"_link.park","args":{"hold_ms":600000}}"#.to_vec(),
        ))
        .await
        .unwrap();
    let answer = next_from_mac(&mut from_mac).await.expect("the Mac answers the park");
    assert_eq!((answer.channel, answer.kind), (3, FrameType::Close));
    assert!(mac.is_parked());

    // The request on the channel the phone has: the Mac's answer comes back.
    to_mac.send(Frame::new(1, FrameType::Data, b"info?".to_vec())).await.unwrap();
    assert_eq!(served.recv().await, Some(ChannelEvent::Data(Bytes::from_static(b"info?"))));
    served.send(Bytes::from_static(b"info")).await.unwrap();
    let reply = next_from_mac(&mut from_mac).await.expect("the parked Mac answers the request");
    assert_eq!((reply.channel, reply.kind, reply.payload), (1, FrameType::Data, Bytes::from_static(b"info")));
    assert!(!mac.is_parked(), "the Mac still holds a link its phone is using");

    // A new channel on a parked link is answered the same way.
    to_mac
        .send(Frame::new(
            5,
            FrameType::Open,
            br#"{"service":"_link.park","args":{"hold_ms":600000}}"#.to_vec(),
        ))
        .await
        .unwrap();
    let answer = next_from_mac(&mut from_mac).await.expect("the Mac answers the second park");
    assert_eq!((answer.channel, answer.kind), (5, FrameType::Close));
    to_mac.send(Frame::new(7, FrameType::Open, br#"{"service":"echo"}"#.to_vec())).await.unwrap();
    let lookup = mac.accept().await.expect("the new channel").channel;
    lookup.send(Bytes::from_static(b"answer")).await.unwrap();
    let reply = next_from_mac(&mut from_mac).await.expect("the parked Mac answers on a new channel");
    assert_eq!(
        (reply.channel, reply.kind, reply.payload),
        (7, FrameType::Data, Bytes::from_static(b"answer"))
    );
    assert!(!mac.is_parked());
    assert!(!mac.is_closed());
}

/// A park is bounded: once its hold passes with nothing heard, the Mac
/// closes the link as a dead one closes.
#[tokio::test(start_paused = true)]
async fn a_parked_link_closes_when_its_hold_passes() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let mac = Link::new(a, Role::Mac, quick_keepalive(), None);
    let (read, write) = tokio::io::split(b);
    let mut from_mac = FramedRead::new(read, FrameCodec);
    let mut to_mac = FramedWrite::new(write, FrameCodec);
    to_mac
        .send(Frame::new(1, FrameType::Open, br#"{"service":"_link.park","args":{"hold_ms":2000}}"#.to_vec()))
        .await
        .unwrap();
    let answer = next_from_mac(&mut from_mac).await.expect("the Mac answers the park");
    assert_eq!(answer.kind, FrameType::Close);
    let started = Instant::now();
    let reason = tokio::time::timeout(Duration::from_secs(5), mac.closed()).await.expect("closes");
    assert_eq!(reason, "park expired");
    assert!(started.elapsed() >= Duration::from_millis(1900), "closed after {:?}", started.elapsed());
}

/// Both ends: the phone parks, both outlive their keepalives while
/// silent, and resume plus one probe brings the link back with no redial.
#[tokio::test(start_paused = true)]
async fn park_then_resume_keeps_the_link() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let phone = Link::new(a, Role::Phone, quick_keepalive(), None);
    let mac = Link::new(b, Role::Mac, quick_keepalive(), None);
    assert!(phone.park(Duration::from_secs(5), Duration::from_secs(1)).await.unwrap());
    assert!(phone.is_parked() && mac.is_parked());
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(!phone.is_closed() && !mac.is_closed(), "a parked link closed");
    assert!(phone.resume());
    assert!(phone.probe(Duration::from_secs(1)).await.is_ok());
    assert!(!phone.is_parked() && !mac.is_parked(), "the park did not end");
    // Unparked, the keepalives run again and the link stays up.
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!phone.is_closed() && !mac.is_closed());
}

#[tokio::test(start_paused = true)]
async fn resume_probe_releases_ordered_output_with_liveness_datagrams() {
    let (a, b) = tokio::io::duplex(1024);
    let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
    let phone = Link::new(a, Role::Phone, config.clone(), None);
    let mac = Link::new(b, Role::Mac, config, None);
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    let mut channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    let served = mac.accept().await.unwrap().channel;
    assert!(phone.park(Duration::from_secs(10), Duration::from_secs(1)).await.unwrap());
    let writes: Vec<_> = (0..20u8).map(|n| Bytes::from(vec![n; 512])).collect();
    for bytes in &writes {
        served.send(bytes.clone()).await.unwrap();
    }
    assert!(phone.resume());
    phone.probe(Duration::from_secs(1)).await.unwrap();
    assert!(!mac.is_parked());
    served.close("done", "").await;
    for bytes in writes {
        assert!(matches!(channel.recv().await, Some(ChannelEvent::Data(got)) if got == bytes));
    }
    assert!(matches!(channel.recv().await, Some(ChannelEvent::Closed(info)) if info.code == "done"));
}

#[tokio::test(start_paused = true)]
async fn foreground_probes_wait_out_a_park() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let sent = Arc::new(AtomicU64::new(0));
    let (phone_lane, mac_lane) = gated_datagrams(&dark, Arc::clone(&sent));
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    phone.set_foreground_probe(true);
    tokio::time::sleep(FOREGROUND_PROBE).await;
    assert!(phone.park(Duration::from_secs(60), Duration::from_secs(1)).await.unwrap());
    dark.send_replace(true);
    let before = sent.load(Ordering::Relaxed);
    tokio::time::sleep(Duration::from_secs(36)).await;
    assert_eq!(sent.load(Ordering::Relaxed), before);
    assert!(!mac.is_suspect() && !phone.is_suspect());

    dark.send_replace(false);
    assert!(phone.resume());
    phone.probe(Duration::from_secs(1)).await.unwrap();
    let resumed = sent.load(Ordering::Relaxed);
    tokio::time::sleep(FOREGROUND_PROBE * 2).await;
    assert!(sent.load(Ordering::Relaxed) > resumed);
}

/// A keepalive beat that fired just before the phone parked must not put
/// its ping on the wire after the park: the Mac takes any ping from a
/// parked phone as the phone back, and would unpark while the phone
/// sleeps. The beat's pinger is held at the test gate (as a pinger the
/// scheduler runs late is) until the park was accepted.
#[tokio::test(start_paused = true)]
async fn a_keepalive_ping_deferred_past_a_park_stays_unsent() {
    let (a, b) = tokio::io::duplex(1024 * 1024);
    let beat = Duration::from_millis(200);
    let config = LinkConfig {
        keepalive: Some(beat),
        keepalive_timeout: Duration::from_secs(30),
        aligned: true,
        ..LinkConfig::default()
    };
    let phone = Link::new(a, Role::Phone, config, None);
    let mac = Link::new(b, Role::Mac, LinkConfig { keepalive: None, ..LinkConfig::default() }, None);

    // The next beat's pinger waits at the gate.
    phone.inner.pinger_gate.send_replace(true);
    tokio::time::timeout(Duration::from_secs(5), async {
        while phone.inner.pinger_gate.receiver_count() == 0 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("a keepalive beat fired");

    // The park is sent and accepted while that pinger waits; then it runs.
    assert!(phone.park(Duration::from_secs(5), Duration::from_secs(1)).await.unwrap());
    assert!(mac.is_parked());
    phone.inner.pinger_gate.send_replace(false);

    tokio::time::sleep(beat * 3).await;
    assert!(phone.is_parked(), "the phone left its park");
    assert!(mac.is_parked(), "a keepalive ping queued after the park unparked the Mac");
}

/// A Mac that predates parking refuses the service: the phone is told,
/// and nothing on its side is parked.
#[tokio::test]
async fn an_older_mac_refuses_the_park() {
    let (a, b) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
    let (read, write) = tokio::io::split(b);
    let mut from_phone = FramedRead::new(read, FrameCodec);
    let mut to_phone = FramedWrite::new(write, FrameCodec);
    let older_mac = tokio::spawn(async move {
        while let Some(Ok(frame)) = from_phone.next().await {
            if frame.kind == FrameType::Open {
                let refusal = br#"{"code":"unknown_service","reason":"no service _link.park"}"#.to_vec();
                to_phone.send(Frame::new(frame.channel, FrameType::Close, refusal)).await.unwrap();
            }
        }
    });
    assert!(!phone.park(Duration::from_secs(60), Duration::from_secs(1)).await.unwrap());
    assert!(!phone.is_parked());
    assert!(!phone.resume());
    older_mac.abort();
}

/// A phone and a Mac link joined by a network that can go dark: while
/// `dark` is true nothing crosses either way (bytes wait, as TCP's do
/// inside the tunnel), and they flow again once it is false.
fn gated_pair(phone: LinkConfig, mac: LinkConfig) -> (Link, Link, watch::Sender<bool>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let (a, a_net) = tokio::io::duplex(1024 * 1024);
    let (b, b_net) = tokio::io::duplex(1024 * 1024);
    let dark = watch::channel(false).0;
    let pump = |mut from: tokio::io::ReadHalf<tokio::io::DuplexStream>,
                mut to: tokio::io::WriteHalf<tokio::io::DuplexStream>,
                mut dark: watch::Receiver<bool>| async move {
        let mut buffer = vec![0u8; 16 * 1024];
        loop {
            if dark.wait_for(|dark| !dark).await.is_err() {
                return;
            }
            let n = match from.read(&mut buffer).await {
                Ok(0) | Err(_) => return,
                Ok(n) => n,
            };
            if dark.wait_for(|dark| !dark).await.is_err() || to.write_all(&buffer[..n]).await.is_err() {
                return;
            }
        }
    };
    let (a_read, a_write) = tokio::io::split(a_net);
    let (b_read, b_write) = tokio::io::split(b_net);
    tokio::spawn(pump(a_read, b_write, dark.subscribe()));
    tokio::spawn(pump(b_read, a_write, dark.subscribe()));
    (Link::new(a, Role::Phone, phone, None), Link::new(b, Role::Mac, mac, None), dark)
}

/// Resolves when `link` turns suspect; how long after `since`.
async fn suspect_after(link: &Link, since: Instant) -> Duration {
    let mut suspect = link.suspect_state();
    let _ = suspect.wait_for(|suspect| *suspect).await;
    since.elapsed()
}

/// Idle, the network goes dark: each end is suspect one ping plus
/// `SUSPECT_AFTER` in (at most the 15 s keepalive plus 3 s, the bound
/// with no app probe), long before the 45 s teardown. A 30 s blackout
/// keeps the link: suspect clears on the first frame after it.
#[tokio::test(start_paused = true)]
async fn an_idle_dark_link_is_suspect_and_survives_30s() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    // Settle past the first keepalive round.
    tokio::time::sleep(Duration::from_secs(16)).await;
    assert!(!phone.is_suspect() && !mac.is_suspect());
    let began = Instant::now();
    dark.send_replace(true);
    let bound = Duration::from_secs(15) + SUSPECT_AFTER + Duration::from_millis(10);
    let (phone_at, mac_at) = tokio::time::timeout(bound, async {
        tokio::join!(suspect_after(&phone, began), suspect_after(&mac, began))
    })
    .await
    .expect("both ends suspect within one keepalive plus SUSPECT_AFTER");
    assert!(phone_at >= SUSPECT_AFTER && mac_at >= SUSPECT_AFTER, "{phone_at:?} {mac_at:?}");
    tokio::time::sleep_until(began + Duration::from_secs(30)).await;
    assert!(!phone.is_closed() && !mac.is_closed(), "closed inside a 30 s blackout");
    assert!(phone.is_suspect() && mac.is_suspect());
    let back = Instant::now();
    dark.send_replace(false);
    // The next suspect probe (every SUSPECT_PROBE) is answered.
    let mut state = phone.suspect_state();
    tokio::time::timeout(SUSPECT_PROBE + Duration::from_millis(100), state.wait_for(|suspect| !suspect))
        .await
        .expect("alive again within one suspect probe")
        .unwrap();
    assert!(back.elapsed() <= SUSPECT_PROBE + Duration::from_millis(100));
    assert!(phone.ping().await.is_ok());
    assert!(!mac.is_suspect());
    assert!(!phone.is_closed() && !mac.is_closed());
}

/// Past `KEEPALIVE_TIMEOUT` of darkness the link still closes: suspect
/// first, teardown later.
#[tokio::test(start_paused = true)]
async fn a_dark_link_closes_only_at_the_keepalive_timeout() {
    let (phone, _mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    tokio::time::sleep(Duration::from_secs(16)).await;
    let began = Instant::now();
    dark.send_replace(true);
    let suspect = suspect_after(&phone, began).await;
    let reason = phone.closed().await;
    let closed = began.elapsed();
    assert_eq!(reason, "keepalive timed out");
    assert!(suspect < Duration::from_secs(19), "{suspect:?}");
    assert!(closed >= KEEPALIVE_TIMEOUT, "{closed:?}");
    assert!(closed <= Duration::from_secs(15) + KEEPALIVE_TIMEOUT + Duration::from_millis(10), "{closed:?}");
}

/// Busy (a frame each way every 100 ms), the network goes dark: the
/// sender's unanswered data gets a ping after `OUTSTANDING_PROBE`, and
/// the link is suspect `SUSPECT_AFTER` later, about 5 s, whatever the
/// keepalive's phase.
#[tokio::test(start_paused = true)]
async fn a_busy_dark_link_is_suspect_in_about_5s() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let echo = tokio::spawn(async move {
        let mut incoming = mac.accept().await.expect("echo");
        while let Some(ChannelEvent::Data(bytes)) = incoming.channel.recv().await {
            if incoming.channel.send(bytes).await.is_err() {
                break;
            }
        }
        mac
    });
    let channel = phone.open("echo", serde_json::json!({})).await.unwrap();
    let (sender, mut receiver) = channel.split();
    tokio::spawn(async move { while receiver.recv().await.is_some() {} });
    tokio::spawn(async move {
        while sender.send(Bytes::from_static(b"frame")).await.is_ok() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    });
    // Mid keepalive interval: the keepalive is no help here.
    tokio::time::sleep(Duration::from_secs(7)).await;
    assert!(!phone.is_suspect());
    let began = Instant::now();
    dark.send_replace(true);
    let at = suspect_after(&phone, began).await;
    let bound = OUTSTANDING_PROBE + SUSPECT_AFTER + Duration::from_millis(200);
    assert!(at <= bound && at >= SUSPECT_AFTER, "suspect after {at:?}");
    dark.send_replace(false);
    let mut state = phone.suspect_state();
    tokio::time::timeout(Duration::from_secs(2), state.wait_for(|suspect| !suspect)).await.unwrap().unwrap();
    assert!(!phone.is_closed());
    echo.abort();
}

/// A one-way stream with a live peer (terminal output to a phone that
/// sends nothing) is never suspect: the Mac's unanswered data gets a
/// ping every `OUTSTANDING_PROBE`, and the pong answers it.
#[tokio::test(start_paused = true)]
async fn a_one_way_stream_to_a_live_peer_is_never_suspect() {
    let (phone, mac, _dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let flagged = Arc::new(AtomicBool::new(false));
    let watcher = {
        let mut suspect = mac.suspect_state();
        let flagged = Arc::clone(&flagged);
        tokio::spawn(async move {
            if suspect.wait_for(|suspect| *suspect).await.is_ok() {
                flagged.store(true, Ordering::SeqCst);
            }
        })
    };
    let server = tokio::spawn(async move {
        let incoming = mac.accept().await.expect("feed");
        for _ in 0..600 {
            if incoming.channel.send(Bytes::from_static(&[7u8; 256])).await.is_err() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        mac
    });
    let mut feed = phone.open("feed", serde_json::json!({})).await.unwrap();
    tokio::spawn(async move { while feed.recv().await.is_some() {} });
    let mac = server.await.unwrap();
    assert!(!flagged.load(Ordering::SeqCst), "a live one-way stream was suspect");
    assert!(!mac.is_suspect() && !phone.is_suspect());
    watcher.abort();
}

/// With the suspect signal off (`suspect_after: None`), nothing extra is
/// sent and the link is never suspect: the old behavior.
#[tokio::test(start_paused = true)]
async fn the_suspect_signal_can_be_turned_off() {
    let off = LinkConfig { suspect_after: None, ..LinkConfig::default() };
    let (phone, _mac, dark) = gated_pair(off.clone(), off);
    tokio::time::sleep(Duration::from_secs(16)).await;
    dark.send_replace(true);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert!(!phone.is_suspect());
    assert!(!phone.is_closed());
}

/// Two linked datagram lanes; `drop_first` of the phone's datagrams are lost.
fn datagram_pair(
    phone_listening: bool,
    mac_listening: bool,
    drop_first: usize,
) -> (LivenessDatagrams, LivenessDatagrams) {
    fn wire(drop_first: usize) -> (mpsc::Sender<Vec<u8>>, mpsc::Receiver<Vec<u8>>) {
        let (outgoing, mut sent) = mpsc::channel::<Vec<u8>>(64);
        let (delivered, incoming) = mpsc::channel(64);
        tokio::spawn(async move {
            let mut seen = 0;
            while let Some(datagram) = sent.recv().await {
                seen += 1;
                if seen > drop_first {
                    let _ = delivered.try_send(datagram);
                }
            }
        });
        (outgoing, incoming)
    }
    let (phone_out, mac_in) = wire(drop_first);
    let (mac_out, phone_in) = wire(0);
    (
        LivenessDatagrams {
            outgoing: phone_out,
            incoming: phone_in,
            peer_listening: mac_listening,
            classes: false,
            screen: false,
        },
        LivenessDatagrams {
            outgoing: mac_out,
            incoming: mac_in,
            peer_listening: phone_listening,
            classes: false,
            screen: false,
        },
    )
}

/// With class datagrams agreed, an input-lane channel's messages cross
/// while the streams are dark, in order and once each, and a
/// latest-wins channel shows the newest; the stream copies that follow
/// when the network is back are dropped as duplicates.
#[tokio::test(start_paused = true)]
async fn class_datagrams_cross_a_dark_stream_once_each() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    phone.attach_liveness_datagrams(LivenessDatagrams { classes: true, ..phone_lane });
    mac.attach_liveness_datagrams(LivenessDatagrams { classes: true, ..mac_lane });
    assert!(phone.class_datagrams() && mac.class_datagrams());
    let server = tokio::spawn({
        let mac = mac.clone();
        async move {
            let keys = mac.accept().await.expect("keys");
            let screen = mac.accept().await.expect("screen");
            (keys.channel, screen.channel)
        }
    });
    let keys = phone.open_on("keys", serde_json::json!({}), Lane::Input).await.unwrap();
    let mut screen = phone.open_latest("screen", serde_json::json!({})).await.unwrap();
    let (mut mac_keys, mac_screen) = server.await.unwrap();
    dark.send_replace(true);
    for key in 0u8..5 {
        keys.send(Bytes::from(vec![key; 3])).await.unwrap();
    }
    for key in 0u8..5 {
        match tokio::time::timeout(Duration::from_millis(100), mac_keys.recv()).await {
            Ok(Some(ChannelEvent::Data(bytes))) => assert_eq!(&bytes[..], &[key; 3]),
            other => panic!("key {key}: {other:?}"),
        }
    }
    let (screen_tx, _screen_rx) = mac_screen.split();
    for state in 0u8..3 {
        screen_tx.send(Bytes::from(vec![state; 2000])).await.unwrap();
    }
    let mut newest = None;
    while let Ok(Some(ChannelEvent::Data(bytes))) =
        tokio::time::timeout(Duration::from_millis(100), screen.recv()).await
    {
        assert!(newest.is_none_or(|seen| bytes[0] > seen), "older state after a newer one");
        newest = Some(bytes[0]);
    }
    assert_eq!(newest, Some(2), "the newest state arrived while dark");
    dark.send_replace(false);
    assert!(phone.ping().await.is_ok());
    assert!(
        tokio::time::timeout(Duration::from_millis(200), mac_keys.recv()).await.is_err(),
        "a stream copy was delivered twice"
    );
    assert!(tokio::time::timeout(Duration::from_millis(200), screen.recv()).await.is_err());
    assert!(mac.datagram_wins() >= 5 && phone.datagram_wins() >= 1);
}

/// The Mac attaches its datagram lane after it accepts the link, so the
/// phone's first opens can be accepted before it. Those channels still
/// send class and screen datagrams once the lane is attached: before,
/// the accept fixed them to the stream path for their life (echo-flood
/// runs with `datagram_wins: 0`).
#[tokio::test(start_paused = true)]
async fn channels_accepted_before_the_lane_attaches_send_datagrams_after() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    phone.attach_liveness_datagrams(LivenessDatagrams { classes: true, screen: true, ..phone_lane });
    let server = tokio::spawn({
        let mac = mac.clone();
        async move {
            let echo = mac.accept().await.expect("echo");
            let screen = mac.accept().await.expect("screen");
            (echo.channel, screen.channel)
        }
    });
    let mut echo = phone.open_latest("echo", serde_json::json!({})).await.unwrap();
    let mut screen = phone.open_screen("screen", serde_json::json!({})).await.unwrap();
    let (mac_echo, mac_screen) = server.await.unwrap();
    assert!(!mac.class_datagrams(), "the Mac's lane is not attached yet");
    let (echo_tx, _echo_rx) = mac_echo.split();
    let (screen_tx, _screen_rx) = mac_screen.split();
    assert!(screen_tx.screen_class(), "the phone's request is the agreement");
    // A message before the lane goes on the stream only, and arrives.
    echo_tx.send(Bytes::from_static(b"early")).await.unwrap();
    match tokio::time::timeout(Duration::from_millis(500), echo.recv()).await {
        Ok(Some(ChannelEvent::Data(bytes))) => assert_eq!(&bytes[..], b"early"),
        other => panic!("early: {other:?}"),
    }
    screen_tx.send_screen(None, b"first").await.unwrap();
    match tokio::time::timeout(Duration::from_millis(500), screen.recv()).await {
        Ok(Some(ChannelEvent::Data(bytes))) => {
            let message = crate::classes::screen_message(&bytes).expect("a screen message");
            assert_eq!(&message.payload[..], b"first");
        }
        other => panic!("first screen: {other:?}"),
    }

    mac.attach_liveness_datagrams(LivenessDatagrams { classes: true, screen: true, ..mac_lane });
    dark.send_replace(true);
    echo_tx.send(Bytes::from_static(b"late")).await.unwrap();
    match tokio::time::timeout(Duration::from_millis(100), echo.recv()).await {
        Ok(Some(ChannelEvent::Data(bytes))) => assert_eq!(&bytes[..], b"late"),
        other => panic!("late echo over a dark stream: {other:?}"),
    }
    screen_tx.send_screen(None, b"second").await.unwrap();
    match tokio::time::timeout(Duration::from_millis(100), screen.recv()).await {
        Ok(Some(ChannelEvent::Data(bytes))) => {
            let message = crate::classes::screen_message(&bytes).expect("a screen message");
            assert_eq!(&message.payload[..], b"second");
        }
        other => panic!("second screen over a dark stream: {other:?}"),
    }
    assert!(phone.datagram_wins() >= 2);
    dark.send_replace(false);
    assert!(phone.ping().await.is_ok());
    assert!(tokio::time::timeout(Duration::from_millis(200), echo.recv()).await.is_err(), "echo twice");
    assert!(tokio::time::timeout(Duration::from_millis(200), screen.recv()).await.is_err(), "screen twice");
}

/// Screen messages cross a dark stream as screen datagrams, newest wins,
/// the receiver's acknowledgements give the sender its base, and the
/// stream copies that follow are dropped as duplicates.
#[tokio::test(start_paused = true)]
async fn screen_datagrams_cross_a_dark_stream_and_are_acknowledged() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    phone.attach_liveness_datagrams(LivenessDatagrams { classes: true, screen: true, ..phone_lane });
    mac.attach_liveness_datagrams(LivenessDatagrams { classes: true, screen: true, ..mac_lane });
    assert!(phone.screen_datagrams() && mac.screen_datagrams());
    let server = tokio::spawn({
        let mac = mac.clone();
        async move { mac.accept().await.expect("screen").channel }
    });
    let mut screen = phone.open_screen("screen", serde_json::json!({})).await.unwrap();
    assert!(screen.screen_class());
    let mac_screen = server.await.unwrap();
    let (mac_tx, _mac_rx) = mac_screen.split();
    assert!(mac_tx.screen_class());
    assert_eq!(mac_tx.screen_base(), None);
    dark.send_replace(true);
    let mut last = 0;
    for state in 0u8..3 {
        last = mac_tx.send_screen(mac_tx.screen_base(), &vec![state; 2000]).await.unwrap();
    }
    let mut newest = None;
    while let Ok(Some(ChannelEvent::Data(bytes))) =
        tokio::time::timeout(Duration::from_millis(100), screen.recv()).await
    {
        let message = crate::classes::screen_message(&bytes).expect("a screen message");
        assert_eq!(message.base, None, "nothing was acknowledged yet");
        assert!(newest.is_none_or(|seen| message.seq > seen), "older state after a newer one");
        newest = Some(message.seq);
        assert_eq!(message.payload.len(), 2000);
    }
    assert_eq!(newest, Some(last), "the newest state arrived while dark");
    // The phone's acknowledgement crossed back as a datagram.
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(mac_tx.screen_base(), Some(last));
    // The next message is a diff against it.
    mac_tx.send_screen(mac_tx.screen_base(), b"diff").await.unwrap();
    let Ok(Some(ChannelEvent::Data(bytes))) =
        tokio::time::timeout(Duration::from_millis(100), screen.recv()).await
    else {
        panic!("no diff arrived")
    };
    let message = crate::classes::screen_message(&bytes).unwrap();
    assert_eq!((message.base, &message.payload[..]), (Some(last), &b"diff"[..]));
    dark.send_replace(false);
    assert!(phone.ping().await.is_ok());
    assert!(tokio::time::timeout(Duration::from_millis(200), screen.recv()).await.is_err());
    // A hidden surface sends no datagrams: its update waits for the stream.
    mac_tx.set_surface_state(false, false);
    dark.send_replace(true);
    mac_tx.send_screen(None, b"hidden").await.unwrap();
    assert!(tokio::time::timeout(Duration::from_millis(100), screen.recv()).await.is_err());
    dark.send_replace(false);
    assert!(matches!(
        tokio::time::timeout(Duration::from_millis(500), screen.recv()).await,
        Ok(Some(ChannelEvent::Data(_)))
    ));
}

/// Mixed builds (RFD 0164 row 1): a phone and a Mac of any two
/// generations (no class lanes; `classes` only; `classes` with
/// `classes-screen-v1`) agree the same lanes through
/// [`crate::classes::ClassLanes`], the dial's own negotiation, and
/// keystrokes and screen updates still arrive once each: keystrokes as
/// datagrams across a dark stream where both listed `classes`, on the
/// stream once it is back otherwise.
#[tokio::test(start_paused = true)]
async fn mixed_builds_negotiate_down_and_still_deliver() {
    use crate::classes::ClassLanes;
    let generations =
        [ClassLanes::offer(false, false), ClassLanes::offer(true, false), ClassLanes::offer(true, true)];
    for phone_offer in generations {
        for mac_offer in generations {
            let case = format!("phone {phone_offer:?}, mac {mac_offer:?}");
            // The phone dials with its lanes; the Mac lists back what it agreed.
            let mac_agreed = mac_offer.agreed(&phone_offer.lanes());
            let phone_agreed = phone_offer.agreed(&mac_agreed.lanes());
            let both = ClassLanes::offer(
                phone_offer.classes && mac_offer.classes,
                phone_offer.screen && mac_offer.screen,
            );
            assert_eq!((phone_agreed, mac_agreed), (both, both), "{case}");

            let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
            let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
            phone.attach_liveness_datagrams(LivenessDatagrams {
                classes: phone_agreed.classes,
                screen: phone_agreed.screen,
                ..phone_lane
            });
            mac.attach_liveness_datagrams(LivenessDatagrams {
                classes: mac_agreed.classes,
                screen: mac_agreed.screen,
                ..mac_lane
            });
            for link in [&phone, &mac] {
                assert_eq!(
                    (link.class_datagrams(), link.screen_datagrams()),
                    (both.classes, both.screen),
                    "{case}"
                );
            }
            let server = tokio::spawn({
                let mac = mac.clone();
                async move {
                    let keys = mac.accept().await.expect("keys");
                    let screen = mac.accept().await.expect("screen");
                    (keys.channel, screen.channel)
                }
            });
            let keys = phone.open_on("keys", serde_json::json!({}), Lane::Input).await.unwrap();
            let mut screen = phone.open_screen("screen", serde_json::json!({})).await.unwrap();
            let (mut mac_keys, mac_screen) = server.await.unwrap();
            assert_eq!(screen.screen_class(), both.screen, "{case}");

            dark.send_replace(true);
            for key in 0u8..3 {
                keys.send(Bytes::from(vec![key; 3])).await.unwrap();
            }
            if !both.classes {
                assert!(
                    tokio::time::timeout(Duration::from_millis(100), mac_keys.recv()).await.is_err(),
                    "{case}: a key crossed a dark stream with no class datagrams agreed"
                );
                dark.send_replace(false);
            }
            for key in 0u8..3 {
                match tokio::time::timeout(Duration::from_millis(500), mac_keys.recv()).await {
                    Ok(Some(ChannelEvent::Data(bytes))) => assert_eq!(&bytes[..], &[key; 3], "{case}"),
                    other => panic!("{case}: key {key}: {other:?}"),
                }
            }
            dark.send_replace(false);
            assert!(phone.ping().await.is_ok(), "{case}");
            assert!(
                tokio::time::timeout(Duration::from_millis(200), mac_keys.recv()).await.is_err(),
                "{case}: a key arrived twice"
            );

            let (mac_tx, _mac_rx) = mac_screen.split();
            assert_eq!(mac_tx.screen_class(), both.screen, "{case}");
            mac_tx.send_screen(None, b"state").await.unwrap();
            match tokio::time::timeout(Duration::from_millis(500), screen.recv()).await {
                Ok(Some(ChannelEvent::Data(bytes))) => {
                    let payload = if both.screen {
                        crate::classes::screen_message(&bytes).expect("a screen message").payload.to_vec()
                    } else {
                        bytes.to_vec()
                    };
                    assert_eq!(payload, b"state", "{case}");
                }
                other => panic!("{case}: screen: {other:?}"),
            }
            assert!(phone.ping().await.is_ok(), "{case}");
            assert!(
                tokio::time::timeout(Duration::from_millis(200), screen.recv()).await.is_err(),
                "{case}: a screen update arrived twice"
            );
        }
    }
}

/// Each side's flags are what negotiation agreed (both listed the lane),
/// so an older peer (no `classes-screen-v1`, or no classes at all) leaves
/// both false. It never sees the `screen` delivery: the channel is a plain stream channel on
/// both sides and screen sends go as ordinary stream messages.
#[tokio::test]
async fn open_screen_negotiates_down_to_the_stream_path() {
    for (phone_classes, phone_screen, mac_classes, mac_screen) in
        [(true, false, true, false), (false, false, false, false)]
    {
        let (phone, mac) = pair();
        let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
        phone.attach_liveness_datagrams(LivenessDatagrams {
            classes: phone_classes,
            screen: phone_screen,
            ..phone_lane
        });
        mac.attach_liveness_datagrams(LivenessDatagrams {
            classes: mac_classes,
            screen: mac_screen,
            ..mac_lane
        });
        let server = tokio::spawn({
            let mac = mac.clone();
            async move { mac.accept().await.expect("screen") }
        });
        let mut screen = phone.open_screen("screen", serde_json::json!({})).await.unwrap();
        let accepted = server.await.unwrap();
        assert!(!screen.screen_class());
        assert!(!accepted.channel.screen_class());
        let (tx, _rx) = accepted.channel.split();
        assert_eq!(tx.send_screen(None, b"plain").await.unwrap(), 0);
        match screen.recv().await {
            Some(ChannelEvent::Data(bytes)) => assert_eq!(&bytes[..], b"plain"),
            other => panic!("{other:?}"),
        }
    }
}

/// `screen` datagrams do not parse as class messages of another kind,
/// and acknowledgements round trip.
#[test]
fn screen_ack_and_kind_round_trip() {
    let ack = crate::classes::screen_ack(7, 99);
    assert_eq!(crate::classes::parse_screen_ack(&ack), Some((7, 99)));
    assert!(crate::classes::parse_datagram(&ack).is_none());
    let datagrams = crate::classes::screen_datagrams(3, 1, &[9; 10]);
    assert_eq!(crate::classes::parse_datagram(&datagrams[0]).unwrap().kind, crate::classes::DATAGRAM_SCREEN);
    assert!(crate::classes::parse_screen_ack(&datagrams[0]).is_none());
}

/// The Mac's stream stalls after one byte (its writes never finish):
/// an in-stream pong would never come back.
fn stalled_pair() -> (Link, Link) {
    let (a, b) = tokio::io::duplex(64 * 1024);
    let b = Throttled { inner: b, chunk: 1, pause: Duration::from_secs(3600), sleep: None };
    let config = LinkConfig { keepalive: None, suspect_after: None, ..LinkConfig::default() };
    (Link::new(a, Role::Phone, config.clone(), None), Link::new(b, Role::Mac, config, None))
}

/// Pings as datagrams do not wait for the stream: a Mac whose stream is
/// stuck still answers, and its own pings switch to datagrams once it
/// hears the phone's.
#[tokio::test]
async fn datagram_pings_skip_a_stalled_stream() {
    let (phone, mac) = stalled_pair();
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    // The Mac listed the lane; the phone binds after its answer.
    let mac_lane = LivenessDatagrams { peer_listening: false, ..mac_lane };
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    assert!(phone.pings_as_datagrams());
    assert!(!mac.pings_as_datagrams());
    let rtt =
        tokio::time::timeout(Duration::from_secs(2), phone.ping()).await.expect("datagram pong").unwrap();
    assert!(rtt < Duration::from_millis(500), "{rtt:?}");
    assert!(mac.pings_as_datagrams(), "the Mac heard the phone's datagram");
    tokio::time::timeout(Duration::from_secs(2), mac.ping()).await.expect("datagram pong").unwrap();
    let stats = phone.take_ping_stats();
    assert_eq!((stats.sent, stats.answered, stats.waiting), (1, 1, 0));
    phone.close("done");
    mac.close("done");
}

/// A pre-wake sends one datagram ping on a quiet link, its pong is
/// counted, and a second call inside the quiet bound sends nothing.
#[tokio::test]
async fn prewake_sends_one_ping_on_a_quiet_link() {
    let (phone, mac) = stalled_pair();
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    // Fresh link: heard just now, so not quiet.
    assert!(!phone.prewake(), "a link that just heard its peer is awake");
    tokio::time::sleep(PREWAKE_QUIET + Duration::from_millis(50)).await;
    assert!(phone.prewake());
    assert!(!phone.prewake(), "a second pre-wake inside the bound is dropped");
    let started = Instant::now();
    loop {
        let stats = phone.take_ping_stats();
        if stats.answered == 1 {
            assert_eq!(stats.sent, 1);
            break;
        }
        assert!(started.elapsed() < Duration::from_secs(2), "pre-wake pong never came");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    phone.close("done");
    assert!(!phone.prewake(), "a closed link sends nothing");
    mac.close("done");
}

/// Any datagram ping keeps the radio awake: a resend or probe ping that
/// just left holds a pre-wake back, and a resuming link sends none.
#[tokio::test]
async fn prewake_counts_every_datagram_ping_and_waits_out_a_resume() {
    let (phone, mac) = stalled_pair();
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    tokio::time::sleep(PREWAKE_QUIET + Duration::from_millis(50)).await;
    // A resend (attempt 1) of another round trip just left.
    let nonce = phone.inner.next_nonce.fetch_add(1, Ordering::Relaxed);
    assert!(phone.inner.send_datagram(DATAGRAM_PING, nonce, 1));
    assert!(!phone.prewake(), "a ping that just left already woke the radio");
    tokio::time::sleep(PREWAKE_QUIET + Duration::from_millis(50)).await;
    phone.inner.park.send_replace(Park::Resuming);
    assert!(!phone.prewake(), "a resuming link sends no pre-wake");
    phone.inner.park.send_replace(Park::Off);
    assert!(phone.prewake());
    phone.close("done");
    mac.close("done");
}

/// A lost datagram ping is sent again; the round trip is the resend's,
/// not the time since the first.
#[tokio::test]
async fn a_lost_datagram_ping_is_resent() {
    let (phone, mac) = stalled_pair();
    let (phone_lane, mac_lane) = datagram_pair(true, true, 2);
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    let started = Instant::now();
    let rtt = tokio::time::timeout(Duration::from_secs(3), phone.ping()).await.expect("resent").unwrap();
    let waited = started.elapsed();
    assert!(waited >= DATAGRAM_PING_RESEND * 2, "answered after {waited:?}");
    assert!(rtt < Duration::from_millis(300), "rtt {rtt:?} counts the lost tries");
    phone.close("done");
    mac.close("done");
}

/// A datagram ping whose every try is lost goes into the stream too, so
/// it is still answered (the unaligned keepalive waits for its pong).
#[tokio::test]
async fn a_datagram_ping_falls_back_to_the_stream() {
    let (phone, mac) = pair();
    let (phone_lane, mac_lane) = datagram_pair(true, true, usize::MAX);
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    let started = Instant::now();
    tokio::time::timeout(Duration::from_secs(5), phone.ping()).await.expect("stream pong").unwrap();
    let waited = started.elapsed();
    let tries = DATAGRAM_PING_RESEND * u32::from(DATAGRAM_PING_ATTEMPTS);
    assert!(waited >= tries, "answered after {waited:?}, before the stream fallback");
    phone.close("done");
    mac.close("done");
}

/// A stream ping sent before the peer was heard on datagrams (stuck
/// behind a stalled stream here) is answered by datagram once it is.
#[tokio::test]
async fn a_stream_ping_gets_datagram_tries_once_the_peer_is_heard() {
    let (phone, mac) = stalled_pair();
    let (phone_lane, mac_lane) = datagram_pair(true, true, 0);
    let mac_lane = LivenessDatagrams { peer_listening: false, ..mac_lane };
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    let waiting = tokio::spawn({
        let mac = mac.clone();
        async move { mac.ping().await }
    });
    tokio::time::sleep(Duration::from_millis(100)).await;
    // The phone's first ping makes the Mac switch.
    tokio::time::timeout(Duration::from_secs(2), phone.ping()).await.expect("phone pong").unwrap();
    let rtt =
        tokio::time::timeout(Duration::from_secs(2), waiting).await.expect("answered").unwrap().unwrap();
    assert!(rtt < Duration::from_millis(300), "rtt {rtt:?} is the datagram try's");
    phone.close("done");
    mac.close("done");
}

/// Until the peer is known to listen, pings stay in the stream: a phone
/// whose Mac has no datagram lane pings as before.
#[tokio::test]
async fn pings_stay_in_the_stream_until_the_peer_listens() {
    let (phone, mac) = pair();
    let (phone_lane, _mac_lane) = datagram_pair(true, false, 0);
    phone.attach_liveness_datagrams(phone_lane);
    assert!(!phone.pings_as_datagrams());
    tokio::time::timeout(Duration::from_secs(2), phone.ping()).await.expect("stream pong").unwrap();
    assert!(!phone.pings_as_datagrams());
    phone.close("done");
    mac.close("done");
}

/// Liveness datagrams across `dark` (dropped while it is true, as a dead
/// path drops them), counting what the phone sends.
fn gated_datagrams(
    dark: &watch::Sender<bool>,
    phone_sent: Arc<AtomicU64>,
) -> (LivenessDatagrams, LivenessDatagrams) {
    fn wire(
        dark: watch::Receiver<bool>,
        sent: Option<Arc<AtomicU64>>,
    ) -> (mpsc::Sender<Vec<u8>>, mpsc::Receiver<Vec<u8>>) {
        let (outgoing, mut from) = mpsc::channel::<Vec<u8>>(64);
        let (delivered, incoming) = mpsc::channel(64);
        tokio::spawn(async move {
            while let Some(datagram) = from.recv().await {
                if let Some(sent) = &sent {
                    sent.fetch_add(1, Ordering::Relaxed);
                }
                if !*dark.borrow() {
                    let _ = delivered.try_send(datagram);
                }
            }
        });
        (outgoing, incoming)
    }
    let (phone_out, mac_in) = wire(dark.subscribe(), Some(phone_sent));
    let (mac_out, phone_in) = wire(dark.subscribe(), None);
    (
        LivenessDatagrams {
            outgoing: phone_out,
            incoming: phone_in,
            peer_listening: true,
            classes: false,
            screen: false,
        },
        LivenessDatagrams {
            outgoing: mac_out,
            incoming: mac_in,
            peer_listening: true,
            classes: false,
            screen: false,
        },
    )
}

/// The foreground probe's steps: an answer at any step ends it quietly;
/// a lost probe whose resend is answered is no miss; probe, resend and
/// confirm all unanswered is suspect since the probe went out.
#[test]
fn a_foreground_probe_is_suspect_only_after_a_miss_and_a_confirm() {
    let wait = Duration::from_millis(600);
    let start = Instant::now();
    let before = start - Duration::from_secs(1);
    // Answered before the resend.
    let mut probe = ForegroundProbe::sent(start, 7);
    let due = probe.due(wait).unwrap();
    assert_eq!(due, start + wait);
    assert_eq!(probe.step(start + Duration::from_millis(30), due, wait), ProbeStep::Quiet);
    assert_eq!(probe, ForegroundProbe::Idle);
    // The resend answered: no miss.
    let mut probe = ForegroundProbe::sent(start, 7);
    assert_eq!(probe.step(before, due, wait), ProbeStep::Resend(7));
    let resend_due = probe.due(wait).unwrap();
    assert_eq!(resend_due, due + wait);
    assert_eq!(probe.step(due + Duration::from_millis(40), resend_due, wait), ProbeStep::Quiet);
    // Dark: resend, confirm, then suspect since the probe.
    let mut probe = ForegroundProbe::sent(start, 7);
    assert_eq!(probe.step(before, due, wait), ProbeStep::Resend(7));
    assert_eq!(probe.step(before, resend_due, wait), ProbeStep::Confirm);
    assert!(matches!(probe, ForegroundProbe::Confirming { .. }));
    let confirm_due = probe.due(wait).unwrap();
    assert_eq!(confirm_due, resend_due + wait.max(FOREGROUND_CONFIRM));
    assert_eq!(probe.step(before, confirm_due, wait), ProbeStep::Suspect(start));
    // The confirm answered: alive.
    let mut probe = ForegroundProbe::sent(start, 7);
    probe.step(before, due, wait);
    probe.step(before, resend_due, wait);
    assert_eq!(probe.step(resend_due + Duration::from_millis(50), confirm_due, wait), ProbeStep::Quiet);
}

/// In the foreground the phone probes every `FOREGROUND_PROBE` over the
/// datagram lane and is suspect after one probe, its resend and a
/// confirm go unanswered: within one probe interval plus three resend
/// waits of the network going dark, not the
/// 15 s keepalive plus `SUSPECT_AFTER`. Backgrounded it is the keepalive
/// alone again.
#[tokio::test(start_paused = true)]
async fn a_foreground_probe_finds_a_dark_link_in_one_miss_and_a_confirm() {
    let (phone, mac, dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    let sent = Arc::new(AtomicU64::new(0));
    let (phone_lane, mac_lane) = gated_datagrams(&dark, Arc::clone(&sent));
    phone.attach_liveness_datagrams(phone_lane);
    mac.attach_liveness_datagrams(mac_lane);
    assert!(!phone.foreground_probe());
    phone.set_foreground_probe(true);
    // Settle into the probe's beat, between two probes.
    tokio::time::sleep(Duration::from_millis(16_500)).await;
    assert!(!phone.is_suspect() && !mac.is_suspect(), "a false suspect on a live link");
    let began = Instant::now();
    dark.send_replace(true);
    let bound = FOREGROUND_PROBE + FOREGROUND_RESEND_CAP * 3 + Duration::from_millis(10);
    let at = tokio::time::timeout(bound, suspect_after(&phone, began))
        .await
        .expect("suspect within a probe interval and three resend waits");
    assert!(at >= DATAGRAM_PING_RESEND * 2 + FOREGROUND_CONFIRM, "suspect after {at:?}");
    dark.send_replace(false);
    let mut state = phone.suspect_state();
    tokio::time::timeout(SUSPECT_PROBE + Duration::from_millis(100), state.wait_for(|suspect| !suspect))
        .await
        .expect("alive again within one suspect probe")
        .unwrap();
    // Backgrounded: a quiet minute costs the keepalive's pings alone.
    phone.set_foreground_probe(false);
    tokio::time::sleep(Duration::from_secs(1)).await;
    let from = sent.load(Ordering::Relaxed);
    tokio::time::sleep(Duration::from_secs(60)).await;
    let background = sent.load(Ordering::Relaxed) - from;
    // Its keepalive pings: the Mac only answers them.
    assert!(background <= 5, "{background} datagrams in a backgrounded minute");
    phone.set_foreground_probe(true);
    let from = sent.load(Ordering::Relaxed);
    tokio::time::sleep(Duration::from_secs(60)).await;
    let foreground = sent.load(Ordering::Relaxed) - from;
    // A probe every beat; the keepalive's pings stand in for four of them.
    assert!((18..=22).contains(&foreground), "{foreground} datagrams in a foreground minute");
    assert!(!phone.is_closed() && !mac.is_closed());
    phone.close("done");
    mac.close("done");
}

/// With no datagram lane (WebRTC, loopback) the foreground probe stays
/// off: the link pings only on its keepalive.
#[tokio::test(start_paused = true)]
async fn no_datagram_lane_no_foreground_probe() {
    let (phone, mac, _dark) = gated_pair(LinkConfig::default(), LinkConfig::default());
    phone.set_foreground_probe(true);
    tokio::time::sleep(Duration::from_secs(31)).await;
    assert_eq!(phone.take_ping_stats().sent, 2, "only the keepalive's pings");
    phone.close("done");
    mac.close("done");
}
