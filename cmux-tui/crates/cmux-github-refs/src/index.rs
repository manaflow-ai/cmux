//! Fast FxHash maps and unified four-tier short-name alias table.

use std::hash::{BuildHasherDefault, Hasher};

use crate::RepoId;
use crate::scan::lower_bytes_into;

/// The store's maps: keys are short names and numbers the store made, not an attacker's choice
/// of collisions, and SipHash was most of a chat's first read in wasm.
pub(crate) type HashMap<K, V> = std::collections::HashMap<K, V, BuildHasherDefault<Fx>>;
pub(crate) type HashSet<K> = std::collections::HashSet<K, BuildHasherDefault<Fx>>;

/// rustc's FxHash: one multiply per word, with branch-minimal sub-word tail loads for short keys.
#[derive(Default, Clone, Copy)]
pub(crate) struct Fx(u64);

impl Hasher for Fx {
    #[inline(always)]
    fn write(&mut self, bytes: &[u8]) {
        let (chunks, mut tail) = bytes.as_chunks::<8>();
        for &chunk in chunks {
            self.write_u64(u64::from_le_bytes(chunk));
        }
        if let Some((&c4, rest)) = tail.split_first_chunk::<4>() {
            self.write_u64(u64::from(u32::from_le_bytes(c4)));
            tail = rest;
        }
        if let Some((&c2, rest)) = tail.split_first_chunk::<2>() {
            self.write_u64(u64::from(u16::from_le_bytes(c2)));
            tail = rest;
        }
        if let Some(&b) = tail.first() {
            self.write_u64(u64::from(b));
        }
    }
    #[inline(always)]
    fn write_u8(&mut self, n: u8) {
        self.write_u64(u64::from(n));
    }
    #[inline(always)]
    fn write_u32(&mut self, n: u32) {
        self.write_u64(u64::from(n));
    }
    #[inline(always)]
    fn write_u64(&mut self, n: u64) {
        self.0 = (self.0.rotate_left(5) ^ n).wrapping_mul(0x51_7c_c1_b7_27_22_0a_95);
    }
    #[inline(always)]
    fn write_usize(&mut self, n: usize) {
        self.write_u64(n as u64);
    }
    #[inline(always)]
    fn finish(&self) -> u64 {
        self.0
    }
}

/// Packed slot state for one alias bucket (empty, one repo id, or ambiguous/shared).
const ALIAS_EMPTY: u32 = u32::MAX;
const ALIAS_SHARED: u32 = u32::MAX - 1;

/// All four precedence levels (`home_name`, `home_derived`, `name`, `derived`) for a lowercase
/// short name in a single hash table entry, so `alias` and `shared` take one probe total.
#[derive(Clone, Copy, Debug)]
pub(crate) struct AliasEntry {
    home_name: u32,
    home_derived: u32,
    name: u32,
    derived: u32,
}

impl Default for AliasEntry {
    fn default() -> Self {
        Self {
            home_name: ALIAS_EMPTY,
            home_derived: ALIAS_EMPTY,
            name: ALIAS_EMPTY,
            derived: ALIAS_EMPTY,
        }
    }
}

impl AliasEntry {
    #[inline(always)]
    fn insert_slot(slot: &mut u32, id: RepoId) {
        if *slot == ALIAS_EMPTY {
            *slot = id;
        } else {
            *slot = ALIAS_SHARED;
        }
    }

    #[inline(always)]
    pub(crate) fn record(&mut self, id: RepoId, is_home: bool, derived: bool) {
        let slot = match (is_home, derived) {
            (true, false) => &mut self.home_name,
            (true, true) => &mut self.home_derived,
            (false, false) => &mut self.name,
            (false, true) => &mut self.derived,
        };
        Self::insert_slot(slot, id);
    }

    /// Precedence: `home_name`, `home_derived`, `name`, `derived`. First populated slot wins
    /// (including `ALIAS_SHARED`, which blocks fallback to lower tiers).
    #[inline(always)]
    pub(crate) fn resolve(self) -> Option<RepoId> {
        for slot in [self.home_name, self.home_derived, self.name, self.derived] {
            if slot != ALIAS_EMPTY {
                return (slot != ALIAS_SHARED).then_some(slot);
            }
        }
        None
    }

    #[inline(always)]
    pub(crate) fn is_repo_name(self) -> bool {
        self.home_name != ALIAS_EMPTY || self.name != ALIAS_EMPTY
    }
}

/// `map[key.to_ascii_lowercase()]`, using a small stack buffer to avoid heap allocation and large
/// stack zeroing under `opt-level = "z"`.
#[inline(always)]
pub(crate) fn lower_get<'a, V>(map: &'a HashMap<Box<[u8]>, V>, key: &[u8]) -> Option<&'a V> {
    if map.is_empty() {
        return None;
    }
    let mut small = [0u8; 48];
    if let Some(lower) = lower_bytes_into(key, &mut small) {
        return map.get(lower);
    }
    let lower: Vec<u8> = key.iter().map(u8::to_ascii_lowercase).collect();
    map.get(lower.as_slice())
}
