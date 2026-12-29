use super::*;

/// `scan_heads_from` (used by host adoption folds and checkpoint resumes) and `newest_window`
/// must decode cold segments through `open_segment` instead of opening `.zst` files raw.
#[test]
fn scan_heads_from_and_newest_window_read_cold_segments() {
    let (_home, _sessions, store) = chat(1500);
    let mut before_heads = Vec::new();
    store
        .scan_heads_from(ID, 0, None, &mut |head, pos| {
            before_heads.push((head.seq, pos));
            true
        })
        .unwrap();
    assert_eq!(before_heads.len(), 1500);
    let before_win_full = store.newest_window(ID, u64::MAX, 1200).unwrap();
    let before_win_mid = store.newest_window(ID, 500, 300).unwrap();

    // Pick a record inside a sealed segment that will move cold.
    let (mid_seq, mid_pos) = before_heads[350];
    let mid_pos = mid_pos.expect("LinePos recorded");

    assert!(move_all(&store) >= 3, "expected multiple sealed segments to move cold");
    assert!(
        store
            .segment_files(ID)
            .unwrap()
            .iter()
            .any(|(idx, p)| *idx == mid_pos.segment && is_cold(p)),
        "hinted segment must be cold"
    );

    // 1. Full scan_heads_from(0, None) across cold + hot segments.
    let mut after_heads = Vec::new();
    store
        .scan_heads_from(ID, 0, None, &mut |head, pos| {
            after_heads.push((head.seq, pos));
            true
        })
        .unwrap();
    assert_eq!(after_heads, before_heads, "scan_heads_from dropped records in cold segments");

    // 2. Resuming scan_heads_from with a pre-cold LinePos hint (seq == from).
    let mut hinted_eq = Vec::new();
    store
        .scan_heads_from(ID, mid_seq, Some(mid_pos), &mut |head, pos| {
            hinted_eq.push((head.seq, pos));
            true
        })
        .unwrap();
    assert_eq!(hinted_eq, before_heads[350..], "hinted scan (seq == from) missed cold segment");

    // 3. Resuming scan_heads_from with a pre-cold LinePos hint at checkpoint's last line (seq == from - 1).
    let mut hinted_prev = Vec::new();
    store
        .scan_heads_from(ID, mid_seq + 1, Some(mid_pos), &mut |head, pos| {
            hinted_prev.push((head.seq, pos));
            true
        })
        .unwrap();
    assert_eq!(
        hinted_prev,
        before_heads[351..],
        "hinted scan (seq == from - 1) missed cold segment"
    );

    // 4. newest_window spanning cold segments.
    assert_eq!(store.newest_window(ID, u64::MAX, 1200).unwrap(), before_win_full);
    assert_eq!(store.newest_window(ID, 500, 300).unwrap(), before_win_mid);
}
