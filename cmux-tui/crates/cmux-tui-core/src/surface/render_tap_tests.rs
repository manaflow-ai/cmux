use super::*;
use ghostty_vt::{RenderState, Terminal};
use std::hint::black_box;
use std::time::Instant;

/// Exact pre-optimization `PendingRenderFrame` kept as a differential oracle
/// and same-harness benchmark baseline.
struct NaivePendingRenderFrame {
    latest: Arc<SurfaceRenderFrame>,
    dirty: Dirty,
    dirty_rows: Vec<u16>,
}

impl NaivePendingRenderFrame {
    fn new(latest: Arc<SurfaceRenderFrame>) -> Self {
        Self { dirty: latest.frame.dirty, dirty_rows: latest.frame.dirty_rows.clone(), latest }
    }

    fn coalesce(&mut self, latest: Arc<SurfaceRenderFrame>) {
        if self.dirty == Dirty::Full
            || latest.frame.dirty == Dirty::Full
            || self.latest.frame.size != latest.frame.size
        {
            self.dirty = Dirty::Full;
            self.dirty_rows = (0..latest.frame.size.1).collect();
        } else {
            self.dirty_rows.extend(latest.frame.dirty_rows.iter().copied());
            self.dirty_rows.sort_unstable();
            self.dirty_rows.dedup();
            self.dirty =
                if self.dirty_rows.is_empty() { latest.frame.dirty } else { Dirty::Partial };
        }
        self.latest = latest;
    }

    fn into_frame(self) -> Arc<SurfaceRenderFrame> {
        if self.dirty == self.latest.frame.dirty && self.dirty_rows == self.latest.frame.dirty_rows
        {
            return self.latest;
        }
        let mut combined = (*self.latest).clone();
        combined.frame.dirty = self.dirty;
        combined.frame.dirty_rows = self.dirty_rows;
        Arc::new(combined)
    }
}

struct Xorshift64(u64);

impl Xorshift64 {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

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

fn template_frame() -> SurfaceRenderFrame {
    let mut term = Terminal::new(8, 2, 0, ghostty_vt::Callbacks::default()).expect("tiny terminal");
    let mut state = RenderState::new().expect("render state");
    state.update(&mut term).expect("render state update");
    let frame = state.build_frame().expect("build frame");
    SurfaceRenderFrame {
        frame,
        content_generation: 0,
        scrollback_rows: 0,
        history_epoch: 1,
        pointer_semantics: term.pointer_semantic_snapshot(),
        palette_colors: [Rgb::default(); 256],
        palette_overridden: [false; 256],
    }
}

fn make_frame(
    template: &SurfaceRenderFrame,
    generation: u64,
    size: (u16, u16),
    dirty: Dirty,
    dirty_rows: Vec<u16>,
) -> Arc<SurfaceRenderFrame> {
    let mut f = template.clone();
    f.content_generation = generation;
    f.frame.seq = generation;
    f.frame.size = size;
    f.frame.dirty = dirty;
    f.frame.dirty_rows = dirty_rows;
    Arc::new(f)
}

#[test]
fn dirty_row_bitset_word_boundaries_and_overflow() {
    let mut inline_only = DirtyRowBitset::new();
    assert!(inline_only.is_empty());
    assert_eq!(inline_only.count_ones(), 0);
    assert_eq!(inline_only.to_sorted_vec(), Vec::<u16>::new());

    let inline_edges = [127, 64, 63, 0, 1, 62, 65, 126, 63, 0, 127];
    inline_only.extend_rows(&inline_edges);
    assert_eq!(
        inline_only.overflow_capacity_words(),
        0,
        "rows < {INLINE_BITSET_ROWS} must never allocate overflow"
    );
    let expected_inline = vec![0, 1, 62, 63, 64, 65, 126, 127];
    assert_eq!(inline_only.count_ones(), expected_inline.len());
    assert_eq!(inline_only.to_sorted_vec(), expected_inline);
    assert!(inline_only.matches_sorted_unique(&expected_inline));
    assert!(!inline_only.matches_sorted_unique(&[0, 1, 62, 63, 64, 65, 127, 126]));
    assert!(!inline_only.matches_sorted_unique(&[0, 1, 62, 63, 64, 65, 126, 126]));
    assert!(!inline_only.matches_sorted_unique(&[0, 1, 62, 63, 64, 65, 126]));

    let mut spilled = DirtyRowBitset::new();
    let edges = [u16::MAX, 1024, 512, 511, 256, 255, 129, 128, 127, 65, 64, 63, 0, 128, u16::MAX];
    spilled.extend_rows(&edges);
    let expected = vec![0, 63, 64, 65, 127, 128, 129, 255, 256, 511, 512, 1024, u16::MAX];
    assert_eq!(spilled.count_ones(), expected.len());
    assert_eq!(spilled.to_sorted_vec(), expected);
    assert!(spilled.matches_sorted_unique(&expected));
    assert!(!spilled.is_empty());
}

#[test]
fn differential_pending_render_frame_matches_naive_across_random_and_edge_sequences() {
    let template = template_frame();
    let heights: [u16; 11] = [0, 1, 24, 63, 64, 65, 127, 128, 129, 256, 512];

    let check_sequence = |label: &str, frames: &[Arc<SurfaceRenderFrame>]| {
        assert!(!frames.is_empty());
        let mut fast = PendingRenderFrame::new(frames[0].clone());
        let mut naive = NaivePendingRenderFrame::new(frames[0].clone());
        for frame in &frames[1..] {
            fast.coalesce(frame.clone());
            naive.coalesce(frame.clone());
        }
        let last = frames.last().unwrap();
        let fast_out = fast.into_frame();
        let naive_out = naive.into_frame();
        assert_eq!(fast_out.frame.dirty, naive_out.frame.dirty, "{label}: dirty mismatch");
        assert_eq!(
            fast_out.frame.dirty_rows, naive_out.frame.dirty_rows,
            "{label}: dirty_rows mismatch"
        );
        assert_eq!(
            fast_out.content_generation, naive_out.content_generation,
            "{label}: generation mismatch"
        );
        assert_eq!(
            Arc::ptr_eq(&fast_out, last),
            Arc::ptr_eq(&naive_out, last),
            "{label}: Arc reuse mismatch"
        );
    };

    // Deterministic edge sequences.
    let edge_cases: Vec<(&str, Vec<Arc<SurfaceRenderFrame>>)> = vec![
        ("single_clean", vec![make_frame(&template, 1, (80, 24), Dirty::Clean, vec![])]),
        ("single_partial", vec![make_frame(&template, 1, (80, 64), Dirty::Partial, vec![0, 63])]),
        ("single_full", vec![make_frame(&template, 1, (80, 64), Dirty::Full, (0..64).collect())]),
        (
            "clean_then_clean",
            vec![
                make_frame(&template, 1, (80, 24), Dirty::Clean, vec![]),
                make_frame(&template, 2, (80, 24), Dirty::Clean, vec![]),
            ],
        ),
        (
            "partial_empty_then_clean",
            vec![
                make_frame(&template, 1, (80, 24), Dirty::Partial, vec![]),
                make_frame(&template, 2, (80, 24), Dirty::Clean, vec![]),
            ],
        ),
        (
            "partial_then_clean_keeps_partial",
            vec![
                make_frame(&template, 1, (80, 24), Dirty::Partial, vec![3, 7]),
                make_frame(&template, 2, (80, 24), Dirty::Clean, vec![]),
            ],
        ),
        (
            "partial_subsumed_by_latest_reuses_arc",
            vec![
                make_frame(&template, 1, (80, 129), Dirty::Partial, vec![0, 63, 128]),
                make_frame(&template, 2, (80, 129), Dirty::Partial, vec![0, 63, 64, 128]),
            ],
        ),
        (
            "unsorted_duplicate_latest_materializes_sorted",
            vec![
                make_frame(&template, 1, (80, 128), Dirty::Clean, vec![]),
                make_frame(&template, 2, (80, 128), Dirty::Partial, vec![64, 63, 64, 0]),
            ],
        ),
        (
            "resize_upgrades_to_full_and_matches_zero_rows",
            vec![
                make_frame(&template, 1, (80, 24), Dirty::Partial, vec![1]),
                make_frame(&template, 2, (80, 0), Dirty::Full, vec![]),
            ],
        ),
        (
            "partial_then_full_reuses_arc_when_full_is_exact",
            vec![
                make_frame(&template, 1, (80, 65), Dirty::Partial, vec![1, 64]),
                make_frame(&template, 2, (80, 65), Dirty::Full, (0..65).collect()),
            ],
        ),
        (
            "full_then_partial_stays_full",
            vec![
                make_frame(&template, 1, (80, 65), Dirty::Full, (0..65).collect()),
                make_frame(&template, 2, (80, 65), Dirty::Partial, vec![1, 64]),
            ],
        ),
    ];
    for (label, seq) in &edge_cases {
        check_sequence(label, seq);
    }

    // 500 randomized sequences covering word boundaries, resizes, and all dirty transitions.
    let mut rng = Xorshift64::new(0x5eed_c0de_cafe_babe);
    for case in 0..500 {
        let len = 1 + rng.gen_range(24);
        let mut size = (80u16, heights[rng.gen_range(heights.len())]);
        let mut frames = Vec::with_capacity(len);
        for step in 0..len {
            if step > 0 && rng.gen_range(12) == 0 {
                size = (80 + rng.gen_range(40) as u16, heights[rng.gen_range(heights.len())]);
            }
            let dirty = match rng.gen_range(10) {
                0..=1 => Dirty::Clean,
                2 => Dirty::Full,
                _ => Dirty::Partial,
            };
            let rows = match dirty {
                Dirty::Clean => {
                    if rng.gen_range(16) == 0 && size.1 > 0 {
                        vec![rng.gen_range(usize::from(size.1)) as u16]
                    } else {
                        Vec::new()
                    }
                }
                Dirty::Full => {
                    if rng.gen_range(4) == 0 {
                        Vec::new()
                    } else {
                        (0..size.1).collect()
                    }
                }
                Dirty::Partial => {
                    let count = rng.gen_range(16);
                    let mut v = Vec::with_capacity(count);
                    for _ in 0..count {
                        let r = if size.1 == 0 {
                            0
                        } else if rng.gen_range(3) == 0 {
                            let boundary_pool =
                                [0u16, 62, 63, 64, 65, 126, 127, 128, 129, 255, 256];
                            let pick = boundary_pool[rng.gen_range(boundary_pool.len())];
                            pick.min(size.1 - 1)
                        } else {
                            rng.gen_range(usize::from(size.1)) as u16
                        };
                        v.push(r);
                    }
                    if rng.gen_range(3) != 0 {
                        v.sort_unstable();
                        v.dedup();
                    }
                    v
                }
            };
            frames.push(make_frame(&template, (step + 1) as u64, size, dirty, rows));
        }
        check_sequence(&format!("random_case_{case}"), &frames);
    }
}

#[test]
fn adversarial_worst_case_coalesce_bounded_memory_and_no_cliff() {
    let template = template_frame();
    // Worst-case reverse-ordered scattered bursts on 128-row (inline) and 512-row (spilled) grids.
    for &(height, max_overflow_words) in &[(128u16, 0usize), (512u16, 6usize)] {
        let burst: Vec<Arc<SurfaceRenderFrame>> = (0..64u64)
            .map(|i| {
                let mut rows = Vec::with_capacity(32);
                for k in (0..32u16).rev() {
                    rows.push(((k * 13 + i as u16 * 7) % height) as u16);
                }
                make_frame(&template, i + 1, (120, height), Dirty::Partial, rows)
            })
            .collect();

        let started = Instant::now();
        for _ in 0..500 {
            let mut pending = PendingRenderFrame::new(burst[0].clone());
            for frame in &burst[1..] {
                pending.coalesce(frame.clone());
            }
            if let CoalescedDirty::Partial(ref bs) = pending.dirty {
                assert!(
                    bs.overflow_len_words() <= max_overflow_words,
                    "height={height}: overflow len {} exceeded bound {max_overflow_words}",
                    bs.overflow_len_words()
                );
                assert!(
                    bs.overflow_capacity_words() <= max_overflow_words * 2,
                    "height={height}: overflow capacity {} exceeded 2x bound {}",
                    bs.overflow_capacity_words(),
                    max_overflow_words * 2
                );
            }
            let out = pending.into_frame();
            assert_eq!(out.frame.dirty, Dirty::Partial);
            assert!(out.frame.dirty_rows.windows(2).all(|w| w[0] < w[1]));
        }
        let elapsed = started.elapsed();
        assert!(
            elapsed.as_secs() < 5,
            "height={height}: adversarial 500x64-frame coalesce took {elapsed:?}"
        );
    }
}

fn percentile_ns(samples: &mut [u128], pct: usize) -> u128 {
    samples.sort_unstable();
    let idx = (samples.len().saturating_sub(1) * pct) / 100;
    samples[idx]
}

#[test]
#[ignore = "same-harness before/after microbenchmark; run in --release -- --ignored --nocapture"]
fn bench_render_tap_coalesce_before_after() {
    let template = template_frame();

    // Scenario 1: Keeping-up stream (1000 single-frame push+drain cycles, 8 dirty rows each).
    let single_frames: Vec<Arc<SurfaceRenderFrame>> = (0..1000u64)
        .map(|i| {
            make_frame(
                &template,
                i + 1,
                (120, 64),
                Dirty::Partial,
                vec![0, 4, 8, 12, 16, 20, 24, 28],
            )
        })
        .collect();

    // Scenario 2: 64-frame partial burst on 64-row grid (8 scattered dirty rows per frame).
    let burst_64: Vec<Arc<SurfaceRenderFrame>> = (0..64u64)
        .map(|i| {
            let mut rows: Vec<u16> = (0..8u16).map(|k| (i as u16 * 5 + k * 7) % 64).collect();
            rows.sort_unstable();
            rows.dedup();
            make_frame(&template, i + 1, (120, 64), Dirty::Partial, rows)
        })
        .collect();

    // Scenario 3: 64-frame partial burst on 256-row tall grid (32 scattered dirty rows per frame).
    let burst_256: Vec<Arc<SurfaceRenderFrame>> = (0..64u64)
        .map(|i| {
            let mut rows: Vec<u16> = (0..32u16).map(|k| (i as u16 * 11 + k * 7) % 256).collect();
            rows.sort_unstable();
            rows.dedup();
            make_frame(&template, i + 1, (160, 256), Dirty::Partial, rows)
        })
        .collect();

    // Scenario 4: 64-frame Dirty::Full burst on 64-row grid.
    let burst_full: Vec<Arc<SurfaceRenderFrame>> = (0..64u64)
        .map(|i| make_frame(&template, i + 1, (120, 64), Dirty::Full, (0..64).collect()))
        .collect();

    let run_bench = |name: &str,
                     rounds: usize,
                     naive_fn: &dyn Fn() -> usize,
                     fast_fn: &dyn Fn() -> usize| {
        // Warmup
        for _ in 0..10 {
            black_box(naive_fn());
            black_box(fast_fn());
        }
        let mut naive_ns = Vec::with_capacity(rounds);
        let mut fast_ns = Vec::with_capacity(rounds);
        for _ in 0..rounds {
            let t0 = Instant::now();
            black_box(naive_fn());
            naive_ns.push(t0.elapsed().as_nanos());

            let t1 = Instant::now();
            black_box(fast_fn());
            fast_ns.push(t1.elapsed().as_nanos());
        }
        let n_p50 = percentile_ns(&mut naive_ns, 50);
        let n_p99 = percentile_ns(&mut naive_ns, 99);
        let f_p50 = percentile_ns(&mut fast_ns, 50);
        let f_p99 = percentile_ns(&mut fast_ns, 99);
        let speedup = n_p50 as f64 / f_p50.max(1) as f64;
        println!(
            "BENCH {name}: naive p50={n_p50}ns p99={n_p99}ns | fast p50={f_p50}ns p99={f_p99}ns | speedup={speedup:.2}x"
        );
    };

    run_bench(
        "keeping_up_1000_frames",
        200,
        &|| {
            let mut sum = 0usize;
            for f in &single_frames {
                let p = NaivePendingRenderFrame::new(f.clone());
                sum += p.into_frame().frame.dirty_rows.len();
            }
            sum
        },
        &|| {
            let mut sum = 0usize;
            for f in &single_frames {
                let p = PendingRenderFrame::new(f.clone());
                sum += p.into_frame().frame.dirty_rows.len();
            }
            sum
        },
    );

    run_bench(
        "partial_burst_64x8_on_64rows",
        500,
        &|| {
            let mut p = NaivePendingRenderFrame::new(burst_64[0].clone());
            for f in &burst_64[1..] {
                p.coalesce(f.clone());
            }
            p.into_frame().frame.dirty_rows.len()
        },
        &|| {
            let mut p = PendingRenderFrame::new(burst_64[0].clone());
            for f in &burst_64[1..] {
                p.coalesce(f.clone());
            }
            p.into_frame().frame.dirty_rows.len()
        },
    );

    run_bench(
        "partial_burst_64x32_on_256rows",
        500,
        &|| {
            let mut p = NaivePendingRenderFrame::new(burst_256[0].clone());
            for f in &burst_256[1..] {
                p.coalesce(f.clone());
            }
            p.into_frame().frame.dirty_rows.len()
        },
        &|| {
            let mut p = PendingRenderFrame::new(burst_256[0].clone());
            for f in &burst_256[1..] {
                p.coalesce(f.clone());
            }
            p.into_frame().frame.dirty_rows.len()
        },
    );

    run_bench(
        "full_burst_64_on_64rows",
        500,
        &|| {
            let mut p = NaivePendingRenderFrame::new(burst_full[0].clone());
            for f in &burst_full[1..] {
                p.coalesce(f.clone());
            }
            p.into_frame().frame.dirty_rows.len()
        },
        &|| {
            let mut p = PendingRenderFrame::new(burst_full[0].clone());
            for f in &burst_full[1..] {
                p.coalesce(f.clone());
            }
            p.into_frame().frame.dirty_rows.len()
        },
    );

    // Exact dirty-metadata heap allocation & peak byte accounting per scenario.
    let measure_allocs = |name: &str, frames: &[Arc<SurfaceRenderFrame>], single_step: bool| {
        let mut naive_allocs = 0usize;
        let mut naive_peak_bytes = 0usize;
        let mut fast_allocs = 0usize;
        let mut fast_peak_bytes = 0usize;

        if single_step {
            for f in frames {
                let np = NaivePendingRenderFrame::new(f.clone());
                if np.dirty_rows.capacity() > 0 {
                    naive_allocs += 1;
                    naive_peak_bytes = naive_peak_bytes.max(np.dirty_rows.capacity() * 2);
                }
                let _ = np.into_frame();

                let fp = PendingRenderFrame::new(f.clone());
                let _ = fp.into_frame();
            }
        } else {
            let mut np = NaivePendingRenderFrame::new(frames[0].clone());
            let mut prev_ptr = np.dirty_rows.as_ptr();
            let mut prev_cap = np.dirty_rows.capacity();
            if prev_cap > 0 {
                naive_allocs += 1;
                naive_peak_bytes = naive_peak_bytes.max(prev_cap * 2);
            }
            for f in &frames[1..] {
                np.coalesce(f.clone());
                let cur_ptr = np.dirty_rows.as_ptr();
                let cur_cap = np.dirty_rows.capacity();
                if cur_cap > 0 && (cur_ptr != prev_ptr || cur_cap != prev_cap) {
                    naive_allocs += 1;
                }
                naive_peak_bytes = naive_peak_bytes.max(cur_cap * 2);
                prev_ptr = cur_ptr;
                prev_cap = cur_cap;
            }
            let last = frames.last().unwrap();
            let nout = np.into_frame();
            if !Arc::ptr_eq(&nout, last) {
                naive_allocs += 1;
            }

            let mut fp = PendingRenderFrame::new(frames[0].clone());
            let mut fprev_cap = 0usize;
            for f in &frames[1..] {
                fp.coalesce(f.clone());
                if let CoalescedDirty::Partial(ref bs) = fp.dirty {
                    let cap = bs.overflow_capacity_words();
                    if cap > fprev_cap {
                        fast_allocs += 1;
                        fprev_cap = cap;
                    }
                    fast_peak_bytes = fast_peak_bytes.max(cap * 8);
                }
            }
            let fout = fp.into_frame();
            if !Arc::ptr_eq(&fout, last) {
                if fout.frame.dirty_rows.capacity() > 0 {
                    fast_allocs += 1;
                    fast_peak_bytes = fast_peak_bytes.max(fout.frame.dirty_rows.capacity() * 2);
                }
                fast_allocs += 1;
            }
        }
        println!(
            "ALLOC {name}: naive allocs={naive_allocs} peak_bytes={naive_peak_bytes}B | fast allocs={fast_allocs} peak_bytes={fast_peak_bytes}B"
        );
    };

    measure_allocs("keeping_up_1000_frames", &single_frames, true);
    measure_allocs("partial_burst_64x8_on_64rows", &burst_64, false);
    measure_allocs("partial_burst_64x32_on_256rows", &burst_256, false);
    measure_allocs("full_burst_64_on_64rows", &burst_full, false);
}
