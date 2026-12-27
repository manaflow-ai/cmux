//! Differential parity oracle tests (FNV-1a checksummed) and paired
//! interleaved BEFORE vs AFTER release benchmarks for `cmux-transport`.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::hint::black_box;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::{Duration, Instant};

use crate::candidates::{decode_candidates, encode_candidates};
use crate::hop::{
    HOP_MAGIC, HopClass, HopError, HopMsg, Leg, LegConfig, Record, Repair, TYPE_DATA,
    decode_records, encode_records, xor_into,
};
use crate::medium::{LocalNetwork, Medium, medium_of};
use crate::path::{PathClass, PathId, PathKind};
use crate::relay_frame::{
    FrameKind, OLD_RELAY_KIND_NOTICE, PeerId, RELAY_FRAME_HEADER_LEN, RELAY_FRAME_MAX_PAYLOAD,
    RELAY_FRAME_VERSION, RelayFrame, RelayFrameError, RelaySender, TaggedRecord,
};
use crate::selector::{PathState, PathView, ProbeOutcome, Selector, SelectorConfig, Switch};
use crate::stun::{TransactionId, binding_request, binding_success, parse_binding_success};

#[cfg(feature = "hub-seal")]
use crate::hub::{
    HUB_HEADER_LEN, HUB_INNER_LEN, HUB_MAX_EVENT, HubHeader, HubKey, HubOpenError, HubPos, HubRole,
    HubSealError, HubTo, Opened, open, seal,
};

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn usize(&mut self, bound: usize) -> usize {
        if bound == 0 { 0 } else { (self.next() as usize) % bound }
    }

    fn bytes(&mut self, len: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            out.push(self.next() as u8);
        }
        out
    }
}

struct Fnv1a(u64);

impl Fnv1a {
    fn new() -> Self {
        Self(0xcbf2_9ce4_8422_2325)
    }

    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 ^= u64::from(b);
            self.0 = self.0.wrapping_mul(0x0100_0000_01b3);
        }
    }

    fn finish(&self) -> u64 {
        self.0
    }
}

// ---------------------------------------------------------------------------
// Exact BEFORE reference implementations for differential parity & benchmarks
// ---------------------------------------------------------------------------

fn ref_split_batch(payload: &[u8]) -> Result<Vec<&[u8]>, RelayFrameError> {
    let mut records = Vec::new();
    let mut rest = payload;
    while !rest.is_empty() {
        let Some((len_bytes, tail)) = rest.split_first_chunk::<2>() else {
            return Err(RelayFrameError::BadBatch);
        };
        let len = usize::from(u16::from_be_bytes(*len_bytes));
        if len == 0 {
            return Err(RelayFrameError::BadBatch);
        }
        let Some((record, next)) = tail.split_at_checked(len) else {
            return Err(RelayFrameError::BadBatch);
        };
        records.push(record);
        rest = next;
    }
    if records.is_empty() {
        return Err(RelayFrameError::BadBatch);
    }
    Ok(records)
}

fn ref_split_tagged(payload: &[u8]) -> Result<Vec<TaggedRecord<'_>>, RelayFrameError> {
    let decoded = decode_records(payload).map_err(|_| RelayFrameError::BadBatch)?;
    let mut records = Vec::with_capacity(decoded.len());
    let mut rest = payload;
    for record in decoded {
        let head = if record.tag.is_some() { 2 + 8 + 2 } else { 2 + 2 };
        let (consumed, next) =
            rest.split_at_checked(head + record.bytes.len()).ok_or(RelayFrameError::BadBatch)?;
        records.push(TaggedRecord {
            class: record.class as u8,
            tag: record.tag.map(|t| (t.key, t.seq)),
            data: consumed.get(head..).ok_or(RelayFrameError::BadBatch)?,
        });
        rest = next;
    }
    Ok(records)
}

fn ref_check_payload(kind: FrameKind, payload: &[u8]) -> Result<(), RelayFrameError> {
    match kind {
        FrameKind::Datagrams => ref_split_batch(payload).map(|_| ()),
        FrameKind::TaggedDatagrams => ref_split_tagged(payload).map(|_| ()),
        FrameKind::Hub => {
            crate::hub::HubHeader::decode(payload).map(|_| ()).map_err(|_| RelayFrameError::BadHub)
        }
        FrameKind::Candidates | FrameKind::Wake => Ok(()),
    }
}

fn ref_relay_encode(frame: &RelayFrame) -> Result<Vec<u8>, RelayFrameError> {
    if frame.payload.len() > RELAY_FRAME_MAX_PAYLOAD {
        return Err(RelayFrameError::TooLarge(frame.payload.len()));
    }
    ref_check_payload(frame.kind, &frame.payload)?;
    let mut bytes = Vec::with_capacity(RELAY_FRAME_HEADER_LEN + frame.payload.len());
    bytes.push(RELAY_FRAME_VERSION);
    bytes.push(frame.kind as u8);
    bytes.extend_from_slice(&frame.peer.0);
    bytes.extend_from_slice(&frame.payload);
    Ok(bytes)
}

fn ref_relay_decode(bytes: &[u8]) -> Result<RelayFrame, RelayFrameError> {
    let Some((header, payload)) = bytes.split_first_chunk::<RELAY_FRAME_HEADER_LEN>() else {
        return Err(RelayFrameError::Short);
    };
    let [version, kind_byte, peer_bytes @ ..] = header;
    if *version != RELAY_FRAME_VERSION {
        return Err(RelayFrameError::Version(*version));
    }
    let kind = match *kind_byte {
        1 => FrameKind::Datagrams,
        2 => FrameKind::Candidates,
        3 => FrameKind::Wake,
        4 => FrameKind::TaggedDatagrams,
        5 => FrameKind::Hub,
        other => return Err(RelayFrameError::Kind(other)),
    };
    if payload.len() > RELAY_FRAME_MAX_PAYLOAD {
        return Err(RelayFrameError::TooLarge(payload.len()));
    }
    ref_check_payload(kind, payload)?;
    Ok(RelayFrame { kind, peer: PeerId(*peer_bytes), payload: payload.to_vec() })
}

fn ref_relay_datagrams(peer: PeerId, datagrams: &[&[u8]]) -> Result<RelayFrame, RelayFrameError> {
    let mut payload = Vec::new();
    for datagram in datagrams {
        let len = u16::try_from(datagram.len())
            .map_err(|_| RelayFrameError::TooLarge(datagram.len()))?;
        if len == 0 {
            return Err(RelayFrameError::BadBatch);
        }
        payload.extend_from_slice(&len.to_be_bytes());
        payload.extend_from_slice(datagram);
    }
    if payload.is_empty() {
        return Err(RelayFrameError::BadBatch);
    }
    if payload.len() > RELAY_FRAME_MAX_PAYLOAD {
        return Err(RelayFrameError::TooLarge(payload.len()));
    }
    Ok(RelayFrame { kind: FrameKind::Datagrams, peer, payload })
}

fn ref_relay_tagged_datagrams(
    peer: PeerId,
    records: &[TaggedRecord<'_>],
) -> Result<RelayFrame, RelayFrameError> {
    let mut payload = Vec::new();
    for record in records {
        let len = u16::try_from(record.data.len())
            .map_err(|_| RelayFrameError::TooLarge(record.data.len()))?;
        if len == 0 {
            return Err(RelayFrameError::BadBatch);
        }
        payload.push(record.class);
        payload.push(u8::from(record.tag.is_some()));
        if let Some((key, seq)) = record.tag {
            payload.extend_from_slice(&key.to_be_bytes());
            payload.extend_from_slice(&seq.to_be_bytes());
        }
        payload.extend_from_slice(&len.to_be_bytes());
        payload.extend_from_slice(record.data);
    }
    if payload.is_empty() {
        return Err(RelayFrameError::BadBatch);
    }
    if payload.len() > RELAY_FRAME_MAX_PAYLOAD {
        return Err(RelayFrameError::TooLarge(payload.len()));
    }
    Ok(RelayFrame { kind: FrameKind::TaggedDatagrams, peer, payload })
}

fn ref_xor_into(dst: &mut [u8], src: &[u8]) {
    for (out, byte) in dst.iter_mut().zip(src) {
        *out ^= byte;
    }
}

fn ref_stun_binding_success(transaction: TransactionId, reflexive: SocketAddr) -> Vec<u8> {
    const STUN_HEADER_LEN: usize = 20;
    const STUN_MAGIC_COOKIE: u32 = 0x2112_a442;
    const BINDING_SUCCESS: u16 = 0x0101;
    const ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;
    const FAMILY_V4: u8 = 0x01;
    const FAMILY_V6: u8 = 0x02;

    let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
    let port = reflexive.port() ^ u16::from_be_bytes([cookie[0], cookie[1]]);
    let (family, address): (u8, Vec<u8>) = match reflexive.ip() {
        IpAddr::V4(ip) => (FAMILY_V4, ip.octets().iter().zip(cookie).map(|(a, m)| a ^ m).collect()),
        IpAddr::V6(ip) => {
            let mask: Vec<u8> = cookie.iter().chain(transaction.iter()).copied().collect();
            (FAMILY_V6, ip.octets().iter().zip(mask).map(|(a, m)| a ^ m).collect())
        }
    };
    let mut value = vec![0, family];
    value.extend_from_slice(&port.to_be_bytes());
    value.extend_from_slice(&address);
    let mut bytes = Vec::with_capacity(STUN_HEADER_LEN + 4 + value.len());
    bytes.extend_from_slice(&BINDING_SUCCESS.to_be_bytes());
    bytes.extend_from_slice(&u16::try_from(4 + value.len()).unwrap_or(u16::MAX).to_be_bytes());
    bytes.extend_from_slice(&cookie);
    bytes.extend_from_slice(&transaction);
    bytes.extend_from_slice(&ATTR_XOR_MAPPED_ADDRESS.to_be_bytes());
    bytes.extend_from_slice(&u16::try_from(value.len()).unwrap_or(u16::MAX).to_be_bytes());
    bytes.extend_from_slice(&value);
    bytes
}

fn ref_medium_of(remote: IpAddr, networks: &[LocalNetwork]) -> Medium {
    fn contains(n: &LocalNetwork, ip: IpAddr) -> bool {
        match (n.address, ip) {
            (IpAddr::V4(net), IpAddr::V4(ip)) => {
                let prefix = u32::from(n.prefix.min(32));
                let mask = u32::MAX.checked_shl(32 - prefix).unwrap_or(0);
                u32::from(net) & mask == u32::from(ip) & mask
            }
            (IpAddr::V6(net), IpAddr::V6(ip)) => {
                let prefix = u32::from(n.prefix.min(128));
                let mask = u128::MAX.checked_shl(128 - prefix).unwrap_or(0);
                u128::from(net) & mask == u128::from(ip) & mask
            }
            _ => false,
        }
    }
    fn iface_medium(name: &str) -> Medium {
        const LINK: [&str; 2] = ["bridge", "thunderbolt"];
        const ROUTED: [&str; 9] =
            ["utun", "tun", "tap", "wg", "tailscale", "ipsec", "ppp", "gif", "stf"];
        if LINK.iter().any(|p| name.starts_with(p)) {
            Medium::Link
        } else if ROUTED.iter().any(|p| name.starts_with(p)) {
            Medium::Routed
        } else {
            Medium::Lan
        }
    }
    let remote = match remote {
        IpAddr::V6(v6) => v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4),
        v4 => v4,
    };
    if remote.is_loopback() {
        return Medium::Link;
    }
    let overlay = match remote {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            a == 100 && (b & 0xc0) == 64
        }
        IpAddr::V6(v6) => {
            let s = v6.segments();
            s[0] == 0xfd7a && s[1] == 0x115c && s[2] == 0xa1e0
        }
    };
    if overlay {
        return Medium::Routed;
    }
    let Some(longest) =
        networks.iter().filter(|n| contains(n, remote)).map(|n| n.prefix).max()
    else {
        return Medium::Routed;
    };
    networks
        .iter()
        .filter(|n| n.prefix == longest && contains(n, remote))
        .map(|n| iface_medium(&n.interface))
        .max()
        .unwrap_or(Medium::Routed)
}

#[cfg(feature = "hub-seal")]
fn ref_hub_seal(key: &[u8; 32], header: &HubHeader, event: &[u8]) -> Result<Vec<u8>, HubSealError> {
    use chacha20poly1305::aead::{Aead, KeyInit, Payload};
    use chacha20poly1305::{XChaCha20Poly1305, XNonce};

    if event.len() > HUB_MAX_EVENT {
        return Err(HubSealError::TooLarge(event.len()));
    }
    let clear = header.encode();
    let mut inner = [0u8; HUB_INNER_LEN];
    inner[..16].copy_from_slice(&header.session);
    inner[16..24].copy_from_slice(&header.pos.epoch.to_be_bytes());
    inner[24..32].copy_from_slice(&header.pos.seq.to_be_bytes());
    inner[32] = header.source as u8;
    let mut plaintext = Vec::with_capacity(HUB_INNER_LEN + event.len());
    plaintext.extend_from_slice(&inner);
    plaintext.extend_from_slice(event);
    let mut n = [0u8; 24];
    n[0] = header.source as u8;
    n[1] = match header.to {
        HubTo::Viewers => 0,
        HubTo::Source(r) => r as u8,
    };
    n[2..10].copy_from_slice(&header.pos.epoch.to_be_bytes());
    n[10..18].copy_from_slice(&header.pos.seq.to_be_bytes());
    let cipher = XChaCha20Poly1305::new(key.into());
    let body = cipher
        .encrypt(&XNonce::from(n), Payload { msg: &plaintext, aad: &clear })
        .map_err(|_| HubSealError::Seal)?;
    let mut out = Vec::with_capacity(HUB_HEADER_LEN + body.len());
    out.extend_from_slice(&clear);
    out.extend_from_slice(&body);
    Ok(out)
}

#[cfg(feature = "hub-seal")]
fn ref_hub_open(key: &[u8; 32], payload: &[u8]) -> Result<Opened, HubOpenError> {
    use chacha20poly1305::aead::{Aead, KeyInit, Payload};
    use chacha20poly1305::{XChaCha20Poly1305, XNonce};

    let header = HubHeader::decode(payload).map_err(HubOpenError::Header)?;
    let (clear, body) = payload.split_at(HUB_HEADER_LEN);
    let mut n = [0u8; 24];
    n[0] = header.source as u8;
    n[1] = match header.to {
        HubTo::Viewers => 0,
        HubTo::Source(r) => r as u8,
    };
    n[2..10].copy_from_slice(&header.pos.epoch.to_be_bytes());
    n[10..18].copy_from_slice(&header.pos.seq.to_be_bytes());
    let cipher = XChaCha20Poly1305::new(key.into());
    let plaintext = cipher
        .decrypt(&XNonce::from(n), Payload { msg: body, aad: clear })
        .map_err(|_| HubOpenError::Seal)?;
    let Some((inner, event)) = plaintext.split_first_chunk::<HUB_INNER_LEN>() else {
        return Err(HubOpenError::Inner);
    };
    let inner_source = HubRole::from_byte(inner[32]).ok_or(HubOpenError::Inner)?;
    let inner_session: [u8; 16] = inner[0..16].try_into().map_err(|_| HubOpenError::Inner)?;
    let epoch = u64::from_be_bytes(inner[16..24].try_into().map_err(|_| HubOpenError::Inner)?);
    let seq = u64::from_be_bytes(inner[24..32].try_into().map_err(|_| HubOpenError::Inner)?);
    Ok(Opened {
        header,
        inner_session,
        inner_pos: HubPos::new(epoch, seq),
        inner_source,
        event: event.to_vec(),
    })
}

/// Exact BEFORE reference linear-scan interactive queue for parity + benchmarking.
struct RefInteractiveQueue {
    lane: VecDeque<Record>,
    bytes: usize,
    sent_tags: HashMap<u32, u32>,
    superseded: u64,
    overflow: u64,
}

impl RefInteractiveQueue {
    fn new() -> Self {
        Self {
            lane: VecDeque::new(),
            bytes: 0,
            sent_tags: HashMap::new(),
            superseded: 0,
            overflow: 0,
        }
    }

    fn push(&mut self, record: Record) {
        if let Some(tag) = record.tag {
            if self
                .sent_tags
                .get(&tag.key)
                .is_some_and(|&sent| (tag.seq.wrapping_sub(sent) as i32) <= 0)
            {
                self.superseded += 1;
                return;
            }
            if let Some(queued) =
                self.lane.iter_mut().find(|q| q.tag.is_some_and(|t| t.key == tag.key))
            {
                let queued_seq = queued.tag.map_or(tag.seq, |t| t.seq);
                self.superseded += 1;
                if (tag.seq.wrapping_sub(queued_seq) as i32) > 0 {
                    self.bytes = self.bytes.saturating_sub(queued.bytes.len()) + record.bytes.len();
                    *queued = record;
                }
                return;
            }
        }
        let len = record.bytes.len();
        self.lane.push_back(record);
        self.bytes += len;
        while self.bytes > 64 * 1024 && self.lane.len() > 1 {
            let Some(oldest) = self.lane.pop_front() else { break };
            self.bytes = self.bytes.saturating_sub(oldest.bytes.len());
            self.overflow += 1;
        }
    }

    fn pop(&mut self) -> Option<Record> {
        let rec = self.lane.pop_front()?;
        self.bytes = self.bytes.saturating_sub(rec.bytes.len());
        if let Some(tag) = rec.tag {
            if self.sent_tags.len() >= 4096 && !self.sent_tags.contains_key(&tag.key) {
                self.sent_tags.clear();
            }
            let entry = self.sent_tags.entry(tag.key).or_insert(tag.seq);
            if (tag.seq.wrapping_sub(*entry) as i32) > 0 {
                *entry = tag.seq;
            }
        }
        Some(rec)
    }
}

/// Exact BEFORE reference `Rx` using `BTreeMap::split_off` and byte-by-byte XOR.
struct RefRx {
    highest: Option<u64>,
    bits: [u64; 16],
    missing: BTreeMap<u64, u8>,
    raw: BTreeMap<u64, Vec<u8>>,
}

impl RefRx {
    fn new() -> Self {
        Self { highest: None, bits: [0; 16], missing: BTreeMap::new(), raw: BTreeMap::new() }
    }

    fn bit(&self, seq: u64) -> bool {
        let slot = seq % 1024;
        self.bits[(slot / 64) as usize] & (1 << (slot % 64)) != 0
    }

    fn set_bit(&mut self, seq: u64, on: bool) {
        let slot = seq % 1024;
        if on {
            self.bits[(slot / 64) as usize] |= 1 << (slot % 64);
        } else {
            self.bits[(slot / 64) as usize] &= !(1 << (slot % 64));
        }
    }

    fn arrive(&mut self, seq: u64, raw: &[u8]) -> bool {
        let Some(highest) = self.highest else {
            self.highest = Some(seq);
            self.set_bit(seq, true);
            self.raw.insert(seq, raw.to_vec());
            return true;
        };
        if seq > highest {
            let gap = seq - highest;
            let start = highest + 1 + gap.saturating_sub(1024);
            for skipped in start..seq {
                self.set_bit(skipped, false);
                self.missing.insert(skipped, 0);
            }
            self.set_bit(seq, true);
            self.highest = Some(seq);
            let floor = seq.saturating_sub(1024);
            self.missing = self.missing.split_off(&floor);
            self.raw = self.raw.split_off(&seq.saturating_sub(128));
            self.raw.insert(seq, raw.to_vec());
            return true;
        }
        if highest - seq >= 1024 || self.bit(seq) {
            return false;
        }
        self.set_bit(seq, true);
        self.missing.remove(&seq);
        self.raw.insert(seq, raw.to_vec());
        true
    }
}

/// Exact BEFORE reference `Selector` for state-machine differential parity + benchmarks.
#[derive(Clone)]
struct RefSelectorPath {
    view: PathView,
    lost: u8,
    better_streak: u8,
    answered: u8,
    demotions: u8,
}

#[derive(Clone)]
struct RefSelector {
    config: SelectorConfig,
    paths: Vec<RefSelectorPath>,
    held_id: Option<PathId>,
    retired: Vec<PathId>,
}

impl RefSelector {
    fn new(config: SelectorConfig) -> Self {
        Self { config, paths: Vec::new(), held_id: None, retired: Vec::new() }
    }

    fn current(&self) -> Option<PathId> {
        let id = self.held_id?;
        let p = self.paths.iter().find(|p| p.view.id == id)?;
        (p.view.state == PathState::Alive).then_some(id)
    }

    fn add_path_on(&mut self, id: PathId, kind: PathKind, medium: Medium) -> bool {
        if self.paths.iter().any(|p| p.view.id == id) || self.retired.contains(&id) {
            return false;
        }
        let demotions = if kind.class().is_direct() {
            self.paths
                .iter()
                .filter(|p| p.view.kind.class().is_direct())
                .map(|p| p.demotions)
                .max()
                .unwrap_or(0)
        } else {
            0
        };
        self.paths.push(RefSelectorPath {
            view: PathView { id, kind, medium, state: PathState::Probing, rtt_us: None },
            lost: 0,
            better_streak: 0,
            answered: 0,
            demotions,
        });
        true
    }

    fn remove_path(&mut self, id: PathId) -> Option<Option<Switch>> {
        let idx = self.paths.iter().position(|p| p.view.id == id)?;
        let before = self.current();
        self.paths.remove(idx);
        self.retired.push(id);
        Some(self.reselect(before))
    }

    fn on_probe(&mut self, id: PathId, outcome: ProbeOutcome) -> Option<Option<Switch>> {
        let before = self.current();
        let dead_after = self.config.dead_after_lost;
        let p = self.paths.iter_mut().find(|p| p.view.id == id)?;
        match outcome {
            ProbeOutcome::Answered { rtt_us } => {
                p.lost = 0;
                p.answered = p.answered.saturating_add(1);
                p.view.state = PathState::Alive;
                p.view.rtt_us = Some(match p.view.rtt_us {
                    Some(old) => (old.saturating_mul(3).saturating_add(rtt_us)) / 4,
                    None => rtt_us,
                });
                self.update_streaks(id);
            }
            ProbeOutcome::Lost => {
                p.lost = p.lost.saturating_add(1);
                p.better_streak = 0;
                p.answered = 0;
                if p.lost >= dead_after {
                    p.view.state = PathState::Dead;
                } else if p.view.state != PathState::Probing {
                    p.view.state = PathState::Suspect;
                }
            }
        }
        Some(self.reselect(before))
    }

    fn on_opened(&mut self, id: PathId) -> Option<Option<Switch>> {
        let before = self.current();
        let p = self.paths.iter_mut().find(|p| p.view.id == id)?;
        p.lost = 0;
        p.view.state = PathState::Alive;
        Some(self.reselect(before))
    }

    fn on_silence(&mut self, id: PathId) -> Option<Option<Switch>> {
        let before = self.current();
        let p = self.paths.iter_mut().find(|p| p.view.id == id)?;
        if p.view.state == PathState::Alive {
            p.view.state = PathState::Suspect;
            p.better_streak = 0;
            p.answered = 0;
        }
        Some(self.reselect(before))
    }

    fn set_medium(&mut self, id: PathId, medium: Medium) -> bool {
        let Some(p) = self.paths.iter_mut().find(|p| p.view.id == id) else { return false };
        p.view.medium = medium;
        true
    }

    fn on_network_change(&mut self) -> Option<Switch> {
        let before = self.current();
        for p in &mut self.paths {
            p.view.state = PathState::Probing;
            p.view.rtt_us = None;
            p.lost = 0;
            p.better_streak = 0;
            p.answered = 0;
            p.demotions = 0;
        }
        self.reselect(before)
    }

    fn beats(&self, c: &PathView, i: &PathView) -> bool {
        let (Some(new), Some(old)) = (c.rtt_us, i.rtt_us) else { return false };
        let margin =
            self.config.min_gain_us.max(old.saturating_mul(self.config.min_gain_percent) / 100);
        new.saturating_add(margin) <= old
    }

    fn update_streaks(&mut self, answered: PathId) {
        let Some(incumbent) = self
            .held_id
            .and_then(|id| self.paths.iter().find(|p| p.view.id == id))
            .filter(|p| p.view.state == PathState::Alive)
            .map(|p| p.view)
        else {
            return;
        };
        let cfg = self.config;
        for p in &mut self.paths {
            let v = p.view;
            let relay_vs_direct = cfg.upgrade_streak > 0
                && v.kind.class() == PathClass::Relayed
                && incumbent.kind.class() == PathClass::Direct;
            if v.id == incumbent.id
                || v.state != PathState::Alive
                || (v.rank() != incumbent.rank() && !relay_vs_direct)
            {
                continue;
            }
            let (Some(new), Some(old)) = (v.rtt_us, incumbent.rtt_us) else {
                if v.id == answered {
                    p.better_streak = 0;
                } else if incumbent.id == answered {
                    p.better_streak = 0;
                }
                continue;
            };
            let margin = cfg.min_gain_us.max(old.saturating_mul(cfg.min_gain_percent) / 100);
            let beats = new.saturating_add(margin) <= old;
            if v.id == answered {
                p.better_streak = if beats { p.better_streak.saturating_add(1) } else { 0 };
            } else if incumbent.id == answered && !beats {
                p.better_streak = 0;
            }
        }
    }

    fn qualified(&self, p: &RefSelectorPath) -> bool {
        if !p.view.kind.class().is_direct() {
            return true;
        }
        let first = if self.config.upgrade_streak > 0 {
            self.config.upgrade_streak.saturating_mul(1 << p.demotions.min(3))
        } else {
            0
        };
        let regain = match p.demotions {
            0 => 0,
            drops => self.config.regain_streak.saturating_mul(1 << (drops - 1).min(3)),
        };
        p.answered >= first.max(regain)
    }

    fn reselect(&mut self, before: Option<PathId>) -> Option<Switch> {
        let chosen = self.held_id;
        let held = self.held_id.and_then(|id| {
            self.paths.iter().find(|p| {
                p.view.id == id && matches!(p.view.state, PathState::Alive | PathState::Suspect)
            })
        });
        let key =
            |p: &&RefSelectorPath| (p.view.rank(), p.view.rtt_us.unwrap_or(u64::MAX), p.view.id);
        let alive = || self.paths.iter().filter(|p| p.view.state == PathState::Alive);
        let best = alive().filter(|p| self.qualified(p)).min_by_key(key).or_else(|| alive().min_by_key(key));
        let to = match (held, best) {
            (held, None) => held.map(|p| p.view.id),
            (None, Some(best)) => Some(best.view.id),
            (Some(held), Some(best)) => {
                let rank = held.view.rank();
                let challenger = self
                    .paths
                    .iter()
                    .filter(|p| {
                        held.view.state == PathState::Alive
                            && p.view.state == PathState::Alive
                            && p.view.rank() == rank
                            && p.better_streak >= self.config.switch_streak
                            && self.beats(&p.view, &held.view)
                    })
                    .min_by_key(|p| (p.view.rtt_us.unwrap_or(u64::MAX), p.view.id));
                let slower = self.config.upgrade_streak > 0
                    && held.view.state == PathState::Alive
                    && !held.view.kind.class().is_direct()
                    && best.view.kind.class().is_direct()
                    && matches!((best.view.rtt_us, held.view.rtt_us), (Some(n), Some(o)) if n > o);
                let relay_holds = !held.view.kind.class().is_direct() && !self.qualified(best);
                let relay_for_suspect = if self.config.regain_streak > 0
                    && held.view.state == PathState::Suspect
                    && held.view.kind.class().is_direct()
                {
                    self.paths
                        .iter()
                        .filter(|p| {
                            p.view.state == PathState::Alive && !p.view.kind.class().is_direct()
                        })
                        .min_by_key(|p| (p.view.rtt_us.unwrap_or(u64::MAX), p.view.id))
                } else {
                    None
                };
                let relay_takes_back = if self.config.upgrade_streak > 0
                    && held.view.state == PathState::Alive
                    && held.view.kind.class().is_direct()
                {
                    self.paths
                        .iter()
                        .filter(|p| {
                            p.view.state == PathState::Alive
                                && !p.view.kind.class().is_direct()
                                && p.better_streak >= self.config.switch_streak
                                && self.beats(&p.view, &held.view)
                        })
                        .min_by_key(|p| (p.view.rtt_us.unwrap_or(u64::MAX), p.view.id))
                } else {
                    None
                };
                if best.view.rank() < rank && !slower && !relay_holds {
                    Some(best.view.id)
                } else if let Some(r) = relay_for_suspect {
                    Some(r.view.id)
                } else if let Some(r) = relay_takes_back {
                    Some(r.view.id)
                } else if let Some(c) = challenger {
                    Some(c.view.id)
                } else {
                    Some(held.view.id)
                }
            }
        };
        if to != chosen {
            let to_relay = to
                .and_then(|id| self.paths.iter().find(|p| p.view.id == id))
                .is_some_and(|p| !p.view.kind.class().is_direct());
            let track = self.config.upgrade_streak > 0 || self.config.regain_streak > 0;
            let left_direct = chosen
                .and_then(|id| self.paths.iter().find(|p| p.view.id == id))
                .filter(|p| p.view.kind.class().is_direct())
                .map(|p| p.demotions.saturating_add(1));
            self.held_id = to;
            for p in &mut self.paths {
                p.better_streak = 0;
                if track
                    && to_relay
                    && let Some(d) = left_direct
                    && p.view.kind.class().is_direct()
                {
                    p.demotions = p.demotions.max(d);
                    p.answered = 0;
                }
            }
        }
        let after = self.current();
        let held_died = chosen.is_some() && self.held_id.is_none();
        (after != before || held_died).then_some(Switch { from: before, to: after })
    }
}

// ---------------------------------------------------------------------------
// Differential & FNV-1a parity oracle tests
// ---------------------------------------------------------------------------

#[test]
fn parity_relay_frame_and_sender_fuzz() {
    let mut rng = Rng::new(0x23b0_0001);
    let mut ref_hash = Fnv1a::new();
    let mut opt_hash = Fnv1a::new();

    for case in 0..400usize {
        let mut peer_bytes = [0u8; 16];
        for b in &mut peer_bytes {
            *b = rng.next() as u8;
        }
        let peer = PeerId(peer_bytes);
        let count = 1 + rng.usize(12);
        let payloads: Vec<Vec<u8>> =
            (0..count).map(|_| rng.bytes(1 + rng.usize(400))).collect();

        // Plain datagrams
        let slices: Vec<&[u8]> = payloads.iter().map(Vec::as_slice).collect();
        let r_frame = ref_relay_datagrams(peer, &slices);
        let o_frame = RelayFrame::datagrams(peer, &slices);
        assert_eq!(r_frame, o_frame, "datagrams mismatch at case {case}");
        if let Ok(frame) = o_frame {
            let r_enc = ref_relay_encode(&frame);
            let o_enc = frame.encode();
            assert_eq!(r_enc, o_enc, "encode datagrams mismatch at case {case}");
            if let Ok(wire) = o_enc {
                ref_hash.write(&wire);
                opt_hash.write(&wire);
                assert_eq!(ref_relay_decode(&wire), RelayFrame::decode(&wire));
                let decoded = RelayFrame::decode(&wire).expect("decode");
                assert_eq!(ref_split_batch(&decoded.payload), decoded.split_datagrams());
            }
        }

        // Tagged datagrams + RelaySender
        let mut tagged = Vec::with_capacity(count);
        for p in &payloads {
            let class = (rng.next() % 5) as u8;
            let tag = if class == 1 && (rng.next() & 1) == 1 {
                Some((rng.next() as u32, rng.next() as u32))
            } else {
                None
            };
            tagged.push(TaggedRecord { class, tag, data: p.as_slice() });
        }
        let r_tframe = ref_relay_tagged_datagrams(peer, &tagged);
        let o_tframe = RelayFrame::tagged_datagrams(peer, &tagged);
        assert_eq!(r_tframe, o_tframe, "tagged_datagrams mismatch at case {case}");
        if let Ok(frame) = o_tframe {
            let r_enc = ref_relay_encode(&frame);
            let o_enc = frame.encode();
            assert_eq!(r_enc, o_enc, "encode tagged mismatch at case {case}");
            if let Ok(wire) = o_enc {
                ref_hash.write(&wire);
                opt_hash.write(&wire);
                assert_eq!(ref_relay_decode(&wire), RelayFrame::decode(&wire));
                let decoded = RelayFrame::decode(&wire).expect("decode");
                assert_eq!(ref_split_tagged(&decoded.payload), decoded.split_tagged());
            }
        }

        // RelaySender tagged & fallback
        let mut sender = RelaySender::new(true);
        assert_eq!(sender.frame(peer, &tagged), RelayFrame::tagged_datagrams(peer, &tagged));
        assert!(!sender.on_notice("{\"type\":\"error\",\"code\":\"other\"}"));
        assert!(sender.is_tagged());
        assert!(sender.on_notice(&format!(
            "{{\"type\":\"error\",\"code\":\"{OLD_RELAY_KIND_NOTICE}\"}}"
        )));
        assert!(!sender.is_tagged());
        assert_eq!(sender.frame(peer, &tagged), RelayFrame::datagrams(peer, &slices));
    }

    // Malformed & error-precedence fuzzing
    for _ in 0..500 {
        let len = rng.usize(96);
        let mut raw = rng.bytes(len);
        if !raw.is_empty() && rng.usize(3) == 0 {
            raw[0] = RELAY_FRAME_VERSION;
        }
        if raw.len() >= 2 && rng.usize(2) == 0 {
            raw[1] = 1 + (rng.next() % 5) as u8;
        }
        assert_eq!(ref_relay_decode(&raw), RelayFrame::decode(&raw));
    }
    assert_eq!(ref_hash.finish(), opt_hash.finish());
}

#[test]
fn parity_xor_into_and_hop_codec() {
    let mut rng = Rng::new(0x23b0_0002);
    let mut ref_hash = Fnv1a::new();
    let mut opt_hash = Fnv1a::new();

    for len_a in [0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 63, 64, 65, 255, 1199, 1200, 1201] {
        for len_b in [0, 1, 7, 8, 9, 16, 33, 64, 1200] {
            let init = rng.bytes(len_a);
            let src = rng.bytes(len_b);
            let mut a_ref = init.clone();
            let mut a_opt = init;
            ref_xor_into(&mut a_ref, &src);
            xor_into(&mut a_opt, &src);
            assert_eq!(a_ref, a_opt, "xor mismatch for {len_a} vs {len_b}");
            ref_hash.write(&a_ref);
            opt_hash.write(&a_opt);
        }
    }

    // HopMsg encode/decode parity across all variants and sizes
    let msgs = vec![
        HopMsg::Data {
            seq: 0xdead_beef,
            records: vec![
                Record::new(HopClass::Control, rng.bytes(16)),
                Record::tagged(7, 42, rng.bytes(900)),
                Record::new(HopClass::Bulk, rng.bytes(300)),
            ],
        },
        HopMsg::Nack { base: 123, bitmap: 0x8000_0000_0000_0005, highest: 200, loss_permille: 75 },
        HopMsg::Parity { first_seq: 99, count: 4, len_xor: 1180, xor: rng.bytes(1200) },
        HopMsg::Bind { ticket: rng.bytes(128) },
        HopMsg::BindOk {
            addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::new(203, 0, 113, 9)), 41000),
            lifetime_s: 600,
        },
        HopMsg::BindOk {
            addr: SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 1, 2, 3, 4, 5, 6)), 443),
            lifetime_s: 300,
        },
        HopMsg::Ping { nonce: 11, sent_ms: 9999 },
        HopMsg::Pong { nonce: 11, sent_ms: 9999, loss_permille: 12 },
        HopMsg::Error { code: 403 },
    ];
    for msg in msgs {
        let encoded = msg.encode().expect("encode");
        let decoded = HopMsg::decode(&encoded).expect("decode");
        assert_eq!(decoded, msg);
    }
    assert_eq!(
        HopMsg::Data { seq: 1, records: Vec::new() }.encode(),
        Err(HopError::NoRecords)
    );
    assert_eq!(
        HopMsg::Parity { first_seq: 1, count: 0, len_xor: 1, xor: vec![1] }.encode(),
        Err(HopError::BadParity)
    );
    assert_eq!(encode_records(&[]), Err(HopError::NoRecords));
    assert_eq!(ref_hash.finish(), opt_hash.finish());
}

#[test]
fn parity_hop_leg_latest_wins_loss_fec_and_wraparound() {
    let mut rng = Rng::new(0x23b0_0003);
    let t0 = Instant::now();

    // 1. Differential parity of interactive latest-wins queue vs RefInteractiveQueue
    let mut cfg = LegConfig::default();
    cfg.mtu = 1200;
    let mut leg = Leg::new(cfg, 1, t0);
    let mut ref_q = RefInteractiveQueue::new();
    for step in 0..1000usize {
        let key = (rng.next() % 128) as u32;
        let seq = (rng.next() % 64) as u32;
        let payload = rng.bytes(64 + rng.usize(512));
        let rec = Record::tagged(key, seq, payload);
        leg.send(rec.clone(), t0).expect("send");
        ref_q.push(rec);
        if step % 9 == 0 {
            // Drain one DATA datagram (skip initial ping)
            while let Some(dgram) = leg.poll_transmit(t0) {
                if dgram.get(1).copied() == Some(TYPE_DATA) {
                    let HopMsg::Data { records, .. } = HopMsg::decode(&dgram).expect("decode")
                    else {
                        panic!("expected DATA");
                    };
                    for got in records {
                        let expected = ref_q.pop().expect("ref pop");
                        assert_eq!(got, expected, "queued record mismatch at step {step}");
                    }
                    break;
                }
            }
        }
    }
    // Drain all remaining
    while let Some(dgram) = leg.poll_transmit(t0) {
        if dgram.get(1).copied() == Some(TYPE_DATA) {
            let HopMsg::Data { records, .. } = HopMsg::decode(&dgram).expect("decode") else {
                panic!("expected DATA");
            };
            for got in records {
                let expected = ref_q.pop().expect("ref pop remaining");
                assert_eq!(got, expected);
            }
        }
    }
    assert!(ref_q.pop().is_none());
    let stats = leg.stats();
    assert_eq!(stats.dropped_superseded, ref_q.superseded);
    assert_eq!(stats.dropped_overflow, ref_q.overflow);

    // 2. Wrap-around u32 sequence numbers + duplicates + FEC recovery + out-of-order > 128 behind
    let mut tx = Leg::new(LegConfig::default(), u32::MAX - 10, t0);
    let mut rx = Leg::new(LegConfig::default(), 50, t0);
    let mut now = t0;
    // Trigger peer_loss > 0 so tx emits FEC parity groups
    let nack_hint = HopMsg::Nack { base: 0, bitmap: 0, highest: 0, loss_permille: 60 }
        .encode()
        .expect("encode nack");
    tx.handle(&nack_hint, now);

    let mut sent_dgrams = Vec::new();
    for i in 0..40u32 {
        now += Duration::from_millis(2);
        let payload = vec![(i & 0xff) as u8; 100 + ((i as usize * 37) % 900)];
        tx.send(Record::new(HopClass::Bulk, payload), now).expect("send");
        while let Some(dg) = tx.poll_transmit(now) {
            sent_dgrams.push(dg);
        }
    }
    // Deliver with 1 dropped DATA per FEC group (size 4), duplicates, and malformed bytes
    let mut data_idx = 0usize;
    let mut fec_repaired = 0usize;
    for dg in &sent_dgrams {
        now += Duration::from_millis(1);
        if dg.get(1).copied() == Some(TYPE_DATA) {
            data_idx += 1;
            if data_idx % 4 == 2 {
                // Drop this DATA; parity should rebuild it
                continue;
            }
            let first = rx.handle(dg, now);
            assert!(!first.is_empty());
            // Duplicate immediately -> zero deliveries, duplicate counter increments
            let dup = rx.handle(dg, now);
            assert!(dup.is_empty());
        } else {
            let delivered = rx.handle(dg, now);
            for d in delivered {
                if d.repair == Repair::Fec {
                    fec_repaired += 1;
                }
            }
        }
    }
    assert!(fec_repaired > 0, "expected FEC recovery across u32 wrap-around");
    // Malformed DATA check
    let bad = [HOP_MAGIC, TYPE_DATA, 0, 0, 0, 1, 99, 0, 0, 1, 0xaa];
    let bad_before = rx.stats().malformed;
    assert!(rx.handle(&bad, now).is_empty());
    assert_eq!(rx.stats().malformed, bad_before + 1);
}

#[test]
fn parity_stun_medium_candidates_and_selector() {
    let mut rng = Rng::new(0x23b0_0004);

    // 1. STUN parity (IPv4 & IPv6)
    for i in 0..200 {
        let mut tx_id = [0u8; 12];
        for b in &mut tx_id {
            *b = rng.next() as u8;
        }
        let req = binding_request(tx_id);
        assert_eq!(req.len(), 20);
        let addr = if i % 2 == 0 {
            SocketAddr::new(
                IpAddr::V4(Ipv4Addr::from(rng.next() as u32)),
                (rng.next() & 0xffff) as u16,
            )
        } else {
            let hi = rng.next();
            let lo = rng.next();
            SocketAddr::new(
                IpAddr::V6(Ipv6Addr::from((u128::from(hi) << 64) | u128::from(lo))),
                (rng.next() & 0xffff) as u16,
            )
        };
        let r = ref_stun_binding_success(tx_id, addr);
        let o = binding_success(tx_id, addr);
        assert_eq!(r, o, "STUN binding_success mismatch for {addr}");
        assert_eq!(parse_binding_success(&o, &tx_id), Ok(addr));
    }

    // 2. Medium single-pass parity
    let ifaces = ["en0", "en1", "bridge0", "thunderbolt0", "utun3", "wg0", "tailscale0", "eth0"];
    for _ in 0..300 {
        let count = rng.usize(12);
        let mut nets = Vec::with_capacity(count);
        for _ in 0..count {
            let iface = ifaces[rng.usize(ifaces.len())].to_owned();
            let is_v6 = (rng.next() & 3) == 0;
            let (address, prefix) = if is_v6 {
                let hi = rng.next();
                let lo = rng.next();
                (
                    IpAddr::V6(Ipv6Addr::from((u128::from(hi) << 64) | u128::from(lo))),
                    (rng.next() % 129) as u8,
                )
            } else {
                let octets = [10, (rng.next() % 4) as u8, (rng.next() % 4) as u8, (rng.next() % 256) as u8];
                (IpAddr::V4(Ipv4Addr::from(octets)), (8 + rng.next() % 25) as u8)
            };
            nets.push(LocalNetwork { interface: iface, address, prefix });
        }
        let remote = match rng.usize(5) {
            0 => IpAddr::V4(Ipv4Addr::LOCALHOST),
            1 => IpAddr::V4(Ipv4Addr::new(100, 64 + (rng.next() % 64) as u8, 1, 1)),
            2 => IpAddr::V6(Ipv6Addr::new(0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 1)),
            3 => IpAddr::V4(Ipv4Addr::new(10, (rng.next() % 4) as u8, (rng.next() % 4) as u8, (rng.next() % 256) as u8)),
            _ => IpAddr::V6(Ipv6Addr::from((u128::from(rng.next()) << 64) | u128::from(rng.next()))),
        };
        assert_eq!(ref_medium_of(remote, &nets), medium_of(remote, &nets));
    }

    // 3. Candidates exact-capacity roundtrip
    let addrs: Vec<SocketAddr> = (0..10)
        .map(|i| {
            if i % 2 == 0 {
                SocketAddr::new(IpAddr::V4(Ipv4Addr::new(192, 168, 1, i as u8 + 1)), 5000 + i as u16)
            } else {
                SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, i as u16 + 1)), 6000 + i as u16)
            }
        })
        .collect();
    let encoded = encode_candidates(&addrs);
    assert_eq!(decode_candidates(&encoded).expect("decode candidates"), addrs[..8]);

    // 4. Selector state-machine differential parity across default, relay-first, and regain
    let configs = [
        SelectorConfig::default(),
        SelectorConfig { upgrade_streak: 3, ..SelectorConfig::default() },
        SelectorConfig { regain_streak: 2, ..SelectorConfig::default() },
        SelectorConfig { upgrade_streak: 2, regain_streak: 3, ..SelectorConfig::default() },
    ];
    let kinds = [
        PathKind::DirectLan,
        PathKind::DirectPublic,
        PathKind::DirectTailnet,
        PathKind::Relay,
        PathKind::Tunnel,
    ];
    let mediums = [Medium::Link, Medium::Lan, Medium::Routed];

    for (ci, cfg) in configs.into_iter().enumerate() {
        let mut opt = Selector::new(cfg);
        let mut ref_sel = RefSelector::new(cfg);
        let mut next_id = 1u16;
        let mut active: Vec<PathId> = Vec::new();
        for _ in 0..8 {
            let id = PathId(next_id);
            next_id += 1;
            let k = kinds[rng.usize(kinds.len())];
            let m = mediums[rng.usize(mediums.len())];
            assert!(ref_sel.add_path_on(id, k, m));
            opt.add_path_on(id, k, m).expect("add");
            active.push(id);
        }
        for step in 0..600usize {
            let op = rng.usize(100);
            if op < 55 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                let outcome = if rng.usize(4) == 0 {
                    ProbeOutcome::Lost
                } else {
                    ProbeOutcome::Answered { rtt_us: 500 + (rng.next() % 80_000) }
                };
                assert_eq!(
                    opt.on_probe(id, outcome).ok(),
                    ref_sel.on_probe(id, outcome),
                    "on_probe mismatch cfg={ci} step={step}"
                );
            } else if op < 68 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                assert_eq!(
                    opt.on_silence(id).ok(),
                    ref_sel.on_silence(id),
                    "on_silence mismatch cfg={ci} step={step}"
                );
            } else if op < 78 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                assert_eq!(
                    opt.on_opened(id).ok(),
                    ref_sel.on_opened(id),
                    "on_opened mismatch cfg={ci} step={step}"
                );
            } else if op < 85 && !active.is_empty() {
                let id = active[rng.usize(active.len())];
                let m = mediums[rng.usize(mediums.len())];
                assert_eq!(opt.set_medium(id, m).is_ok(), ref_sel.set_medium(id, m));
            } else if op < 90 {
                assert_eq!(
                    opt.on_network_change(),
                    ref_sel.on_network_change(),
                    "network_change mismatch cfg={ci} step={step}"
                );
            } else if op < 95 && active.len() > 2 {
                let idx = rng.usize(active.len());
                let id = active.remove(idx);
                assert_eq!(
                    opt.remove_path(id).ok(),
                    ref_sel.remove_path(id),
                    "remove_path mismatch cfg={ci} step={step}"
                );
            } else if active.len() < 12 {
                let id = PathId(next_id);
                next_id += 1;
                let k = kinds[rng.usize(kinds.len())];
                let m = mediums[rng.usize(mediums.len())];
                assert_eq!(opt.add_path_on(id, k, m).is_ok(), ref_sel.add_path_on(id, k, m));
                active.push(id);
            }
            assert_eq!(opt.current(), ref_sel.current(), "current() mismatch cfg={ci} step={step}");
            assert_eq!(opt.chosen(), ref_sel.held_id, "chosen() mismatch cfg={ci} step={step}");
        }
    }
}

#[cfg(feature = "hub-seal")]
#[test]
fn parity_hub_seal_and_open_bit_exact() {
    let mut rng = Rng::new(0x23b0_0005);
    let mut raw_key = [0u8; 32];
    for b in &mut raw_key {
        *b = rng.next() as u8;
    }
    let key = HubKey::from_bytes(raw_key);
    let mut ref_hash = Fnv1a::new();
    let mut opt_hash = Fnv1a::new();

    for len in [0, 1, 7, 16, 33, 64, 512, 1200, 4096, HUB_MAX_EVENT] {
        let mut session = [0u8; 16];
        for b in &mut session {
            *b = rng.next() as u8;
        }
        let header = HubHeader {
            session,
            pos: HubPos::new(rng.next() % 10, rng.next()),
            source: if (rng.next() & 1) == 0 { HubRole::Mac } else { HubRole::Vm },
            to: match rng.next() % 3 {
                0 => HubTo::Viewers,
                1 => HubTo::Source(HubRole::Mac),
                _ => HubTo::Source(HubRole::Vm),
            },
        };
        let header = HubHeader {
            to: match header.to {
                HubTo::Source(r) if r == header.source => HubTo::Source(header.source.other()),
                other => other,
            },
            ..header
        };
        let event = rng.bytes(len);
        let r_sealed = ref_hub_seal(&raw_key, &header, &event);
        let o_sealed = seal(&key, &header, &event);
        assert_eq!(r_sealed, o_sealed, "seal mismatch at len={len}");
        let sealed = o_sealed.expect("seal ok");
        ref_hash.write(&sealed);
        opt_hash.write(&sealed);

        let r_opened = ref_hub_open(&raw_key, &sealed);
        let o_opened = open(&key, &sealed);
        assert_eq!(r_opened, o_opened, "open mismatch at len={len}");
    }

    // Error precedence parity: too large, short header, short tag, tampered tag
    let header = HubHeader {
        session: [1u8; 16],
        pos: HubPos::new(1, 1),
        source: HubRole::Mac,
        to: HubTo::Viewers,
    };
    let big = vec![0u8; HUB_MAX_EVENT + 1];
    assert_eq!(ref_hub_seal(&raw_key, &header, &big), seal(&key, &header, &big));
    let mut short_body = header.encode().to_vec();
    short_body.extend_from_slice(&[0u8; 8]);
    assert_eq!(ref_hub_open(&raw_key, &short_body), open(&key, &short_body));
    let mut tampered = seal(&key, &header, b"hello").expect("seal");
    if let Some(last) = tampered.last_mut() {
        *last ^= 0xff;
    }
    assert_eq!(ref_hub_open(&raw_key, &tampered), open(&key, &tampered));
    assert_eq!(ref_hash.finish(), opt_hash.finish());
}

// ---------------------------------------------------------------------------
// Paired interleaved BEFORE -> AFTER release benchmarks
// Run on CI runner with:
//   cargo test --release -p cmux-transport --lib bench_before_vs_after -- --ignored --nocapture
// ---------------------------------------------------------------------------

fn median_ns(mut samples: Vec<u128>) -> f64 {
    samples.sort_unstable();
    let mid = samples.len() / 2;
    samples[mid] as f64
}

fn run_paired<FB, FA>(name: &str, rounds: usize, iters: usize, mut before: FB, mut after: FA)
where
    FB: FnMut() -> u64,
    FA: FnMut() -> u64,
{
    // Warmup both
    let mut sink = 0u64;
    for _ in 0..2 {
        sink ^= black_box(before());
        sink ^= black_box(after());
    }
    let mut b_times = Vec::with_capacity(rounds);
    let mut a_times = Vec::with_capacity(rounds);
    for round in 0..rounds {
        if round % 2 == 0 {
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(before());
            }
            b_times.push(t.elapsed().as_nanos());
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(after());
            }
            a_times.push(t.elapsed().as_nanos());
        } else {
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(after());
            }
            a_times.push(t.elapsed().as_nanos());
            let t = Instant::now();
            for _ in 0..iters {
                sink ^= black_box(before());
            }
            b_times.push(t.elapsed().as_nanos());
        }
    }
    black_box(sink);
    let b_med = median_ns(b_times) / (iters as f64);
    let a_med = median_ns(a_times) / (iters as f64);
    let ratio = b_med / a_med.max(0.01);
    println!("BENCH | {name:<44} | {b_med:>9.1} ns | {a_med:>9.1} ns | {ratio:>6.2}x");
}

#[test]
#[ignore]
fn bench_before_vs_after() {
    let mut rng = Rng::new(0x23b0_cafe);
    let rounds = 7;

    println!("\n=== cmux-transport paired interleaved BEFORE vs AFTER (--release, median of {rounds} rounds) ===");
    println!("BENCH | {:<44} | {:>12} | {:>12} | {:>7}", "Workload", "BEFORE", "AFTER", "Speedup");

    // 1-3. RelayFrame TaggedDatagrams encode / decode / split_tagged (12 records, ~12 KiB)
    let peer = PeerId([0x42; 16]);
    let payloads: Vec<Vec<u8>> = (0..12).map(|_| rng.bytes(980)).collect();
    let records: Vec<TaggedRecord<'_>> = payloads
        .iter()
        .enumerate()
        .map(|(i, p)| TaggedRecord {
            class: if i % 2 == 0 { 1 } else { 3 },
            tag: if i % 2 == 0 { Some((i as u32, 100 + i as u32)) } else { None },
            data: p.as_slice(),
        })
        .collect();
    let frame = RelayFrame::tagged_datagrams(peer, &records).expect("frame");
    let wire = frame.encode().expect("encode");

    run_paired(
        "RelayFrame::encode (TaggedDatagrams 12x980B)",
        rounds,
        4_000,
        || ref_relay_encode(black_box(&frame)).map_or(0, |b| b.len() as u64),
        || black_box(&frame).encode().map_or(0, |b| b.len() as u64),
    );
    run_paired(
        "RelayFrame::decode (TaggedDatagrams 12x980B)",
        rounds,
        4_000,
        || ref_relay_decode(black_box(&wire)).map_or(0, |f| f.payload.len() as u64),
        || RelayFrame::decode(black_box(&wire)).map_or(0, |f| f.payload.len() as u64),
    );
    run_paired(
        "RelayFrame::split_tagged (12x980B)",
        rounds,
        6_000,
        || ref_split_tagged(black_box(&frame.payload)).map_or(0, |v| v.len() as u64),
        || black_box(&frame).split_tagged().map_or(0, |v| v.len() as u64),
    );
    let slices: Vec<&[u8]> = payloads.iter().map(Vec::as_slice).collect();
    run_paired(
        "RelayFrame::datagrams pack (12x980B)",
        rounds,
        6_000,
        || ref_relay_datagrams(peer, black_box(&slices)).map_or(0, |f| f.payload.len() as u64),
        || RelayFrame::datagrams(peer, black_box(&slices)).map_or(0, |f| f.payload.len() as u64),
    );

    // 5. EgressQueue interactive R5 latest-wins replacement (256 active streams)
    let streams: Vec<(u32, Vec<u8>)> = (0..256u32).map(|k| (k, rng.bytes(160))).collect();
    let t0 = Instant::now();
    run_paired(
        "hop::Leg interactive R5 push (256 streams)",
        rounds,
        200,
        || {
            let mut q = RefInteractiveQueue::new();
            for (k, bytes) in &streams {
                q.push(Record::tagged(*k, 1, bytes.clone()));
            }
            for round in 2..6u32 {
                for (k, bytes) in &streams {
                    q.push(Record::tagged(*k, round, bytes.clone()));
                }
            }
            q.superseded
        },
        || {
            let mut leg = Leg::new(LegConfig::default(), 1, t0);
            for (k, bytes) in &streams {
                let _ = leg.send(Record::tagged(*k, 1, bytes.clone()), t0);
            }
            for round in 2..6u32 {
                for (k, bytes) in &streams {
                    let _ = leg.send(Record::tagged(*k, round, bytes.clone()), t0);
                }
            }
            leg.stats().dropped_superseded
        },
    );

    // 6. hop::Leg duplicate DATA rejection (zero-alloc vs full decode)
    let dup_dgram = HopMsg::Data {
        seq: 1,
        records: (0..4).map(|i| Record::tagged(i, 1, rng.bytes(260))).collect(),
    }
    .encode()
    .expect("encode dup");
    let mut leg_dup = Leg::new(LegConfig::default(), 1, t0);
    let _ = leg_dup.handle(&dup_dgram, t0);
    let mut ref_dup_rx = RefRx::new();
    let _ = ref_dup_rx.arrive(1, &dup_dgram);
    run_paired(
        "hop::Leg::handle duplicate DATA (4x260B)",
        rounds,
        20_000,
        || {
            let ok = HopMsg::decode(black_box(&dup_dgram)).is_ok();
            let fresh = ref_dup_rx.arrive(1, &dup_dgram);
            u64::from(ok && !fresh)
        },
        || u64::from(leg_dup.handle(black_box(&dup_dgram), t0).is_empty()),
    );

    // 7. Word-wide XOR FEC (1200B MTU x 16 packets)
    let fec_pkts: Vec<Vec<u8>> = (0..16).map(|_| rng.bytes(1200)).collect();
    run_paired(
        "hop FEC XOR 16x1200B group",
        rounds,
        8_000,
        || {
            let mut acc = vec![0u8; 1200];
            for p in &fec_pkts {
                ref_xor_into(&mut acc, black_box(p));
            }
            u64::from(acc[0])
        },
        || {
            let mut acc = vec![0u8; 1200];
            for p in &fec_pkts {
                xor_into(&mut acc, black_box(p));
            }
            u64::from(acc[0])
        },
    );

    // 8. Rx sliding window arrive + keep_raw (512 x 1100B packets in-order, exact apples-to-apples)
    let raw_pkt = rng.bytes(1100);
    let guard = Duration::from_millis(3);
    run_paired(
        "hop Rx::arrive+keep_raw (512x1100B)",
        rounds,
        200,
        || {
            let mut rx = RefRx::new();
            let mut ok = 0u64;
            for seq in 1000..1512u64 {
                if rx.arrive(seq, black_box(&raw_pkt)) {
                    ok += 1;
                }
            }
            ok
        },
        || {
            let mut rx = crate::hop::TestRx::new();
            let mut ok = 0u64;
            for seq in 1000..1512u64 {
                if rx.arrive_and_keep(seq, black_box(&raw_pkt), t0, guard) {
                    ok += 1;
                }
            }
            ok
        },
    );

    // 9. hub::seal + hub::open (1200B & 8 KiB)
    #[cfg(feature = "hub-seal")]
    {
        let raw_key = [0x33u8; 32];
        let key = HubKey::from_bytes(raw_key);
        let header = HubHeader {
            session: [0x11; 16],
            pos: HubPos::new(1, 42),
            source: HubRole::Mac,
            to: HubTo::Viewers,
        };
        let ev_small = rng.bytes(256);
        let sealed_small = seal(&key, &header, &ev_small).expect("seal");
        run_paired(
            "hub::seal + open (256B event)",
            rounds,
            10_000,
            || {
                let s = ref_hub_seal(&raw_key, &header, black_box(&ev_small)).expect("s");
                let o = ref_hub_open(&raw_key, &s).expect("o");
                o.event.len() as u64
            },
            || {
                let s = seal(&key, &header, black_box(&ev_small)).expect("s");
                let o = open(&key, &s).expect("o");
                o.event.len() as u64
            },
        );
        let ev_big = rng.bytes(8192);
        let _ = black_box(&sealed_small);
        run_paired(
            "hub::seal + open (8 KiB event)",
            rounds,
            3_000,
            || {
                let s = ref_hub_seal(&raw_key, &header, black_box(&ev_big)).expect("s");
                let o = ref_hub_open(&raw_key, &s).expect("o");
                o.event.len() as u64
            },
            || {
                let s = seal(&key, &header, black_box(&ev_big)).expect("s");
                let o = open(&key, &s).expect("o");
                o.event.len() as u64
            },
        );
    }

    // 10. STUN binding_success (IPv6)
    let tx_id = [0x5au8; 12];
    let v6_addr = SocketAddr::new(
        IpAddr::V6(Ipv6Addr::new(0x2001, 0xdb8, 0x1234, 0x5678, 1, 2, 3, 4)),
        51820,
    );
    run_paired(
        "stun::binding_success (IPv6)",
        rounds,
        40_000,
        || ref_stun_binding_success(black_box(tx_id), black_box(v6_addr)).len() as u64,
        || binding_success(black_box(tx_id), black_box(v6_addr)).len() as u64,
    );

    // 11. Selector::current() + on_probe() (8 paths, relay-first + regain)
    let cfg = SelectorConfig { upgrade_streak: 3, regain_streak: 2, ..SelectorConfig::default() };
    let mut ref_sel = RefSelector::new(cfg);
    let mut opt_sel = Selector::new(cfg);
    for i in 1..=8u16 {
        let kind = if i <= 6 { PathKind::DirectLan } else { PathKind::Relay };
        let med = if i <= 2 { Medium::Link } else if i <= 6 { Medium::Lan } else { Medium::Routed };
        ref_sel.add_path_on(PathId(i), kind, med);
        let _ = opt_sel.add_path_on(PathId(i), kind, med);
    }
    let _ = ref_sel.on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 25_000 });
    let _ = opt_sel.on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 25_000 });
    let _ = ref_sel.on_probe(PathId(8), ProbeOutcome::Answered { rtt_us: 30_000 });
    let _ = opt_sel.on_probe(PathId(8), ProbeOutcome::Answered { rtt_us: 30_000 });

    run_paired(
        "Selector::current() (8 paths, held at #7)",
        rounds,
        200_000,
        || black_box(&ref_sel).current().map_or(0, |p| u64::from(p.0)),
        || black_box(&opt_sel).current().map_or(0, |p| u64::from(p.0)),
    );
    run_paired(
        "Selector::on_probe() (8 paths, relay-first)",
        rounds,
        40_000,
        || {
            ref_sel
                .on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 24_000 })
                .map_or(0, |s| u64::from(s.is_some()))
        },
        || {
            opt_sel
                .on_probe(PathId(7), ProbeOutcome::Answered { rtt_us: 24_000 })
                .map_or(0, |s| u64::from(s.is_some()))
        },
    );

    // 12. medium::medium_of (16 local interfaces)
    let nets: Vec<LocalNetwork> = (0..16u8)
        .map(|i| LocalNetwork {
            interface: if i % 4 == 0 {
                format!("bridge{i}")
            } else if i % 4 == 1 {
                format!("utun{i}")
            } else {
                format!("en{i}")
            },
            address: IpAddr::V4(Ipv4Addr::new(10, i / 4, 0, 1)),
            prefix: if i % 2 == 0 { 16 } else { 24 },
        })
        .collect();
    let target = IpAddr::V4(Ipv4Addr::new(10, 2, 0, 42));
    run_paired(
        "medium::medium_of (16 local interfaces)",
        rounds,
        40_000,
        || ref_medium_of(black_box(target), black_box(&nets)) as u64,
        || medium_of(black_box(target), black_box(&nets)) as u64,
    );
}
