//! Chrome metrics parity (plus SidebarCustomization.swift goldens): ports TopRowAlignmentTests (the PaneChromeMetrics cases; TopRowLine stays
//! with window/top_row), SidebarCardMetricsTests, SidebarBandTokensTests, SignInButtonTests (the
//! metrics cases; the AppKit view cases stay Swift) and ThinScrollerTrackTests
//! (Packages/macOS/CmuxNext/Tests/CmuxNextDesignTests/), case by case.

use cmux_design_core::ops::call;
use cmux_design_core::tokens::chrome::pane::{self, PaneChromeMetrics};
use cmux_design_core::tokens::chrome::sidebar_row::{
    Base, SidebarCardMetrics, SidebarDensity, SidebarRowTokens, SidebarTextSize,
};
use cmux_design_core::tokens::chrome::small_looks::{
    SignInButtonMetrics, ThinScrollerTrack, TrackPart,
};
use cmux_design_core::tokens::chrome::tab_corner;
use cmux_design_core::tokens::density::{DensityPreset, DensityTokens};
use serde_json::{Value, json};
use std::collections::BTreeMap;

fn op(name: &str, request: &Value) -> Value {
    call(&format!("tokens.{name}"), request).unwrap()
}

// MARK: TopRowAlignmentTests.swift

const MODES: [(&str, f64, f64); 5] = [
    ("ultraCompact", 23.0, 21.0),
    ("compact", 28.0, 24.0),
    ("cozy", 31.0, 27.0),
    ("comfortable", 36.0, 30.0),
    ("spacious", 41.0, 35.0),
];
const LIGHTS: [f64; 2] = [16.0, 16.25];
const GUTTER: f64 = 6.0;
const RIM: f64 = 1.0;

fn metrics(strip: f64, tab: f64, padding: f64) -> PaneChromeMetrics {
    PaneChromeMetrics::new(strip, tab, padding, false)
}

/// `TopRowAlignmentTests.card`: `WindowTitlebar.topRowCardTop` in a titled window.
fn card(m: &PaneChromeMetrics, line: f64, scale: f64) -> f64 {
    let c = GUTTER.min(m.card_top(line, RIM, scale)).max(RIM);
    m.even_split_card_top(c, RIM, GUTTER, RIM, scale)
}

#[test]
fn the_top_row_pill_keeps_equal_gaps_above_and_below() {
    for (name, strip, tab) in MODES {
        for scale in [1.0, 2.0] {
            for line in LIGHTS {
                let m = metrics(strip, tab, 0.0);
                let c = card(&m, line, scale);
                let pill = m.pill_top_at(c, RIM, scale);
                let (above, below) = (c - RIM + pill, strip - tab - pill);
                assert_eq!(above, below, "{name} line {line} @{scale}x: card {c}");
                assert!(pill >= 0.0 && pill + tab <= strip, "{name} @{scale}x: inside its strip");
            }
        }
    }
}

#[test]
fn the_pill_reaches_the_lights_line_where_the_card_can_move() {
    for (name, strip, tab) in MODES {
        for scale in [1.0, 2.0] {
            let m = metrics(strip, tab, 0.0);
            let c = card(&m, 16.0, scale);
            let center = m.top_row_pill_center(c, RIM, scale);
            match name {
                "compact" | "cozy" => {
                    assert!((center - 16.0).abs() <= 1.0 / scale, "{name} @{scale}x: {center}");
                }
                "comfortable" | "spacious" => {
                    assert!(center > 16.0 && c <= RIM + 1.0 / scale, "{name} @{scale}x: {center}");
                }
                _ => assert!(c <= GUTTER),
            }
        }
    }
}

#[test]
fn compact_and_comfortable_at_2x() {
    let compact = metrics(28.0, 24.0, 0.0);
    assert_eq!(compact.card_top(16.0, 0.0, 2.0), 4.0);
    assert_eq!(compact.pill_top_at(4.0, 0.0, 2.0), 0.0);
    assert_eq!(compact.top_row_pill_center(4.0, 0.0, 2.0), 16.0);
    let comfortable = metrics(36.0, 30.0, 0.0);
    assert_eq!(comfortable.card_top(16.0, 0.0, 2.0), 0.0);
    assert_eq!(comfortable.pill_top_at(1.0, 0.0, 2.0), 2.5);
}

#[test]
fn the_cards_edge_cases() {
    assert_eq!(metrics(24.0, 24.0, 2.0).card_top(16.0, 0.0, 2.0), 0.0);
    let compact = metrics(28.0, 24.0, 0.0);
    assert_eq!(compact.card_top_keeping_strip_centering(16.0, 2.0), 2.0, "2 + 2 + 24 / 2 = 16");
    assert_eq!(
        compact.even_split_card_top(3.0, 1.0, 3.0, 0.0, 1.0),
        2.0,
        "odd room, no room below the gutter: up"
    );
    assert_eq!(compact.even_split_card_top(3.0, 1.0, 6.0, 0.0, 1.0), 4.0, "odd room: down");
    assert_eq!(compact.even_split_card_top(2.0, 1.0, 6.0, 0.0, 1.0), 2.0, "even room: unchanged");
}

#[test]
fn the_pill_never_leaves_its_strip() {
    for (name, strip, tab) in MODES {
        let m = metrics(strip, tab, 0.0);
        for strip_top in [0.0, 1.0, 2.0, 4.0, 6.0, 8.0, 12.0, 16.0, 24.0] {
            for scale in [1.0, 2.0] {
                let top = m.pill_top_at(strip_top, 0.0, scale);
                assert!(top >= 0.0, "{name} stripTop {strip_top} @{scale}x: {top}");
                assert!(top + tab <= strip, "{name} stripTop {strip_top} @{scale}x: {top}");
            }
        }
    }
}

#[test]
fn a_pill_as_tall_as_its_strip_stays_inside() {
    for scale in [1.0, 2.0] {
        assert_eq!(metrics(24.0, 24.0, 0.0).pill_top_at(0.0, 0.0, scale), 0.0);
        let roomy = metrics(25.0, 24.0, 0.0).pill_top_at(0.0, 0.0, scale);
        assert!((0.0..=1.0).contains(&roomy), "@{scale}x: {roomy}");
    }
}

/// `theTabsLineIsWhereTheStripsOwnPaddingPutsThePills`: `TopRowLine.tabsCenterY` is the pill's
/// center at its own padding (`topRowPillCenter(cardTop: 0)`), which moves nothing.
#[test]
fn the_tabs_line_is_where_the_strips_own_padding_puts_the_pills() {
    for padding in [0.0, 2.0, 6.0, 12.0] {
        for (name, strip, tab) in MODES {
            for scale in [1.0, 2.0] {
                let m = metrics(strip, tab, padding);
                let line = m.top_row_pill_center(0.0, 0.0, scale);
                assert_eq!(m.card_top(line, 0.0, scale), 0.0, "{name} padding {padding} @{scale}x");
                let strip_top = pane::snap(padding, scale);
                assert_eq!(
                    m.pill_top_at(strip_top, 0.0, scale),
                    m.pill_top(scale),
                    "{name} padding {padding} @{scale}x"
                );
            }
        }
    }
}

/// `theVariantsResolveTheirOwnLines`' tabs line: 18 for Comfortable at 2x.
#[test]
fn the_tabs_line_of_comfortable_is_18() {
    assert_eq!(metrics(36.0, 30.0, 0.0).top_row_pill_center(0.0, 0.0, 2.0), 18.0);
}

#[test]
fn the_pane_op_reports_the_pill() {
    let out = op(
        "chrome_pane",
        &json!({"metrics": {"stripHeight": 28, "tabHeight": 24, "panePadding": -3, "outlinedContent": false}, "scale": 2}),
    );
    assert_eq!(out["metrics"]["panePadding"], json!(0.0), "init clamps the padding");
    assert_eq!(out["pillTop"], json!(2.0));
    assert_eq!(out["terminalTextInset"], json!(4.0));
    assert_eq!(
        op(
            "pane_chrome",
            &json!({"metrics": {"stripHeight": 28, "tabHeight": 24, "panePadding": 0, "outlinedContent": false}, "scale": 2})
        )["pillTop"],
        json!(2.0)
    );
}

// MARK: SidebarCardMetricsTests.swift / SidebarBandTokensTests.swift

fn base() -> Base {
    Base {
        row_height: 24.0,
        space1: 2.0,
        space2: 4.0,
        space3: 6.0,
        space4: 8.0,
        corner_radius: 6.0,
        body: 12.0,
        caption: 10.5,
        is_codex_density: false,
        row_corner_radius: None,
    }
}

fn rows(density: SidebarDensity, text: SidebarTextSize) -> SidebarRowTokens {
    SidebarRowTokens::new(density, text, base())
}

#[allow(clippy::too_many_arguments)]
fn card_metrics(
    px: f64,
    py: f64,
    gap: f64,
    r: f64,
    title: f64,
    note: f64,
    bh: f64,
    bpx: f64,
    br: f64,
    close: f64,
) -> SidebarCardMetrics {
    SidebarCardMetrics {
        padding_x: px,
        padding_y: py,
        gap,
        corner_radius: r,
        title_size: title,
        note_size: note,
        button_height: bh,
        button_padding_x: bpx,
        button_radius: br,
        close_side: close,
    }
}

#[test]
fn compact_is_as_tight_as_a_row() {
    let r = rows(SidebarDensity::Compact, SidebarTextSize::Standard);
    assert_eq!(r.row_height(), 24.0);
    assert_eq!(r.horizontal_inset(), 6.0);
    assert_eq!(r.card(), card_metrics(6.0, 4.0, 2.0, 10.0, 12.0, 10.5, 20.0, 6.0, 6.0, 16.0));
}

#[test]
fn comfortable_takes_the_comfortable_rows_room() {
    let r = rows(SidebarDensity::Comfortable, SidebarTextSize::Standard);
    assert_eq!(r.row_height(), 28.0);
    assert_eq!(r.horizontal_inset(), 8.0);
    assert_eq!(r.card(), card_metrics(8.0, 6.0, 4.0, 12.0, 12.0, 10.5, 24.0, 8.0, 6.0, 20.0));
}

#[test]
fn expanded_keeps_compacts_tokens() {
    assert_eq!(
        rows(SidebarDensity::Expanded, SidebarTextSize::Standard).card(),
        rows(SidebarDensity::Compact, SidebarTextSize::Standard).card()
    );
}

#[test]
fn text_size_grows_text_and_button() {
    let c = rows(SidebarDensity::Compact, SidebarTextSize::Large).card();
    assert_eq!(c.title_size, 13.0);
    assert_eq!(c.note_size, 11.5);
    assert_eq!(c.button_height, 23.0);
    assert_eq!(c.padding_y, 4.0);
}

fn sorted(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    let mut v: Vec<(String, String)> =
        pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
    v.sort();
    v
}

#[test]
fn row_css_variables_are_the_list_rows_in_page_pixels() {
    let codex_base =
        Base { row_height: 28.0, body: 13.0, caption: 11.0, is_codex_density: true, ..base() };
    let codex =
        SidebarRowTokens::new(SidebarDensity::Compact, SidebarTextSize::Standard, codex_base)
            .row_css_variables(1.0);
    assert_eq!(
        codex,
        sorted(&[
            ("--cmux-sidebar-row-height", "30px"),
            // SidebarCardMetricsTests.swift expects 8px (and 3px below) here, but SidebarRowTokens.swift's
            // `listRowCornerRadius` is `(30 * 8 / 28).rounded()`, which is 9. The port follows the
            // Swift code; PR B settles the Swift test.
            ("--cmux-sidebar-row-radius", "9px"),
            ("--cmux-sidebar-row-inset", "8px"),
            ("--cmux-sidebar-row-font-size", "13px"),
            ("--cmux-sidebar-row-gap", "2px"),
        ])
    );
    let compact = rows(SidebarDensity::Compact, SidebarTextSize::Standard).row_css_variables(2.0);
    assert_eq!(
        compact,
        sorted(&[
            ("--cmux-sidebar-row-height", "12px"),
            // The Swift test says 3px; the Swift code gives (24 * 8 / 28).rounded() / 2 = 3.5px.
            ("--cmux-sidebar-row-radius", "3.5px"),
            ("--cmux-sidebar-row-inset", "3px"),
            ("--cmux-sidebar-row-font-size", "6px"),
            ("--cmux-sidebar-row-gap", "1px"),
        ])
    );
}

#[test]
fn css_variables_are_in_page_pixels() {
    let c = rows(SidebarDensity::Compact, SidebarTextSize::Standard).card();
    let one: BTreeMap<String, String> = c.css_variables(1.0).into_iter().collect();
    for (k, v) in [
        ("--cmux-sidebar-card-padding-x", "6px"),
        ("--cmux-sidebar-card-padding-y", "4px"),
        ("--cmux-sidebar-card-gap", "2px"),
        ("--cmux-sidebar-card-radius", "10px"),
        ("--cmux-sidebar-card-title", "12px"),
        ("--cmux-sidebar-card-note", "10.5px"),
        ("--cmux-sidebar-card-button", "20px"),
        ("--cmux-sidebar-card-button-padding-x", "6px"),
        ("--cmux-sidebar-card-button-radius", "6px"),
        ("--cmux-sidebar-card-close", "16px"),
    ] {
        assert_eq!(one.get(k).map(String::as_str), Some(v), "{k}");
    }
    let two: BTreeMap<String, String> = c.css_variables(2.0).into_iter().collect();
    assert_eq!(two["--cmux-sidebar-card-button"], "10px");
}

#[test]
fn expanded_band_rows_are_comfortable_rows() {
    for text in SidebarTextSize::ALL {
        let expanded = rows(SidebarDensity::Expanded, text);
        let comfortable = rows(SidebarDensity::Comfortable, text);
        assert_eq!(expanded.band().row_height(), comfortable.row_height());
        assert!(expanded.band().row_height() > expanded.row_height());
    }
}

#[test]
fn expanded_hover_card_is_comfortable_card() {
    for text in SidebarTextSize::ALL {
        assert_eq!(
            rows(SidebarDensity::Expanded, text).hover_card(),
            rows(SidebarDensity::Comfortable, text).hover_card()
        );
    }
}

#[test]
fn compact_and_comfortable_keep_their_own_band() {
    for density in [SidebarDensity::Compact, SidebarDensity::Comfortable] {
        for text in SidebarTextSize::ALL {
            let t = rows(density, text);
            assert_eq!(t.band(), t);
        }
    }
}

#[test]
fn expanded_list_rows_keep_the_app_row() {
    assert_eq!(rows(SidebarDensity::Expanded, SidebarTextSize::Standard).row_height(), 24.0);
    assert_eq!(rows(SidebarDensity::Expanded, SidebarTextSize::Standard).horizontal_inset(), 6.0);
}

#[test]
fn the_sidebar_row_op_carries_the_card() {
    let req = json!({"density": "compact", "textSize": "default", "base": {"rowHeight": 24, "space1": 2, "space2": 4, "space3": 6, "space4": 8, "cornerRadius": 6, "body": 12, "caption": 10.5}});
    let out = op("chrome_sidebar_row", &req);
    assert_eq!(out["rowHeight"], json!(24.0));
    assert_eq!(out["card"]["closeSide"], json!(16.0));
    assert_eq!(op("sidebar_row", &req), out);
    assert_eq!(op("sidebar_hover_card", &req), out["hoverCard"]);
}

// MARK: SignInButtonTests.swift

fn same(a: SignInButtonMetrics, height: f64, padding_x: f64, corner: f64, text: f64) {
    assert_eq!((a.height, a.padding_x, a.corner_radius), (height, padding_x, corner), "{a:?}");
    assert!((a.text_size - text).abs() < 0.01, "{a:?}");
}

fn custom(id: &str, level: f64, spacing: f64, tokens: &[(&str, f64)]) -> DensityTokens {
    let map = tokens.iter().map(|(k, v)| (k.to_string(), *v)).collect();
    DensityTokens::new(id, id, None, level, spacing, None, map)
}

#[test]
fn compact_is_a_controls_size() {
    same(SignInButtonMetrics::new(DensityPreset::Compact.tokens(), 6.0, 1.0), 25.0, 9.0, 6.0, 12.6);
}

#[test]
fn level_one_is_a_comfortable_controls_size() {
    same(
        SignInButtonMetrics::new(&custom("comfortable", 1.0, 1.0, &[]), 7.0, 1.0),
        30.0,
        10.0,
        7.0,
        13.0,
    );
}

#[test]
fn denser_and_roomier_levels_follow() {
    same(
        SignInButtonMetrics::new(DensityPreset::UltraCompact.tokens(), 6.0, 1.0),
        22.0,
        8.0,
        6.0,
        11.2,
    );
    same(
        SignInButtonMetrics::new(&custom("roomy", 1.75, 1.25, &[]), 8.0, 1.0),
        35.0,
        13.0,
        8.0,
        14.0,
    );
}

#[test]
fn exact_control_height_wins() {
    let tight = custom("tight", 0.0, 1.0, &[("controlHeight", 22.0)]);
    assert_eq!(SignInButtonMetrics::new(&tight, 6.0, 1.0).height, 22.0);
}

// MARK: ThinScrollerTrackTests.swift

const TRACK: ThinScrollerTrack =
    ThinScrollerTrack { slot_start: 0.0, slot_length: 200.0, knob_start: 30.0, knob_length: 50.0 };

#[test]
fn a_press_lands_before_on_or_after_the_knob_half_open() {
    assert_eq!(TRACK.part(29.9), TrackPart::Before);
    assert_eq!(TRACK.part(30.0), TrackPart::Knob);
    assert_eq!(TRACK.part(79.9), TrackPart::Knob);
    assert_eq!(TRACK.part(80.0), TrackPart::After);
}

#[test]
fn the_value_puts_the_knob_start_where_the_drag_takes_it() {
    assert_eq!(TRACK.travel(), 150.0);
    assert_eq!(TRACK.value(0.0), 0.0);
    assert_eq!(TRACK.value(75.0), 0.5);
    assert_eq!(TRACK.value(150.0), 1.0);
    assert_eq!(TRACK.value(-40.0), 0.0);
    assert_eq!(TRACK.value(400.0), 1.0);
}

#[test]
fn a_jump_centers_the_knob_on_the_press() {
    assert_eq!(TRACK.value_centered(100.0), 0.5);
    assert_eq!(TRACK.value_centered(5.0), 0.0);
}

#[test]
fn a_knob_as_long_as_the_slot_has_no_travel() {
    let full = ThinScrollerTrack {
        slot_start: 0.0,
        slot_length: 100.0,
        knob_start: 0.0,
        knob_length: 100.0,
    };
    assert_eq!(full.value(30.0), 0.0);
}

#[test]
fn the_scroller_op_answers_each_question() {
    let out = op(
        "chrome_scroller_track",
        &json!({"track": {"slotStart": 0, "slotLength": 200, "knobStart": 30, "knobLength": 50}, "position": 80, "knobStart": 75, "centeredAt": 100}),
    );
    assert_eq!(out, json!({"travel": 150.0, "part": "after", "value": 0.5, "centered": 0.5}));
}

// MARK: Goldens: TabCornerRadius.swift, HeliumCorners.swift, small looks

/// HeliumCorners.swift: Helium's fixed 8 pt tab corner.
#[test]
fn helium_tab_corner_is_8() {
    assert_eq!(tab_corner::HELIUM_TAB_CORNER_RADIUS, 8.0);
}

/// TabCornerRadius.swift `chipCornerRadius`: the item corner, at most a quarter of the chip.
#[test]
fn a_chip_corner_is_at_most_a_quarter_of_its_height() {
    assert_eq!(tab_corner::chip_corner_radius(6.0, 16.0), 4.0);
    assert_eq!(tab_corner::chip_corner_radius(3.0, 16.0), 3.0);
}

/// GooeyTabs.swift / TitleAreaTone.swift: gooey tabs force the subtle tone.
#[test]
fn gooey_tabs_take_the_subtle_tone() {
    assert_eq!(
        op(
            "chrome_effective_title_area_tone",
            &json!({"titleAreaTone": "oneColor", "gooeyTabs": "subtle"})
        ),
        json!("subtleTone")
    );
    assert_eq!(
        op(
            "chrome_effective_title_area_tone",
            &json!({"titleAreaTone": "oneColor", "gooeyTabs": "off"})
        ),
        json!("oneColor")
    );
    let looks = op("small_looks", &json!({}));
    assert_eq!(looks["titleAreaSubtleShare"], json!(0.5));
}

// MARK: SidebarCustomization.swift SidebarRowDecoration.parse

#[test]
fn a_decoration_reads_its_row_and_props() {
    let out = op(
        "chrome_sidebar_row_decoration",
        &json!({"props": {"row": "w1", "icon": "star", "weight": "bold", "indicator": "dot", "badge": "hi"}}),
    );
    assert_eq!(
        out,
        json!({"row": "w1", "decoration": {"icon": "star", "weight": "bold", "indicator": "dot", "badge": "hi", "glyph": null}})
    );
    let titled = op(
        "chrome_sidebar_row_decoration",
        &json!({"props": {"row": "", "title": "Docs", "weight": "heavy", "indicator": "default"}}),
    );
    assert_eq!(titled["row"], json!("title:Docs"));
    assert_eq!(titled["decoration"]["weight"], Value::Null, "unknown values are ignored");
    assert_eq!(
        titled["decoration"]["indicator"],
        Value::Null,
        "default keeps the shared indicator"
    );
    assert_eq!(op("chrome_sidebar_row_decoration", &json!({"props": {"icon": "x"}})), Value::Null);
}

#[test]
fn decoration_text_caps_count_characters() {
    use cmux_design_core::tokens::chrome::decoration::prefix;
    let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    assert_eq!(prefix(&family.repeat(3), 1), family, "one emoji is one Character");
    let long = "b".repeat(50);
    let out = op("chrome_sidebar_row_decoration", &json!({"props": {"row": "w", "badge": long}}));
    assert_eq!(out["decoration"]["badge"], json!("b".repeat(40)));
}
