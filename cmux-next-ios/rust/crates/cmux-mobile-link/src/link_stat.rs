//! The phone's path report (PROTOCOL.md "Link stats"): which path its link to a Mac takes, how
//! long it took to come up, and its round trips and lost pings, sent as one small `link_stat`
//! text frame on the signaling socket. The service logs each one (with where the phone entered
//! Cloudflare and where its hub runs), so production can see path, RTT, loss and setup time.
//!
//! When: one stat once the link's first ping is answered (or [`FIRST_WAIT`] after it came up),
//! then one every [`PERIOD`] while it is up, one on a path change (at most one per
//! [`PATH_GAP`]; a change inside it is counted in `switches` and goes in the next stat), and one
//! when the link drops. Every stat is at most [`MAX_FRAME_BYTES`]: fixed fields, bounded
//! numbers, and only the dial marks of [`MARKS`]. It names no device, session or address.
//!
//! Beside the ping numbers a stat carries what a transport change should move
//! ([`crate::link_proof`]): keystroke echo on a quiet stream, the input lane's round trip, the
//! main stream's round trip while it carries a transfer, the wait after a path change, the app's
//! probes, uploads the link held back, the tunnel's loss repair, and on the last stat whether a
//! transfer was in flight. Each is absent when there is nothing to say. With the build the app
//! names ([`set_app_build`]: version, build number, source commit, configuration) two builds
//! can be read side by side. To take those numbers, this task pings the main stream once after
//! each path change and every [`crate::link_proof::BUSY_PING_EVERY`] while the link carries a
//! transfer; those pings are not in `pings`, `lost` or `rtt`, which keep their meaning.
//!
//! A Worker older than the frame refuses it once; the socket then sends no more
//! ([`crate::SignalingClient::sends_link_stats`]), and the refusal never fails a dial.

use std::collections::BTreeMap;
use std::sync::{PoisonError, RwLock};
use std::time::{Duration, Instant};

use serde::Serialize;
use tokio::sync::watch;
use tokio::task::JoinHandle;

use crate::dial::{LinkPath, TransportKind};
use crate::hybrid::SignalingSource;
use crate::link::{Link, PingStats};
use crate::link_proof::{BUSY_PING_EVERY, BUSY_PING_MAX, MOVE_MAX, ProbeCounts, ProofWindow, RepairCounts};
use crate::timing::Timeline;

/// The `v` of the frame this side sends.
pub const VERSION: u8 = 1;
/// The most a stat serializes to.
pub const MAX_FRAME_BYTES: usize = 1536;
/// How often a stat goes out while the link is up.
pub const PERIOD: Duration = Duration::from_secs(60);
/// The least time between a stat and a path change's stat.
pub const PATH_GAP: Duration = Duration::from_secs(10);
/// How long the first stat waits for the link's first pong.
pub const FIRST_WAIT: Duration = Duration::from_secs(5);
/// Every millisecond value is clamped to this (ten minutes).
pub const MAX_MS: u32 = 600_000;
/// The dial marks a first stat carries (each once, when the dial recorded it).
pub const MARKS: &[&str] = &[
    "signaling_open",
    "signaling_reused",
    "dial_start",
    "offer_sent",
    "answer_received",
    "wg_init_sent",
    "wg_resp_received",
    "endpoints_gathered",
    "ice_connected",
    "dtls_connected",
    "channel_open",
    "alive",
    "link_ready",
    "first_pong",
];

/// Why a stat went out.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Reason {
    First,
    Periodic,
    Path,
    End,
}

/// The round trips of one stat's window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct RttSummary {
    pub n: u32,
    pub p50: u32,
    pub p95: u32,
    pub max: u32,
}

impl RttSummary {
    /// `None` for no samples. Nearest-rank percentiles, every value clamped to [`MAX_MS`].
    pub fn of(samples: &[u32]) -> Option<Self> {
        if samples.is_empty() {
            return None;
        }
        let mut sorted: Vec<u32> = samples.iter().map(|ms| (*ms).min(MAX_MS)).collect();
        sorted.sort_unstable();
        let rank =
            |p: usize| sorted[(sorted.len() * p).div_ceil(100).saturating_sub(1).min(sorted.len() - 1)];
        Some(Self {
            n: u32::try_from(sorted.len()).unwrap_or(u32::MAX),
            p50: rank(50),
            p95: rank(95),
            max: sorted[sorted.len() - 1],
        })
    }
}

/// Keystroke round trips of one stat's window (`echo`, `ack`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct KeySummary {
    pub n: u32,
    pub p50: u32,
    pub p95: u32,
    pub p99: u32,
    pub max: u32,
}

impl KeySummary {
    /// `None` for no samples. Nearest-rank percentiles, every value clamped to [`MAX_MS`].
    pub fn of(samples: &[u32]) -> Option<Self> {
        if samples.is_empty() {
            return None;
        }
        let mut sorted: Vec<u32> = samples.iter().map(|ms| (*ms).min(MAX_MS)).collect();
        sorted.sort_unstable();
        let rank =
            |p: usize| sorted[(sorted.len() * p).div_ceil(100).saturating_sub(1).min(sorted.len() - 1)];
        Some(Self {
            n: u32::try_from(sorted.len()).unwrap_or(u32::MAX),
            p50: rank(50),
            p95: rank(95),
            p99: rank(99),
            max: sorted[sorted.len() - 1],
        })
    }
}

/// The app's probes in one stat's window (`probes`; [`ProbeCounts`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct ProbeStat {
    /// Probes begun.
    pub n: u32,
    /// Late enough to ask on the input lane too.
    pub late: u32,
    /// Answered on the lane while the main stream was silent.
    pub lane: u32,
    /// Heard nothing before the timeout.
    pub lost: u32,
}

/// The tunnel's loss repair in one stat's window (`repair`; [`RepairCounts`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct RepairStat {
    /// Times Auto turned repair data on.
    pub on: u32,
    /// Datagrams rebuilt from repair data.
    pub rebuilt: u32,
}

/// Uploads the link held back in one stat's window (`held`): how long the main stream wrote with
/// its outbox backed up, and the KiB it took then.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct UploadStat {
    pub ms: u32,
    pub kib: u32,
}

/// The build a stat comes from, as the app named it ([`set_app_build`]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AppBuild {
    /// `<version>+<build number>`, e.g. `1.2.0+812`.
    pub app: Option<String>,
    /// The first 12 hex digits of the source commit.
    pub sha: Option<String>,
    /// `AppStore`, `Beta`, `TestFlight`, `Production` or `Debug`.
    pub cfg: Option<&'static str>,
}

/// The build configurations a stat may name.
pub const CONFIGS: &[&str] = &["AppStore", "Beta", "TestFlight", "Production", "Debug"];

impl AppBuild {
    /// What a stat may carry of the app's own description of its build: each part is kept only
    /// when it is a version-like word, a hex commit or one of [`CONFIGS`], so nothing free-form
    /// (a name, a path) can ride in it.
    pub fn parse(version: &str, build: &str, commit: &str, config: &str) -> Self {
        fn word(text: &str, max: usize) -> Option<&str> {
            (!text.is_empty()
                && text.len() <= max
                && text.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-'))
            .then_some(text)
        }
        let app = word(version, 16).zip(word(build, 12)).map(|(version, build)| format!("{version}+{build}"));
        let hex: String = commit.chars().take(12).map(|c| c.to_ascii_lowercase()).collect();
        let sha = (hex.len() >= 7 && hex.bytes().all(|b| b.is_ascii_hexdigit())).then_some(hex);
        let cfg = CONFIGS.iter().find(|known| **known == config).copied();
        Self { app, sha, cfg }
    }
}

static APP_BUILD: RwLock<Option<AppBuild>> = RwLock::new(None);

/// Name this process's build for its stats: the app's version and build number, the commit it
/// was built from and its configuration. Called once at launch; parts that are not
/// [`AppBuild::parse`]'s shape are left out.
pub fn set_app_build(version: &str, build: &str, commit: &str, config: &str) {
    *APP_BUILD.write().unwrap_or_else(PoisonError::into_inner) =
        Some(AppBuild::parse(version, build, commit, config));
}

fn app_build() -> AppBuild {
    APP_BUILD.read().unwrap_or_else(PoisonError::into_inner).clone().unwrap_or_default()
}

/// One `link_stat` frame.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkStat {
    #[serde(rename = "type")]
    pub kind: &'static str,
    pub v: u8,
    pub transport: &'static str,
    pub path: &'static str,
    pub reason: Reason,
    /// First stat only: ms from the app's `connect` to the first pong (else to `link_ready`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub setup_ms: Option<u32>,
    /// First stat only: the dial's marks of [`MARKS`], ms since `connect`.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub marks: BTreeMap<&'static str, u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rtt: Option<RttSummary>,
    /// Pings sent since the last stat.
    pub pings: u32,
    /// Pings lost since the last stat (sent, never answered, no longer waiting).
    pub lost: u32,
    /// Path changes since the link came up.
    pub switches: u32,
    /// `cellular` or `other` (the app's last network report).
    pub net: &'static str,
    /// Seconds the link has been up.
    pub up_s: u32,
    /// `end` only: why the link closed (`app`, `keepalive`, `transport` or `other`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end: Option<&'static str>,
    /// The link library's version.
    pub lib: &'static str,
    /// The app's version and build number, `1.2.0+812` ([`set_app_build`]).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    /// The first 12 hex digits of the commit the app was built from.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha: Option<String>,
    /// The app's build configuration, one of [`CONFIGS`].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cfg: Option<&'static str>,
    /// Keystroke to echo on a quiet main stream since the last stat (ms).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub echo: Option<KeySummary>,
    /// The input lane's round trip since the last stat (ms).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ack: Option<KeySummary>,
    /// The main stream's round trip while it carried a transfer (ms).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub busy_rtt: Option<RttSummary>,
    /// After each path change, until a pong on the main stream (ms).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub moved: Option<RttSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub probes: Option<ProbeStat>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repair: Option<RepairStat>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub held: Option<UploadStat>,
    /// The best whole second each way since the last stat, KiB.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub up_peak_kib: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub down_peak_kib: Option<u32>,
    /// `end` only: whether a transfer was in flight; whether a probe had just failed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_busy: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end_probe: Option<bool>,
}

impl LinkStat {
    pub fn to_text(&self) -> String {
        serde_json::to_string(self).expect("link_stat serializes")
    }
}

/// Why a link closed, as one of a few fixed words (its reason is free text).
pub fn end_kind(reason: &str) -> &'static str {
    let reason = reason.to_ascii_lowercase();
    if reason.contains("by the app") || reason.contains("handle dropped") {
        "app"
    } else if reason.contains("keepalive") {
        "keepalive"
    } else if reason.contains("transport") || reason.contains("tunnel") || reason.contains("channel") {
        "transport"
    } else {
        "other"
    }
}

fn ms(duration: Duration) -> u32 {
    u32::try_from(duration.as_millis()).unwrap_or(u32::MAX).min(MAX_MS)
}

/// What the report remembers between stats, and when the next one is due. Pure: the clock and
/// the link's numbers are passed in, so tests drive it.
#[derive(Debug)]
pub struct Reporter {
    transport: TransportKind,
    path: LinkPath,
    up_at: Instant,
    switches: u32,
    last_sent: Option<Instant>,
    /// Counts at the last stat.
    sent_before: u64,
    lost_reported: u64,
    ended: bool,
    /// The probe and repair counters at the last stat (they count from the link's start).
    probes_before: ProbeCounts,
    repair_before: RepairCounts,
}

impl Reporter {
    pub fn new(transport: TransportKind, path: LinkPath, up_at: Instant) -> Self {
        Self {
            transport,
            path,
            up_at,
            switches: 0,
            last_sent: None,
            sent_before: 0,
            lost_reported: 0,
            ended: false,
            probes_before: ProbeCounts::default(),
            repair_before: RepairCounts::default(),
        }
    }

    /// When the next periodic stat is due (the first one counts as a stat).
    pub fn next_periodic(&self) -> Instant {
        self.last_sent.unwrap_or(self.up_at) + PERIOD
    }

    /// The path changed; whether a stat is due for it now.
    pub fn path_changed(&mut self, path: LinkPath, now: Instant) -> bool {
        if path == self.path {
            return false;
        }
        self.path = path;
        self.switches = self.switches.saturating_add(1);
        !self.ended && self.last_sent.is_some_and(|at| now.saturating_duration_since(at) >= PATH_GAP)
    }

    /// Build the stat for `reason` from the link's ping numbers and the dial's timeline, and
    /// count it as sent at `now`. `None` after the end stat (at most one).
    pub fn build(
        &mut self,
        reason: Reason,
        now: Instant,
        pings: &PingStats,
        timeline: Option<&Timeline>,
        end: Option<&str>,
        cellular: bool,
    ) -> Option<LinkStat> {
        if self.ended {
            return None;
        }
        self.ended = reason == Reason::End;
        let first = self.last_sent.is_none();
        let (setup_ms, marks) = match (first, timeline) {
            (true, Some(timeline)) => {
                let marks: BTreeMap<&'static str, u32> =
                    MARKS.iter().filter_map(|name| timeline.get(name).map(|at| (*name, ms(at)))).collect();
                let setup = marks.get("first_pong").or_else(|| marks.get("link_ready")).copied();
                (setup, marks)
            }
            _ => (None, BTreeMap::new()),
        };
        // Lost: sent, not answered, and no longer waiting. A pong that comes after its ping was
        // counted lost cannot take the count back; that overcount is bounded by late pongs.
        let lost_now = pings.sent.saturating_sub(pings.answered).saturating_sub(pings.waiting);
        let lost = lost_now.saturating_sub(self.lost_reported);
        self.lost_reported = self.lost_reported.max(lost_now);
        let sent = pings.sent.saturating_sub(self.sent_before);
        self.sent_before = pings.sent;
        self.last_sent = Some(now);
        let clamp = |n: u64| u32::try_from(n).unwrap_or(u32::MAX).min(100_000);
        Some(LinkStat {
            kind: "link_stat",
            v: VERSION,
            transport: self.transport.as_str(),
            path: self.path.as_str(),
            reason,
            setup_ms,
            marks,
            rtt: RttSummary::of(&pings.samples),
            pings: clamp(sent),
            lost: clamp(lost),
            switches: self.switches.min(10_000),
            net: if cellular { "cellular" } else { "other" },
            up_s: u32::try_from(now.saturating_duration_since(self.up_at).as_secs())
                .unwrap_or(u32::MAX)
                .min(30 * 86_400),
            end: end.map(end_kind),
            lib: env!("CARGO_PKG_VERSION"),
            app: None,
            sha: None,
            cfg: None,
            echo: None,
            ack: None,
            busy_rtt: None,
            moved: None,
            probes: None,
            repair: None,
            held: None,
            up_peak_kib: None,
            down_peak_kib: None,
            end_busy: None,
            end_probe: None,
        })
    }

    /// Put what the link measured since the last stat ([`Link::take_proof`]) and the app's build
    /// on `stat`. A figure with nothing to say stays absent.
    pub fn prove(&mut self, stat: &mut LinkStat, window: &ProofWindow, build: AppBuild) {
        let count = |n: u64| u32::try_from(n).unwrap_or(u32::MAX).min(100_000);
        // Bytes to KiB, rounded down; at most 10 GiB.
        let kib = |bytes: u64| u32::try_from(bytes / 1024).unwrap_or(u32::MAX).min(10 * 1024 * 1024);
        stat.app = build.app;
        stat.sha = build.sha;
        stat.cfg = build.cfg;
        stat.echo = KeySummary::of(&window.echo);
        stat.ack = KeySummary::of(&window.ack);
        stat.busy_rtt = RttSummary::of(&window.busy_rtt);
        stat.moved = RttSummary::of(&window.moved);
        let probes = window.probes.since(self.probes_before);
        self.probes_before = window.probes;
        stat.probes = (!probes.is_empty()).then(|| ProbeStat {
            n: count(probes.begun),
            late: count(probes.late),
            lane: count(probes.lane),
            lost: count(probes.failed),
        });
        if let Some(now) = window.repair {
            let repair = now.since(self.repair_before);
            self.repair_before = now;
            stat.repair = (!repair.is_empty())
                .then(|| RepairStat { on: count(repair.turned_on), rebuilt: count(repair.rebuilt) });
        }
        let busy = ms(window.upload_busy);
        stat.held = (busy > 0 && window.upload_bytes >= 1024)
            .then(|| UploadStat { ms: busy, kib: kib(window.upload_bytes) });
        stat.up_peak_kib = Some(kib(window.peak_up)).filter(|peak| *peak > 0);
        stat.down_peak_kib = Some(kib(window.peak_down)).filter(|peak| *peak > 0);
        if stat.reason == Reason::End
            && let Some(close) = window.close
        {
            // Both always, so a reader can tell "no" from a build that does not say.
            stat.end_busy = Some(close.busy);
            stat.end_probe = Some(close.after_probe);
        }
    }
}

/// Time a path change on `link`: one ping on the main stream, which waits behind whatever the
/// tunnel still resends ([`crate::link_proof::ProofMeter::begin_move`]).
fn time_move(link: &Link) {
    if !link.proof().begin_move() {
        return;
    }
    let link = link.clone();
    tokio::spawn(async move {
        let after = match tokio::time::timeout(MOVE_MAX, link.proof_ping()).await {
            Ok(Ok(rtt)) => Some(rtt),
            // The link closed first: no sample.
            Ok(Err(_)) => None,
            Err(_) => Some(MOVE_MAX),
        };
        link.proof().moved(after);
    });
}

/// Time the main stream of a `link` that carries a transfer: one ping behind what the stream
/// already took ([`crate::link_proof::ProofMeter::begin_busy_ping`]).
fn time_busy(link: &Link) {
    if !link.proof().begin_busy_ping() {
        return;
    }
    let link = link.clone();
    tokio::spawn(async move {
        if let Ok(Ok(rtt)) = tokio::time::timeout(BUSY_PING_MAX, link.proof_ping()).await {
            link.proof().on_busy_rtt(rtt);
        }
        link.proof().busy_ping_done();
    });
}

/// Send `stat` on the current signaling socket. `false` when that socket's Worker refused stats
/// (no more go out), or there is none.
async fn send(signaling: &SignalingSource, stat: &LinkStat) -> bool {
    let Some(client) = signaling().await else { return true };
    if !client.sends_link_stats() {
        return false;
    }
    let text = stat.to_text();
    debug_assert!(text.len() <= MAX_FRAME_BYTES, "{text}");
    let _ = client.send_link_stat(text);
    true
}

/// Report `link`'s path until it closes (the phone's links: the FFI starts one per `connect`).
pub fn spawn(
    link: Link,
    transport: TransportKind,
    mut path: watch::Receiver<LinkPath>,
    timeline: Timeline,
    signaling: SignalingSource,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut reporter = Reporter::new(transport, *path.borrow_and_update(), Instant::now());
        let mut closed = link.closed_state();
        let cellular = crate::dial::wireguard::cellular_path;
        // The first stat waits for the first pong (its setup time), at most FIRST_WAIT.
        let mut rtt = link.rtt();
        let first_closed = tokio::select! {
            _ = tokio::time::timeout(FIRST_WAIT, rtt.wait_for(Option::is_some)) => false,
            _ = closed.wait_for(Option::is_some) => true,
        };
        if !first_closed {
            let stat = reporter.build(
                Reason::First,
                Instant::now(),
                &link.take_ping_stats(),
                Some(&timeline),
                None,
                cellular(),
            );
            if let Some(mut stat) = stat {
                reporter.prove(&mut stat, &link.take_proof(), app_build());
                if !send(&signaling, &stat).await {
                    return;
                }
            }
        }
        let mut busy = tokio::time::interval(BUSY_PING_EVERY);
        busy.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        // The dialer's path watch can end before the link (then the link's close ends the report).
        let mut path_open = true;
        loop {
            let periodic = tokio::time::Instant::from_std(reporter.next_periodic());
            let reason = tokio::select! {
                () = tokio::time::sleep_until(periodic) => Reason::Periodic,
                changed = path.changed(), if path_open => {
                    if changed.is_err() {
                        path_open = false;
                        continue;
                    }
                    let (before, now) = (reporter.path, *path.borrow_and_update());
                    if now != before && now != LinkPath::NoPath {
                        time_move(&link);
                    }
                    if reporter.path_changed(now, Instant::now()) {
                        Reason::Path
                    } else {
                        continue;
                    }
                }
                _ = busy.tick() => {
                    if link.carrying() {
                        time_busy(&link);
                    }
                    continue;
                }
                _ = closed.wait_for(Option::is_some) => Reason::End,
            };
            let end =
                (reason == Reason::End).then(|| link.closed_state().borrow().clone().unwrap_or_default());
            let first = reporter.last_sent.is_none();
            let stat = reporter.build(
                reason,
                Instant::now(),
                &link.take_ping_stats(),
                first.then_some(&timeline),
                end.as_deref(),
                cellular(),
            );
            let Some(mut stat) = stat else { return };
            reporter.prove(&mut stat, &link.take_proof(), app_build());
            if !send(&signaling, &stat).await || reason == Reason::End {
                return;
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pings(sent: u64, answered: u64, waiting: u64, samples: &[u32]) -> PingStats {
        PingStats { sent, answered, waiting, samples: samples.to_vec() }
    }

    #[test]
    fn rtt_summary_is_nearest_rank_and_clamped() {
        assert_eq!(RttSummary::of(&[]), None);
        assert_eq!(RttSummary::of(&[40]), Some(RttSummary { n: 1, p50: 40, p95: 40, max: 40 }));
        let samples: Vec<u32> = (1..=100).collect();
        assert_eq!(RttSummary::of(&samples), Some(RttSummary { n: 100, p50: 50, p95: 95, max: 100 }));
        assert_eq!(RttSummary::of(&[30, 10, 20]).unwrap().p50, 20);
        assert_eq!(RttSummary::of(&[u32::MAX]).unwrap().max, MAX_MS);
    }

    #[test]
    fn the_first_stat_carries_setup_and_marks_and_the_shape_matches_the_contract() {
        let up = Instant::now();
        let timeline = Timeline::starting_at(up - Duration::from_millis(500));
        timeline.mark("signaling_open");
        timeline.mark("not_a_listed_mark");
        timeline.mark("first_pong");
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Direct, up);
        let stat = reporter
            .build(
                Reason::First,
                up + Duration::from_secs(1),
                &pings(1, 1, 0, &[42]),
                Some(&timeline),
                None,
                true,
            )
            .unwrap();
        let json: serde_json::Value = serde_json::from_str(&stat.to_text()).unwrap();
        assert_eq!(json["type"], "link_stat");
        assert_eq!(json["v"], 1);
        assert_eq!(json["transport"], "wireguard");
        assert_eq!(json["path"], "direct");
        assert_eq!(json["reason"], "first");
        assert_eq!(json["rtt"], serde_json::json!({"n":1,"p50":42,"p95":42,"max":42}));
        assert_eq!(json["pings"], 1);
        assert_eq!(json["lost"], 0);
        assert_eq!(json["net"], "cellular");
        assert_eq!(json["upS"], 1);
        assert!(json["setupMs"].as_u64().unwrap() >= 500);
        let marks = json["marks"].as_object().unwrap();
        assert!(marks.contains_key("signaling_open") && marks.contains_key("first_pong"));
        assert!(!marks.contains_key("not_a_listed_mark"));
        assert!(json.get("end").is_none());
        // Later stats carry neither setup nor marks.
        let next = reporter
            .build(Reason::Periodic, up + PERIOD, &pings(5, 4, 1, &[]), Some(&timeline), None, false)
            .unwrap();
        assert_eq!((next.setup_ms, next.marks.len(), next.rtt), (None, 0, None));
        assert_eq!((next.pings, next.lost), (4, 0));
    }

    #[test]
    fn loss_counts_pings_neither_answered_nor_waiting_once() {
        let up = Instant::now();
        let mut reporter = Reporter::new(TransportKind::WebRtc, LinkPath::Turn, up);
        let a = reporter.build(Reason::First, up, &pings(4, 2, 1, &[]), None, None, false).unwrap();
        assert_eq!((a.pings, a.lost), (4, 1));
        // The waiting one was lost too; nothing counted twice.
        let b =
            reporter.build(Reason::Periodic, up + PERIOD, &pings(6, 4, 0, &[]), None, None, false).unwrap();
        assert_eq!((b.pings, b.lost), (2, 1));
        // A late pong (answered grows past what was counted) never takes loss below zero.
        let c = reporter
            .build(Reason::Periodic, up + PERIOD * 2, &pings(6, 6, 0, &[]), None, None, false)
            .unwrap();
        assert_eq!((c.pings, c.lost), (0, 0));
    }

    #[test]
    fn every_stat_is_bounded_whatever_its_numbers() {
        let up = Instant::now();
        let timeline = Timeline::starting_at(up);
        for name in MARKS {
            timeline.mark(name);
        }
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::TurnTls, up);
        for _ in 0..50 {
            reporter.path_changed(LinkPath::Direct, up);
            reporter.path_changed(LinkPath::TurnTls, up);
        }
        let huge = pings(u64::MAX, 0, 0, &vec![u32::MAX; PingStats::MAX_SAMPLES]);
        let stat = reporter
            .build(
                Reason::End,
                up + Duration::from_secs(10 * 365 * 86_400),
                &huge,
                Some(&timeline),
                Some("keepalive timed out"),
                true,
            )
            .unwrap();
        let mut stat = stat;
        let most = vec![u32::MAX; crate::link_proof::WINDOW_SAMPLES];
        // Every field is set today; the update keeps this compiling when another change adds one.
        #[allow(clippy::needless_update)]
        let window = ProofWindow {
            echo: most.clone(),
            ack: most.clone(),
            busy_rtt: most.clone(),
            moved: most,
            probes: ProbeCounts::of(u64::MAX, u64::MAX, u64::MAX, u64::MAX),
            upload_busy: Duration::from_secs(u64::MAX / 4),
            upload_bytes: u64::MAX,
            peak_up: u64::MAX,
            peak_down: u64::MAX,
            repair: Some(RepairCounts { turned_on: u64::MAX, rebuilt: u64::MAX }),
            close: Some(crate::link_proof::Close { busy: true, after_probe: true }),
            ..ProofWindow::default()
        };
        let build = AppBuild::parse(&"9".repeat(16), &"9".repeat(12), &"f".repeat(40), "TestFlight");
        reporter.prove(&mut stat, &window, build);
        let text = stat.to_text();
        assert!(text.len() <= MAX_FRAME_BYTES, "{} bytes: {text}", text.len());
        let json: serde_json::Value = serde_json::from_str(&text).unwrap();
        for key in PROOF_KEYS {
            assert!(json.get(key).is_some(), "{key} missing: {text}");
        }
        assert_eq!(json["moved"]["max"], MAX_MS);
        assert_eq!(json["held"], serde_json::json!({"ms": MAX_MS, "kib": 10 * 1024 * 1024}));
        assert_eq!(json["probes"]["n"], 100_000);
        assert_eq!(stat.marks.len(), MARKS.len());
        assert_eq!(stat.end, Some("keepalive"));
        assert!(stat.lost <= stat.pings);
        // Nothing after the end stat.
        assert!(reporter.build(Reason::Periodic, up, &huge, None, None, false).is_none());
    }

    fn window() -> ProofWindow {
        ProofWindow {
            echo: vec![12, 30, 18],
            ack: vec![9, 11],
            busy_rtt: vec![110, 98, 125],
            moved: vec![81],
            probes: ProbeCounts::of(24, 3, 2, 1),
            upload_busy: Duration::from_millis(14_800),
            upload_bytes: 32 * 1024 * 1024,
            peak_up: 2_300_000,
            peak_down: 96_000,
            repair: Some(RepairCounts { turned_on: 2, rebuilt: 40 }),
            ..ProofWindow::default()
        }
    }

    const PROOF_KEYS: &[&str] = &[
        "app",
        "sha",
        "cfg",
        "echo",
        "ack",
        "busyRtt",
        "moved",
        "probes",
        "repair",
        "held",
        "upPeakKib",
        "downPeakKib",
        "endBusy",
        "endProbe",
    ];

    #[test]
    fn a_stat_carries_what_the_link_measured_and_a_quiet_link_adds_nothing() {
        let up = Instant::now();
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Turn, up);
        let mut stat = reporter
            .build(Reason::Periodic, up + PERIOD, &pings(4, 4, 0, &[40, 41]), None, None, false)
            .unwrap();
        let build = AppBuild::parse("1.2.0", "812", "1D31410DAC948D9EB6A875C44CB4FACEE7F122A7", "TestFlight");
        reporter.prove(&mut stat, &window(), build);
        let json: serde_json::Value = serde_json::from_str(&stat.to_text()).unwrap();
        assert_eq!(json["app"], "1.2.0+812");
        assert_eq!(json["sha"], "1d31410dac94");
        assert_eq!(json["cfg"], "TestFlight");
        assert_eq!(json["echo"], serde_json::json!({"n":3,"p50":18,"p95":30,"p99":30,"max":30}));
        assert_eq!(json["ack"], serde_json::json!({"n":2,"p50":9,"p95":11,"p99":11,"max":11}));
        assert_eq!(json["busyRtt"], serde_json::json!({"n":3,"p50":110,"p95":125,"max":125}));
        assert_eq!(json["moved"], serde_json::json!({"n":1,"p50":81,"p95":81,"max":81}));
        assert_eq!(json["probes"], serde_json::json!({"n":24,"late":3,"lane":2,"lost":1}));
        assert_eq!(json["repair"], serde_json::json!({"on":2,"rebuilt":40}));
        assert_eq!(json["held"], serde_json::json!({"ms":14_800,"kib":32 * 1024}));
        assert_eq!(json["upPeakKib"], 2_246);
        assert_eq!(json["downPeakKib"], 93);
        // The ping numbers are the link's own, as before.
        assert_eq!(json["rtt"], serde_json::json!({"n":2,"p50":40,"p95":41,"max":41}));
        assert_eq!((json["pings"].as_u64(), json["lost"].as_u64()), (Some(4), Some(0)));
        assert!(json.get("endBusy").is_none() && json.get("endProbe").is_none(), "not the end stat");

        // A link that measured nothing, in an app that named no build: the frame an older phone sends.
        let mut quiet = reporter
            .build(Reason::Periodic, up + PERIOD * 2, &pings(8, 8, 0, &[]), None, None, false)
            .unwrap();
        let nothing =
            ProofWindow { probes: window().probes, repair: window().repair, ..ProofWindow::default() };
        reporter.prove(&mut quiet, &nothing, AppBuild::default());
        let json: serde_json::Value = serde_json::from_str(&quiet.to_text()).unwrap();
        for key in PROOF_KEYS {
            assert!(json.get(key).is_none(), "{key} in a stat with nothing to say: {json}");
        }
    }

    #[test]
    fn probes_and_repair_are_what_changed_since_the_last_stat() {
        let up = Instant::now();
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Direct, up);
        let quiet = PingStats::default();
        let mut first = reporter.build(Reason::First, up, &quiet, None, None, false).unwrap();
        reporter.prove(&mut first, &window(), AppBuild::default());
        assert_eq!(first.probes, Some(ProbeStat { n: 24, late: 3, lane: 2, lost: 1 }));
        assert_eq!(first.repair, Some(RepairStat { on: 2, rebuilt: 40 }));
        let later = ProofWindow {
            probes: ProbeCounts::of(30, 3, 2, 2),
            repair: Some(RepairCounts { turned_on: 2, rebuilt: 47 }),
            ..ProofWindow::default()
        };
        let mut next = reporter.build(Reason::Periodic, up + PERIOD, &quiet, None, None, false).unwrap();
        reporter.prove(&mut next, &later, AppBuild::default());
        assert_eq!(next.probes, Some(ProbeStat { n: 6, late: 0, lane: 0, lost: 1 }));
        assert_eq!(next.repair, Some(RepairStat { on: 0, rebuilt: 7 }));
        // A transport with no repair (WebRTC, a tailnet link) says nothing about it.
        let none = ProofWindow { probes: later.probes, ..ProofWindow::default() };
        let mut last = reporter.build(Reason::Periodic, up + PERIOD * 2, &quiet, None, None, false).unwrap();
        reporter.prove(&mut last, &none, AppBuild::default());
        assert_eq!((last.probes, last.repair), (None, None));
    }

    #[test]
    fn only_the_end_stat_says_what_the_link_was_doing_when_it_closed() {
        use crate::link_proof::Close;
        let up = Instant::now();
        let closing =
            ProofWindow { close: Some(Close { busy: true, after_probe: true }), ..ProofWindow::default() };
        let quiet = PingStats::default();
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Turn, up);
        let mut periodic = reporter.build(Reason::Periodic, up, &quiet, None, None, false).unwrap();
        reporter.prove(&mut periodic, &closing, AppBuild::default());
        assert_eq!((periodic.end_busy, periodic.end_probe), (None, None));
        let mut end =
            reporter.build(Reason::End, up + PERIOD, &quiet, None, Some("closed by the app"), false).unwrap();
        reporter.prove(&mut end, &closing, AppBuild::default());
        let json: serde_json::Value = serde_json::from_str(&end.to_text()).unwrap();
        assert_eq!(
            (json["end"].as_str(), json["endBusy"].as_bool(), json["endProbe"].as_bool()),
            (Some("app"), Some(true), Some(true))
        );
        // An idle link the person closed: both say no.
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Turn, up);
        let mut idle =
            reporter.build(Reason::End, up, &quiet, None, Some("closed by the app"), false).unwrap();
        let closed = ProofWindow { close: Some(Close::default()), ..ProofWindow::default() };
        reporter.prove(&mut idle, &closed, AppBuild::default());
        assert_eq!((idle.end_busy, idle.end_probe), (Some(false), Some(false)));
    }

    #[test]
    fn a_build_is_named_only_in_fixed_shapes() {
        let build = AppBuild::parse("1.2.0", "812", "1d31410dac948d9e", "Debug");
        assert_eq!(build.app.as_deref(), Some("1.2.0+812"));
        assert_eq!(build.sha.as_deref(), Some("1d31410dac94"));
        assert_eq!(build.cfg, Some("Debug"));
        // Anything free-form is left out, part by part.
        let odd = AppBuild::parse("1.2.0 (Aziz's phone)", "812", "not a commit", "Nightly");
        assert_eq!(odd, AppBuild::default());
        assert_eq!(AppBuild::parse("1.2.0", "", "", "AppStore").app, None, "a version needs its build");
        assert_eq!(AppBuild::parse("", "", "abc123", "").sha, None, "fewer than seven digits");
        assert_eq!(AppBuild::parse(&"9".repeat(17), "1", "", "").app, None);
        assert_eq!(AppBuild::parse("1.0", "1", "", "").app.as_deref(), Some("1.0+1"));
    }

    /// The task itself, on a link pair with no signaling socket (a stat is then built and
    /// dropped): a change to a working path is timed with a ping of its own, a change to no
    /// path is not, and a link that carries a transfer is pinged while it does. None of those
    /// pings is one of the link's own.
    #[tokio::test(start_paused = true)]
    async fn the_task_times_a_path_change_and_a_busy_stream_without_counting_its_pings() {
        use crate::link::{ChannelEvent, LinkConfig, Role};
        let (a, b) = tokio::io::duplex(1024 * 1024);
        let config = LinkConfig { keepalive: None, ..LinkConfig::default() };
        let phone = Link::new(a, Role::Phone, config.clone(), None);
        let mac = Link::new(b, Role::Mac, config, None);
        let (path_tx, path_rx) = watch::channel(LinkPath::Direct);
        let no_socket: SignalingSource = std::sync::Arc::new(|| Box::pin(async { None }));
        let task = spawn(
            phone.clone(),
            TransportKind::WireGuard,
            path_rx,
            Timeline::starting_at(Instant::now()),
            no_socket,
        );
        let read = |link: &Link| {
            link.report(
                TransportKind::WireGuard,
                LinkPath::Direct,
                None,
                crate::link_report::CandidatePair::default(),
            )
            .proof
        };
        // Past the first stat's wait for a pong nobody sends.
        tokio::time::sleep(FIRST_WAIT + Duration::from_secs(1)).await;
        assert_eq!(read(&phone).moved.samples, 0);
        path_tx.send(LinkPath::NoPath).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(read(&phone).moved.samples, 0, "no path is nothing to time");
        path_tx.send(LinkPath::Turn).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(read(&phone).moved.samples, 1);
        assert_eq!(read(&phone).busy_rtt.samples, 0, "an idle link is not pinged");

        // 3 MB to the Mac in a few seconds: the task's 2 s tick finds the link carrying.
        let sink = tokio::spawn(async move {
            let mut incoming = mac.accept().await.expect("incoming");
            while let Some(ChannelEvent::Data(_)) = incoming.channel.recv().await {}
            mac
        });
        let channel = phone.open("sink", serde_json::json!({})).await.unwrap();
        for _ in 0..48 {
            channel.send(bytes::Bytes::from(vec![1u8; 64 * 1024])).await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert!(read(&phone).busy_rtt.samples >= 1, "{:?}", read(&phone).busy_rtt);
        let own = phone.take_ping_stats();
        assert_eq!((own.sent, own.answered, own.samples.len()), (0, 0, 0), "none of them is the link's own");
        phone.close("closed by the app");
        tokio::time::timeout(Duration::from_secs(5), task)
            .await
            .expect("the task ends with the link")
            .unwrap();
        sink.abort();
    }

    #[test]
    fn cadence_one_per_period_and_path_changes_at_most_one_per_gap() {
        let up = Instant::now();
        let mut reporter = Reporter::new(TransportKind::WireGuard, LinkPath::Direct, up);
        assert_eq!(reporter.next_periodic(), up + PERIOD);
        // Before the first stat a change is only counted.
        assert!(!reporter.path_changed(LinkPath::Turn, up + Duration::from_secs(1)));
        let first = up + Duration::from_secs(2);
        reporter.build(Reason::First, first, &PingStats::default(), None, None, false).unwrap();
        assert_eq!(reporter.next_periodic(), first + PERIOD);
        // The same path is no change; a change inside the gap is counted, not sent.
        assert!(!reporter.path_changed(LinkPath::Turn, first + Duration::from_secs(20)));
        assert!(!reporter.path_changed(LinkPath::Direct, first + PATH_GAP - Duration::from_millis(1)));
        assert!(reporter.path_changed(LinkPath::Turn, first + PATH_GAP));
        let stat =
            reporter.build(Reason::Path, first + PATH_GAP, &PingStats::default(), None, None, false).unwrap();
        assert_eq!((stat.path, stat.switches), ("turn", 3));
        assert_eq!(reporter.next_periodic(), first + PATH_GAP + PERIOD);
    }

    #[test]
    fn end_reasons_are_fixed_words() {
        assert_eq!(end_kind("closed by the app"), "app");
        assert_eq!(end_kind("keepalive timed out"), "keepalive");
        assert_eq!(end_kind("transport closed"), "transport");
        assert_eq!(end_kind("something 10.0.0.1 said"), "other");
    }
}
