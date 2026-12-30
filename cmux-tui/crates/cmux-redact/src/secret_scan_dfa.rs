//! 4-way/2-way ILP `u16` pre-shifted Aho-Corasick DFA (`CompactDfa`) and hybrid
//! [`KeywordPrefilter`] for single-pass case-insensitive keyword prefiltering plus
//! compact exact-case Teddy triggers.

use std::collections::VecDeque;

use aho_corasick::packed::{
    Config as PackedConfig, MatchKind as PackedMatchKind, Searcher as PackedSearcher,
};
use aho_corasick::{AhoCorasick, AhoCorasickBuilder, AhoCorasickKind};

use super::fast::BitSet;
use super::matchers::is_ascii_word;

/// Builds a guaranteed AVX2/NEON Teddy packed searcher for small exact-case pattern sets.
pub(super) fn build_teddy<I, P>(patterns: I) -> Option<PackedSearcher>
where
    I: IntoIterator<Item = P>,
    P: AsRef<[u8]>,
{
    let mut builder = PackedConfig::new()
        .match_kind(PackedMatchKind::LeftmostFirst)
        .heuristic_pattern_limits(false)
        .builder();
    builder.extend(patterns);
    builder.build()
}

/// Bit 15 in a `CompactDfa` `u16` transition marks that the target state emits >= 1 pattern match.
const MATCH_BIT: u16 = 0x8000;
const STATE_MASK: u16 = 0x7FFF;

/// Fixed power-of-2 row count for the zero-bounds-check fast path (`2048 * 64 * 2 = 256 KiB`).
/// Covers all ~1,305 states of gitleaks+cmux keywords with `st & 2047` and `cls & 63` proven
/// in-bounds by LLVM at compile time (zero bounds checks on every transition under `opt-level = "z"`).
const FAST_STATES: usize = 2048;
const FAST_STATE_MASK: usize = FAST_STATES - 1;
const FAST_STRIDE: usize = 64;
const FAST_CLASS_MASK: usize = FAST_STRIDE - 1;

enum DfaTable {
    Fixed64(Box<[[u16; FAST_STRIDE]; FAST_STATES]>),
    Dynamic { trans: Box<[u16]>, class_shift: u32 },
}

/// Compact ASCII-case-insensitive Aho-Corasick DFA using `u16` state transitions (half the cache
/// footprint of `aho-corasick`'s `u32` DFA), a zero-bounds-check `[u16; 64]` row layout, a
/// single-bit match flag (`0x8000`) allowing branchless 4-byte batching, and 2-way / 4-way
/// overlapping ILP scanning to hide L1D load latency under `opt-level = "z"`.
pub(super) struct CompactDfa {
    byte_class: [u8; 256],
    table: DfaTable,
    /// CSR offsets into `out_pats` per state (`len == num_states + 1`).
    out_offsets: Box<[u32]>,
    out_pats: Box<[u16]>,
    pat_lens: Box<[u16]>,
    max_pat_len: usize,
}

impl CompactDfa {
    /// Builds a case-insensitive `CompactDfa` over ASCII `patterns`. Returns `None` if state
    /// count exceeds `STATE_MASK` (32,767) or `patterns.len() > u16::MAX`.
    #[allow(
        clippy::indexing_slicing,
        reason = "class/state indices are bounded by stride and num_states during construction"
    )]
    pub(super) fn build<S: AsRef<str>>(patterns: &[S]) -> Option<Self> {
        if patterns.is_empty() || patterns.len() > usize::from(u16::MAX) {
            return None;
        }
        // Class 0 is reserved for all bytes not appearing in any pattern.
        let mut byte_class = [0u8; 256];
        let mut next_class = 1usize;
        let mut max_pat_len = 0usize;
        let mut pat_lens = Vec::with_capacity(patterns.len());

        for pat in patterns {
            let pb = pat.as_ref().as_bytes();
            max_pat_len = max_pat_len.max(pb.len());
            pat_lens.push(u16::try_from(pb.len()).ok()?);
            for &b in pb {
                let low = b.to_ascii_lowercase();
                if byte_class[low as usize] == 0 {
                    let cls = u8::try_from(next_class).ok()?;
                    byte_class[low as usize] = cls;
                    if low.is_ascii_lowercase() {
                        byte_class[low.to_ascii_uppercase() as usize] = cls;
                    }
                    next_class = next_class.wrapping_add(1);
                }
            }
        }

        let stride = next_class.next_power_of_two().max(16);
        let class_shift = stride.trailing_zeros();

        // Build trie.
        let mut goto: Vec<u16> = vec![0; stride];
        let mut outputs: Vec<Vec<u16>> = vec![Vec::new()];
        let mut num_states = 1usize;

        for (pid, pat) in patterns.iter().enumerate() {
            let mut st = 0usize;
            for &b in pat.as_ref().as_bytes() {
                let cls = byte_class[b as usize] as usize;
                let slot = (st << class_shift) | cls;
                let next = goto[slot];
                if next == 0 {
                    if num_states >= usize::from(STATE_MASK) {
                        return None;
                    }
                    let new_st = u16::try_from(num_states).ok()?;
                    num_states = num_states.wrapping_add(1);
                    goto.resize(num_states.wrapping_mul(stride), 0);
                    outputs.push(Vec::new());
                    goto[slot] = new_st;
                    st = usize::from(new_st);
                } else {
                    st = usize::from(next);
                }
            }
            outputs[st].push(u16::try_from(pid).ok()?);
        }

        // BFS failure links + full DFA transition completion.
        let mut fail = vec![0usize; num_states];
        let mut queue = VecDeque::new();
        for &entry in goto.iter().take(stride) {
            let nxt = usize::from(entry);
            if nxt != 0 {
                fail[nxt] = 0;
                queue.push_back(nxt);
            }
        }
        while let Some(u) = queue.pop_front() {
            let f = fail[u];
            // Inherit suffix outputs from failure state.
            if !outputs[f].is_empty() {
                let inherited = outputs[f].clone();
                outputs[u].extend(inherited);
            }
            let u_base = u << class_shift;
            let f_base = f << class_shift;
            for cls in 0..stride {
                let nxt = usize::from(goto[u_base | cls]);
                if nxt != 0 {
                    fail[nxt] = usize::from(goto[f_base | cls]);
                    queue.push_back(nxt);
                } else {
                    goto[u_base | cls] = goto[f_base | cls];
                }
            }
        }

        // Pack outputs into CSR and set `MATCH_BIT` on every transition targeting a match state.
        let mut has_match = vec![false; num_states];
        let mut out_offsets = Vec::with_capacity(num_states.wrapping_add(1));
        let mut out_pats = Vec::new();
        for (st, outs) in outputs.into_iter().enumerate() {
            out_offsets.push(u32::try_from(out_pats.len()).ok()?);
            if !outs.is_empty() {
                has_match[st] = true;
                out_pats.extend(outs);
            }
        }
        out_offsets.push(u32::try_from(out_pats.len()).ok()?);

        for entry in &mut goto {
            if has_match[usize::from(*entry)] {
                *entry |= MATCH_BIT;
            }
        }

        let table = if num_states <= FAST_STATES && stride <= FAST_STRIDE {
            let mut fixed = vec![[0u16; FAST_STRIDE]; FAST_STATES].into_boxed_slice();
            for st in 0..num_states {
                let row = &mut fixed[st];
                let base = st << class_shift;
                for cls in 0..stride {
                    row[cls] = goto[base | cls];
                }
            }
            match fixed.try_into() {
                Ok(boxed) => DfaTable::Fixed64(boxed),
                Err(_) => DfaTable::Dynamic { trans: goto.into_boxed_slice(), class_shift },
            }
        } else {
            DfaTable::Dynamic { trans: goto.into_boxed_slice(), class_shift }
        };

        Some(Self {
            byte_class,
            table,
            out_offsets: out_offsets.into_boxed_slice(),
            out_pats: out_pats.into_boxed_slice(),
            pat_lens: pat_lens.into_boxed_slice(),
            max_pat_len,
        })
    }

    #[inline]
    #[allow(
        clippy::indexing_slicing,
        reason = "byte_class has 256 entries; Fixed64 masks st & 2047 and cls & 63; Dynamic is bounded by num_states << class_shift"
    )]
    fn step(&self, st: usize, b: u8) -> u16 {
        let cls = usize::from(self.byte_class[b as usize]);
        match &self.table {
            DfaTable::Fixed64(rows) => rows[st & FAST_STATE_MASK][cls & FAST_CLASS_MASK],
            DfaTable::Dynamic { trans, class_shift } => trans[(st << class_shift) | cls],
        }
    }

    #[inline]
    #[allow(
        clippy::indexing_slicing,
        reason = "state is bounded by num_states and out_offsets has len num_states + 1"
    )]
    fn emit_state(
        &self,
        st: usize,
        end_pos: usize,
        on_match: &mut impl FnMut(usize, usize, usize),
    ) {
        let lo = self.out_offsets[st] as usize;
        let hi = self.out_offsets[st.wrapping_add(1)] as usize;
        for &pid in &self.out_pats[lo..hi] {
            let pid_usize = usize::from(pid);
            let plen = usize::from(self.pat_lens[pid_usize]);
            on_match(pid_usize, end_pos.saturating_sub(plen), end_pos);
        }
    }

    /// Scans `bytes` in exact left-to-right order, invoking `on_match(pat_id, start, end)` for
    /// every overlapping match. Uses a branchless 4-byte unrolled loop (`MATCH_BIT` accumulation).
    #[inline]
    #[allow(
        clippy::indexing_slicing,
        reason = "Fixed64 masks st & 2047 and cls & 63 (provably in-bounds); byte_class has 256 entries"
    )]
    pub(super) fn scan_with_positions(
        &self,
        bytes: &[u8],
        mut on_match: impl FnMut(usize, usize, usize),
    ) {
        let mut st = 0usize;
        let (chunks, rem) = bytes.as_chunks::<4>();
        let mut base = 0usize;
        if let DfaTable::Fixed64(rows) = &self.table {
            let bc = &self.byte_class;
            for &[b0, b1, b2, b3] in chunks {
                let st_before = st;
                let n0 = rows[st & FAST_STATE_MASK][usize::from(bc[b0 as usize]) & FAST_CLASS_MASK];
                st = usize::from(n0 & STATE_MASK);
                let n1 = rows[st & FAST_STATE_MASK][usize::from(bc[b1 as usize]) & FAST_CLASS_MASK];
                st = usize::from(n1 & STATE_MASK);
                let n2 = rows[st & FAST_STATE_MASK][usize::from(bc[b2 as usize]) & FAST_CLASS_MASK];
                st = usize::from(n2 & STATE_MASK);
                let n3 = rows[st & FAST_STATE_MASK][usize::from(bc[b3 as usize]) & FAST_CLASS_MASK];
                st = usize::from(n3 & STATE_MASK);
                if ((n0 | n1 | n2 | n3) & MATCH_BIT) != 0 {
                    let mut replay = st_before;
                    for (k, &b) in [b0, b1, b2, b3].iter().enumerate() {
                        let n = rows[replay & FAST_STATE_MASK]
                            [usize::from(bc[b as usize]) & FAST_CLASS_MASK];
                        replay = usize::from(n & STATE_MASK);
                        if (n & MATCH_BIT) != 0 {
                            self.emit_state(
                                replay,
                                base.wrapping_add(k).wrapping_add(1),
                                &mut on_match,
                            );
                        }
                    }
                }
                base = base.wrapping_add(4);
            }
            for &b in rem {
                let n = rows[st & FAST_STATE_MASK][usize::from(bc[b as usize]) & FAST_CLASS_MASK];
                st = usize::from(n & STATE_MASK);
                base = base.wrapping_add(1);
                if (n & MATCH_BIT) != 0 {
                    self.emit_state(st, base, &mut on_match);
                }
            }
            return;
        }
        for &b in bytes {
            let n = self.step(st, b);
            st = usize::from(n & STATE_MASK);
            base = base.wrapping_add(1);
            if (n & MATCH_BIT) != 0 {
                self.emit_state(st, base, &mut on_match);
            }
        }
    }

    /// Scans `bytes` for all overlapping matches, invoking `on_match(pat_id, start, end)` in
    /// arbitrary order (callers sort/dedup results). Uses 2-way ILP for `>= 96 + overlap` bytes
    /// on `Fixed64` tables to halve L1D load latency on label-heavy lines.
    #[allow(
        clippy::indexing_slicing,
        reason = "half slices have equal chunk counts; Fixed64 masks st & 2047 and cls & 63"
    )]
    pub(super) fn scan_with_positions_unordered(
        &self,
        bytes: &[u8],
        mut on_match: impl FnMut(usize, usize, usize),
    ) {
        let len = bytes.len();
        let overlap = self.max_pat_len.saturating_sub(1);
        let DfaTable::Fixed64(rows) = &self.table else {
            self.scan_with_positions(bytes, on_match);
            return;
        };
        if len < 96usize.wrapping_add(overlap) {
            self.scan_with_positions(bytes, on_match);
            return;
        }
        let bc = &self.byte_class;
        let mid = len / 2;
        let s0_base = 0usize;
        let s1_base = mid.wrapping_sub(overlap);
        let s0 = &bytes[0..mid];
        let s1 = &bytes[s1_base..len];
        let common = s0.len().min(s1.len());

        let (mut st0, mut st1) = (0usize, 0usize);
        let (c0, r0) = s0[..common].as_chunks::<4>();
        let (c1, r1) = s1[..common].as_chunks::<4>();

        for idx in 0..c0.len() {
            let [a0, a1, a2, a3] = c0[idx];
            let [b0, b1, b2, b3] = c1[idx];
            let (p0, p1) = (st0, st1);

            let na0 = rows[st0 & FAST_STATE_MASK][usize::from(bc[a0 as usize]) & FAST_CLASS_MASK];
            let nb0 = rows[st1 & FAST_STATE_MASK][usize::from(bc[b0 as usize]) & FAST_CLASS_MASK];
            st0 = usize::from(na0 & STATE_MASK);
            st1 = usize::from(nb0 & STATE_MASK);
            let mut hit = na0 | nb0;

            let na1 = rows[st0 & FAST_STATE_MASK][usize::from(bc[a1 as usize]) & FAST_CLASS_MASK];
            let nb1 = rows[st1 & FAST_STATE_MASK][usize::from(bc[b1 as usize]) & FAST_CLASS_MASK];
            st0 = usize::from(na1 & STATE_MASK);
            st1 = usize::from(nb1 & STATE_MASK);
            hit |= na1 | nb1;

            let na2 = rows[st0 & FAST_STATE_MASK][usize::from(bc[a2 as usize]) & FAST_CLASS_MASK];
            let nb2 = rows[st1 & FAST_STATE_MASK][usize::from(bc[b2 as usize]) & FAST_CLASS_MASK];
            st0 = usize::from(na2 & STATE_MASK);
            st1 = usize::from(nb2 & STATE_MASK);
            hit |= na2 | nb2;

            let na3 = rows[st0 & FAST_STATE_MASK][usize::from(bc[a3 as usize]) & FAST_CLASS_MASK];
            let nb3 = rows[st1 & FAST_STATE_MASK][usize::from(bc[b3 as usize]) & FAST_CLASS_MASK];
            st0 = usize::from(na3 & STATE_MASK);
            st1 = usize::from(nb3 & STATE_MASK);
            hit |= na3 | nb3;

            if (hit & MATCH_BIT) != 0 {
                let off = idx.wrapping_mul(4);
                self.replay_positions(p0, &[a0, a1, a2, a3], s0_base + off, &mut on_match);
                self.replay_positions(
                    p1,
                    &[b0, b1, b2, b3],
                    s1_base.wrapping_add(off),
                    &mut on_match,
                );
            }
        }
        let chunk_bytes = c0.len().wrapping_mul(4);
        st0 = self.replay_positions(st0, r0, s0_base + chunk_bytes, &mut on_match);
        st1 = self.replay_positions(st1, r1, s1_base.wrapping_add(chunk_bytes), &mut on_match);
        self.replay_positions(st0, &s0[common..], s0_base + common, &mut on_match);
        self.replay_positions(st1, &s1[common..], s1_base.wrapping_add(common), &mut on_match);
    }

    #[inline]
    fn replay_positions(
        &self,
        mut st: usize,
        slice: &[u8],
        base: usize,
        on_match: &mut impl FnMut(usize, usize, usize),
    ) -> usize {
        for (k, &b) in slice.iter().enumerate() {
            let n = self.step(st, b);
            st = usize::from(n & STATE_MASK);
            if (n & MATCH_BIT) != 0 {
                self.emit_state(st, base.wrapping_add(k).wrapping_add(1), on_match);
            }
        }
        st
    }

    /// Scans `bytes` for the SET of matched pattern IDs (order-independent), invoking
    /// `on_pat(pat_id)` once per distinct matched pattern.
    /// Uses 4-way ILP for `>= 256 + 3*overlap` bytes and 2-way ILP for `>= 96 + overlap` bytes
    /// with zero-bounds-check `Fixed64` rows to saturate L1D load ports under `opt-level = "z"`.
    #[allow(
        clippy::indexing_slicing,
        reason = "slices have equal chunk counts; Fixed64 masks st & 2047 and cls & 63; byte_class has 256 entries"
    )]
    pub(super) fn scan_presence(
        &self,
        bytes: &[u8],
        seen: &mut BitSet,
        on_pat: &mut impl FnMut(usize),
    ) {
        let len = bytes.len();
        let overlap = self.max_pat_len.saturating_sub(1);
        let DfaTable::Fixed64(rows) = &self.table else {
            self.replay_presence(0, bytes, seen, on_pat);
            return;
        };
        let bc = &self.byte_class;

        if len >= 256usize.wrapping_add(overlap.wrapping_mul(3)) {
            let q1 = len / 4;
            let q2 = len / 2;
            let q3 = (len.wrapping_mul(3)) / 4;
            let s0 = &bytes[0..q1];
            let s1 = &bytes[q1.wrapping_sub(overlap)..q2];
            let s2 = &bytes[q2.wrapping_sub(overlap)..q3];
            let s3 = &bytes[q3.wrapping_sub(overlap)..len];
            let common = s0.len().min(s1.len()).min(s2.len()).min(s3.len());

            let (mut st0, mut st1, mut st2, mut st3) = (0usize, 0usize, 0usize, 0usize);
            let (c0, r0) = s0[..common].as_chunks::<4>();
            let (c1, r1) = s1[..common].as_chunks::<4>();
            let (c2, r2) = s2[..common].as_chunks::<4>();
            let (c3, r3) = s3[..common].as_chunks::<4>();

            for idx in 0..c0.len() {
                let [a0, a1, a2, a3] = c0[idx];
                let [b0, b1, b2, b3] = c1[idx];
                let [d0, d1, d2, d3] = c2[idx];
                let [e0, e1, e2, e3] = c3[idx];
                let (p0, p1, p2, p3) = (st0, st1, st2, st3);

                let na0 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a0 as usize]) & FAST_CLASS_MASK];
                let nb0 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b0 as usize]) & FAST_CLASS_MASK];
                let nd0 =
                    rows[st2 & FAST_STATE_MASK][usize::from(bc[d0 as usize]) & FAST_CLASS_MASK];
                let ne0 =
                    rows[st3 & FAST_STATE_MASK][usize::from(bc[e0 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na0 & STATE_MASK);
                st1 = usize::from(nb0 & STATE_MASK);
                st2 = usize::from(nd0 & STATE_MASK);
                st3 = usize::from(ne0 & STATE_MASK);
                let mut hit = na0 | nb0 | nd0 | ne0;

                let na1 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a1 as usize]) & FAST_CLASS_MASK];
                let nb1 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b1 as usize]) & FAST_CLASS_MASK];
                let nd1 =
                    rows[st2 & FAST_STATE_MASK][usize::from(bc[d1 as usize]) & FAST_CLASS_MASK];
                let ne1 =
                    rows[st3 & FAST_STATE_MASK][usize::from(bc[e1 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na1 & STATE_MASK);
                st1 = usize::from(nb1 & STATE_MASK);
                st2 = usize::from(nd1 & STATE_MASK);
                st3 = usize::from(ne1 & STATE_MASK);
                hit |= na1 | nb1 | nd1 | ne1;

                let na2 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a2 as usize]) & FAST_CLASS_MASK];
                let nb2 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b2 as usize]) & FAST_CLASS_MASK];
                let nd2 =
                    rows[st2 & FAST_STATE_MASK][usize::from(bc[d2 as usize]) & FAST_CLASS_MASK];
                let ne2 =
                    rows[st3 & FAST_STATE_MASK][usize::from(bc[e2 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na2 & STATE_MASK);
                st1 = usize::from(nb2 & STATE_MASK);
                st2 = usize::from(nd2 & STATE_MASK);
                st3 = usize::from(ne2 & STATE_MASK);
                hit |= na2 | nb2 | nd2 | ne2;

                let na3 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a3 as usize]) & FAST_CLASS_MASK];
                let nb3 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b3 as usize]) & FAST_CLASS_MASK];
                let nd3 =
                    rows[st2 & FAST_STATE_MASK][usize::from(bc[d3 as usize]) & FAST_CLASS_MASK];
                let ne3 =
                    rows[st3 & FAST_STATE_MASK][usize::from(bc[e3 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na3 & STATE_MASK);
                st1 = usize::from(nb3 & STATE_MASK);
                st2 = usize::from(nd3 & STATE_MASK);
                st3 = usize::from(ne3 & STATE_MASK);
                hit |= na3 | nb3 | nd3 | ne3;

                if (hit & MATCH_BIT) != 0 {
                    self.replay_presence(p0, &[a0, a1, a2, a3], seen, on_pat);
                    self.replay_presence(p1, &[b0, b1, b2, b3], seen, on_pat);
                    self.replay_presence(p2, &[d0, d1, d2, d3], seen, on_pat);
                    self.replay_presence(p3, &[e0, e1, e2, e3], seen, on_pat);
                }
            }
            st0 = self.replay_presence(st0, r0, seen, on_pat);
            st1 = self.replay_presence(st1, r1, seen, on_pat);
            st2 = self.replay_presence(st2, r2, seen, on_pat);
            st3 = self.replay_presence(st3, r3, seen, on_pat);
            self.replay_presence(st0, &s0[common..], seen, on_pat);
            self.replay_presence(st1, &s1[common..], seen, on_pat);
            self.replay_presence(st2, &s2[common..], seen, on_pat);
            self.replay_presence(st3, &s3[common..], seen, on_pat);
            return;
        }

        if len >= 96usize.wrapping_add(overlap) {
            let mid = len / 2;
            let s0 = &bytes[0..mid];
            let s1 = &bytes[mid.wrapping_sub(overlap)..len];
            let common = s0.len().min(s1.len());
            let (mut st0, mut st1) = (0usize, 0usize);
            let (c0, r0) = s0[..common].as_chunks::<4>();
            let (c1, r1) = s1[..common].as_chunks::<4>();
            for idx in 0..c0.len() {
                let [a0, a1, a2, a3] = c0[idx];
                let [b0, b1, b2, b3] = c1[idx];
                let (p0, p1) = (st0, st1);

                let na0 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a0 as usize]) & FAST_CLASS_MASK];
                let nb0 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b0 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na0 & STATE_MASK);
                st1 = usize::from(nb0 & STATE_MASK);
                let mut hit = na0 | nb0;

                let na1 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a1 as usize]) & FAST_CLASS_MASK];
                let nb1 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b1 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na1 & STATE_MASK);
                st1 = usize::from(nb1 & STATE_MASK);
                hit |= na1 | nb1;

                let na2 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a2 as usize]) & FAST_CLASS_MASK];
                let nb2 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b2 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na2 & STATE_MASK);
                st1 = usize::from(nb2 & STATE_MASK);
                hit |= na2 | nb2;

                let na3 =
                    rows[st0 & FAST_STATE_MASK][usize::from(bc[a3 as usize]) & FAST_CLASS_MASK];
                let nb3 =
                    rows[st1 & FAST_STATE_MASK][usize::from(bc[b3 as usize]) & FAST_CLASS_MASK];
                st0 = usize::from(na3 & STATE_MASK);
                st1 = usize::from(nb3 & STATE_MASK);
                hit |= na3 | nb3;

                if (hit & MATCH_BIT) != 0 {
                    self.replay_presence(p0, &[a0, a1, a2, a3], seen, on_pat);
                    self.replay_presence(p1, &[b0, b1, b2, b3], seen, on_pat);
                }
            }
            st0 = self.replay_presence(st0, r0, seen, on_pat);
            st1 = self.replay_presence(st1, r1, seen, on_pat);
            self.replay_presence(st0, &s0[common..], seen, on_pat);
            self.replay_presence(st1, &s1[common..], seen, on_pat);
            return;
        }

        let mut st = 0usize;
        let (chunks, rem) = bytes.as_chunks::<4>();
        for &[b0, b1, b2, b3] in chunks {
            let st_before = st;
            let n0 = rows[st & FAST_STATE_MASK][usize::from(bc[b0 as usize]) & FAST_CLASS_MASK];
            st = usize::from(n0 & STATE_MASK);
            let n1 = rows[st & FAST_STATE_MASK][usize::from(bc[b1 as usize]) & FAST_CLASS_MASK];
            st = usize::from(n1 & STATE_MASK);
            let n2 = rows[st & FAST_STATE_MASK][usize::from(bc[b2 as usize]) & FAST_CLASS_MASK];
            st = usize::from(n2 & STATE_MASK);
            let n3 = rows[st & FAST_STATE_MASK][usize::from(bc[b3 as usize]) & FAST_CLASS_MASK];
            st = usize::from(n3 & STATE_MASK);
            if ((n0 | n1 | n2 | n3) & MATCH_BIT) != 0 {
                self.replay_presence(st_before, &[b0, b1, b2, b3], seen, on_pat);
            }
        }
        self.replay_presence(st, rem, seen, on_pat);
    }

    #[inline]
    #[allow(
        clippy::indexing_slicing,
        reason = "out_offsets has len num_states + 1 and state is bounded by num_states"
    )]
    fn replay_presence(
        &self,
        mut st: usize,
        slice: &[u8],
        seen: &mut BitSet,
        on_pat: &mut impl FnMut(usize),
    ) -> usize {
        for &b in slice {
            let n = self.step(st, b);
            st = usize::from(n & STATE_MASK);
            if (n & MATCH_BIT) != 0 {
                let lo = self.out_offsets[st] as usize;
                let hi = self.out_offsets[st.wrapping_add(1)] as usize;
                for &pid in &self.out_pats[lo..hi] {
                    let pid_usize = usize::from(pid);
                    if seen.insert(pid_usize) {
                        on_pat(pid_usize);
                    }
                }
            }
        }
        st
    }
}

/// One exact-case short trigger separated out of the case-insensitive keyword set so English
/// prose (`"they"`, `"task"`, `"tests."`) never false-triggers `jwt`, `twilio-api-key`,
/// `azure-ad-client-secret`, or `vault-service-token`.
pub(super) struct ExactTrigger {
    pub(super) literal: &'static [u8],
    pub(super) rule_idx: usize,
    /// When `true`, the byte before the match must be start-of-input or non-word (`\b`).
    pub(super) word_boundary_before: bool,
}

/// Hit reported by [`KeywordPrefilter::scan`].
pub(super) enum PrefilterHit {
    Keyword(usize),
    ExactRule(usize),
}

/// Single-pass 4-way ILP `CompactDfa` (`u16` transitions) for all case-insensitive keywords
/// plus one tiny 4-pattern exact-case Teddy SIMD searcher for tightened len-2 triggers.
pub(super) struct KeywordPrefilter {
    dfa: CompactDfa,
    exact_teddy: Option<PackedSearcher>,
    exact_ac: Option<AhoCorasick>,
    exact_triggers: Vec<ExactTrigger>,
    total_patterns: usize,
}

impl KeywordPrefilter {
    pub(super) fn build(keywords: &[String], exact_triggers: Vec<ExactTrigger>) -> Option<Self> {
        let dfa = CompactDfa::build(keywords)?;
        let (exact_teddy, exact_ac) = if exact_triggers.is_empty() {
            (None, None)
        } else {
            let pats: Vec<&[u8]> = exact_triggers.iter().map(|t| t.literal).collect();
            let teddy = build_teddy(&pats);
            let ac = AhoCorasickBuilder::new()
                .kind(Some(AhoCorasickKind::DFA))
                .build(&pats)
                .or_else(|_| AhoCorasickBuilder::new().build(&pats))
                .ok()?;
            (teddy, Some(ac))
        };
        Some(Self { dfa, exact_teddy, exact_ac, exact_triggers, total_patterns: keywords.len() })
    }

    /// Scans `bytes` directly (zero lowercasing copy), invoking `on_hit` once per matched
    /// keyword or tightened exact-case rule.
    pub(super) fn scan(&self, bytes: &[u8], mut on_hit: impl FnMut(PrefilterHit)) {
        if bytes.is_empty() {
            return;
        }
        let mut seen_pat = BitSet::new(self.total_patterns);
        self.dfa.scan_presence(bytes, &mut seen_pat, &mut |pid| {
            on_hit(PrefilterHit::Keyword(pid));
        });

        if let Some(exact_ac) = &self.exact_ac {
            let scan_from = match &self.exact_teddy {
                Some(teddy) => teddy.find(bytes).map(|m| m.start()),
                None => exact_ac.is_match(bytes).then_some(0),
            };
            if let Some(from) = scan_from
                && let Some(tail) = bytes.get(from..)
            {
                let mut seen_exact = 0u64;
                for m in exact_ac.find_overlapping_iter(tail) {
                    let pat = m.pattern().as_usize();
                    let bit =
                        u32::try_from(pat).ok().and_then(|p| 1u64.checked_shl(p)).unwrap_or(0);
                    if bit != 0 && (seen_exact & bit) != 0 {
                        continue;
                    }
                    let Some(trigger) = self.exact_triggers.get(pat) else { continue };
                    let abs_start = from.wrapping_add(m.start());
                    if trigger.word_boundary_before
                        && abs_start > 0
                        && bytes.get(abs_start.wrapping_sub(1)).is_some_and(|&b| is_ascii_word(b))
                    {
                        continue;
                    }
                    seen_exact |= bit;
                    on_hit(PrefilterHit::ExactRule(trigger.rule_idx));
                }
            }
        }
    }
}
