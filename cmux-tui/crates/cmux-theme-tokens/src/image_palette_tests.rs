use super::*;

#[test]
fn hsl_round_trips_the_primaries() {
    for hex in [0xFF0000, 0x00FF00, 0x0000FF, 0xFFFF00, 0x00FFFF, 0xFF00FF, 0x808080] {
        let c = Rgb::hex(hex);
        let (h, s, l) = hsl(c);
        assert_eq!(from_hsl(h, s, l).to_hex(), hex, "{hex:06x}");
    }
}

#[test]
fn median_cut_splits_two_tones_by_share() {
    let mut colors = vec![[10u8, 20, 40]; 70];
    colors.extend(vec![[220u8, 110, 30]; 30]);
    let swatches = median_cut(colors, 8);
    assert_eq!(swatches.len(), 2, "{swatches:?}");
    assert_eq!(swatches[0].0.to_hex(), 0x0A1428);
    assert!((swatches[0].1 - 0.7).abs() < 1e-9);
}

/// Test-only copy of the previous sort-based `median_cut` to verify exact
/// multiset/swatch parity against the O(N) histogram-partition implementation.
fn median_cut_sorted_reference(mut colors: Vec<[u8; 3]>, k: usize) -> Vec<(Rgb, f64)> {
    let total = colors.len();
    colors.sort_unstable();
    let mut boxes: Vec<CutBox> = Vec::with_capacity(k);
    boxes.push(CutBox::from_slice(&colors, 0, total));
    while boxes.len() < k {
        let pick = boxes
            .iter()
            .enumerate()
            .filter(|(_, b)| b.end.saturating_sub(b.start) > 1 && b.range > 0)
            .max_by(|(ia, a), (ib, b)| a.score.total_cmp(&b.score).then(ib.cmp(ia)))
            .map(|(i, _)| i);
        let Some(index) = pick else { break };
        let taken = boxes.swap_remove(index);
        let channel = taken.channel;
        let Some(slice) = colors.get_mut(taken.start..taken.end) else { break };
        slice.sort_unstable_by_key(|p| (p.get(channel).copied().unwrap_or(0), *p));
        let value = |i: usize| slice.get(i).and_then(|p| p.get(channel)).copied();
        let half = slice.len() / 2;
        let changes = |i: &usize| *i > 0 && value(*i) != value(i.saturating_sub(1));
        let above = (half..slice.len()).find(changes);
        let below = (1..=half).rev().find(changes);
        let at = match (below, above) {
            (Some(b), Some(a)) => {
                if half.saturating_sub(b) <= a.saturating_sub(half) {
                    b
                } else {
                    a
                }
            }
            (Some(b), None) => b,
            (None, Some(a)) => a,
            (None, None) => break,
        };
        let mid = taken.start.saturating_add(at);
        boxes.push(CutBox::from_slice(&colors, taken.start, mid));
        boxes.push(CutBox::from_slice(&colors, mid, taken.end));
    }
    let mut keyed: Vec<(u32, Rgb, f64)> = boxes
        .iter()
        .filter(|b| b.end > b.start)
        .map(|b| {
            let slice = colors.get(b.start..b.end).unwrap_or_default();
            let n = slice.len() as f64;
            let (mut sr, mut sg, mut sb) = (0u64, 0u64, 0u64);
            for &[r, g, b] in slice {
                sr = sr.saturating_add(u64::from(r));
                sg = sg.saturating_add(u64::from(g));
                sb = sb.saturating_add(u64::from(b));
            }
            let color =
                Rgb::new(sr as f64 / n / 255.0, sg as f64 / n / 255.0, sb as f64 / n / 255.0, 1.0);
            let hex = color.to_hex();
            (hex, Rgb::hex(hex), n / total as f64)
        })
        .collect();
    keyed.sort_unstable_by_key(|&(hex, _, _)| hex);
    keyed.dedup_by(|later, kept| {
        let same = later.0 == kept.0;
        if same {
            kept.2 += later.2;
        }
        same
    });
    keyed.sort_unstable_by(|a, b| b.2.total_cmp(&a.2).then(a.0.cmp(&b.0)));
    keyed.into_iter().map(|(_, rgb, share)| (rgb, share)).collect()
}

#[test]
fn median_cut_histogram_matches_sorted_reference_on_complex_cases() {
    // 1. Multi-color gradient shuffled deterministically (exercises repeated splits up to k=8).
    let mut gradient = Vec::with_capacity(512);
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    for i in 0..512usize {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let r = ((i * 7 + (state >> 56) as usize) % 256) as u8;
        let g = ((i * 13 + ((state >> 48) & 0xff) as usize) % 256) as u8;
        let b = ((i * 29 + ((state >> 40) & 0xff) as usize) % 256) as u8;
        gradient.push([r, g, b]);
    }
    // 2. Equally close median boundaries: 2 at v=10, 4 at v=20, 2 at v=30 (half=4; below=2, above=6).
    let equal_boundary = vec![
        [30, 10, 5],
        [20, 40, 50],
        [10, 200, 100],
        [20, 40, 50],
        [30, 10, 5],
        [20, 45, 55],
        [10, 200, 100],
        [20, 45, 55],
    ];
    // 3. Exact channel range ties across R, G, and B plus identical box score ties.
    let mut channel_ties = Vec::new();
    for _ in 0..16 {
        channel_ties.push([0, 0, 0]);
        channel_ties.push([100, 0, 0]);
        channel_ties.push([0, 100, 0]);
        channel_ties.push([0, 0, 100]);
        channel_ties.push([100, 100, 100]);
    }
    // Rotate to break sorted order.
    channel_ties.rotate_left(17);
    // 4. Uniform single color (zero range, no splits).
    let uniform = vec![[42, 84, 126]; 37];

    for (label, sample) in [
        ("gradient", gradient),
        ("equal_boundary", equal_boundary),
        ("channel_ties", channel_ties),
        ("uniform", uniform),
    ] {
        for k in [1, 2, 4, SWATCHES] {
            let got = median_cut(sample.clone(), k);
            let want = median_cut_sorted_reference(sample.clone(), k);
            assert_eq!(got, want, "median_cut parity mismatch on {label} (k={k})");
        }
    }
}
