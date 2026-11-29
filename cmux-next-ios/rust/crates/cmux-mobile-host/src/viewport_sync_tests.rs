use super::*;
use cmux_terminal_projection::sync::SyncReceiver;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

fn driver(now: Instant) -> ViewportSync {
    ViewportSync::new(80, 24, UDP_MAX_DATAGRAM, Config::default(), now)
}

#[test]
fn viewport_sync_is_off_unless_asked() {
    assert!(!enabled_from(None));
    assert!(!enabled_from(Some("")));
    assert!(!enabled_from(Some("0")));
    assert!(!enabled_from(Some("off")));
    assert!(enabled_from(Some("1")));
    assert!(enabled_from(Some("true")));
    assert_eq!(PORT, 7424);
}

#[test]
fn viewport_sync_pacer_holds_a_send_until_its_debt_is_paid() {
    let start = Instant::now();
    let mut pacer = Pacer::new(10_000.0, Duration::from_millis(50), start);
    assert!(pacer.ready(start));
    // 500 bytes of burst; a 2500-byte diff goes whole and leaves 2000 bytes of debt.
    pacer.spend(2_500, start);
    assert!(!pacer.ready(start));
    let at = pacer.ready_at(start);
    let wait = at - start;
    assert!(wait >= Duration::from_millis(200) && wait < Duration::from_millis(202), "{wait:?}");
    assert!(!pacer.ready(start + Duration::from_millis(150)));
    assert!(pacer.ready(at));
    // Idle time saves up only the burst.
    let later = at + Duration::from_secs(10);
    pacer.ready(later);
    pacer.spend(501, later);
    assert!(!pacer.ready(later));
}

#[test]
fn viewport_sync_pacer_coalesces_to_the_newest_screen() {
    let start = Instant::now();
    let config = Config { initial_rate: 1_000.0, burst: Duration::from_millis(1), ..Config::default() };
    let mut sync = ViewportSync::new(80, 24, UDP_MAX_DATAGRAM, config, start);
    sync.record_captures();
    sync.feed(b"first");
    let first = sync.poll(start);
    assert!(!first.is_empty());
    // Ten redraws while the pacer is in debt: none goes, none is captured.
    for i in 0..10 {
        sync.feed(format!("\r\x1b[2Kredraw {i}").as_bytes());
        let now = start + Duration::from_millis(i);
        assert!(sync.poll(now).is_empty());
    }
    let at = sync.next_wake(start).expect("a dirty screen wakes the driver");
    let next = sync.poll(at);
    assert!(!next.is_empty());
    let captures = sync.captures();
    assert_eq!(captures.len(), 2, "one capture per send: {captures:?}");
    assert_eq!(captures[1].batches, 11, "the second covers every redraw");
    assert_eq!(captures[1].seq, 2);
}

#[test]
fn viewport_sync_resends_the_latest_until_acked() {
    let start = Instant::now();
    let mut sync = driver(start);
    let mut phone = SyncReceiver::new();
    sync.feed(b"hello");
    let first = sync.poll(start);
    assert!(!first.is_empty());
    // Lost. Nothing goes before the resend interval (100 ms unmeasured).
    assert!(sync.poll(start + Duration::from_millis(50)).is_empty());
    let wake = sync.next_wake(start + Duration::from_millis(50)).unwrap();
    assert_eq!(wake, start + Duration::from_millis(100));
    let again = sync.poll(wake);
    assert!(!again.is_empty(), "the latest diff again");
    let mut ack = None;
    for datagram in &again {
        ack = phone.on_datagram(datagram).or(ack);
    }
    assert_eq!(phone.seq(), sync.latest_seq());
    sync.on_datagram(&ack.expect("an ack"), wake + Duration::from_millis(5));
    assert!(sync.settled());
    assert!(sync.poll(wake + Duration::from_secs(5)).is_empty());
    assert_eq!(sync.next_wake(wake + Duration::from_secs(5)), None);
    assert_eq!(phone.screen(), Some(&sync.capture()));
}

#[test]
fn viewport_sync_resend_interval_follows_the_round_trip() {
    let start = Instant::now();
    let mut sync = driver(start);
    let mut phone = SyncReceiver::new();
    sync.feed(b"one");
    let mut ack = None;
    for datagram in sync.poll(start) {
        ack = phone.on_datagram(&datagram).or(ack);
    }
    // A 200 ms round trip.
    let acked_at = start + Duration::from_millis(200);
    sync.on_datagram(&ack.unwrap(), acked_at);
    assert_eq!(sync.srtt(), Some(Duration::from_millis(200)));
    sync.feed(b" two");
    assert!(!sync.poll(acked_at).is_empty());
    // Unacked: the resend waits 1.25 * srtt.
    assert_eq!(sync.next_wake(acked_at), Some(acked_at + Duration::from_millis(250)));
    assert!(sync.poll(acked_at + Duration::from_millis(249)).is_empty());
    assert!(!sync.poll(acked_at + Duration::from_millis(250)).is_empty());
}

#[test]
fn viewport_sync_rate_comes_down_when_the_round_trip_floor_rises() {
    let start = Instant::now();
    let mut sync = driver(start);
    let mut phone = SyncReceiver::new();
    let mut now = start;
    // A link whose queue grows: each redraw's round trip is 10 ms longer than the last.
    let mut in_flight: VecDeque<(Instant, Vec<Vec<u8>>)> = VecDeque::new();
    let initial = sync.rate();
    for i in 0..200_u64 {
        now += Duration::from_millis(16);
        sync.feed(format!("\x1b[H\x1b[2Kline {i}").as_bytes());
        let datagrams = sync.poll(now);
        if !datagrams.is_empty() {
            in_flight.push_back((now + Duration::from_millis(20 + 10 * i), datagrams));
        }
        while let Some((due, _)) = in_flight.front()
            && *due <= now
        {
            let (_, datagrams) = in_flight.pop_front().unwrap();
            for datagram in datagrams {
                if let Some(ack) = phone.on_datagram(&datagram) {
                    sync.on_datagram(&ack, now);
                }
            }
        }
    }
    assert!(sync.rate() < initial, "{} >= {initial}", sync.rate());
}

/// A link for the driver's unit tests: each datagram (and its ack) delayed by `delay` plus
/// up to `jitter`, each way lost with probability `loss`, the jitter and loss from a seed.
struct FakeLink {
    delay: Duration,
    jitter: Duration,
    loss: f64,
    seed: u64,
    to_phone: Vec<(Instant, Vec<u8>)>,
    to_host: Vec<(Instant, Vec<u8>)>,
}

impl FakeLink {
    fn new(delay: Duration, jitter: Duration, loss: f64) -> Self {
        Self { delay, jitter, loss, seed: 0x9e37_79b9_7f4a_7c15, to_phone: Vec::new(), to_host: Vec::new() }
    }

    fn random(&mut self) -> f64 {
        self.seed ^= self.seed << 13;
        self.seed ^= self.seed >> 7;
        self.seed ^= self.seed << 17;
        (self.seed >> 11) as f64 / (1_u64 << 53) as f64
    }

    fn arrival(&mut self, now: Instant) -> Option<Instant> {
        if self.random() < self.loss {
            return None;
        }
        Some(now + self.delay + self.jitter.mul_f64(self.random()))
    }

    /// Moves the clock to `now`: datagrams reach the phone, acks reach the host.
    fn step(&mut self, sync: &mut ViewportSync, phone: &mut SyncReceiver, sent: Vec<Vec<u8>>, now: Instant) {
        for datagram in sent {
            if let Some(at) = self.arrival(now) {
                self.to_phone.push((at, datagram));
            }
        }
        let (due, later): (Vec<_>, Vec<_>) = self.to_phone.drain(..).partition(|(at, _)| *at <= now);
        self.to_phone = later;
        for (_, datagram) in due {
            if let Some(ack) = phone.on_datagram(&datagram)
                && let Some(at) = self.arrival(now)
            {
                self.to_host.push((at, ack));
            }
        }
        let (due, later): (Vec<_>, Vec<_>) = self.to_host.drain(..).partition(|(at, _)| *at <= now);
        self.to_host = later;
        for (_, ack) in due {
            sync.on_datagram(&ack, now);
        }
    }
}

/// Redraws every 16 ms for `seconds` over `link`, polled every millisecond.
fn drive_fake(sync: &mut ViewportSync, link: &mut FakeLink, start: Instant, seconds: u64) -> Instant {
    let mut phone = SyncReceiver::new();
    let mut now = start;
    for ms in 0..seconds * 1000 {
        now = start + Duration::from_millis(ms);
        if ms.is_multiple_of(16) {
            sync.feed(format!("\x1b[H\x1b[2Kline {ms}\r\n").as_bytes());
        }
        let sent = sync.poll(now);
        link.step(sync, &mut phone, sent, now);
    }
    now
}

#[test]
fn viewport_sync_pacer_does_not_back_off_on_loss_alone() {
    // lossy-3: 35 ms each way, 300 ms of jitter, 3% loss each way, no queue at all.
    let start = Instant::now();
    let mut sync = driver(start);
    let initial = sync.rate();
    let mut link = FakeLink::new(Duration::from_millis(35), Duration::from_millis(300), 0.03);
    drive_fake(&mut sync, &mut link, start, 20);
    assert!(sync.rate() >= initial, "{} < {initial}: loss and jitter are not a queue", sync.rate());
    let loss = sync.loss().expect("enough settled");
    assert!((0.03..0.10).contains(&loss), "round-trip loss {loss}");
}

#[test]
fn viewport_sync_copies_the_newest_diff_only_on_a_jittery_link() {
    // lossy-3's jitter: each diff goes up to twice more, on spare budget.
    let start = Instant::now();
    let mut sync = driver(start);
    let mut link = FakeLink::new(Duration::from_millis(35), Duration::from_millis(300), 0.03);
    drive_fake(&mut sync, &mut link, start, 10);
    let (copies, bytes) = sync.copies_sent();
    assert!(copies > 100, "{copies} copies on a jittery link");
    assert!(bytes > 0);
    // A steady 70 ms round trip: no copies.
    let mut sync = driver(start);
    let mut link = FakeLink::new(Duration::from_millis(35), Duration::ZERO, 0.0);
    drive_fake(&mut sync, &mut link, start, 10);
    assert_eq!(sync.copies_sent().0, 0);
}

#[test]
fn viewport_sync_a_copy_never_outlives_its_diff() {
    let start = Instant::now();
    let mut sync = driver(start);
    sync.jitter = true;
    sync.feed(b"one");
    assert!(!sync.poll(start).is_empty());
    let at = sync.next_wake(start).expect("a copy is due");
    assert_eq!(at, start + Duration::from_millis(4));
    assert!(!sync.poll(at).is_empty(), "the first copy");
    // A newer diff replaces the rest of the old one's copies.
    sync.feed(b" two");
    let now = at + Duration::from_millis(4);
    assert!(!sync.poll(now).is_empty());
    assert_eq!(sync.copy.as_ref().map(|copy| copy.seq), Some(2));
    assert_eq!(sync.copies_sent().0, 1);
}

#[test]
fn viewport_sync_selector_keeps_the_stream_on_a_fast_clean_link() {
    let start = Instant::now();
    let mut sync = driver(start);
    sync.select_path(SelectorConfig::default());
    assert_eq!(sync.path(), Path::Stream);
    let mut link = FakeLink::new(Duration::from_millis(1), Duration::ZERO, 0.0);
    drive_fake(&mut sync, &mut link, start, 15);
    assert_eq!(sync.path(), Path::Stream);
    assert!(sync.switches().is_empty());
    assert_eq!(sync.loss(), Some(0.0), "the probes measured it");
    // The probes are all it sent after the first state: no screen went by datagram.
    assert_eq!(sync.latest_seq(), 1);
}

#[test]
fn viewport_sync_selector_switches_on_a_long_round_trip_and_back_with_hysteresis() {
    let start = Instant::now();
    let mut sync = driver(start);
    sync.select_path(SelectorConfig::default());
    let mut link = FakeLink::new(Duration::from_millis(35), Duration::ZERO, 0.0);
    let now = drive_fake(&mut sync, &mut link, start, 2);
    assert_eq!(sync.path(), Path::Datagram);
    assert_eq!(sync.take_switch(), Some(Path::Datagram));
    let switch = sync.switches()[0];
    assert!(switch.at < start + Duration::from_millis(600), "{:?}", switch.at - start);
    assert!(switch.evidence.slow >= 3, "{:?}", switch.evidence);
    // The link gets fast: back to the stream only after the hold, once.
    link.delay = Duration::from_millis(1);
    let mut phone_link = link;
    let later = drive_fake(&mut sync, &mut phone_link, now + Duration::from_millis(1), 20);
    assert_eq!(sync.path(), Path::Stream);
    let switches = sync.switches();
    assert_eq!(switches.len(), 2, "{switches:?}");
    assert!(switches[1].at >= now + SelectorConfig::default().hold);
    assert!(later > switches[1].at);
}

#[test]
fn viewport_sync_datagram_start_switches_before_anything_and_back_on_a_fast_link() {
    let start = Instant::now();
    let mut sync = driver(start);
    sync.select_path(SelectorConfig { start: Path::Datagram, ..SelectorConfig::default() });
    assert_eq!(sync.path(), Path::Datagram);
    assert_eq!(sync.take_switch(), Some(Path::Datagram), "the phone hears it first");
    assert!(!sync.poll(start).is_empty(), "the screen goes at once");
    // A fast, clean link: back to the stream after the hold.
    let mut link = FakeLink::new(Duration::from_millis(1), Duration::ZERO, 0.0);
    drive_fake(&mut sync, &mut link, start, 20);
    assert_eq!(sync.path(), Path::Stream);
    assert_eq!(sync.take_switch(), Some(Path::Stream));
    assert!(sync.switches()[0].at >= start + SelectorConfig::default().hold);
    // The default still starts on the stream.
    let mut sync = driver(start);
    sync.select_path(SelectorConfig::default());
    assert_eq!((sync.path(), sync.take_switch()), (Path::Stream, None));
}

#[test]
fn viewport_sync_selector_switches_within_a_second_on_lossy_10() {
    let start = Instant::now();
    let mut sync = driver(start);
    sync.select_path(SelectorConfig::default());
    // lossy-10: 500 ms each way, 300 ms of jitter, 10% loss each way. No ack comes back for
    // a second; the sends still unacked past 20 ms say the round trip is long.
    let mut link = FakeLink::new(Duration::from_millis(500), Duration::from_millis(300), 0.10);
    drive_fake(&mut sync, &mut link, start, 2);
    let switch = sync.switches().first().copied().expect("a switch");
    assert_eq!(switch.to, Path::Datagram);
    assert!(switch.at - start <= Duration::from_secs(1), "{:?}", switch.at - start);
}

#[test]
fn viewport_sync_selector_switches_on_loss() {
    let start = Instant::now();
    let mut sync = driver(start);
    sync.select_path(SelectorConfig::default());
    // A fast link losing 2% each way.
    let mut link = FakeLink::new(Duration::from_millis(1), Duration::ZERO, 0.02);
    drive_fake(&mut sync, &mut link, start, 30);
    assert_eq!(sync.switches().first().map(|s| s.to), Some(Path::Datagram));
}

/// RFD 0140 §4: on a 200 ms round trip with 5% loss each way (and jitter that reorders), the
/// phone's screen matches the host's within one round trip after a burst of output ends. A
/// burst's last diff lost on the way comes back with its copy (`loss_copy_after` later) or,
/// both lost, the resend at 1.25 * srtt: the 95th percentile within one round trip, the worst
/// within three.
/// (ms from each burst's end to a match, bytes sent, bytes of copies)
fn lossy_link_bursts(seed: u64, bursts: usize) -> (Vec<u64>, u64, u64) {
    let start = Instant::now();
    let mut sync = driver(start);
    let mut link = FakeLink::new(Duration::from_millis(90), Duration::from_millis(20), 0.05);
    link.seed ^= seed.wrapping_mul(0x2545_f491_4f6c_dd1d);
    let mut phone = SyncReceiver::new();
    let mut ms = 0_u64;
    let mut line = 0_u64;
    let mut took_ms = Vec::with_capacity(bursts);
    let tick = |sync: &mut ViewportSync, phone: &mut SyncReceiver, link: &mut FakeLink, ms: u64| {
        let now = start + Duration::from_millis(ms);
        let sent = sync.poll(now);
        link.step(sync, phone, sent, now);
    };
    for _ in 0..bursts {
        // 1 to 40 lines over up to 300 ms: test output, a progress line, typing.
        let ticks = 1 + (link.random() * 20.0) as u64;
        for _ in 0..ticks {
            for _ in 0..(link.random() * 3.0) as u64 {
                line += 1;
                let text = match line % 4 {
                    0 => format!("\x1b[32mok\x1b[0m test_{line} ... passed\r\n"),
                    1 => format!("\r\x1b[Kbuilding {}%", line % 100),
                    2 => "x".to_string(),
                    _ => format!("\x1b[1;31merror\x1b[0m[E{line:04}]: at src/lib.rs:{line}\r\n"),
                };
                sync.feed(text.as_bytes());
            }
            for _ in 0..16 {
                tick(&mut sync, &mut phone, &mut link, ms);
                ms += 1;
            }
        }
        let end = ms;
        let target = sync.capture();
        while phone.screen() != Some(&target) {
            tick(&mut sync, &mut phone, &mut link, ms);
            ms += 1;
            assert!(ms - end < 10_000, "seed {seed}: no match 10 s after a burst");
        }
        took_ms.push(ms - end);
        // Idle between commands.
        for _ in 0..(200 + (link.random() * 400.0) as u64) {
            tick(&mut sync, &mut phone, &mut link, ms);
            ms += 1;
        }
    }
    (took_ms, sync.bytes_sent(), sync.copies_sent().1)
}

#[test]
fn viewport_sync_matches_within_one_round_trip_after_a_burst_on_a_lossy_link() {
    // 90 ms each way plus up to 20 ms of jitter each way: a 200 ms round trip at most.
    const RTT: u64 = 200;
    let mut all = Vec::new();
    for seed in 1..=10 {
        let (mut took, bytes, copy_bytes) = lossy_link_bursts(seed, 50);
        all.extend_from_slice(&took);
        took.sort_unstable();
        let within = took.iter().filter(|&&ms| ms <= RTT).count();
        let worst = took.last().copied().unwrap_or(0);
        println!(
            "seed {seed}: {within}/{} within {RTT} ms, worst {worst} ms, {bytes} B sent, {copy_bytes} B of copies",
            took.len()
        );
    }
    all.sort_unstable();
    let p95 = all[(all.len() * 95).div_ceil(100) - 1];
    let p50 = all[all.len() / 2];
    let worst = all.last().copied().unwrap_or(0);
    let within = all.iter().filter(|&&ms| ms <= RTT).count();
    println!(
        "all: {within}/{} within one round trip, p50 {p50} ms, p95 {p95} ms, worst {worst} ms",
        all.len()
    );
    assert!(p95 <= RTT, "p95 {p95} ms > one round trip ({RTT} ms)");
    assert!(worst <= 3 * RTT, "worst {worst} ms > three round trips");
}

#[tokio::test]
async fn viewport_sync_runs_over_udp_and_the_phone_converges() {
    let host = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let phone = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    phone.connect(host.local_addr().unwrap()).await.unwrap();
    let (output, batches) = mpsc::channel(64);
    let sync = ViewportSync::new(80, 24, UDP_MAX_DATAGRAM, Config::default(), Instant::now());
    let peer = Some(phone.local_addr().unwrap());
    let host_task = tokio::spawn(run(sync, host, peer, batches, None, Duration::from_secs(5)));
    let phone_task = tokio::spawn(async move {
        let mut receiver = SyncReceiver::new();
        let mut buffer = vec![0_u8; 64 * 1024];
        loop {
            let Ok(Ok(n)) = tokio::time::timeout(Duration::from_millis(500), phone.recv(&mut buffer)).await
            else {
                return receiver;
            };
            if let Some(ack) = receiver.on_datagram(&buffer[..n]) {
                phone.send(&ack).await.unwrap();
            }
        }
    });
    for i in 0..50 {
        output.send(format!("line {i}\r\n").into_bytes()).await.unwrap();
    }
    drop(output);
    let sync = host_task.await.unwrap().unwrap();
    assert!(sync.settled());
    let receiver = phone_task.await.unwrap();
    assert_eq!(receiver.screen(), Some(&sync.capture()));
}

#[test]
fn viewport_sync_send_errors_classify_by_what_the_next_send_can_expect() {
    let os = io::Error::from_raw_os_error;
    assert_eq!(SendError::classify(&os(libc::EMSGSIZE)), SendError::TooLarge);
    assert_eq!(SendError::classify(&os(libc::ENOBUFS)), SendError::NoBuffers);
    assert_eq!(SendError::classify(&io::Error::from(io::ErrorKind::WouldBlock)), SendError::NoBuffers);
    assert_eq!(SendError::classify(&os(libc::EPERM)), SendError::Refused);
    assert_eq!(SendError::classify(&os(libc::ECONNREFUSED)), SendError::Refused);
    assert_eq!(SendError::classify(&os(libc::EPIPE)), SendError::Fatal);
    assert_eq!(SendError::classify(&io::Error::from(io::ErrorKind::NotConnected)), SendError::Fatal);
    assert_eq!(SendError::classify(&io::Error::other("odd")), SendError::Other);
    let too_large = wg_io_error(cmux_wg::WgError::DatagramTooLarge { len: 1500, max: 1200 });
    assert_eq!(SendError::classify(&too_large), SendError::TooLarge);
    assert_eq!(SendError::classify(&wg_io_error(cmux_wg::WgError::Shutdown)), SendError::Fatal);
}

/// A UDP socket behind a path narrower than the driver was told: every send above `path`
/// bytes is refused with `EMSGSIZE`, as a kernel with path MTU discovery on refuses it.
struct NarrowPath {
    socket: UdpSocket,
    path: usize,
    refused: Arc<AtomicU64>,
    delivered: Arc<AtomicU64>,
    fatal_after: Option<u64>,
}

impl DatagramIo for NarrowPath {
    fn max_datagram(&self) -> usize {
        1500
    }

    async fn send_to(&self, payload: &[u8], peer: SocketAddr) -> io::Result<()> {
        let sends = self.refused.load(Ordering::Relaxed) + self.delivered.load(Ordering::Relaxed);
        if self.fatal_after.is_some_and(|after| sends >= after) {
            return Err(io::Error::from_raw_os_error(libc::EPIPE));
        }
        if payload.len() > self.path {
            self.refused.fetch_add(1, Ordering::Relaxed);
            return Err(io::Error::from_raw_os_error(libc::EMSGSIZE));
        }
        self.delivered.fetch_add(1, Ordering::Relaxed);
        DatagramIo::send_to(&self.socket, payload, peer).await
    }

    async fn recv_from(&mut self) -> io::Result<(Vec<u8>, SocketAddr)> {
        DatagramIo::recv_from(&mut self.socket).await
    }
}

async fn narrow_path_drill(fatal_after: Option<u64>) -> (io::Result<ViewportSync>, u64, u64) {
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let phone = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    phone.connect(socket.local_addr().unwrap()).await.unwrap();
    let refused = Arc::new(AtomicU64::new(0));
    let delivered = Arc::new(AtomicU64::new(0));
    let io = NarrowPath {
        socket,
        path: 600,
        refused: Arc::clone(&refused),
        delivered: Arc::clone(&delivered),
        fatal_after,
    };
    // The pin the driver believes (1500) is wider than the path (600).
    let config = Config { initial_rate: 50_000_000.0, ..Config::default() };
    let sync = ViewportSync::new(160, 48, 1500, config, Instant::now());
    let (output, batches) = mpsc::channel(1024);
    let peer = Some(phone.local_addr().unwrap());
    let host = tokio::spawn(run(sync, io, peer, batches, None, Duration::from_millis(300)));
    let acker = tokio::spawn(async move {
        let mut receiver = SyncReceiver::new();
        let mut buffer = vec![0_u8; 64 * 1024];
        while let Ok(Ok(n)) = tokio::time::timeout(Duration::from_millis(500), phone.recv(&mut buffer)).await
        {
            if let Some(ack) = receiver.on_datagram(&buffer[..n]) {
                let _ = phone.send(&ack).await;
            }
        }
    });
    // A burst of 1,000 whole-screen redraws of noise (nothing for a diff or a run length to
    // shrink): every diff far above 600 bytes, many datagrams each.
    let mut seed = 0x2545_f491_u32;
    for _ in 0..1_000 {
        let mut screen = b"\x1b[H".to_vec();
        for _ in 0..48 * 160 {
            seed = seed.wrapping_mul(1_103_515_245).wrapping_add(12_345);
            screen.push(b'!' + (seed >> 16) as u8 % 94);
        }
        if output.send(screen).await.is_err() {
            break;
        }
        tokio::time::sleep(Duration::from_micros(200)).await;
    }
    drop(output);
    let result = host.await.unwrap();
    acker.abort();
    (result, refused.load(Ordering::Relaxed), delivered.load(Ordering::Relaxed))
}

#[tokio::test]
async fn viewport_sync_drops_and_counts_every_oversized_send_and_keeps_sending() {
    let (result, refused, delivered) = narrow_path_drill(None).await;
    let sync = result.expect("an oversized send never ends the driver");
    let errors = sync.send_errors();
    assert!(refused > 0, "the drill refused nothing");
    assert_eq!(errors.too_large, refused, "every EMSGSIZE counted");
    assert_eq!(errors.total(), refused);
    assert!(delivered > 0, "sends under the path still went out after the refusals");
}

#[tokio::test]
async fn viewport_sync_ends_on_a_send_into_a_gone_socket() {
    let (result, _, _) = narrow_path_drill(Some(20)).await;
    let error = result.err().expect("a gone socket ends the driver");
    assert_eq!(SendError::classify(&error), SendError::Fatal);
}
