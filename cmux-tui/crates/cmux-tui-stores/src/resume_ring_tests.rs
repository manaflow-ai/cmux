use super::*;

#[test]
fn missing_bytes_are_exact_and_the_ring_is_bounded() {
    let ring = ResumeRing::with_budget(8);
    ring.append(b"abcd");
    let stamp = ring.stamp();
    let held = (stamp.nonce, stamp.epoch);
    assert_eq!(ring.missing_after(held, 2).unwrap().0, b"cd");
    assert_eq!(ring.missing_after(held, 4).unwrap().0, b"");
    assert!(ring.missing_after(held, 5).is_none());
    {
        let released = ResumeRing::with_budget(8);
        released.append(b"abcd");
        let before = released.stamp();
        released.release();
        assert_eq!(released.stamp(), before);
        assert_eq!(released.inner.lock().unwrap().bytes.capacity(), 0);
        assert_eq!(released.missing_after((before.nonce, before.epoch), 4).unwrap().0, b"");
        assert!(released.missing_after((before.nonce, before.epoch), 2).is_none());
    }
    ring.append(b"efghij");
    // Ten bytes written, the last eight kept: offsets 2.. resume.
    assert_eq!(ring.missing_after(held, 2).unwrap().0, b"cdefghij");
    assert!(ring.missing_after(held, 1).is_none());
    ring.append(&[b'z'; 100]);
    assert_eq!(ring.stamp().offset, 110);
    assert_eq!(ring.missing_after(held, 102).unwrap().0.len(), 8);
    ring.bump_epoch();
    assert!(ring.missing_after(held, 110).is_none());
    assert!(ring.missing_after((held.0 ^ 1, ring.stamp().epoch), 110).is_none());
}

#[test]
fn a_bounded_resume_refuses_more_missed_bytes_than_its_bound() {
    let ring = ResumeRing::with_budget(64);
    ring.append(b"0123456789");
    let stamp = ring.stamp();
    let held = (stamp.nonce, stamp.epoch);
    assert_eq!(ring.missing_within(held, 6, Some(4)).unwrap().0, b"6789");
    assert!(ring.missing_within(held, 5, Some(4)).is_none());
    assert_eq!(ring.missing_within(held, 10, Some(0)).unwrap().0, b"");
    assert_eq!(ring.missing_within(held, 0, None).unwrap().0.len(), 10);
}

#[test]
fn generation_strings_round_trip() {
    let stamp = StreamStamp { nonce: 0xdead_beef_0123, epoch: 7, offset: 9 };
    assert_eq!(
        StreamStamp::parse_generation(&stamp.generation()),
        Some((stamp.nonce, stamp.epoch))
    );
    assert_eq!(StreamStamp::parse_generation("nope"), None);
}

struct Xorshift64(u64);

impl Xorshift64 {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn gen_range(&mut self, upper: usize) -> usize {
        if upper <= 1 {
            return 0;
        }
        (self.next_u64() as usize) % upper
    }
}

struct NaiveResumeOracle {
    budget: usize,
    bytes: std::collections::VecDeque<u8>,
    end: u64,
    epoch: u64,
}

impl NaiveResumeOracle {
    fn new(budget: usize) -> Self {
        Self { budget, bytes: std::collections::VecDeque::new(), end: 0, epoch: 0 }
    }

    fn append(&mut self, output: &[u8]) {
        self.end += output.len() as u64;
        let tail = output.get(output.len().saturating_sub(self.budget)..).unwrap_or_default();
        self.bytes.extend(tail.iter().copied());
        let over = self.bytes.len().saturating_sub(self.budget);
        if over > 0 {
            self.bytes.drain(..over);
        }
    }

    fn release(&mut self) {
        self.bytes = std::collections::VecDeque::new();
    }

    fn missing_within(&self, offset: u64, max_bytes: Option<u64>) -> Option<Vec<u8>> {
        if offset > self.end {
            return None;
        }
        let start = self.end - self.bytes.len() as u64;
        if offset < start || max_bytes.is_some_and(|max| self.end - offset > max) {
            return None;
        }
        let skip = (offset - start) as usize;
        Some(self.bytes.range(skip..).copied().collect())
    }
}

#[test]
fn differential_byte_ring_matches_vecdeque_oracle_across_random_chunks_and_budgets() {
    let budgets = [0usize, 1, 2, 7, 8, 16, 63, 64, 65, 256, 4096];
    let mut rng = Xorshift64(0x9e37_79b9_7f4a_7c15);

    for &budget in &budgets {
        let ring = ResumeRing::with_budget(budget);
        let mut oracle = NaiveResumeOracle::new(budget);
        let mut next_byte = 0u8;

        for step in 0..80 {
            // Periodically test release() + fresh appends.
            if step == 45 {
                ring.release();
                oracle.release();
                assert_eq!(ring.inner.lock().unwrap().bytes.capacity(), 0);
            }
            if step == 60 {
                ring.bump_epoch();
                oracle.epoch += 1;
            }
            let chunk_len = match rng.gen_range(8) {
                0 => 0,
                1 => 1,
                2 => budget.saturating_sub(1),
                3 => budget,
                4 => budget + 5,
                _ => rng.gen_range(budget.max(4) + 12),
            };
            let mut chunk = Vec::with_capacity(chunk_len);
            for _ in 0..chunk_len {
                chunk.push(next_byte);
                next_byte = next_byte.wrapping_add(1);
            }
            ring.append(&chunk);
            oracle.append(&chunk);

            // Strict peak-capacity invariant: never exceed `budget`.
            let cap = ring.inner.lock().unwrap().bytes.capacity();
            assert!(
                cap <= budget,
                "budget={budget} step={step}: capacity {cap} exceeded budget {budget}"
            );

            let stamp = ring.stamp();
            assert_eq!(stamp.offset, oracle.end);
            assert_eq!(stamp.epoch, oracle.epoch);
            let held = (stamp.nonce, stamp.epoch);
            let start = oracle.end - oracle.bytes.len() as u64;

            // Check edge offsets: before start, start, mid, end-1, end, past end.
            let probe_offsets = [
                start.saturating_sub(1),
                start,
                start + (oracle.bytes.len() as u64) / 2,
                oracle.end.saturating_sub(1),
                oracle.end,
                oracle.end + 1,
            ];
            for &off in &probe_offsets {
                for max_bytes in [None, Some(0), Some(3), Some(budget as u64)] {
                    let fast = ring.missing_within(held, off, max_bytes).map(|(b, _)| b);
                    let naive = oracle.missing_within(off, max_bytes);
                    assert_eq!(
                        fast, naive,
                        "budget={budget} step={step} off={off} max={max_bytes:?}"
                    );
                }
            }
        }
    }
}

#[test]
fn steady_state_4mib_ring_never_exceeds_budget_capacity() {
    let ring = ResumeRing::default();
    let chunk = vec![0xab; 64 * 1024];
    for i in 0..160u8 {
        let mut buf = chunk.clone();
        buf[0] = i;
        buf[64 * 1024 - 1] = i.wrapping_add(1);
        ring.append(&buf);
        let cap = ring.inner.lock().unwrap().bytes.capacity();
        assert!(
            cap <= RESUME_RING_BYTES,
            "capacity {cap} exceeded RESUME_RING_BYTES ({RESUME_RING_BYTES})"
        );
    }
    let cap = ring.inner.lock().unwrap().bytes.capacity();
    assert_eq!(cap, RESUME_RING_BYTES);
    let stamp = ring.stamp();
    assert_eq!(stamp.offset, 160 * 64 * 1024);
    let (tail, end_stamp) = ring
        .missing_within((stamp.nonce, stamp.epoch), stamp.offset - RESUME_RING_BYTES as u64, None)
        .unwrap();
    assert_eq!(tail.len(), RESUME_RING_BYTES);
    assert_eq!(end_stamp, stamp);
    // Oldest surviving 64 KiB chunk is chunk #96 (160 - 64), newest is #159.
    assert_eq!(tail[0], 96);
    assert_eq!(tail[RESUME_RING_BYTES - 1], 160);
}

#[test]
fn generation_stack_formatter_matches_std_format_at_boundaries() {
    let values = [0u64, 1, 9, 10, 15, 16, 255, 0xdead_beef_cafe_babe, u64::MAX - 1, u64::MAX];
    for &nonce in &values {
        for &epoch in &values {
            let stamp = StreamStamp { nonce, epoch, ..Default::default() };
            let formatted = stamp.generation();
            assert_eq!(formatted, format!("{nonce:x}.{epoch}"));
            assert_eq!(StreamStamp::parse_generation(&formatted), Some((nonce, epoch)));
        }
    }
}
