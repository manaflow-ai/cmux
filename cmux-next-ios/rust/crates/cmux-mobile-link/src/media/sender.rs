//! The Mac's half of the media core: frames in, RTP out, RTCP back.
//! Pure and clocked by the caller ([`SenderCore`]); [`run`] drives it on a
//! carrier.
//!
//! webrtc-rs's interceptors answer NACKs (the responder keeps the history)
//! and write sender reports. What it has no part for is bandwidth
//! estimation: this core stamps the transport-wide sequence number itself
//! (so it knows each packet's send time), reads the receiver's TWCC
//! feedback, and feeds the delay-based controller `cmux.rd/1` already uses
//! (`cmux-rd-core`). Its target and in-flight window drive the Mac's
//! encoder and frame skipping.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;

use bytes::Bytes;
use cmux_rd_core::cc::{CcConfig, CongestionController, PathKind};
use cmux_rd_core::loss::LossMeter;
use cmux_rd_proto::Arrival;
use tokio::sync::{broadcast, mpsc, watch};
use webrtc::rtcp::payload_feedbacks::full_intra_request::FullIntraRequest;
use webrtc::rtcp::payload_feedbacks::picture_loss_indication::PictureLossIndication;
use webrtc::rtcp::transport_feedbacks::transport_layer_cc::TransportLayerCc;
use webrtc::rtcp::transport_feedbacks::transport_layer_nack::TransportLayerNack;
use webrtc::rtp::header::Header;
use webrtc::rtp::packet::Packet;

use super::{
    KeyframeStats, MediaCarrier, OutgoingFrame, RTP_PAYLOAD_MTU, RtcpPackets, SenderState, h264, twcc,
};

/// Shortest time between two keyframe requests passed to the source.
pub const MIN_KEYFRAME_INTERVAL_US: u64 = 250_000;
/// A sent packet no feedback mentioned after this long no longer counts as
/// in flight.
const IN_FLIGHT_EXPIRY_US: u64 = 1_000_000;
/// The controller gets at most one sample per this long, as from rd's
/// viewer (`cmux-rd-ffi` `FEEDBACK_INTERVAL_US`): its constants (a 15 % cut
/// per overusing sample) assume that cadence, and TWCC comes every 25 ms.
const CC_INTERVAL_US: u64 = 50_000;
/// After the controller lowers the target, it hears nothing new until the
/// path could show the effect (the feedback delay plus this, within
/// [`CC_HOLD_MIN_US`, `CC_HOLD_MAX_US`]). Without it a queue that is still
/// draining reads as more overuse every 50 ms, and NACK resends plus
/// keyframe requests during the episode cut the target to the floor (one
/// decrease per round trip, as GCC does).
const CC_HOLD_MARGIN_US: u64 = 50_000;
const CC_HOLD_MIN_US: u64 = 100_000;
const CC_HOLD_MAX_US: u64 = 400_000;
/// The lane's byte budget: what it puts on the carrier follows the
/// controller's target, keyframes included. Credit fills at the target and
/// banks at most this much time of it (at least [`BUDGET_FLOOR_BYTES`]), so a
/// source that sent nothing for a while cannot dump seconds of video at once.
const BUDGET_BANK_US: u64 = 250_000;
const BUDGET_FLOOR_BYTES: f64 = 16.0 * 1024.0;
/// A frame that would leave the lane this much time of the target in debt is
/// refused (the next frame it takes is a keyframe). The source is told to skip
/// frames long before (`congested`); this bounds a source that does not.
///
/// A keyframe is taken whenever the lane is not in debt, whatever it costs,
/// and at a low target it alone costs more than this (190 KB at 1 Mbit/s).
/// The frames behind it are judged by what they add: refused for the
/// keyframe's debt, the stream could only start again at another keyframe,
/// which costs the same (pair check M4 on B8, run 6: 50 s of keyframes only,
/// one every 1.5 s, nothing lost).
const BUDGET_MAX_DEBT_US: u64 = 1_000_000;
/// How long the source may be kept from its next frame by a held ack while
/// the lane says `congested` (hostd's `TrackBridge`). The rd host answers a
/// frame that stays unacked for a second with a keyframe (its tail probe:
/// three resends 250 ms apart, then an IDR), the largest frame there is, on
/// a lane that is still paying for the last one; under a second the hold is
/// what it is meant to be, the page's damage coalescing at the source.
pub const ACK_HOLD_MAX_US: u64 = 800_000;
/// A keyframe asked for again before the last one could arrive and be decoded
/// is another keyframe on a path that is already behind: two feedback delays
/// between requests passed to the source, at most this long.
const KEYFRAME_INTERVAL_MAX_US: u64 = 2_000_000;
/// The delivery cap. The controller reads delay first and was built for
/// paths that lose little; on the phone's link it held 5 to 10 Mbit/s for
/// 10 to 25 s while 60 to 80 % of the packets were dropped (verify/M2).
/// Whatever it thinks, a lane that loses a fifth of what it sends for a
/// second is sending more than the path delivers: the lane then sends at
/// most [`CAP_SHARE`] of what the feedback says arrived. The cap goes when
/// the controller's own target is at or under it. Otherwise it is raised by
/// [`CAP_PROBE`] after [`CAP_CLEAR_US`] with next to no loss, so a cap taken
/// in a loss burst that was not the stream's doing (a radio glitch) does not
/// stay. [`CAP_CLEAR_US`] is long enough for the path to answer a raise: one
/// that makes the path's delay grow by [`CAP_PROBE_DELAY_US`] (a queue is
/// filling) is taken back, and each raise the path answers that way, or with
/// loss, doubles the wait, up to [`CAP_CLEAR_MAX_US`]: a slow link is probed
/// rarely and gently.
///
/// The delay that says "a queue is filling" is the least one a feedback
/// showed in the last two windows, not the smoothed newest one. A frame as
/// large as a keyframe takes the link half a second to carry at 1.5 Mbit/s:
/// its last packets wait behind its first, and the smoothed delay reads that
/// wait at the end of every burst. A capped lane that sent only such frames
/// (pair check M4, rep 3: one every 2 s at a cap of 371 kbit/s) read 700 ms
/// against a base of 514 ms learned while frames still flowed, called it a
/// queue in every window and never probed, with two thirds of the link free.
/// A burst's first packets wait behind nothing of the lane's own; a queue
/// that stands makes every packet wait, the first ones too.
///
/// The controller needs the same delay for its outage rule (silence longer
/// than four round trips is a path that went away): see
/// [`CongestionController::on_path_rtt`].
const CAP_WINDOW_US: u64 = 500_000;
/// A frame's packets leave at this many times the target, after a first
/// [`PACE_BURST_PACKETS`] at once. Handed to the carrier in one go, a frame
/// of 190 KB (what the page's encoder makes of a full-page change, pair
/// check M4 on B7) is 160 packets in the same millisecond: a link whose
/// queue holds 100 drops the rest, the resend budget cannot repair a third
/// of a frame, the phone asks for a keyframe, and that one is cut short the
/// same way. The lane sat at its floor for two minutes with a fifth of its
/// packets dropped on a link it used a third of. The byte budget already
/// holds the lane to its target over a second; this holds it within one
/// frame. Small frames (all there is on a path that keeps up) fit the burst
/// and go at once.
const PACE_FACTOR: f64 = 1.5;
const PACE_BURST_PACKETS: usize = 32;
const CAP_WINDOW_PACKETS: u64 = 8;
const CAP_WINDOW_SAMPLES: u32 = 4;
const CAP_PROBE_DELAY_US: u64 = 150_000;
const CAP_LOSS: f64 = 0.20;
const CAP_STRIKES: u8 = 2;
const CAP_SHARE: f64 = 0.85;
const CAP_CLEAR_LOSS: f64 = 0.05;
const CAP_CLEAR_US: u64 = 2_000_000;
const CAP_CLEAR_MAX_US: u64 = 16_000_000;
const CAP_PROBE: f64 = 1.25;
/// The proven ceiling. The controller reads queues: a page that uses less
/// than the path carries builds none, so on a 1.5 Mbit/s link the controller
/// forgot the capacity it had measured and probed on to its bound for a quiet
/// screen, twice what arrives plus 2 Mbit/s (pair check M4 on B8: 4.1 to 4.9
/// Mbit/s, not congested, with 1.0 to 1.3 Mbit/s arriving), and the page's
/// next large frame went out at three times the link. Once a path has shown
/// that it is slow (the controller cut the target, the delivery cap came
/// down, or the path got longer), the lane's target is at most [`PROVEN_HEADROOM`] times what the path
/// has been shown to carry: the most that arrived in one window of the last
/// [`PROVEN_WINDOW_US`], or the capacity the controller last measured at a
/// queue, whichever is more, and never under the start rate. A stream that
/// fills the headroom on a path that carries it raises the ceiling window by
/// window; a path that never showed a limit (a LAN) has no ceiling.
///
/// A path whose delay grew by [`PATH_LONGER_US`] and stayed there (the least
/// delay of two delivery windows, so not one large frame's own wait) is not
/// the path the target was raised on: the phone left its Wi-Fi, or a shaper
/// came on. A page lighter than the new link builds no queue on it, so the
/// controller never cuts and no cap comes down, and the target earned on the
/// short path (4.9 Mbit/s) stood on a 1.5 Mbit/s link for good. The longer
/// path counts as slow from then, and only what arrived on it as proven.
const PROVEN_HEADROOM: f64 = 1.2;
const PROVEN_WINDOW_US: u64 = 10_000_000;
const PATH_LONGER_US: u64 = 150_000;

#[derive(Debug, Clone, Copy)]
pub struct SenderConfig {
    pub cc: CcConfig,
    pub ssrc: u32,
    pub payload_type: u8,
    /// The smallest in-flight window, so one keyframe can always go out.
    pub window_floor_bytes: u64,
}

impl Default for SenderConfig {
    fn default() -> Self {
        Self {
            // WireGuard may be a metered or shaped route. Start below the
            // smallest useful path estimate so the first burst cannot fill a
            // bottleneck queue before TWCC supplies a measurement.
            cc: CcConfig {
                min_bps: 250_000,
                max_bps: 20_000_000,
                start_bps: 1_000_000,
                relay_max_bps: 20_000_000,
                ..CcConfig::default()
            },
            ssrc: 0x636e_7876, // "cnxv"; the WebRTC carrier sets its own.
            payload_type: super::DEFAULT_PAYLOAD_TYPE,
            window_floor_bytes: 96 * 1024,
        }
    }
}

/// What one RTCP compound asks of the sender.
#[derive(Debug, Default)]
pub struct RtcpOutcome {
    /// The receiver asked for a keyframe (PLI or FIR), rate limited.
    pub keyframe: bool,
}

/// Something the source should act on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SenderEvent {
    Keyframe,
}

#[derive(Debug, Clone, Copy)]
struct Sent {
    bytes: u64,
    at_us: u64,
}

#[derive(Debug)]
pub struct SenderCore {
    config: SenderConfig,
    ext_id: u8,
    payload_mtu: usize,
    packetizer: h264::Packetizer,
    seq: u16,
    twcc_seq: u16,
    sent: HashMap<u16, Sent>,
    sent_order: VecDeque<u16>,
    in_flight: u64,
    cc: CongestionController,
    loss_meter: LossMeter,
    loss: f64,
    /// TWCC arrivals not yet given to the controller. Loss is sampled by
    /// the shared packet-weighted meter, independently of TWCC batch size.
    cc_pending: Vec<Arrival>,
    last_cc_us: Option<u64>,
    cc_hold_until_us: u64,
    feedback_delay_us: u64,
    last_keyframe_us: Option<u64>,
    keyframe_requests: u64,
    packets_sent: u64,
    nacks_received: u64,
    /// When the oldest packet sent since the last TWCC feedback went out
    /// (None: every packet so far was followed by feedback).
    unanswered_since_us: Option<u64>,
    /// The newest time this core was told (`frame`, `on_rtcp`, `expire`).
    now_us: u64,
    /// `seq - twcc_seq` of the packets sent (both count packets), to find the
    /// transport sequence of a NACKed RTP sequence number.
    seq_offset: u16,
    /// Bytes the lane may still send (negative: in debt), as of `credit_at_us`.
    credit: f64,
    credit_at_us: u64,
    /// A frame was refused: only a keyframe goes next.
    awaiting_keyframe: bool,
    /// A keyframe to ask the source for once the budget and the interval allow.
    keyframe_wanted: bool,
    frames_refused: u64,
    /// The delivery cap on the target, while one holds.
    cap_bps: Option<u64>,
    /// The cap's current window: when it began, packets the feedback
    /// reported as arrived, the loss meter's settled samples, and the
    /// windows in a row that lost [`CAP_LOSS`] or more.
    cap_window_us: Option<u64>,
    cap_arrived: u64,
    cap_loss_sum: f64,
    cap_loss_samples: u32,
    cap_strikes: u8,
    /// Since when the capped lane has lost next to nothing, how long that
    /// must last before the cap is raised, the cap before the last raise
    /// (until the path answered it) and the least path delay seen under the
    /// cap.
    cap_clear_since_us: Option<u64>,
    cap_clear_need_us: u64,
    cap_raised_from: Option<u64>,
    cap_base_delay_us: Option<u64>,
    /// The least delay a feedback showed in the cap's current window and in
    /// the one before it.
    cap_delay_us: Option<u64>,
    cap_delay_before_us: Option<u64>,
    /// The mean size of a sent packet (the feedback names packets, not bytes).
    packet_bytes: f64,
    /// Packets of accepted frames that have not left yet (see
    /// [`PACE_FACTOR`]), their bytes, and the bytes that may leave now
    /// (negative: the last packet took more than there was), as of
    /// `pace_at_us`.
    paced: VecDeque<(Packet, bool)>,
    paced_bytes: u64,
    pace_tokens: f64,
    pace_at_us: u64,
    /// What the last keyframe left the lane in debt, until that is paid.
    keyframe_debt: f64,
    /// Keyframe counters for the source's log, and the transport sequence
    /// numbers of the newest keyframe's packets no feedback reported yet.
    keyframes: KeyframeStats,
    keyframe_unreported: HashSet<u16>,
    /// The path showed that it is slow (see [`PROVEN_HEADROOM`]); what
    /// arrived per delivery window, newest last; and the capacity the
    /// controller last measured.
    slow_path: bool,
    proven: VecDeque<(u64, u64)>,
    measured_capacity_bps: u64,
    /// The least path delay a delivery window showed on this path.
    path_least_delay_us: Option<u64>,
}

impl SenderCore {
    pub fn new(config: SenderConfig, twcc_ext_id: u8) -> Self {
        Self {
            config,
            ext_id: twcc_ext_id,
            payload_mtu: RTP_PAYLOAD_MTU,
            packetizer: h264::Packetizer::default(),
            seq: rand_u16(),
            twcc_seq: 0,
            sent: HashMap::new(),
            sent_order: VecDeque::new(),
            in_flight: 0,
            cc: CongestionController::new(config.cc, PathKind::DirectWan),
            loss_meter: LossMeter::default(),
            loss: 0.0,
            cc_pending: Vec::new(),
            last_cc_us: None,
            cc_hold_until_us: 0,
            feedback_delay_us: 0,
            last_keyframe_us: None,
            keyframe_requests: 0,
            packets_sent: 0,
            nacks_received: 0,
            unanswered_since_us: None,
            now_us: 0,
            seq_offset: 0,
            // The first keyframe is free, as the window's floor promises.
            credit: config.window_floor_bytes as f64,
            credit_at_us: 0,
            awaiting_keyframe: false,
            keyframe_wanted: false,
            frames_refused: 0,
            cap_bps: None,
            cap_window_us: None,
            cap_arrived: 0,
            cap_loss_sum: 0.0,
            cap_loss_samples: 0,
            cap_strikes: 0,
            cap_clear_since_us: None,
            cap_clear_need_us: CAP_CLEAR_US,
            cap_raised_from: None,
            cap_base_delay_us: None,
            cap_delay_us: None,
            cap_delay_before_us: None,
            packet_bytes: 0.0,
            paced: VecDeque::new(),
            paced_bytes: 0,
            pace_tokens: (PACE_BURST_PACKETS * RTP_PAYLOAD_MTU) as f64,
            pace_at_us: 0,
            keyframe_debt: 0.0,
            keyframes: KeyframeStats::default(),
            keyframe_unreported: HashSet::new(),
            slow_path: false,
            proven: VecDeque::new(),
            measured_capacity_bps: 0,
            path_least_delay_us: None,
        }
    }

    /// What the lane sends at: the controller's target, under the delivery
    /// cap while one holds and under the proven ceiling on a slow path.
    fn target_bps(&self) -> u64 {
        let target = self.cap_bps.map_or(self.cc.target_bps(), |cap| cap.min(self.cc.target_bps()));
        self.proven_ceiling_bps().map_or(target, |ceiling| ceiling.min(target))
    }

    /// See [`PROVEN_HEADROOM`].
    fn proven_ceiling_bps(&self) -> Option<u64> {
        if !self.slow_path {
            return None;
        }
        let arrived = self.proven.iter().map(|&(_, bps)| bps).max()?;
        let proven = arrived.max(self.measured_capacity_bps);
        Some(((PROVEN_HEADROOM * proven as f64) as u64).max(self.config.cc.start_bps))
    }

    /// One delivery window's rate, for the proven ceiling.
    fn on_proven(&mut self, delivered_bps: f64, now_us: u64) {
        self.proven.push_back((now_us, delivered_bps as u64));
        while self.proven.len() > 1
            && self.proven.front().is_some_and(|&(at, _)| now_us.saturating_sub(at) > PROVEN_WINDOW_US)
        {
            self.proven.pop_front();
        }
        if let Some(capacity) = self.cc.capacity_bps() {
            self.measured_capacity_bps = capacity;
        }
    }

    /// One delivery window's path delay (see [`PATH_LONGER_US`]).
    fn on_path_delay(&mut self, delay_us: u64) {
        let least = self.path_least_delay_us.map_or(delay_us, |least| least.min(delay_us));
        self.path_least_delay_us = Some(least);
        if self.slow_path || delay_us <= least + PATH_LONGER_US {
            return;
        }
        self.slow_path = true;
        // What arrived on the short path says nothing of this one: the window
        // that just ended is the first that counts.
        let newest = self.proven.pop_back();
        self.proven.clear();
        self.proven.extend(newest);
    }

    fn drop_cap(&mut self) {
        self.cap_bps = None;
        self.cap_window_us = None;
        self.cap_arrived = 0;
        self.cap_loss_sum = 0.0;
        self.cap_loss_samples = 0;
        self.cap_strikes = 0;
        self.cap_clear_since_us = None;
        self.cap_clear_need_us = CAP_CLEAR_US;
        self.cap_raised_from = None;
        self.forget_cap_delay();
    }

    /// The delays seen so far are a queue's (a full one, or one that drains
    /// from here), not the path's.
    fn forget_cap_delay(&mut self) {
        self.cap_base_delay_us = None;
        self.cap_delay_us = None;
        self.cap_delay_before_us = None;
    }

    /// One feedback, for the delivery cap (see [`CAP_LOSS`]): the packets it
    /// reports as arrived and, when the loss meter settled some, the share of
    /// those lost on the path. (A feedback's own "not received" marks are no
    /// measure: one that reports a late copy lists every packet since as not
    /// received, although earlier feedback reported them.) `delay_us`: how
    /// long ago the newest packet it reports as arrived was sent.
    fn on_delivery(&mut self, arrived: u64, settled_loss: Option<f64>, delay_us: Option<u64>, now_us: u64) {
        let started = *self.cap_window_us.get_or_insert(now_us);
        self.cap_arrived += arrived;
        if let Some(delay) = delay_us {
            self.cap_delay_us = Some(self.cap_delay_us.map_or(delay, |least| least.min(delay)));
        }
        if let Some(loss) = settled_loss {
            self.cap_loss_sum += loss;
            self.cap_loss_samples += 1;
        }
        let elapsed = now_us.saturating_sub(started);
        if elapsed < CAP_WINDOW_US
            || self.cap_arrived < CAP_WINDOW_PACKETS
            || self.cap_loss_samples < CAP_WINDOW_SAMPLES
        {
            return;
        }
        let loss = self.cap_loss_sum / f64::from(self.cap_loss_samples);
        let delivered_bps = self.cap_arrived as f64 * self.packet_bytes * 8e6 / elapsed as f64;
        self.on_proven(delivered_bps, now_us);
        self.cap_window_us = Some(now_us);
        self.cap_arrived = 0;
        self.cap_loss_sum = 0.0;
        self.cap_loss_samples = 0;
        // The path's delay now: what the packets that waited least waited.
        let window_delay_us = self.cap_delay_us.take();
        let path_delay_us = match (window_delay_us, self.cap_delay_before_us) {
            (Some(now), Some(before)) => now.min(before),
            (now, before) => now.or(before).unwrap_or(self.feedback_delay_us),
        };
        self.cap_delay_before_us = window_delay_us;
        // The controller's outage rule (silence longer than four round trips)
        // needs the path's round trip as it is now: the lane's path gets longer
        // with no path change (the phone's link, a shaper), and one large frame
        // a second on a 300 ms path judged by the fast path's 5 ms is an outage
        // at every frame, which freezes the controller's target for good.
        if window_delay_us.is_some() {
            self.cc.on_path_rtt(path_delay_us);
            self.on_path_delay(path_delay_us);
        }
        self.cap_strikes = if loss >= CAP_LOSS { self.cap_strikes.saturating_add(1) } else { 0 };
        if self.cap_strikes >= CAP_STRIKES {
            let cap = ((CAP_SHARE * delivered_bps) as u64).max(self.config.cc.min_bps);
            if self.cap_bps != Some(cap) {
                tracing::debug!(cap_kbps = cap / 1000, loss, "media lane: delivery cap");
            }
            if self.cap_raised_from.take().is_some() {
                // The raise was too much for this path: wait longer before the next.
                self.cap_clear_need_us = (2 * self.cap_clear_need_us).min(CAP_CLEAR_MAX_US);
            }
            self.cap_bps = Some(cap);
            self.slow_path = true;
            self.cap_clear_since_us = None;
            // A full queue's delay is not the path's.
            self.forget_cap_delay();
            return;
        }
        let Some(cap) = self.cap_bps else { return };
        // The path's delay with no queue of ours: the least seen under the cap.
        let base_delay_us = self.cap_base_delay_us.map_or(path_delay_us, |d| d.min(path_delay_us));
        self.cap_base_delay_us = Some(base_delay_us);
        let queueing = path_delay_us > base_delay_us + CAP_PROBE_DELAY_US;
        if queueing && let Some(before) = self.cap_raised_from.take() {
            // The raise is filling a queue: take it back before the path drops
            // anything, to under what arrives (resends ride on top of the cap).
            let delivered = ((CAP_SHARE * delivered_bps) as u64).max(self.config.cc.min_bps);
            self.cap_bps = Some(before.min(delivered));
            self.cap_clear_need_us = (2 * self.cap_clear_need_us).min(CAP_CLEAR_MAX_US);
            self.cap_clear_since_us = None;
            // The queue drains from here; a path that got longer is the new base.
            self.forget_cap_delay();
        } else if self.cc.target_bps() <= cap {
            // The controller is at or under what the path delivers: it leads again.
            self.drop_cap();
        } else if loss < CAP_CLEAR_LOSS && !queueing {
            let since = *self.cap_clear_since_us.get_or_insert(now_us);
            if now_us.saturating_sub(since) >= self.cap_clear_need_us {
                self.cap_raised_from = Some(cap);
                self.cap_bps = Some((cap as f64 * CAP_PROBE) as u64);
                self.cap_clear_since_us = Some(now_us);
            }
        } else {
            self.cap_clear_since_us = None;
        }
    }

    /// Packetize at most `bytes` of payload per RTP packet (the carrier's
    /// limit, so packets never fragment).
    pub fn set_payload_mtu(&mut self, bytes: usize) {
        self.payload_mtu = bytes.max(200);
    }

    /// The path changed under the lane (a WireGuard roam): packets in flight
    /// on the old path will not be reported, so they no longer hold the
    /// window. Returns whether to ask the source for a keyframe now (rate
    /// limited with the receiver's PLIs).
    pub fn on_path_change(&mut self, now_us: u64) -> bool {
        self.sent.clear();
        self.sent_order.clear();
        self.in_flight = 0;
        // A new path has its own delay: drop the controller's baseline.
        self.cc_pending.clear();
        self.loss_meter.reset_congestion_window();
        self.loss = 0.0;
        self.cc_hold_until_us = 0;
        self.cc.on_path_changed(PathKind::DirectWan);
        self.drop_cap();
        // What the old path carried says nothing of the new one.
        self.slow_path = false;
        self.proven.clear();
        self.measured_capacity_bps = 0;
        self.path_least_delay_us = None;
        // What the old path was owed is not the new path's debt.
        self.keyframe_debt = 0.0;
        self.credit = self.config.window_floor_bytes as f64;
        self.credit_at_us = now_us;
        // The phone asks too; whichever is first wins the interval.
        self.keyframe_wanted |= self.keyframe_interval_passed(now_us);
        self.take_keyframe(now_us)
    }

    /// The shortest time between two keyframe requests passed to the source.
    fn keyframe_interval_us(&self) -> u64 {
        (2 * self.feedback_delay_us).clamp(MIN_KEYFRAME_INTERVAL_US, KEYFRAME_INTERVAL_MAX_US)
    }

    fn keyframe_interval_passed(&self, now_us: u64) -> bool {
        self.last_keyframe_us.is_none_or(|t| now_us.saturating_sub(t) >= self.keyframe_interval_us())
    }

    /// Whether to ask the source for a keyframe now: one is wanted (the
    /// receiver asked, the path changed or a frame was refused), the lane is
    /// not in debt (a keyframe is the largest frame there is) and the last
    /// request is an interval old. Call it whenever time passed.
    pub fn take_keyframe(&mut self, now_us: u64) -> bool {
        if !self.keyframe_wanted {
            return false;
        }
        self.refill(now_us);
        if self.credit < 0.0 || !self.keyframe_interval_passed(now_us) {
            return false;
        }
        self.last_keyframe_us = Some(now_us);
        self.keyframes.asked += 1;
        // While frames are refused the request repeats until a keyframe goes.
        self.keyframe_wanted = self.awaiting_keyframe;
        true
    }

    /// Credit for the time since the last refill, at the target.
    fn refill(&mut self, now_us: u64) {
        let elapsed = now_us.saturating_sub(self.credit_at_us);
        self.credit_at_us = self.credit_at_us.max(now_us);
        let target = self.target_bps() as f64;
        let bank = (target * BUDGET_BANK_US as f64 / 8e6).max(BUDGET_FLOOR_BYTES);
        // Credit above the bank (the start's) is spent, not refilled.
        let earned = target * elapsed as f64 / 8e6;
        if self.credit < bank {
            self.credit = (self.credit + earned).min(bank);
        }
        // The keyframe's debt is paid first: what is left of the debt is what
        // the frames behind it added.
        self.keyframe_debt = if self.credit >= 0.0 { 0.0 } else { (self.keyframe_debt - earned).max(0.0) };
    }

    /// The RTP packets of one frame, stamped and recorded as sent at `now_us`.
    ///
    /// Empty when the lane refused the frame: it would leave the lane more
    /// than [`BUDGET_MAX_DEBT_US`] of its target in debt on top of what the
    /// last keyframe left, it is a keyframe while the lane is in debt, or an
    /// earlier frame was refused and this one is not the keyframe that starts
    /// the stream again. The lane asks the source for that keyframe itself
    /// ([`Self::take_keyframe`]).
    pub fn frame(&mut self, frame: &OutgoingFrame, now_us: u64) -> Vec<Packet> {
        self.refill(now_us);
        let keyframe = h264::is_keyframe(&frame.access_unit);
        let max_debt = self.target_bps() as f64 * BUDGET_MAX_DEBT_US as f64 / 8e6;
        let after = self.credit - frame.access_unit.len() as f64;
        let refused = if keyframe {
            self.credit < 0.0
        } else {
            self.awaiting_keyframe || after < -(max_debt + self.keyframe_debt)
        };
        if refused {
            self.awaiting_keyframe = true;
            self.keyframe_wanted = true;
            self.frames_refused += 1;
            self.keyframes.refused += u64::from(keyframe);
            return Vec::new();
        }
        if keyframe {
            self.awaiting_keyframe = false;
            self.keyframe_wanted = false;
            // The one before it never arrived whole, as far as feedback said.
            self.keyframes.incomplete += u64::from(!self.keyframe_unreported.is_empty());
            self.keyframe_unreported.clear();
            // Its packets that have not left yet are no longer this keyframe's.
            for (_, of_keyframe) in &mut self.paced {
                *of_keyframe = false;
            }
            self.keyframes.sent += 1;
            self.keyframes.last_bytes = frame.access_unit.len() as u64;
            self.keyframes.max_bytes = self.keyframes.max_bytes.max(self.keyframes.last_bytes);
        }
        let timestamp = super::rtp_timestamp(frame.capture_us);
        let payloads = self.packetizer.payloads(&frame.access_unit, self.payload_mtu);
        let last = payloads.len().saturating_sub(1);
        for (i, payload) in payloads.into_iter().enumerate() {
            let packet = Packet {
                header: Header {
                    version: 2,
                    marker: i == last,
                    payload_type: self.config.payload_type,
                    sequence_number: self.seq,
                    timestamp,
                    ssrc: self.config.ssrc,
                    ..Header::default()
                },
                payload,
            };
            self.seq = self.seq.wrapping_add(1);
            // The budget is charged for the whole frame now: the next frame
            // is judged against it while this one's packets still leave.
            let bytes = wire_bytes(&packet);
            self.credit -= bytes as f64;
            self.paced_bytes += bytes;
            self.paced.push_back((packet, keyframe));
        }
        if keyframe {
            self.keyframe_debt = (-self.credit).max(0.0);
        }
        self.take_due(now_us)
    }

    /// How fast a frame's packets leave, and how many bytes may go at once.
    fn pace(&self) -> (f64, f64) {
        (PACE_FACTOR * self.target_bps() as f64, (PACE_BURST_PACKETS * self.payload_mtu) as f64)
    }

    /// The packets that may leave now, stamped and recorded as sent at
    /// `now_us`. Call it at [`Self::next_send_us`].
    pub fn take_due(&mut self, now_us: u64) -> Vec<Packet> {
        let (pace_bps, burst) = self.pace();
        let elapsed = now_us.saturating_sub(self.pace_at_us);
        self.pace_at_us = self.pace_at_us.max(now_us);
        self.pace_tokens = (self.pace_tokens + pace_bps * elapsed as f64 / 8e6).min(burst);
        let mut due = Vec::new();
        while self.pace_tokens >= 0.0
            && let Some((mut packet, of_keyframe)) = self.paced.pop_front()
        {
            let bytes = wire_bytes(&packet);
            self.pace_tokens -= bytes as f64;
            self.paced_bytes = self.paced_bytes.saturating_sub(bytes);
            self.seq_offset = packet.header.sequence_number.wrapping_sub(self.twcc_seq);
            if of_keyframe {
                self.keyframe_unreported.insert(self.twcc_seq);
            }
            self.record(&mut packet, now_us);
            self.packets_sent += 1;
            due.push(packet);
        }
        due
    }

    /// When the next waiting packet may leave (`None`: none waits).
    pub fn next_send_us(&self) -> Option<u64> {
        self.paced.front()?;
        let (pace_bps, _) = self.pace();
        let wait_us = (-self.pace_tokens).max(0.0) * 8e6 / pace_bps.max(1.0);
        Some(self.pace_at_us + wait_us.ceil() as u64)
    }

    /// Gives `packet` the next transport-wide sequence number, records it as
    /// sent and charges the budget for it.
    #[cfg(test)]
    fn stamp(&mut self, packet: &mut Packet, now_us: u64) {
        self.credit -= wire_bytes(packet) as f64;
        self.record(packet, now_us);
    }

    /// Gives `packet` the next transport-wide sequence number and records it
    /// as sent at `now_us`.
    fn record(&mut self, packet: &mut Packet, now_us: u64) {
        let seq = self.twcc_seq;
        self.twcc_seq = self.twcc_seq.wrapping_add(1);
        let _ = packet.header.set_extension(self.ext_id, Bytes::copy_from_slice(&seq.to_be_bytes()));
        let bytes = wire_bytes(packet);
        self.cc.on_sent_bytes(seq, now_us, bytes as usize);
        self.loss_meter.on_sent(seq);
        if let Some(old) = self.sent.insert(seq, Sent { bytes, at_us: now_us }) {
            self.in_flight = self.in_flight.saturating_sub(old.bytes);
        }
        self.sent_order.push_back(seq);
        self.in_flight += bytes;
        self.packet_bytes = if self.packet_bytes == 0.0 {
            bytes as f64
        } else {
            0.98 * self.packet_bytes + 0.02 * bytes as f64
        };
        self.unanswered_since_us.get_or_insert(now_us);
        self.expire(now_us);
    }

    pub(crate) fn expire(&mut self, now_us: u64) {
        self.now_us = self.now_us.max(now_us);
        self.refill(now_us);
        while let Some(&oldest) = self.sent_order.front() {
            match self.sent.get(&oldest) {
                Some(sent) if now_us.saturating_sub(sent.at_us) < IN_FLIGHT_EXPIRY_US => break,
                Some(sent) => {
                    self.in_flight = self.in_flight.saturating_sub(sent.bytes);
                    self.sent.remove(&oldest);
                }
                None => {}
            }
            self.sent_order.pop_front();
        }
    }

    /// Applies one RTCP compound received at `now_us`.
    pub fn on_rtcp(&mut self, packets: &RtcpPackets, now_us: u64) -> RtcpOutcome {
        let mut outcome = RtcpOutcome::default();
        for packet in packets {
            let any = packet.as_any();
            if let Some(cc) = any.downcast_ref::<TransportLayerCc>() {
                self.on_twcc(cc, now_us);
            } else if let Some(nack) = any.downcast_ref::<TransportLayerNack>() {
                // The NACK responder interceptor resends; count it.
                self.nacks_received += 1;
                self.on_nack(nack);
            } else if any.downcast_ref::<PictureLossIndication>().is_some()
                || any.downcast_ref::<FullIntraRequest>().is_some()
            {
                self.keyframe_requests += 1;
                // One asked for inside the interval is the same loss asking again.
                if self.keyframe_interval_passed(now_us) {
                    self.keyframe_wanted = true;
                }
            }
        }
        self.expire(now_us);
        outcome.keyframe = self.take_keyframe(now_us);
        outcome
    }

    /// The responder resends each NACKed packet under its transport sequence
    /// number, so the receipt that comes back may be the copy's. Timed from
    /// the original's send it reads as a delay of a round trip or more (to
    /// the controller a path that went away, D12). As the rd host does for
    /// its own resends, the controller forgets the packet's send time.
    fn on_nack(&mut self, nack: &TransportLayerNack) {
        for seq in nack.nacks.iter().flat_map(|pair| pair.packet_list()) {
            self.cc.on_retransmitted(seq.wrapping_sub(self.seq_offset));
        }
    }

    fn on_twcc(&mut self, feedback: &TransportLayerCc, now_us: u64) {
        // The path answers: whatever was waiting for feedback got some.
        self.unanswered_since_us = None;
        let results = twcc::results(feedback);
        let mut arrivals = Vec::with_capacity(results.len());
        let mut newest_delay = None;
        for result in &results {
            if let Some(sent) = self.sent.remove(&result.seq) {
                self.in_flight = self.in_flight.saturating_sub(sent.bytes);
                if result.arrival_us.is_some() {
                    newest_delay = Some(now_us.saturating_sub(sent.at_us));
                }
            }
            if let Some(arrival) = result.arrival_us {
                self.keyframe_unreported.remove(&result.seq);
                arrivals.push(Arrival { transport_seq: result.seq, arrival_us: arrival as u32 });
            }
        }
        let settled = self.loss_meter.on_arrivals(arrivals.iter().map(|a| a.transport_seq), now_us);
        self.on_delivery(arrivals.len() as u64, settled, newest_delay, now_us);
        if let Some(lost) = settled {
            self.loss = 0.8 * self.loss + 0.2 * lost;
        }
        self.cc_pending.extend(arrivals);
        let due = self.last_cc_us.is_none_or(|last| now_us.saturating_sub(last) >= CC_INTERVAL_US)
            && now_us >= self.cc_hold_until_us;
        if due {
            self.last_cc_us = Some(now_us);
            let loss = self.loss_meter.take_congestion_loss(now_us).unwrap_or(0.0);
            let arrivals = std::mem::take(&mut self.cc_pending);
            let before = self.cc.target_bps();
            self.cc.on_feedback(&arrivals, loss, now_us);
            if self.cc.target_bps() < before {
                self.slow_path = true;
                let hold = (self.feedback_delay_us + CC_HOLD_MARGIN_US).clamp(CC_HOLD_MIN_US, CC_HOLD_MAX_US);
                self.cc_hold_until_us = now_us + hold;
            }
        }
        // The controller's own target follows the ceiling: left above it, the
        // controller takes the lane for a quiet screen and neither measures a
        // queue's capacity nor cuts to it.
        if let Some(ceiling) = self.proven_ceiling_bps() {
            self.cc.on_target_limit(ceiling);
        }
        if let Some(delay) = newest_delay {
            self.feedback_delay_us =
                if self.feedback_delay_us == 0 { delay } else { (self.feedback_delay_us * 7 + delay) / 8 };
        }
    }

    /// Bytes the path may hold before the source should skip frames: the
    /// target rate over the feedback delay plus a margin.
    pub fn window_bytes(&self) -> u64 {
        let horizon_us = self.feedback_delay_us.max(30_000) + 60_000;
        (self.target_bps() * horizon_us / 8_000_000).max(self.config.window_floor_bytes)
    }

    pub fn state(&self) -> SenderState {
        SenderState {
            target_bps: self.target_bps(),
            // What waits to leave is on its way as far as the source goes.
            in_flight_bytes: self.in_flight + self.paced_bytes,
            // In debt: the source skips frames until the budget is paid.
            congested: self.in_flight + self.paced_bytes > self.window_bytes() || self.credit < 0.0,
            loss: self.loss,
            feedback_delay_us: self.feedback_delay_us,
            keyframe_requests: self.keyframe_requests,
            packets_sent: self.packets_sent,
            nacks_received: self.nacks_received,
            frames_refused: self.frames_refused,
            keyframes: self.keyframes,
            feedback_wait_us: self.unanswered_since_us.map_or(0, |since| self.now_us.saturating_sub(since)),
        }
    }
}

/// What a packet counts as on the path: its payload and the headers around it.
fn wire_bytes(packet: &Packet) -> u64 {
    (packet.payload.len() + 32) as u64
}

fn rand_u16() -> u16 {
    let mut bytes = [0u8; 2];
    let _ = getrandom::fill(&mut bytes);
    u16::from_le_bytes(bytes)
}

/// Drives a [`SenderCore`] on `carrier` until the carrier ends or every
/// [`super::VideoOut`] handle is gone.
pub(crate) async fn run(
    carrier: Arc<dyn MediaCarrier>,
    config: SenderConfig,
    mut frames: mpsc::Receiver<(u64, OutgoingFrame)>,
    state: watch::Sender<SenderState>,
    keyframes: broadcast::Sender<()>,
    mut closed: Option<watch::Receiver<Option<String>>>,
) {
    let epoch = std::time::Instant::now();
    let mut core = SenderCore::new(config, carrier.twcc_ext_id());
    core.set_payload_mtu(carrier.max_payload());
    let mut ticker = tokio::time::interval(std::time::Duration::from_millis(100));
    let mut path = carrier.path_changes();
    loop {
        let path_changed = async {
            match path.as_mut() {
                Some(path) => path.changed().await.is_ok(),
                None => std::future::pending().await,
            }
        };
        // The packets of a large frame leave over time (`PACE_FACTOR`).
        let next_send = core.next_send_us().map(|at| epoch + std::time::Duration::from_micros(at));
        let paced = async {
            match next_send {
                Some(at) => tokio::time::sleep_until(tokio::time::Instant::from_std(at)).await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            () = super::link_closed(&mut closed) => return,
            () = paced => {
                for packet in &core.take_due(super::micros_since(epoch)) {
                    if carrier.send_rtp(packet).await.is_err() {
                        return;
                    }
                }
            }
            changed = path_changed => {
                if !changed {
                    path = None;
                } else if core.on_path_change(super::micros_since(epoch)) {
                    // The phone asks too (PLI); whichever is first wins the
                    // rate limit, so the source makes one keyframe.
                    tracing::debug!("media path changed; asking the source for a keyframe");
                    let _ = keyframes.send(());
                }
            }
            frame = frames.recv() => {
                let Some((_, frame)) = frame else { return };
                let packets = core.frame(&frame, super::micros_since(epoch));
                for packet in &packets {
                    if carrier.send_rtp(packet).await.is_err() {
                        return;
                    }
                }
                // A refused frame: the stream starts again at a keyframe.
                if core.take_keyframe(super::micros_since(epoch)) {
                    let _ = keyframes.send(());
                }
            }
            rtcp = carrier.recv_rtcp() => {
                let Some(rtcp) = rtcp else { return };
                let outcome = core.on_rtcp(&rtcp, super::micros_since(epoch));
                if outcome.keyframe {
                    let _ = keyframes.send(());
                }
            }
            _ = ticker.tick() => {
                let now = super::micros_since(epoch);
                core.expire(now);
                // A keyframe request the budget held back.
                if core.take_keyframe(now) {
                    let _ = keyframes.send(());
                }
            }
        }
        state.send_replace(core.state());
    }
}

#[cfg(test)]
#[path = "slow_link_tests.rs"]
mod slow_link_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::h264::tests::access_unit;
    use crate::media::twcc::Recorder;
    use webrtc::rtcp::transport_feedbacks::transport_layer_nack::nack_pairs_from_sequence_numbers;

    fn twcc_seq(packet: &Packet) -> u16 {
        let ext = packet.header.get_extension(super::super::DEFAULT_TWCC_EXT_ID).unwrap();
        u16::from_be_bytes([ext[0], ext[1]])
    }

    fn report(core: &mut SenderCore, seqs: impl IntoIterator<Item = u16>, at_us: i64, now_us: u64) {
        let seqs: Vec<_> = seqs.into_iter().collect();
        let mut recorder = Recorder::new(9);
        for &seq in &seqs {
            recorder.record(core.config.ssrc, seq, at_us);
        }
        let feedback = recorder.build_feedback_packet();
        let reported: Vec<_> = feedback
            .iter()
            .filter_map(|p| p.as_any().downcast_ref::<TransportLayerCc>())
            .flat_map(twcc::results)
            .filter_map(|r| r.arrival_us.map(|_| r.seq))
            .collect();
        assert_eq!(reported, seqs, "fixture must report every supplied arrival");
        core.on_rtcp(&feedback, now_us);
    }

    #[test]
    fn reordered_twcc_chunks_do_not_invent_loss_or_cut_bitrate() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let start = core.state().target_bps;
        for _ in 0..300 {
            core.stamp(&mut Packet::default(), 0);
        }
        report(&mut core, 200..300, 25_000, 50_000);
        report(&mut core, 100..200, 25_000, 75_000);
        report(&mut core, 0..100, 25_000, 100_000);
        for i in 0..12 {
            let now = 125_000 + i * 50_000;
            let seq = core.twcc_seq;
            core.stamp(&mut Packet::default(), now);
            core.stamp(&mut Packet::default(), now);
            report(&mut core, seq..seq + 2, now as i64 + 25_000, now + 50_000);
        }
        assert_eq!(core.state().loss, 0.0);
        assert!(core.state().target_bps >= start);
    }

    #[test]
    fn deferred_loss_uses_settled_packet_weight_not_current_twcc_size() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let start = core.state().target_bps;
        for _ in 0..100 {
            core.stamp(&mut Packet::default(), 0);
        }
        // One of the first four packets is lost; the other96 arrive later.
        // The first tiny settlement must not become a25% congestion sample.
        report(&mut core, [0, 1, 3], 25_000, 50_000);
        report(&mut core, 4..100, 25_000, 100_000);
        core.on_twcc(&TransportLayerCc::default(), 150_000);
        assert!(core.state().loss > 0.0, "the first gap must have settled");
        assert!(core.state().target_bps >= start, "four settled packets are not a congestion window");
        for i in 0..12 {
            let now = 150_000 + i * 50_000;
            let seq = core.twcc_seq;
            core.stamp(&mut Packet::default(), now);
            core.stamp(&mut Packet::default(), now);
            report(&mut core, seq..seq + 2, now as i64 + 25_000, now + 50_000);
        }
        assert!(core.state().target_bps >= start, "a1% loss window must not lower the target");
    }

    #[test]
    fn path_change_discards_pending_loss_before_new_path_feedback() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        for _ in 0..100 {
            core.stamp(&mut Packet::default(), 0);
        }
        report(&mut core, 90..100, 25_000, 50_000);
        core.on_path_change(75_000);
        core.stamp(&mut Packet::default(), 100_000);
        core.stamp(&mut Packet::default(), 100_000);
        report(&mut core, 100..102, 125_000, 200_000);
        assert_eq!(core.state().loss, 0.0, "old-path gaps must not reach new-path feedback");
    }

    #[test]
    fn frames_get_consecutive_sequence_numbers_a_marker_and_the_capture_timestamp() {
        let mut core = SenderCore::new(SenderConfig::default(), super::super::DEFAULT_TWCC_EXT_ID);
        let a =
            core.frame(&OutgoingFrame { access_unit: access_unit(true, 4000, 3), capture_us: 1_000_000 }, 0);
        let b = core
            .frame(&OutgoingFrame { access_unit: access_unit(false, 200, 4), capture_us: 1_016_000 }, 16_000);
        assert!(a.len() > 3 && b.len() == 1);
        let all: Vec<_> = a.iter().chain(&b).collect();
        for pair in all.windows(2) {
            assert_eq!(pair[1].header.sequence_number, pair[0].header.sequence_number.wrapping_add(1));
            assert_eq!(twcc_seq(pair[1]), twcc_seq(pair[0]).wrapping_add(1));
        }
        assert!(a.last().unwrap().header.marker && !a[0].header.marker);
        assert_eq!(a[0].header.timestamp, 90_000);
        assert_eq!(b[0].header.timestamp, 91_440);
        assert!(core.state().in_flight_bytes > 4000);
    }

    #[test]
    fn pli_and_fir_ask_for_a_keyframe_at_most_every_250_ms() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let nack: RtcpPackets = vec![Box::new(TransportLayerNack {
            sender_ssrc: 0,
            media_ssrc: core.config.ssrc,
            nacks: nack_pairs_from_sequence_numbers(&[3, 5]),
        })];
        assert!(!core.on_rtcp(&nack, 30_000).keyframe);
        assert_eq!(core.state().nacks_received, 1);
        let pli: RtcpPackets = vec![Box::new(PictureLossIndication { sender_ssrc: 0, media_ssrc: 1 })];
        assert!(core.on_rtcp(&pli, 40_000).keyframe);
        assert!(!core.on_rtcp(&pli, 100_000).keyframe);
        let fir: RtcpPackets =
            vec![Box::new(FullIntraRequest { sender_ssrc: 0, media_ssrc: 1, fir: vec![] })];
        assert!(core.on_rtcp(&fir, 300_000).keyframe);
        assert_eq!(core.state().keyframe_requests, 3);
    }

    /// No feedback (a stalled path): the in-flight window fills and the
    /// source is told to skip frames; feedback reopens it.
    #[test]
    fn a_stalled_path_marks_the_sender_congested_until_feedback_arrives() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let mut sent = Vec::new();
        let mut now = 0;
        while !core.state().congested {
            sent.extend(core.frame(
                // Under the target (1 Mbit/s), so only the window fills.
                &OutgoingFrame { access_unit: access_unit(false, 2_000, 5), capture_us: now },
                now,
            ));
            now += 16_667;
            assert!(now < 2_000_000);
        }
        let mut recorder = Recorder::new(9);
        for p in &sent {
            recorder.record(1, twcc_seq(p), now as i64);
        }
        core.on_rtcp(&recorder.build_feedback_packet(), now + 5_000);
        assert!(!core.state().congested);
        assert_eq!(core.state().in_flight_bytes, 0);
        assert!(core.state().feedback_delay_us > 0);
    }

    /// A path that delivers about 1 Mbit/s: the receiver's TWCC feedback
    /// keeps the target at the low start instead of probing above capacity.
    #[test]
    fn twcc_feedback_from_a_slow_path_lowers_the_target() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let mut recorder = Recorder::new(9);
        let path_bps = 1_000_000.0;
        let mut queue_free_us = 0.0f64;
        let mut now = 0u64;
        let mut pending: Vec<(u16, i64)> = Vec::new();
        for frame in 0..300u64 {
            now = frame * 16_667;
            let bytes = (core.state().target_bps / 8 / 60) as usize;
            let packets = core.frame(
                &OutgoingFrame { access_unit: access_unit(frame % 120 == 0, bytes, 5), capture_us: now },
                now,
            );
            for p in &packets {
                let size = (p.payload.len() + 40) as f64 * 8.0;
                queue_free_us = queue_free_us.max(now as f64) + size / path_bps * 1e6;
                pending.push((twcc_seq(p), queue_free_us as i64 + 20_000));
            }
            if frame % 3 == 2 {
                let (arrived, rest): (Vec<_>, Vec<_>) = pending.iter().partition(|(_, at)| *at <= now as i64);
                pending = rest;
                for (seq, at) in arrived {
                    recorder.record(1, seq, at);
                }
                core.on_rtcp(&recorder.build_feedback_packet(), now + 10_000);
            }
        }
        let target = core.state().target_bps;
        assert!(target < 1_300_000, "target {target} after {now} us");
    }
}

#[cfg(test)]
mod budget_tests {
    use super::*;
    use crate::media::h264::tests::access_unit;

    fn frame(core: &mut SenderCore, keyframe: bool, bytes: usize, now_us: u64) -> usize {
        core.frame(
            &OutgoingFrame { access_unit: access_unit(keyframe, bytes, 5), capture_us: now_us },
            now_us,
        )
        .len()
    }

    /// A source that sends four times the target and ignores `congested`: the
    /// lane says so at once, refuses what would leave it a second in debt, and
    /// then takes only the keyframe it asks for once the debt is paid.
    #[test]
    fn a_source_far_over_the_target_is_told_refused_and_restarted_at_a_keyframe() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let target = core.state().target_bps;
        assert!(frame(&mut core, true, 60_000, 0) > 0, "the first keyframe is free");
        let per_frame = (target * 4 / 8 / 60) as usize;
        let (mut sent_bytes, mut refused_at) = (0u64, None);
        let mut now = 0;
        for i in 1..=600u64 {
            now = i * 16_667;
            let packets = frame(&mut core, false, per_frame, now);
            if packets == 0 {
                refused_at.get_or_insert(now);
            } else {
                assert!(refused_at.is_none(), "after a refusal only a keyframe goes");
                sent_bytes += per_frame as u64;
            }
            if i == 20 {
                assert!(core.state().congested, "in debt: the source is told to skip frames");
            }
            if i == 40 {
                // In debt no keyframe is asked for, and none is taken.
                assert!(refused_at.is_some());
                assert!(!core.take_keyframe(now));
                assert_eq!(frame(&mut core, true, 60_000, now), 0);
            }
        }
        let refused_at = refused_at.expect("a frame was refused");
        assert!(refused_at < 1_000_000, "refused after {refused_at} us");
        // What went is the bank and at most a second of debt above the target.
        assert!(sent_bytes <= target / 8 * (refused_at + 1_300_000) / 1_000_000 + 96 * 1024);
        assert!(core.state().frames_refused > 500);
        // The debt is long paid: the lane asks for the keyframe, once per interval.
        assert!(core.take_keyframe(now));
        assert!(!core.take_keyframe(now + 10_000));
        assert_eq!(frame(&mut core, false, 500, now + 20_000), 0, "still only a keyframe");
        assert!(frame(&mut core, true, 60_000, now + 30_000) > 0);
        assert!(frame(&mut core, false, 500, now + 2_000_000) > 0);
    }

    /// A keyframe request that arrives while the lane is in debt is passed on
    /// when the debt is paid, not dropped and not at once.
    #[test]
    fn a_keyframe_request_waits_for_the_budget() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        assert!(frame(&mut core, true, 150_000, 0) > 0);
        assert!(core.state().congested);
        let pli: RtcpPackets = vec![Box::new(PictureLossIndication { sender_ssrc: 0, media_ssrc: 1 })];
        assert!(!core.on_rtcp(&pli, 300_000).keyframe, "about 58 KB in debt at 1 Mbit/s: 470 ms to pay");
        assert!(!core.take_keyframe(400_000));
        assert!(core.take_keyframe(500_000));
    }

    /// A keyframe that costs more than a second of the target (190 KB at
    /// 1 Mbit/s: pair check M4 on B8, run 6) is taken, as any keyframe is when
    /// the lane is not in debt. The frame right behind it (hostd acks a frame
    /// as it hands it over, before the lane's state says what it cost) was
    /// then refused for the keyframe's debt, and a refusal can only be
    /// answered with the next keyframe: every frame became one. The frames
    /// behind a keyframe are judged by what they add themselves.
    #[test]
    fn the_frame_behind_a_large_keyframe_is_not_refused_for_the_keyframes_debt() {
        let mut core = SenderCore::new(SenderConfig::default(), 1);
        let target = core.state().target_bps;
        assert!(frame(&mut core, true, 60_000, 0) > 0, "the first keyframe is free");
        // Two seconds on, with the budget's bank full, the phone asks again.
        let pli: RtcpPackets = vec![Box::new(PictureLossIndication { sender_ssrc: 0, media_ssrc: 1 })];
        assert!(core.on_rtcp(&pli, 2_000_000).keyframe);
        assert!(frame(&mut core, true, 190_000, 2_010_000) > 0);
        assert!(core.state().congested, "in debt: the source is told to skip frames");
        frame(&mut core, false, 2_000, 2_027_000);
        assert_eq!(core.state().frames_refused, 0, "the frame behind the keyframe goes");
        assert!(!core.take_keyframe(4_500_000), "and no further keyframe is asked for");
        // What the frames behind it add is still bounded: a second of the target.
        let mut now = 4_500_000;
        assert!(frame(&mut core, true, 190_000, now) > 0);
        let (mut added, mut refused) = (0u64, false);
        while !refused {
            now += 1_000;
            frame(&mut core, false, 10_000, now);
            refused = core.state().frames_refused > 0;
            added += 10_000;
            assert!(added <= target / 8 + 30_000, "{added} bytes behind a keyframe at {target} bit/s");
        }
        assert!(added >= target / 8 - 30_000, "refused after {added} bytes");
    }

    fn twcc(p: &Packet) -> u16 {
        let ext = p.header.get_extension(crate::media::DEFAULT_TWCC_EXT_ID).unwrap();
        u16::from_be_bytes([ext[0], ext[1]])
    }

    /// A path that carries 300 kbit/s and drops the rest, with no delay
    /// signal at all (what arrives is on time): within three seconds the lane
    /// sends at what arrives, whatever the controller made of it.
    #[test]
    fn a_path_that_drops_what_it_cannot_carry_caps_the_lane_at_what_arrives() {
        use crate::media::twcc::Recorder;
        let mut core = SenderCore::new(SenderConfig::default(), crate::media::DEFAULT_TWCC_EXT_ID);
        let ssrc = core.config.ssrc;
        let mut recorder = Recorder::new(9);
        let path_bps = 300_000.0;
        let mut room = 0.0f64;
        let mut last_second = 0u64;
        for i in 0..240u64 {
            let now = i * 16_667;
            room = (room + path_bps / 8.0 / 60.0).min(3_000.0);
            if i == 0 || !core.state().congested {
                // The page wants 2 Mbit/s.
                for p in core.frame(
                    &OutgoingFrame { access_unit: access_unit(i == 0, 4_100, 5), capture_us: now },
                    now,
                ) {
                    let bytes = p.payload.len() as f64 + 32.0;
                    if i >= 180 {
                        last_second += bytes as u64;
                    }
                    if room >= bytes {
                        room -= bytes;
                        recorder.record(ssrc, twcc(&p), now as i64 + 10_000);
                    }
                }
            }
            if i % 2 == 1 {
                core.on_rtcp(&recorder.build_feedback_packet(), now + 12_000);
            }
        }
        let target = core.state().target_bps;
        assert!((250_000..=450_000).contains(&target), "target {target} on a 300 kbit/s path");
        assert!(last_second * 8 <= 500_000, "sent {} bit/s in the last second", last_second * 8);
    }
}
