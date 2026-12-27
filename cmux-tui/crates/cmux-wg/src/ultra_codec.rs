//! Parity encoding, header parsing, and received-ciphertext buffer for [`super::UltraUnderlay`].

use std::collections::{HashMap, VecDeque};

use super::{
    KEEP, MAX_GROUP, MAX_KEPT, PARITY_HEADER, TAG, UltraMode, VERSION, VERSION_RS, WG_DATA_HEADER,
};
use crate::pacing::Priority;

/// The data datagrams of the group being sent.
pub(super) struct Group {
    pub(super) index: [u8; 4],
    pub(super) first: u64,
    pub(super) ciphertexts: Vec<Vec<u8>>,
    pub(super) priority: Option<Priority>,
}

fn parity_header(
    group: &Group,
    version: u8,
    j: u8,
    m_and_parities: u8,
    members: u8,
    k: u8,
    len_bytes: [u8; 2],
) -> [u8; PARITY_HEADER] {
    let [l0, l1] = len_bytes;
    let [i0, i1, i2, i3] = group.index;
    let [f0, f1, f2, f3] = (group.first as u32).to_le_bytes();
    [TAG, version, j, m_and_parities, members, k, l0, l1, i0, i1, i2, i3, f0, f1, f2, f3]
}

/// The parity datagrams for one closed group.
pub(super) fn parity_datagrams(group: &Group, k: u8, m: u8) -> Vec<Vec<u8>> {
    let members = group.ciphertexts.len();
    let parities = UltraMode::parities_for(k, m, members);
    (0..parities)
        .map(|j| {
            let subgroup = group.ciphertexts.iter().skip(j).step_by(parities);
            let longest = subgroup.clone().map(Vec::len).max().unwrap_or(0);
            let mut out = vec![0u8; PARITY_HEADER.saturating_add(longest)];
            let mut lengths = 0u16;
            if let Some(xor) = out.get_mut(PARITY_HEADER..) {
                for ciphertext in subgroup {
                    lengths ^= u16::try_from(ciphertext.len()).unwrap_or(u16::MAX);
                    crate::ultra_rs::xor_into(xor, ciphertext);
                }
            }
            let header = parity_header(
                group,
                VERSION,
                j as u8,
                (m << 4) | parities as u8,
                members as u8,
                k,
                lengths.to_be_bytes(),
            );
            if let Some(dst) = out.get_mut(..PARITY_HEADER) {
                dst.copy_from_slice(&header);
            }
            out
        })
        .collect()
}

/// The Reed-Solomon parity datagrams for one closed group: the XOR layout,
/// version [`VERSION_RS`], bytes 6-7 the length code.
///
/// Each parity is as long as the group's longest datagram, so a group of one
/// full datagram and small ones (a frame and keystrokes) would send several
/// times its bytes in parity. `cap` (a mode taken up from the peer:
/// `MAX_AGREED_OVERHEAD`; a metered network: `ultra_auto::METERED_OVERHEAD`)
/// keeps the group's datagrams and parity within that many times its data
/// bytes by sending fewer parities, at least one. XOR parity needs no cap:
/// each member is in one subgroup, so it is at most 2x the bytes.
///
/// `most`: no more parities than that (none at 0: the bulk class's budget,
/// `UltraUnderlay::bulk_parities`).
pub(super) fn rs_parity_datagrams(
    group: &Group,
    k: u8,
    m: u8,
    cap: Option<u32>,
    most: usize,
) -> Vec<Vec<u8>> {
    let members = group.ciphertexts.len();
    let mut parities = UltraMode::rs_parities_for(k, m, members).min(most);
    if let Some(cap) = cap {
        parities = parities.min(rs_parity_budget(&group.ciphertexts, cap));
    }
    let longest = group.ciphertexts.iter().map(Vec::len).max().unwrap_or(0);
    let Ok(parities_u8) = u8::try_from(parities) else { return Vec::new() };
    let Ok(members_u8) = u8::try_from(members) else { return Vec::new() };
    (0..parities)
        .filter_map(|j| {
            let j_u8 = u8::try_from(j).ok()?;
            let mut out = vec![0u8; PARITY_HEADER.saturating_add(longest)];
            let code =
                crate::ultra_rs::encode_into(j, &group.ciphertexts, out.get_mut(PARITY_HEADER..)?)?;
            let header =
                parity_header(group, VERSION_RS, j_u8, (m << 4) | parities_u8, members_u8, k, code);
            out.get_mut(..PARITY_HEADER)?.copy_from_slice(&header);
            Some(out)
        })
        .collect()
}

/// The most Reed-Solomon parities a group of `ciphertexts` sends under
/// `cap`: repair bytes at most `cap - 1` times the group's data bytes (whole
/// datagrams, header and all), and at least one parity.
pub(super) fn rs_parity_budget(ciphertexts: &[Vec<u8>], cap: u32) -> usize {
    let data: usize = ciphertexts.iter().map(|ciphertext| WG_DATA_HEADER + ciphertext.len()).sum();
    let parity = PARITY_HEADER + ciphertexts.iter().map(Vec::len).max().unwrap_or(0);
    let repair = data * (cap.max(2) as usize - 1);
    (repair / parity.max(1)).max(1)
}

/// Which code a parity carries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Code {
    Xor,
    ReedSolomon,
}

/// A parsed parity header. Bytes 3 (high nibble) and 5 carry the sender's
/// M and K; they are not read, since a mode learned from unauthenticated
/// parity would be an attacker's choice.
pub(super) struct Parity<'a> {
    pub(super) code: Code,
    pub(super) j: usize,
    pub(super) parities: usize,
    pub(super) members: usize,
    pub(super) lengths: u16,
    pub(super) index: [u8; 4],
    pub(super) first_low: u32,
    pub(super) xor: &'a [u8],
}

pub(super) fn parse_parity(datagram: &[u8]) -> Option<Parity<'_>> {
    let header: [u8; PARITY_HEADER] = datagram.get(..PARITY_HEADER)?.try_into().ok()?;
    let [tag, ver, j_b, mp, mem, _, l0, l1, i0, i1, i2, i3, f0, f1, f2, f3] = header;
    let code = match (tag, ver) {
        (TAG, VERSION) => Code::Xor,
        (TAG, VERSION_RS) => Code::ReedSolomon,
        _ => return None,
    };
    let parities = usize::from(mp & 0x0F);
    let (j, members) = (usize::from(j_b), usize::from(mem));
    if parities == 0 || j >= parities || members == 0 || members > usize::from(MAX_GROUP) {
        return None;
    }
    Some(Parity {
        code,
        j,
        parities,
        members,
        lengths: u16::from_be_bytes([l0, l1]),
        index: [i0, i1, i2, i3],
        first_low: u32::from_le_bytes([f0, f1, f2, f3]),
        xor: datagram.get(PARITY_HEADER..)?,
    })
}

/// The group a Reed-Solomon parity belongs to: its siblings share it.
pub(super) type GroupKey = ([u8; 4], u32, usize, usize);

impl Parity<'_> {
    pub(super) fn group_key(&self) -> GroupKey {
        (self.index, self.first_low, self.members, self.parities)
    }
}

/// The rebuilt WireGuard data datagram for `ciphertext` at `counter`.
pub(super) fn data_datagram(index: [u8; 4], counter: u64, ciphertext: &[u8]) -> Vec<u8> {
    let mut datagram = Vec::with_capacity(WG_DATA_HEADER.saturating_add(ciphertext.len()));
    datagram.extend_from_slice(&[4, 0, 0, 0]);
    datagram.extend_from_slice(&index);
    datagram.extend_from_slice(&counter.to_le_bytes());
    datagram.extend_from_slice(ciphertext);
    datagram
}

/// The full counter whose low 32 bits are `low`, nearest to `near`.
pub(super) fn widen(low: u32, near: u64) -> u64 {
    let base = (near & !0xFFFF_FFFF) | u64::from(low);
    [base.wrapping_sub(1 << 32), base, base.wrapping_add(1 << 32)]
        .into_iter()
        .min_by_key(|candidate| candidate.abs_diff(near))
        .unwrap_or(base)
}

/// What a parity can do with the members received so far.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Rebuild {
    /// Exactly one member was missing: here it is.
    Done(Vec<u8>),
    /// Reed-Solomon: every missing member, rebuilt.
    DoneAll(Vec<Vec<u8>>),
    /// Nothing to do: every member arrived, or the parity is malformed.
    Whole,
    /// Two or more members are missing; a late one may still arrive.
    Waiting,
}

impl Rebuild {
    #[cfg(test)]
    pub(super) fn rebuilt(self) -> Option<Vec<u8>> {
        match self {
            Self::Done(datagram) => Some(datagram),
            _ => None,
        }
    }
}

/// Received data ciphertexts, for rebuilding a lost one from parity.
#[derive(Default)]
pub(super) struct Kept {
    pub(super) kept: HashMap<([u8; 4], u64), Vec<u8>>,
    pub(super) order: VecDeque<([u8; 4], u64)>,
    pub(super) newest: HashMap<[u8; 4], u64>,
    recycled: Option<Vec<u8>>,
}

impl Kept {
    pub(super) fn keep(&mut self, index: [u8; 4], counter: u64, ciphertext: &[u8]) {
        if ciphertext.len() > MAX_KEPT {
            return;
        }
        let newest = self.newest.entry(index).or_insert(counter);
        *newest = (*newest).max(counter);
        let mut buf = self.recycled.take().unwrap_or_default();
        buf.clear();
        buf.extend_from_slice(ciphertext);
        if let Some(previous) = self.kept.insert((index, counter), buf) {
            self.recycled = Some(previous);
        } else {
            self.order.push_back((index, counter));
            while self.order.len() > KEEP {
                if let Some(old) = self.order.pop_front()
                    && let Some(evicted) = self.kept.remove(&old)
                {
                    self.recycled = Some(evicted);
                }
            }
        }
        if self.newest.len() > 8 {
            // Sessions rotate every two minutes; forget all but the live one.
            self.newest.retain(|kept, _| *kept == index);
        }
    }

    /// The first counter of `parity`'s group, once a member of its session
    /// arrived.
    pub(super) fn first(&self, parity: &Parity<'_>) -> Option<u64> {
        let near = *self.newest.get(&parity.index)?;
        Some(widen(parity.first_low, near))
    }

    /// True when every member of `parity`'s group is already in `self.kept`.
    pub(super) fn group_is_whole(&self, parity: &Parity<'_>) -> bool {
        let Some(first) = self.first(parity) else { return false };
        (0..parity.members).all(|member| {
            self.kept.contains_key(&(parity.index, first.wrapping_add(member as u64)))
        })
    }

    /// The datagram rebuilt from `parity`, when exactly one member of its
    /// subgroup is missing.
    pub(super) fn rebuild(&self, parity: &Parity<'_>) -> Rebuild {
        let Some(first) = self.first(parity) else { return Rebuild::Waiting };
        let mut missing = None;
        let mut lengths = parity.lengths;
        let mut present: [&[u8]; MAX_GROUP as usize] = [&[]; MAX_GROUP as usize];
        let mut present_len = 0usize;
        for member in (parity.j..parity.members).step_by(parity.parities) {
            let counter = first.wrapping_add(member as u64);
            match self.kept.get(&(parity.index, counter)) {
                Some(ciphertext) => {
                    lengths ^= u16::try_from(ciphertext.len()).unwrap_or(u16::MAX);
                    if let Some(slot) = present.get_mut(present_len) {
                        *slot = ciphertext.as_slice();
                        present_len = present_len.saturating_add(1);
                    }
                }
                None if missing.is_none() => missing = Some(counter),
                None => return Rebuild::Waiting,
            }
        }
        let Some(counter) = missing else { return Rebuild::Whole };
        let length = usize::from(lengths);
        let Some(parity_body) = parity.xor.get(..length).filter(|_| length >= WG_DATA_HEADER)
        else {
            return Rebuild::Whole;
        };
        let mut datagram = Vec::with_capacity(WG_DATA_HEADER.saturating_add(length));
        datagram.extend_from_slice(&[4, 0, 0, 0]);
        datagram.extend_from_slice(&parity.index);
        datagram.extend_from_slice(&counter.to_le_bytes());
        datagram.extend_from_slice(parity_body);
        if let Some(dst) = datagram.get_mut(WG_DATA_HEADER..) {
            for ciphertext in present.get(..present_len).unwrap_or_default() {
                crate::ultra_rs::xor_into(dst, ciphertext);
            }
        }
        Rebuild::Done(datagram)
    }

    /// The datagrams rebuilt from the Reed-Solomon `parities` of one group
    /// (siblings: one [`GroupKey`]), once no more members are missing than
    /// distinct parities arrived.
    pub(super) fn rebuild_rs(&self, parities: &[Parity<'_>]) -> Rebuild {
        let Some(first_parity) = parities.first() else { return Rebuild::Whole };
        let Some(first) = self.first(first_parity) else { return Rebuild::Waiting };
        let mut received = Vec::with_capacity(first_parity.members);
        let mut missing = Vec::new();
        for member in 0..first_parity.members {
            match self.kept.get(&(first_parity.index, first.wrapping_add(member as u64))) {
                Some(ciphertext) => received.push((member, ciphertext.as_slice())),
                None => missing.push(member),
            }
        }
        if missing.is_empty() {
            return Rebuild::Whole;
        }
        let mut shards: Vec<crate::ultra_rs::Shard<'_>> = Vec::with_capacity(missing.len());
        for parity in parities {
            if shards.len() == missing.len() {
                break;
            }
            if !shards.iter().any(|shard| shard.parity == parity.j) {
                shards.push(crate::ultra_rs::Shard {
                    parity: parity.j,
                    code: parity.lengths.to_be_bytes(),
                    body: parity.xor,
                });
            }
        }
        if shards.len() < missing.len() {
            return Rebuild::Waiting;
        }
        let Some(ciphertexts) = crate::ultra_rs::decode(&shards, &received, &missing) else {
            return Rebuild::Whole;
        };
        if ciphertexts.iter().any(|ciphertext| ciphertext.len() < WG_DATA_HEADER) {
            return Rebuild::Whole;
        }
        let rebuilt = missing
            .iter()
            .zip(ciphertexts)
            .map(|(member, ciphertext)| {
                data_datagram(first_parity.index, first.wrapping_add(*member as u64), &ciphertext)
            })
            .collect();
        Rebuild::DoneAll(rebuilt)
    }
}
