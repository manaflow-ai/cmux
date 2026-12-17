//! Bounds NACK resends on the sender, below webrtc-rs's NACK responder.
//!
//! The NACK generator asks for every missing packet again each interval
//! (20 ms here) until it arrives or leaves the window, with no retry limit,
//! and the responder resends each time. On a congested path the resends
//! queue behind the losses they repair and get lost too, so the same packets
//! are asked for again and again: on a 1.5 Mbit/s bottleneck with a 250 ms
//! queue the resends alone kept the queue full and lost half of all packets
//! for four seconds, with the target at its floor. libwebrtc bounds this by
//! RTT and retry count; this interceptor does the same for any carrier: a
//! sequence number goes out again only [`MIN_RESEND_GAP`] after its last
//! send, and at most [`MAX_RESENDS`] times. A packet still missing after
//! that is the receiver's to give up (its deadline, then a keyframe).

use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::time::{Duration, Instant};

use webrtc::interceptor::stream_info::StreamInfo;
use webrtc::interceptor::{
    Attributes, Interceptor, InterceptorBuilder, RTCPReader, RTCPWriter, RTPReader, RTPWriter,
};

use super::rtp;

/// Shortest time between two sends of one sequence number: about one NACK
/// round on a direct or TURN path, so a resend that is still on its way
/// is not sent again.
pub const MIN_RESEND_GAP: Duration = Duration::from_millis(40);
/// Most resends of one packet.
pub const MAX_RESENDS: u8 = 3;
/// Resends may add this share to the bytes of the packets sent first: on a
/// path that loses a few percent every loss is repaired, and on one that
/// drops most packets (a bottleneck far under the send rate) the resends
/// cannot multiply the overload. Without it each lost packet went out three
/// more times, 40 ms apart, on a path with a 300 ms round trip: the Mac
/// offered 14 to 17 Mbit/s to a 1.5 Mbit/s link while its target said 5
/// (cmuxterm-hq reports/latency-20261211/verify/M2).
pub const RESEND_SHARE: f64 = 0.15;
/// Resend credit banked at most (and at the start): a burst of losses on a
/// quiet stream is still repaired.
pub const RESEND_BANK_BYTES: f64 = 24.0 * 1024.0;
/// Sequence numbers remembered (about two seconds of video at 2.5 Mbit/s;
/// longer at lower rates). A NACK for an older one is past the generator's
/// 512-packet window anyway.
const REMEMBERED: usize = 4096;

pub(super) struct ResendGuardBuilder;

impl InterceptorBuilder for ResendGuardBuilder {
    fn build(&self, _id: &str) -> Result<Arc<dyn Interceptor + Send + Sync>, webrtc::interceptor::Error> {
        Ok(Arc::new(ResendGuard))
    }
}

struct ResendGuard;

/// When each recent sequence number was last sent, and how often again.
pub(super) struct Sends {
    last: HashMap<u16, (Instant, u8)>,
    order: VecDeque<u16>,
    /// Bytes resends may still take ([`RESEND_SHARE`]).
    resend_credit: f64,
    pub(super) refused_for_budget: u64,
}

impl Default for Sends {
    fn default() -> Self {
        Self {
            last: HashMap::new(),
            order: VecDeque::new(),
            resend_credit: RESEND_BANK_BYTES,
            refused_for_budget: 0,
        }
    }
}

impl Sends {
    /// Whether packet `seq` of `len` bytes may go now.
    pub(super) fn allow(&mut self, seq: u16, len: usize, now: Instant) -> bool {
        match self.last.get_mut(&seq) {
            None => {
                self.resend_credit = (self.resend_credit + len as f64 * RESEND_SHARE).min(RESEND_BANK_BYTES);
                self.last.insert(seq, (now, 0));
                self.order.push_back(seq);
                while self.order.len() > REMEMBERED {
                    if let Some(old) = self.order.pop_front() {
                        self.last.remove(&old);
                    }
                }
                true
            }
            Some((at, resends)) => {
                if *resends >= MAX_RESENDS || now.duration_since(*at) < MIN_RESEND_GAP {
                    return false;
                }
                if self.resend_credit < len as f64 {
                    self.refused_for_budget += 1;
                    return false;
                }
                self.resend_credit -= len as f64;
                *at = now;
                *resends += 1;
                true
            }
        }
    }
}

struct GuardWriter {
    next: Arc<dyn RTPWriter + Send + Sync>,
    sends: std::sync::Mutex<Sends>,
}

#[async_trait::async_trait]
impl RTPWriter for GuardWriter {
    async fn write(
        &self,
        packet: &rtp::packet::Packet,
        attributes: &Attributes,
    ) -> Result<usize, webrtc::interceptor::Error> {
        let allowed = self.sends.lock().unwrap_or_else(std::sync::PoisonError::into_inner).allow(
            packet.header.sequence_number,
            packet.payload.len(),
            Instant::now(),
        );
        if !allowed {
            return Ok(0);
        }
        self.next.write(packet, attributes).await
    }
}

#[async_trait::async_trait]
impl Interceptor for ResendGuard {
    async fn bind_rtcp_reader(
        &self,
        reader: Arc<dyn RTCPReader + Send + Sync>,
    ) -> Arc<dyn RTCPReader + Send + Sync> {
        reader
    }

    async fn bind_rtcp_writer(
        &self,
        writer: Arc<dyn RTCPWriter + Send + Sync>,
    ) -> Arc<dyn RTCPWriter + Send + Sync> {
        writer
    }

    async fn bind_local_stream(
        &self,
        _info: &StreamInfo,
        writer: Arc<dyn RTPWriter + Send + Sync>,
    ) -> Arc<dyn RTPWriter + Send + Sync> {
        Arc::new(GuardWriter { next: writer, sends: std::sync::Mutex::new(Sends::default()) })
    }

    async fn unbind_local_stream(&self, _info: &StreamInfo) {}

    async fn bind_remote_stream(
        &self,
        _info: &StreamInfo,
        reader: Arc<dyn RTPReader + Send + Sync>,
    ) -> Arc<dyn RTPReader + Send + Sync> {
        reader
    }

    async fn unbind_remote_stream(&self, _info: &StreamInfo) {}

    async fn close(&self) -> Result<(), webrtc::interceptor::Error> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_packet_goes_again_only_after_the_gap_and_at_most_three_times() {
        let mut sends = Sends::default();
        let t0 = Instant::now();
        let ms = |n| t0 + Duration::from_millis(n);
        assert!(sends.allow(7, 1000, ms(0)));
        assert!(sends.allow(8, 1000, ms(0)));
        // The generator's 20 ms NACK rounds: every other one goes.
        assert!(!sends.allow(7, 1000, ms(20)));
        assert!(sends.allow(7, 1000, ms(40)));
        assert!(!sends.allow(7, 1000, ms(60)));
        assert!(sends.allow(7, 1000, ms(80)));
        assert!(sends.allow(7, 1000, ms(120)));
        // Three resends: no more.
        assert!(!sends.allow(7, 1000, ms(500)));
        assert!(sends.allow(8, 1000, ms(500)));
    }

    /// A path that drops most packets: every packet is asked for again, and
    /// the resends stay a share of what was sent first.
    #[test]
    fn resends_take_at_most_their_share_of_the_bytes_sent() {
        let mut sends = Sends::default();
        let t0 = Instant::now();
        let ms = |n| t0 + Duration::from_millis(n);
        let (mut first, mut again) = (0usize, 0usize);
        for seq in 0..2000u16 {
            let now = u64::from(seq) * 2;
            assert!(sends.allow(seq, 1100, ms(now)));
            first += 1100;
            // Each packet 100 ms old is NACKed, every 20 ms, three rounds.
            for round in 0..3u64 {
                if let Some(old) = seq.checked_sub(50 + 10 * round as u16)
                    && sends.allow(old, 1100, ms(now))
                {
                    again += 1100;
                }
            }
        }
        let most = (first as f64 * RESEND_SHARE + RESEND_BANK_BYTES) as usize;
        assert!(again <= most, "{again} bytes of resends for {first} bytes sent");
        assert!(again >= most * 9 / 10, "the share is used: {again} of {most}");
        assert!(sends.refused_for_budget > 0);
    }

    /// A few percent of loss on a steady stream: every loss is repaired.
    #[test]
    fn a_few_percent_of_loss_is_always_resent() {
        let mut sends = Sends::default();
        let t0 = Instant::now();
        let ms = |n| t0 + Duration::from_millis(n);
        for seq in 0..5000u16 {
            let now = u64::from(seq) * 8;
            assert!(sends.allow(seq, 1100, ms(now)));
            if seq % 20 == 19 {
                assert!(sends.allow(seq - 10, 1100, ms(now)), "5 % of the packets, each resent once");
            }
        }
        assert_eq!(sends.refused_for_budget, 0);
    }

    #[test]
    fn old_sequence_numbers_are_forgotten_so_a_wrap_sends_again() {
        let mut sends = Sends::default();
        let t0 = Instant::now();
        for seq in 0..=u16::MAX {
            assert!(sends.allow(seq, 1000, t0));
        }
        // 65536 later the same number is a new packet.
        assert!(sends.allow(0, 1000, t0 + Duration::from_secs(2)));
    }
}
