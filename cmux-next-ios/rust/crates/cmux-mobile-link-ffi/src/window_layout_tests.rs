use super::*;

/// Window sizes in points: Apple's published simulator sizes, except the
/// foldable's, which are derived (cmuxterm-hq docs/design/ios-foldable.md
/// section 1): the outer screen, and the two candidates for the inner one
/// (Apple's panel pixels / 3, or App Store Connect's screenshot size / 3).
const IPHONE_SE: (f64, f64) = (375.0, 667.0);
const IPHONE_17_PRO: (f64, f64) = (402.0, 874.0);
const IPHONE_17_PRO_MAX: (f64, f64) = (440.0, 956.0);
const IPAD_MINI: (f64, f64) = (744.0, 1133.0);
const FOLD_OUTER: (f64, f64) = (466.0, 678.0);
const FOLD_INNER_PANEL: (f64, f64) = (626.0, 890.0);
const FOLD_INNER_RENDERED: (f64, f64) = (669.0, 951.0);

#[test]
fn every_phone_is_one_pane_and_portrait() {
    for (w, h) in [IPHONE_SE, IPHONE_17_PRO, IPHONE_17_PRO_MAX, FOLD_OUTER] {
        let layout = window_layout(w, h);
        assert!(!layout.unfolded, "{w}x{h}");
        assert!(!layout.two_pane, "{w}x{h}");
        assert_eq!(layout.list_width, w);
        assert_eq!(layout.detail_width, w);
        assert_eq!(layout.overview_columns, 2, "{w}x{h}");
    }
}

#[test]
fn a_landscape_phone_stays_one_pane() {
    let layout = window_layout(IPHONE_17_PRO_MAX.1, IPHONE_17_PRO_MAX.0);
    assert!(!layout.unfolded);
    assert!(!layout.two_pane);
    assert_eq!(layout.overview_columns, 4);
}

#[test]
fn an_ipad_mini_in_portrait_shows_two_panes() {
    let (w, h) = IPAD_MINI;
    let layout = window_layout(w, h);
    assert!(layout.unfolded);
    assert!(layout.two_pane);
    assert_eq!(layout.list_width, 300.0);
    assert_eq!(layout.detail_width, w - 301.0);
    assert_eq!(layout.overview_columns, 2);
}

#[test]
fn the_unfolded_foldable_in_portrait_is_one_wide_pane() {
    for (w, h) in [FOLD_INNER_PANEL, FOLD_INNER_RENDERED] {
        let layout = window_layout(w, h);
        assert!(layout.unfolded, "{w}x{h}");
        assert!(!layout.two_pane, "{w}x{h}");
        assert_eq!(layout.detail_width, w);
        assert_eq!(layout.overview_columns, 3, "{w}x{h}");
    }
}

#[test]
fn the_unfolded_foldable_in_landscape_shows_two_panes() {
    let layout = window_layout(FOLD_INNER_PANEL.1, FOLD_INNER_PANEL.0);
    assert!(layout.two_pane);
    assert_eq!(layout.list_width, 320.0);
    assert_eq!(layout.detail_width, 890.0 - 321.0);
    assert_eq!(layout.overview_columns, 2);
    let rendered = window_layout(FOLD_INNER_RENDERED.1, FOLD_INNER_RENDERED.0);
    assert!(rendered.two_pane);
    assert_eq!(rendered.list_width, 342.0);
    assert_eq!(rendered.overview_columns, 3);
    let mini = window_layout(IPAD_MINI.1, IPAD_MINI.0);
    assert_eq!(mini.list_width, LIST_MAX_WIDTH);
    assert_eq!(mini.overview_columns, 3);
    let wide = window_layout(1400.0, 1000.0);
    assert_eq!(wide.list_width, LIST_MAX_WIDTH);
    assert_eq!(wide.overview_columns, 4);
}

#[test]
fn a_square_window_too_narrow_for_two_panes_is_one_unfolded_pane() {
    let layout = window_layout(650.0, 650.0);
    assert!(layout.unfolded);
    assert!(!layout.two_pane);
    assert_eq!(layout.detail_width, 650.0);
    assert_eq!(layout.overview_columns, 3);
}

#[test]
fn the_detail_never_gets_narrower_than_a_compact_phone() {
    let mut w = TWO_PANE_MIN_WIDTH;
    while w <= 1400.0 {
        let layout = window_layout(w, 1000.0);
        assert!(layout.two_pane);
        assert!(layout.detail_width >= 375.0, "{w}: {}", layout.detail_width);
        assert!((layout.list_width + DIVIDER_WIDTH + layout.detail_width - w).abs() < 1e-9);
        w += 1.0;
    }
}

/// A live fold walks every width; the decision changes exactly once each
/// way, at the threshold, so a resize mid-gesture cannot flicker.
#[test]
fn a_live_resize_crosses_two_panes_once_each_way() {
    let widths: Vec<f64> = (390..=744).chain((390..=744).rev()).map(f64::from).collect();
    let flips = widths
        .windows(2)
        .filter(|pair| window_layout(pair[0], 1000.0).two_pane != window_layout(pair[1], 1000.0).two_pane)
        .count();
    assert_eq!(flips, 2);
}

#[test]
fn an_unknown_size_is_one_pane() {
    for (w, h) in
        [(0.0, 0.0), (f64::NAN, 900.0), (-10.0, 900.0), (f64::INFINITY, f64::INFINITY), (900.0, 0.0)]
    {
        let layout = window_layout(w, h);
        assert!(!layout.two_pane, "{w}x{h}");
        assert!(!layout.unfolded, "{w}x{h}");
        assert_eq!(layout.overview_columns, 2);
    }
}
