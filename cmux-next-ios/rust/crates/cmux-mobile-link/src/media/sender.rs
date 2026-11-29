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

use std::collections::{HashMap, VecDeque};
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

use super::{MediaCarrier, OutgoingFrame, RTP_PAYLOAD_MTU, RtcpPackets, SenderState, h264, twcc};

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
        self.keyframe_allowed(now_us)
    }

    fn keyframe_allowed(&mut self, now_us: u64) -> bool {
        let allowed =
            self.last_keyframe_us.is_none_or(|t| now_us.saturating_sub(t) >= MIN_KEYFRAME_INTERVAL_US);
        if allowed {
            self.last_keyframe_us = Some(now_us);
        }
        allowed
    }

    /// The RTP packets of one frame, stamped and recorded as sent at `now_us`.
    pub fn frame(&mut self, frame: &OutgoingFrame, now_us: u64) -> Vec<Packet> {
        let timestamp = super::rtp_timestamp(frame.capture_us);
        let payloads = self.packetizer.payloads(&frame.access_unit, self.payload_mtu);
        let last = payloads.len().saturating_sub(1);
        let mut packets = Vec::with_capacity(payloads.len());
        for (i, payload) in payloads.into_iter().enumerate() {
            let mut packet = Packet {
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
            self.stamp(&mut packet, now_us);
            self.packets_sent += 1;
            packets.push(packet);
        }
        packets
    }

    /// Gives `packet` the next transport-wide sequence number and records it.
    fn stamp(&mut self, packet: &mut Packet, now_us: u64) {
        let seq = self.twcc_seq;
        self.twcc_seq = self.twcc_seq.wrapping_add(1);
        let _ = packet.header.set_extension(self.ext_id, Bytes::copy_from_slice(&seq.to_be_bytes()));
        let bytes = (packet.payload.len() + 32) as u64;
        self.cc.on_sent_bytes(seq, now_us, bytes as usize);
        self.loss_meter.on_sent(seq);
        if let Some(old) = self.sent.insert(seq, Sent { bytes, at_us: now_us }) {
            self.in_flight = self.in_flight.saturating_sub(old.bytes);
        }
        self.sent_order.push_back(seq);
        self.in_flight += bytes;
        self.unanswered_since_us.get_or_insert(now_us);
        self.expire(now_us);
    }

    pub(crate) fn expire(&mut self, now_us: u64) {
        self.now_us = self.now_us.max(now_us);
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
            } else if any.downcast_ref::<TransportLayerNack>().is_some() {
                // The NACK responder interceptor resends; count it.
                self.nacks_received += 1;
            } else if any.downcast_ref::<PictureLossIndication>().is_some()
                || any.downcast_ref::<FullIntraRequest>().is_some()
            {
                self.keyframe_requests += 1;
                if self.keyframe_allowed(now_us) {
                    outcome.keyframe = true;
                }
            }
        }
        self.expire(now_us);
        outcome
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
                arrivals.push(Arrival { transport_seq: result.seq, arrival_us: arrival as u32 });
            }
        }
        let settled = self.loss_meter.on_arrivals(arrivals.iter().map(|a| a.transport_seq), now_us);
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
                let hold = (self.feedback_delay_us + CC_HOLD_MARGIN_US).clamp(CC_HOLD_MIN_US, CC_HOLD_MAX_US);
                self.cc_hold_until_us = now_us + hold;
            }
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
        (self.cc.target_bps() * horizon_us / 8_000_000).max(self.config.window_floor_bytes)
    }

    pub fn state(&self) -> SenderState {
        SenderState {
            target_bps: self.cc.target_bps(),
            in_flight_bytes: self.in_flight,
            congested: self.in_flight > self.window_bytes(),
            loss: self.loss,
            feedback_delay_us: self.feedback_delay_us,
            keyframe_requests: self.keyframe_requests,
            packets_sent: self.packets_sent,
            nacks_received: self.nacks_received,
            feedback_wait_us: self.unanswered_since_us.map_or(0, |since| self.now_us.saturating_sub(since)),
        }
    }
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
        tokio::select! {
            () = super::link_closed(&mut closed) => return,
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
            }
            rtcp = carrier.recv_rtcp() => {
                let Some(rtcp) = rtcp else { return };
                let outcome = core.on_rtcp(&rtcp, super::micros_since(epoch));
                if outcome.keyframe {
                    let _ = keyframes.send(());
                }
            }
            _ = ticker.tick() => {
                core.expire(super::micros_since(epoch));
            }
        }
        state.send_replace(core.state());
    }
}

#[cfg(test)]
#[path = "sender_tests.rs"]
mod tests;
