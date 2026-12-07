//! What a link travels on right now, for a person to read: the phone's Settings → Connection and
//! its debug overlay, and the Mac's `cmux-mobile-host links`. One [`LinkReport`] is a snapshot,
//! cheap enough to take every second: the path as a person names it (direct on this network,
//! direct over the internet or a tailnet, TURN, TURN over TLS, cmux's HTTPS relay), the
//! candidate types at each end where the transport says, the round trip, recent throughput, and
//! keystroke-to-echo latency.
//!
//! [`LinkMeter`] is what the link itself feeds: frame bytes each way (totals and one-second
//! buckets for the recent rate), each ping's round trip, and echo samples. An echo sample is the
//! time from a data frame leaving on the input lane (a keystroke) to the next data frame arriving
//! on the main stream (the terminal's output), taken only when the main stream had been quiet for
//! [`ECHO_QUIET`] before the keystroke, so output that was already streaming is not mistaken for
//! its echo, and only within [`ECHO_MAX`]. A link without an input lane takes no samples.

use std::collections::VecDeque;
use std::net::IpAddr;
use std::sync::Mutex;
use std::sync::PoisonError;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use serde::Serialize;
use tokio::time::Instant;

use crate::dial::{LinkPath, TransportKind};

/// Throughput is averaged over this many whole seconds.
pub const RATE_WINDOW_SECS: u64 = 5;
/// Round trips and echoes kept for the median.
pub const SAMPLES_KEPT: usize = 32;
/// The main stream must have been quiet this long before a keystroke for its echo to count.
pub const ECHO_QUIET: Duration = Duration::from_millis(50);
/// An answer later than this is not counted as the keystroke's echo.
pub const ECHO_MAX: Duration = Duration::from_secs(1);
/// Frame bytes in the current and the previous second that make a link one that carries a
/// transfer ([`LinkMeter::carrying`]): more than typing and its echoes move.
pub const CARRYING_BYTES: u64 = 32 * 1024;
/// Frame bytes in a link's last seconds (the rate buckets) that say a transfer was in flight
/// when it closed ([`crate::link_proof::Close`]).
pub const CLOSE_BUSY_BYTES: u64 = 256 * 1024;

/// The kind of address at one end of the route, in ICE's terms.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum CandidateKind {
    /// The device's own interface address (same network).
    Host,
    /// The address a NAT maps it to, learned from a STUN server.
    ServerReflexive,
    /// A NAT mapping learned from the peer's datagrams.
    PeerReflexive,
    /// A TURN server's relayed address.
    Relay,
    /// A tailnet (Tailscale or CGNAT) address.
    Tailnet,
}

impl CandidateKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Host => "host",
            Self::ServerReflexive => "srflx",
            Self::PeerReflexive => "prflx",
            Self::Relay => "relay",
            Self::Tailnet => "tailnet",
        }
    }
}

/// The candidate types at both ends of the route the link's bytes take, each `None` where the
/// transport does not say.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct CandidatePair {
    pub local: Option<CandidateKind>,
    pub remote: Option<CandidateKind>,
}

/// The current route's candidates, beside [`crate::dial::PeerAddr`].
pub type RouteWatch = tokio::sync::watch::Receiver<CandidatePair>;

/// The path as a person names it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum PathLabel {
    /// Peer to peer on this network: a private, link-local or loopback peer address.
    DirectLan,
    /// Peer to peer across the internet (hole-punched).
    DirectInternet,
    /// Peer to peer over a tailnet address.
    DirectTailnet,
    /// Through a TURN server, UDP.
    Turn,
    /// Through a TURN server reached over TCP or TLS.
    TurnTls,
    /// Through cmux's own WebSocket relay over HTTPS.
    HttpsRelay,
    /// No working route at the moment.
    #[default]
    None,
}

impl PathLabel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::DirectLan => "direct-lan",
            Self::DirectInternet => "direct-internet",
            Self::DirectTailnet => "direct-tailnet",
            Self::Turn => "turn",
            Self::TurnTls => "turn-tls",
            Self::HttpsRelay => "https-relay",
            Self::None => "none",
        }
    }

    /// Whether the bytes go peer to peer.
    pub fn is_direct(self) -> bool {
        matches!(self, Self::DirectLan | Self::DirectInternet | Self::DirectTailnet)
    }
}

/// The label of `path` whose direct peer address is `peer` (`None` where the transport does not
/// say: a direct path then counts as the internet, the conservative reading).
pub fn path_label(path: LinkPath, peer: Option<IpAddr>) -> PathLabel {
    match path {
        LinkPath::Direct => match crate::dial::peer_scope(peer) {
            "lan" => PathLabel::DirectLan,
            "tailnet" => PathLabel::DirectTailnet,
            _ => PathLabel::DirectInternet,
        },
        LinkPath::Turn => PathLabel::Turn,
        LinkPath::TurnTls => PathLabel::TurnTls,
        LinkPath::HttpsRelay => PathLabel::HttpsRelay,
        LinkPath::NoPath => PathLabel::None,
    }
}

/// The candidates a direct route to `peer` implies when the transport reported none: both ends'
/// own addresses on a LAN or a tailnet, NAT mappings across the internet.
pub fn implied_candidates(path: LinkPath, peer: Option<IpAddr>) -> CandidatePair {
    match path_label(path, peer) {
        PathLabel::DirectLan => {
            CandidatePair { local: Some(CandidateKind::Host), remote: Some(CandidateKind::Host) }
        }
        PathLabel::DirectTailnet => {
            CandidatePair { local: Some(CandidateKind::Tailnet), remote: Some(CandidateKind::Tailnet) }
        }
        PathLabel::DirectInternet if peer.is_some() => CandidatePair {
            local: Some(CandidateKind::ServerReflexive),
            remote: Some(CandidateKind::ServerReflexive),
        },
        _ => CandidatePair::default(),
    }
}

/// The kind of a peer's address this side sends plain UDP to (not one of its relayed ones).
pub fn kind_of_peer_addr(ip: IpAddr) -> CandidateKind {
    match crate::dial::peer_scope(Some(ip)) {
        "lan" => CandidateKind::Host,
        "tailnet" => CandidateKind::Tailnet,
        _ => CandidateKind::ServerReflexive,
    }
}

/// One snapshot of a link. The default is a link with no path and nothing measured.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct LinkReport {
    pub transport: &'static str,
    pub path: PathLabel,
    pub candidates: CandidatePair,
    /// The latest ping's round trip, and the median of the last [`SAMPLES_KEPT`].
    pub rtt_ms: Option<u32>,
    pub rtt_p50_ms: Option<u32>,
    /// Frame bytes since the link opened.
    pub bytes_sent: u64,
    pub bytes_received: u64,
    /// Bytes per second over the last [`RATE_WINDOW_SECS`] whole seconds.
    pub send_bps: u64,
    pub receive_bps: u64,
    /// The latest keystroke-to-echo time, the median of the last [`SAMPLES_KEPT`], and how many
    /// were taken since the link opened.
    pub echo_ms: Option<u32>,
    pub echo_p50_ms: Option<u32>,
    pub echo_samples: u64,
    /// What a transport change should move ([`crate::link_proof`]): the lane's round trip, the
    /// main stream's while it carries a transfer, the wait after a path change, probes, uploads
    /// the link held back and loss repair.
    pub proof: crate::link_proof::ProofReading,
}

pub fn transport_name(kind: TransportKind) -> &'static str {
    match kind {
        TransportKind::WebRtc => "webrtc",
        TransportKind::WireGuard => "wireguard",
        TransportKind::Tailnet => "tailnet",
    }
}

/// The nearest-rank median of `samples`.
pub fn median(samples: &VecDeque<u32>) -> Option<u32> {
    if samples.is_empty() {
        return None;
    }
    let mut sorted: Vec<u32> = samples.iter().copied().collect();
    sorted.sort_unstable();
    Some(sorted[(sorted.len() - 1) / 2])
}

fn millis(duration: Duration) -> u32 {
    u32::try_from(duration.as_millis()).unwrap_or(u32::MAX)
}

fn push_sample(ring: &mut VecDeque<u32>, value: u32) {
    if ring.len() == SAMPLES_KEPT {
        ring.pop_front();
    }
    ring.push_back(value);
}

#[derive(Debug, Default, Clone, Copy)]
struct Bucket {
    second: u64,
    sent: u64,
    received: u64,
}

#[derive(Debug, Default)]
struct Echo {
    /// When the keystroke waiting for its echo left.
    pending: Option<Instant>,
    /// When a data frame last arrived on the main stream.
    last_output: Option<Instant>,
    samples: VecDeque<u32>,
    taken: u64,
    /// The samples since the last [`LinkMeter::take_echo_window`].
    window: Vec<u32>,
}

#[derive(Debug)]
struct Meters {
    /// One-second buckets, keyed by whole seconds since `origin`.
    buckets: [Bucket; RATE_WINDOW_SECS as usize + 2],
    rtt: VecDeque<u32>,
    echo: Echo,
    /// The best second each way since the last [`LinkMeter::take_peaks`], and since the link opened.
    peak: (u64, u64),
    best: (u64, u64),
}

/// What a link feeds while it runs; [`LinkMeter::report`] reads it.
#[derive(Debug)]
pub struct LinkMeter {
    origin: Instant,
    sent: AtomicU64,
    received: AtomicU64,
    meters: Mutex<Meters>,
}

impl Default for LinkMeter {
    fn default() -> Self {
        Self::new(Instant::now())
    }
}

impl LinkMeter {
    pub fn new(origin: Instant) -> Self {
        Self {
            origin,
            sent: AtomicU64::new(0),
            received: AtomicU64::new(0),
            meters: Mutex::new(Meters {
                buckets: [Bucket::default(); RATE_WINDOW_SECS as usize + 2],
                rtt: VecDeque::with_capacity(SAMPLES_KEPT),
                echo: Echo::default(),
                peak: (0, 0),
                best: (0, 0),
            }),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Meters> {
        self.meters.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn second(&self, now: Instant) -> u64 {
        now.saturating_duration_since(self.origin).as_secs()
    }

    fn add(&self, now: Instant, sent: u64, received: u64) {
        self.sent.fetch_add(sent, Ordering::Relaxed);
        self.received.fetch_add(received, Ordering::Relaxed);
        let second = self.second(now);
        let mut meters = self.lock();
        let len = meters.buckets.len() as u64;
        let bucket = &mut meters.buckets[(second % len) as usize];
        if bucket.second != second {
            *bucket = Bucket { second, sent: 0, received: 0 };
        }
        bucket.sent += sent;
        bucket.received += received;
        let second = (bucket.sent, bucket.received);
        meters.peak = (meters.peak.0.max(second.0), meters.peak.1.max(second.1));
        meters.best = (meters.best.0.max(second.0), meters.best.1.max(second.1));
    }

    /// Frame bytes both ways in the `seconds` whole seconds up to and including the current one.
    fn recent_bytes(&self, now: Instant, seconds: u64) -> u64 {
        let current = self.second(now);
        self.lock()
            .buckets
            .iter()
            .filter(|bucket| bucket.second <= current && bucket.second + seconds > current)
            .map(|bucket| bucket.sent + bucket.received)
            .sum()
    }

    /// Whether the link carries a transfer at `now`: [`CARRYING_BYTES`] in this second and the
    /// one before.
    pub fn carrying(&self, now: Instant) -> bool {
        self.recent_bytes(now, 2) >= CARRYING_BYTES
    }

    /// Frame bytes both ways in the link's last seconds (every rate bucket).
    pub fn last_seconds_bytes(&self, now: Instant) -> u64 {
        self.recent_bytes(now, RATE_WINDOW_SECS + 2)
    }

    /// The best second each way (bytes) since the last call, which it takes: one reader, the
    /// path report ([`crate::link_stat`]).
    pub fn take_peaks(&self) -> (u64, u64) {
        std::mem::take(&mut self.lock().peak)
    }

    /// The best second each way (bytes) since the link opened.
    pub fn best_seconds(&self) -> (u64, u64) {
        self.lock().best
    }

    /// The keystroke echoes (ms) since the last call, at most
    /// [`crate::link_proof::WINDOW_SAMPLES`], which it takes: one reader, the path report.
    pub fn take_echo_window(&self) -> Vec<u32> {
        std::mem::take(&mut self.lock().echo.window)
    }

    /// A frame of `bytes` left (any stream).
    pub fn on_sent(&self, bytes: usize, now: Instant) {
        self.add(now, bytes as u64, 0);
    }

    /// A frame of `bytes` arrived (any stream).
    pub fn on_received(&self, bytes: usize, now: Instant) {
        self.add(now, 0, bytes as u64);
    }

    /// A ping was answered after `rtt`.
    pub fn on_rtt(&self, rtt: Duration) {
        push_sample(&mut self.lock().rtt, millis(rtt));
    }

    /// A data frame left on the input lane: a keystroke whose echo is timed if the main stream
    /// was quiet and none is already waiting.
    pub fn on_input(&self, now: Instant) {
        let mut meters = self.lock();
        let echo = &mut meters.echo;
        if echo.pending.is_some_and(|at| now.saturating_duration_since(at) > ECHO_MAX) {
            echo.pending = None;
        }
        let quiet = echo.last_output.is_none_or(|at| now.saturating_duration_since(at) >= ECHO_QUIET);
        if echo.pending.is_none() && quiet {
            echo.pending = Some(now);
        }
    }

    /// A data frame arrived on the main stream: the echo of a waiting keystroke.
    pub fn on_output(&self, now: Instant) {
        let mut meters = self.lock();
        let echo = &mut meters.echo;
        echo.last_output = Some(now);
        if let Some(at) = echo.pending.take() {
            let took = now.saturating_duration_since(at);
            if took <= ECHO_MAX {
                push_sample(&mut echo.samples, millis(took));
                echo.taken += 1;
                if echo.window.len() < crate::link_proof::WINDOW_SAMPLES {
                    echo.window.push(millis(took));
                }
            }
        }
    }

    /// The report at `now` for a link on `transport` and `path` to `peer`, whose route reported
    /// `candidates` (empty: implied from the path).
    pub fn report(
        &self,
        transport: TransportKind,
        path: LinkPath,
        peer: Option<IpAddr>,
        candidates: CandidatePair,
        now: Instant,
    ) -> LinkReport {
        let label = path_label(path, peer);
        let candidates = match label {
            PathLabel::None => CandidatePair::default(),
            _ if candidates == CandidatePair::default() => implied_candidates(path, peer),
            _ => candidates,
        };
        let meters = self.lock();
        // Whole seconds before the current one.
        let current = self.second(now);
        let (mut sent, mut received) = (0u64, 0u64);
        let window = RATE_WINDOW_SECS.min(current);
        for bucket in &meters.buckets {
            if bucket.second < current && bucket.second + window >= current {
                sent += bucket.sent;
                received += bucket.received;
            }
        }
        let (send_bps, receive_bps) =
            (sent.checked_div(window).unwrap_or(0), received.checked_div(window).unwrap_or(0));
        LinkReport {
            transport: transport_name(transport),
            path: label,
            candidates,
            rtt_ms: meters.rtt.back().copied(),
            rtt_p50_ms: median(&meters.rtt),
            bytes_sent: self.sent.load(Ordering::Relaxed),
            bytes_received: self.received.load(Ordering::Relaxed),
            send_bps,
            receive_bps,
            echo_ms: meters.echo.samples.back().copied(),
            echo_p50_ms: median(&meters.echo.samples),
            echo_samples: meters.echo.taken,
            proof: crate::link_proof::ProofReading::default(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(text: &str) -> Option<IpAddr> {
        Some(text.parse().unwrap())
    }

    #[test]
    fn labels_name_where_a_direct_path_goes() {
        assert_eq!(path_label(LinkPath::Direct, ip("172.20.21.225")), PathLabel::DirectLan);
        assert_eq!(path_label(LinkPath::Direct, ip("192.168.1.4")), PathLabel::DirectLan);
        assert_eq!(path_label(LinkPath::Direct, ip("100.70.231.80")), PathLabel::DirectTailnet);
        assert_eq!(path_label(LinkPath::Direct, ip("203.0.113.7")), PathLabel::DirectInternet);
        assert_eq!(path_label(LinkPath::Direct, None), PathLabel::DirectInternet);
        assert_eq!(path_label(LinkPath::Turn, ip("192.168.1.4")), PathLabel::Turn);
        assert_eq!(path_label(LinkPath::TurnTls, None), PathLabel::TurnTls);
        assert_eq!(path_label(LinkPath::HttpsRelay, None), PathLabel::HttpsRelay);
        assert_eq!(path_label(LinkPath::NoPath, None), PathLabel::None);
        assert!(PathLabel::DirectTailnet.is_direct());
        assert!(!PathLabel::Turn.is_direct());
    }

    #[test]
    fn labels_and_kinds_have_stable_names() {
        let names: Vec<_> = [
            PathLabel::DirectLan,
            PathLabel::DirectInternet,
            PathLabel::DirectTailnet,
            PathLabel::Turn,
            PathLabel::TurnTls,
            PathLabel::HttpsRelay,
            PathLabel::None,
        ]
        .iter()
        .map(|label| {
            let json = serde_json::to_string(label).unwrap();
            assert_eq!(json.trim_matches('"'), label.as_str(), "serde and as_str agree");
            label.as_str()
        })
        .collect();
        assert_eq!(
            names,
            ["direct-lan", "direct-internet", "direct-tailnet", "turn", "turn-tls", "https-relay", "none"]
        );
        assert_eq!(serde_json::to_string(&CandidateKind::ServerReflexive).unwrap(), "\"server-reflexive\"");
        assert_eq!(CandidateKind::ServerReflexive.as_str(), "srflx");
    }

    #[test]
    fn candidates_are_implied_only_for_a_direct_path_the_transport_left_unnamed() {
        let host = CandidatePair { local: Some(CandidateKind::Host), remote: Some(CandidateKind::Host) };
        assert_eq!(implied_candidates(LinkPath::Direct, ip("10.0.0.2")), host);
        assert_eq!(
            implied_candidates(LinkPath::Direct, ip("100.64.1.1")).remote,
            Some(CandidateKind::Tailnet)
        );
        assert_eq!(
            implied_candidates(LinkPath::Direct, ip("198.51.100.1")).local,
            Some(CandidateKind::ServerReflexive)
        );
        assert_eq!(implied_candidates(LinkPath::Direct, None), CandidatePair::default());
        assert_eq!(implied_candidates(LinkPath::Turn, ip("10.0.0.2")), CandidatePair::default());
        assert_eq!(kind_of_peer_addr("192.168.0.9".parse().unwrap()), CandidateKind::Host);
        assert_eq!(kind_of_peer_addr("198.51.100.9".parse().unwrap()), CandidateKind::ServerReflexive);

        let meter = LinkMeter::new(Instant::now());
        let named = CandidatePair { local: Some(CandidateKind::Relay), remote: Some(CandidateKind::Host) };
        let now = Instant::now();
        let report = meter.report(TransportKind::WireGuard, LinkPath::Turn, None, named, now);
        assert_eq!(report.candidates, named, "the transport's own answer wins");
        let report = meter.report(TransportKind::WireGuard, LinkPath::NoPath, None, named, now);
        assert_eq!(report.candidates, CandidatePair::default(), "no path, no candidates");
    }

    #[test]
    fn throughput_counts_whole_seconds_of_the_window() {
        let origin = Instant::now();
        let meter = LinkMeter::new(origin);
        let at = |secs: f64| origin + Duration::from_secs_f64(secs);
        for second in 0..10u64 {
            meter.on_sent(1_000, at(second as f64 + 0.5));
            meter.on_received(10_000, at(second as f64 + 0.5));
        }
        // Inside second 10: seconds 5..=9 are the window.
        meter.on_sent(999_999, at(10.2));
        let report = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            ip("10.0.0.2"),
            CandidatePair::default(),
            at(10.4),
        );
        assert_eq!(report.send_bps, 1_000);
        assert_eq!(report.receive_bps, 10_000);
        assert_eq!(report.bytes_sent, 10 * 1_000 + 999_999);
        assert_eq!(report.bytes_received, 100_000);
        // Ten quiet seconds later the rate is zero, the totals stay.
        let later = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            None,
            CandidatePair::default(),
            at(25.0),
        );
        assert_eq!((later.send_bps, later.receive_bps), (0, 0));
        assert_eq!(later.bytes_received, 100_000);
        // In the first second there is no whole second yet.
        let fresh = LinkMeter::new(origin);
        fresh.on_sent(500, at(0.1));
        let first =
            fresh.report(TransportKind::WebRtc, LinkPath::Direct, None, CandidatePair::default(), at(0.5));
        assert_eq!(first.send_bps, 0);
        assert_eq!(first.transport, "webrtc");
    }

    #[test]
    fn rtt_keeps_the_latest_and_the_median() {
        let meter = LinkMeter::default();
        for ms in [3, 4, 50, 2, 5] {
            meter.on_rtt(Duration::from_millis(ms));
        }
        let report = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            None,
            CandidatePair::default(),
            Instant::now(),
        );
        assert_eq!(report.rtt_ms, Some(5));
        assert_eq!(report.rtt_p50_ms, Some(4));
        for ms in 0..100 {
            meter.on_rtt(Duration::from_millis(ms));
        }
        let report = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            None,
            CandidatePair::default(),
            Instant::now(),
        );
        assert_eq!(report.rtt_ms, Some(99));
        assert_eq!(report.rtt_p50_ms, Some(83), "the median of the last 32 (68..=99)");
    }

    #[test]
    fn an_echo_is_timed_from_a_keystroke_on_a_quiet_stream_to_the_next_output() {
        let origin = Instant::now();
        let meter = LinkMeter::new(origin);
        let ms = |n: u64| origin + Duration::from_millis(n);
        meter.on_input(ms(100));
        meter.on_input(ms(105)); // the same burst: still the first keystroke's echo
        meter.on_output(ms(112));
        let report =
            meter.report(TransportKind::WireGuard, LinkPath::Direct, None, CandidatePair::default(), ms(200));
        assert_eq!(report.echo_ms, Some(12));
        assert_eq!(report.echo_samples, 1);

        // Output still streaming 20 ms before the keystroke: not counted.
        meter.on_output(ms(300));
        meter.on_input(ms(320));
        meter.on_output(ms(330));
        assert_eq!(
            meter
                .report(TransportKind::WireGuard, LinkPath::Direct, None, CandidatePair::default(), ms(400))
                .echo_samples,
            1
        );

        // No answer within a second: dropped, and the next keystroke is timed.
        meter.on_input(ms(1_000));
        meter.on_input(ms(2_500));
        meter.on_output(ms(2_530));
        let report = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            None,
            CandidatePair::default(),
            ms(3_000),
        );
        assert_eq!(report.echo_ms, Some(30));
        assert_eq!(report.echo_p50_ms, Some(12));
        assert_eq!(report.echo_samples, 2);

        // A late answer to a waiting keystroke is not its echo.
        meter.on_input(ms(4_000));
        meter.on_output(ms(5_200));
        assert_eq!(
            meter
                .report(TransportKind::WireGuard, LinkPath::Direct, None, CandidatePair::default(), ms(6_000))
                .echo_samples,
            2
        );
    }

    #[test]
    fn the_stat_window_takes_echoes_and_the_best_second_once() {
        let origin = Instant::now();
        let meter = LinkMeter::new(origin);
        let ms = |n: u64| origin + Duration::from_millis(n);
        meter.on_input(ms(100));
        meter.on_output(ms(112));
        meter.on_input(ms(2_000));
        meter.on_output(ms(2_030));
        assert_eq!(meter.take_echo_window(), vec![12, 30]);
        assert_eq!(meter.take_echo_window(), Vec::<u32>::new(), "taken once");
        // The person's report still has them.
        let report = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            None,
            CandidatePair::default(),
            ms(3_000),
        );
        assert_eq!((report.echo_ms, report.echo_samples), (Some(30), 2));

        // Second 4 moves 50 kB up in two frames, second 5 moves 20 kB up and 90 kB down.
        meter.on_sent(30_000, ms(4_100));
        meter.on_sent(20_000, ms(4_900));
        meter.on_sent(20_000, ms(5_100));
        meter.on_received(90_000, ms(5_200));
        assert_eq!(meter.take_peaks(), (50_000, 90_000));
        meter.on_sent(1_000, ms(9_000));
        assert_eq!(meter.take_peaks(), (1_000, 0), "the next window starts over");
        assert_eq!(meter.best_seconds(), (50_000, 90_000), "since the link opened");
    }

    #[test]
    fn a_link_carries_a_transfer_while_its_last_two_seconds_moved_enough() {
        let origin = Instant::now();
        let meter = LinkMeter::new(origin);
        let ms = |n: u64| origin + Duration::from_millis(n);
        // Typing: a few hundred bytes a second is no transfer.
        for step in 0..20u64 {
            meter.on_sent(60, ms(step * 100));
            meter.on_received(200, ms(step * 100 + 20));
        }
        assert!(!meter.carrying(ms(2_000)));
        // Output arrives: 40 kB in second 3.
        meter.on_received(40_000, ms(3_500));
        assert!(meter.carrying(ms(3_600)));
        assert!(meter.carrying(ms(4_900)), "the second after still counts");
        assert!(!meter.carrying(ms(5_000)));
        // The close reads every bucket: 45 kB (typing and that output) is no transfer in flight,
        // 300 kB more is one.
        assert_eq!(meter.last_seconds_bytes(ms(5_000)), 45_200);
        meter.on_sent(300_000, ms(6_000));
        assert!(meter.last_seconds_bytes(ms(8_000)) >= CLOSE_BUSY_BYTES);
        assert_eq!(meter.last_seconds_bytes(ms(20_000)), 0, "long quiet");
    }

    #[test]
    fn a_report_serializes_to_the_cli_shape() {
        let meter = LinkMeter::default();
        let report = meter.report(
            TransportKind::WireGuard,
            LinkPath::Direct,
            ip("192.168.1.9"),
            CandidatePair::default(),
            Instant::now(),
        );
        let json = serde_json::to_value(&report).unwrap();
        assert_eq!(json["transport"], "wireguard");
        assert_eq!(json["path"], "direct-lan");
        assert_eq!(json["candidates"]["local"], "host");
        assert_eq!(json["candidates"]["remote"], "host");
        assert!(json["rtt_ms"].is_null());
    }
}
