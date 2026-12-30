//! Exact BEFORE reference implementations for `cmux-transport` differential
//! parity tests and paired release benchmarks.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::net::{IpAddr, SocketAddr};

use crate::hop::{Record, decode_records};
use crate::hub::HubHeader;
use crate::medium::{LocalNetwork, Medium};
use crate::relay_frame::{
    FrameKind, PeerId, RELAY_FRAME_HEADER_LEN, RELAY_FRAME_MAX_PAYLOAD, RELAY_FRAME_VERSION,
    RelayFrame, RelayFrameError, TaggedRecord,
};
use crate::stun::TransactionId;

#[cfg(feature = "hub-seal")]
use crate::hub::{
    HUB_HEADER_LEN, HUB_INNER_LEN, HUB_MAX_EVENT, HubOpenError, HubPos, HubRole, HubSealError,
    HubTo, Opened,
};

pub(crate) struct Rng(u64);

impl Rng {
    pub(crate) fn new(seed: u64) -> Self {
        Self(seed)
    }

    pub(crate) fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    pub(crate) fn usize(&mut self, bound: usize) -> usize {
        if bound == 0 { 0 } else { (self.next() as usize) % bound }
    }

    pub(crate) fn bytes(&mut self, len: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            out.push(self.next() as u8);
        }
        out
    }
}

pub(crate) struct Fnv1a(u64);

impl Fnv1a {
    pub(crate) fn new() -> Self {
        Self(0xcbf2_9ce4_8422_2325)
    }

    pub(crate) fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 ^= u64::from(b);
            self.0 = self.0.wrapping_mul(0x0100_0000_01b3);
        }
    }

    pub(crate) fn finish(&self) -> u64 {
        self.0
    }
}

// ---------------------------------------------------------------------------
// Exact BEFORE reference implementations for differential parity & benchmarks
// ---------------------------------------------------------------------------

pub(crate) fn ref_split_batch(payload: &[u8]) -> Result<Vec<&[u8]>, RelayFrameError> {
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

pub(crate) fn ref_split_tagged(payload: &[u8]) -> Result<Vec<TaggedRecord<'_>>, RelayFrameError> {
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
            HubHeader::decode(payload).map(|_| ()).map_err(|_| RelayFrameError::BadHub)
        }
        FrameKind::Candidates | FrameKind::Wake => Ok(()),
    }
}

pub(crate) fn ref_relay_encode(frame: &RelayFrame) -> Result<Vec<u8>, RelayFrameError> {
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

pub(crate) fn ref_relay_decode(bytes: &[u8]) -> Result<RelayFrame, RelayFrameError> {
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

pub(crate) fn ref_relay_datagrams(
    peer: PeerId,
    datagrams: &[&[u8]],
) -> Result<RelayFrame, RelayFrameError> {
    let mut payload = Vec::new();
    for datagram in datagrams {
        let len =
            u16::try_from(datagram.len()).map_err(|_| RelayFrameError::TooLarge(datagram.len()))?;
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

pub(crate) fn ref_relay_tagged_datagrams(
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

pub(crate) fn ref_xor_into(dst: &mut [u8], src: &[u8]) {
    for (out, byte) in dst.iter_mut().zip(src) {
        *out ^= byte;
    }
}

pub(crate) fn ref_stun_binding_success(
    transaction: TransactionId,
    reflexive: SocketAddr,
) -> Vec<u8> {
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

pub(crate) fn ref_medium_of(remote: IpAddr, networks: &[LocalNetwork]) -> Medium {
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
    let Some(longest) = networks.iter().filter(|n| contains(n, remote)).map(|n| n.prefix).max()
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
pub(crate) fn ref_hub_seal(
    key: &[u8; 32],
    header: &HubHeader,
    event: &[u8],
) -> Result<Vec<u8>, HubSealError> {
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
pub(crate) fn ref_hub_open(key: &[u8; 32], payload: &[u8]) -> Result<Opened, HubOpenError> {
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
pub(crate) struct RefInteractiveQueue {
    lane: VecDeque<Record>,
    bytes: usize,
    sent_tags: HashMap<u32, u32>,
    pub(crate) superseded: u64,
    pub(crate) overflow: u64,
}

impl RefInteractiveQueue {
    pub(crate) fn new() -> Self {
        Self {
            lane: VecDeque::new(),
            bytes: 0,
            sent_tags: HashMap::new(),
            superseded: 0,
            overflow: 0,
        }
    }

    pub(crate) fn push(&mut self, record: Record) {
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

    pub(crate) fn pop(&mut self) -> Option<Record> {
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
pub(crate) struct RefRx {
    highest: Option<u64>,
    bits: [u64; 16],
    missing: BTreeMap<u64, u8>,
    raw: BTreeMap<u64, Vec<u8>>,
}

impl RefRx {
    pub(crate) fn new() -> Self {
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

    pub(crate) fn arrive(&mut self, seq: u64, raw: &[u8]) -> bool {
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
