//! Settings parity: ports InterfaceScaleScriptTests (the script text cases; the JavaScriptCore
//! run stays Swift) and DensityTokensTests' `customGlyphsStillUseTheIconGrid`
//! (Packages/macOS/CmuxNext/Tests/CmuxNextDesignTests/), plus goldens that cite DesignSettings.swift
//! (`MetricKey`, `allowedRange`, `setOverride`, the clamps, `composerScript`) and MetricTunables.swift.

use cmux_design_core::ops::call;
use cmux_design_core::tokens::density::{DensityPreset, DensityTokens};
use cmux_design_core::tokens::settings::format::{format_g, swift_double};
use cmux_design_core::tokens::settings::keys::{self, METRIC_KEYS};
use cmux_design_core::tokens::settings::script::{self, ScriptInputs};
use cmux_design_core::tokens::settings::tunables::{self, ICON_SCALE, Live, METRICS};
use serde_json::{Value, json};
use std::collections::BTreeMap;

fn op(name: &str, request: &Value) -> Value {
    call(&format!("tokens.{name}"), request).unwrap()
}

fn inputs(ui_scale: f64, page_zoom: Option<f64>) -> ScriptInputs {
    serde_json::from_value(json!({
        "pageScale": 1.0, "pageDensityScale": 0.9, "pageDensityTextScale": 0.95,
        "pageChatTextScale": 1.0, "pageRowTextScale": 1.0, "pageRowIconScale": 1.0,
        "uiScale": ui_scale, "pageZoom": page_zoom,
    }))
    .unwrap()
}

// MARK: InterfaceScaleScriptTests.swift

#[test]
fn script_publishes_the_effective_page_zoom_and_not_only_ui_scale() {
    let script = script::interface_scale_script(&inputs(1.25, Some(1.5625)));
    assert!(script.contains("--cmux-ui-scale', '1.5625"), "{script}");
    assert!(script.contains("cmux-ui-scale-change"));
}

#[test]
fn omitted_page_zoom_uses_ui_scale() {
    assert!(
        script::interface_scale_script(&inputs(1.25, None)).contains("--cmux-ui-scale', '1.25")
    );
}

/// `pageDensityScalesShrinkBelowDefault`: the scales go in as Swift's `"\(x)"`.
#[test]
fn the_script_writes_each_scale_as_swift_does() {
    let script = script::interface_scale_script(&inputs(1.0, None));
    assert!(script.contains("--cmux-interface-scale', '1.0'"));
    assert!(script.contains("--cmux-density-scale', '0.9'"));
    assert!(script.contains("--cmux-density-text-scale', '0.95'"));
    assert!(
        script.contains("if (window.__cmuxSyncPageZoom) { window.__cmuxSyncPageZoom(); } else { ")
    );
    assert!(script.ends_with("window.dispatchEvent(new Event('cmux-ui-scale-change'))"));
}

/// DesignSettings.swift `composerScript`: the density's tokens and the overrides, `%g` px.
#[test]
fn the_composer_script_sets_every_variable() {
    let mut i = inputs(1.0, None);
    i.tokens = BTreeMap::from([
        ("composerMaxWidth".to_string(), 720.0),
        ("composerZoom".to_string(), 0.9),
    ]);
    i.composer_padding = Some(12.5);
    let s = script::composer_script(&i);
    assert_eq!(s.matches("setProperty(").count(), 10);
    assert!(s.contains("--cmux-composer-zoom', '0.9'"));
    assert!(s.contains("--cmux-composer-column', 'min(720px, 100%)'"));
    assert!(s.contains("--cmux-composer-inset', '12.5px'"));
    assert!(s.contains("--cmux-composer-box', ''"), "unset clears");
    assert_eq!(
        op(
            "settings_composer_script",
            &serde_json::to_value(json!({
                "pageScale": 1.0, "pageDensityScale": 0.9, "pageDensityTextScale": 0.95,
                "pageChatTextScale": 1.0, "pageRowTextScale": 1.0, "pageRowIconScale": 1.0,
                "tokens": {"composerMaxWidth": 720, "composerZoom": 0.9}, "composerPadding": 12.5,
            }))
            .unwrap()
        ),
        json!(s)
    );
}

#[test]
fn the_scale_op_is_the_script() {
    let out = op(
        "settings_scale",
        &json!({
            "pageScale": 1.0, "pageDensityScale": 0.9, "pageDensityTextScale": 0.95,
            "pageChatTextScale": 1.0, "pageRowTextScale": 1.0, "pageRowIconScale": 1.0,
            "uiScale": 1.25, "pageZoom": 1.5625,
        }),
    );
    assert_eq!(out, json!(script::interface_scale_script(&inputs(1.25, Some(1.5625)))));
}

// MARK: Number text (String(format: "%g") and "\(x)")

#[test]
fn format_g_matches_c() {
    for (v, s) in [
        (0.0, "0"),
        (1.0, "1"),
        (12.5, "12.5"),
        (720.0, "720"),
        (0.1, "0.1"),
        (1.0 / 3.0, "0.333333"),
        (123456.0, "123456"),
        (1234567.0, "1.23457e+06"),
        (0.00001, "1e-05"),
    ] {
        assert_eq!(format_g(v), s, "{v}");
    }
    assert_eq!(op("settings_format_g", &json!({"value": 2.25})), json!("2.25"));
}

#[test]
fn swift_double_matches_swift() {
    for (v, s) in [
        (1.0, "1.0"),
        (0.25, "0.25"),
        (1.5625, "1.5625"),
        (100.0, "100.0"),
        (0.00001, "1e-05"),
        (1e16, "1e+16"),
    ] {
        assert_eq!(swift_double(v), s, "{v}");
    }
    assert_eq!(op("settings_swift_double", &json!({"value": 2})), json!("2.0"));
}

// MARK: DesignSettings.swift MetricKey, allowedRange, setOverride, clamps

#[test]
fn every_metric_key_has_its_range() {
    assert_eq!(METRIC_KEYS.len(), 28);
    assert_eq!(keys::allowed_range("sidebarWidth"), Some((160.0, 420.0)));
    assert_eq!(keys::allowed_range("toolbarButtonActiveFill"), Some((0.0, 0.4)));
    assert_eq!(keys::allowed_range("composerMinHeight"), Some((32.0, 160.0)));
    assert_eq!(keys::allowed_range("nope"), None);
    let listed = op("settings_metric_keys", &json!({}));
    assert_eq!(listed[0], json!({"key": "sidebarWidth", "range": [160.0, 420.0]}));
    assert_eq!(listed.as_array().unwrap().len(), 28);
    assert_eq!(op("settings_allowed_range", &json!({"key": "tabFontSize"})), json!([10.0, 18.0]));
    assert!(call("tokens.settings_allowed_range", &json!({"key": "nope"})).is_err());
}

#[test]
fn set_override_clamps_into_the_range() {
    assert_eq!(keys::clamp_override("sidebarWidth", Some(1000.0)), Some(420.0));
    assert_eq!(keys::clamp_override("sidebarWidth", Some(10.0)), Some(160.0));
    assert_eq!(keys::clamp_override("sidebarWidth", Some(300.0)), Some(300.0));
    assert_eq!(keys::clamp_override("sidebarWidth", None), None, "nil clears");
    assert_eq!(op("settings_clamp", &json!({"key": "spacingScale", "value": 9})), json!(2.0));
    assert_eq!(op("settings_clamp", &json!({"key": "spacingScale"})), Value::Null);
    assert!(call("tokens.settings_clamp", &json!({"key": "nope", "value": 1})).is_err());
}

#[test]
fn the_scale_clamps() {
    assert_eq!(keys::clamped_ui_scale(0.1), 0.25);
    assert_eq!(keys::clamped_ui_scale(9.0), 5.0);
    assert_eq!(keys::clamped_ui_scale(1.5), 1.5);
    assert_eq!(keys::clamped_interface_scale(0.5), 0.9);
    assert_eq!(keys::clamped_interface_scale(2.0), 1.25);
    assert_eq!(op("settings_clamped_ui_scale", &json!({"value": 6})), json!(5.0));
    assert_eq!(op("settings_clamped_interface_scale", &json!({"value": 1.1})), json!(1.1));
}

/// Swift's `max(NaN, lo)` and `min(NaN, hi)` keep the NaN (`y >= x ? y : x`, `y < x ? y : x`);
/// the port's `smax`/`smin` do the same.
#[test]
fn a_nan_override_follows_swift() {
    let swift = {
        let lo = 160.0_f64;
        let hi = 420.0_f64;
        let v = f64::NAN;
        let a = if lo > v { lo } else { v }; // Swift.max(v, lo) returns v unless lo > v
        if hi < a { hi } else { a } // Swift.min(a, hi)
    };
    let ours = keys::clamp_override("sidebarWidth", Some(f64::NAN)).unwrap();
    assert_eq!(ours.is_nan(), swift.is_nan());
}

#[test]
fn the_defaults_carry_every_setting() {
    let d = op("settings_defaults", &json!({}));
    let map = d.as_object().unwrap();
    assert!(map.len() >= 80, "{}", map.len());
    assert_eq!(map["overrides"], json!({}));
    assert_eq!(map["menuLook"], json!("standard"));
    assert_eq!(map["flourishes"], json!("none"));
}

// MARK: DensityTokensTests.swift customGlyphsStillUseTheIconGrid / DensityTokens.resolveGlyph

fn custom(level: f64) -> DensityTokens {
    DensityTokens::new("custom", "Custom", None, level, 1.0, None, BTreeMap::new())
}

#[test]
fn custom_glyphs_still_use_the_icon_grid() {
    let mut level = 0.0;
    while level <= 2.0 {
        let g = tunables::resolve_glyph(&custom(level), 14.0, 16.0, None);
        assert!(ICON_SCALE.contains(&g), "level {level}: {g}");
        level += 0.25;
    }
}

/// `Sequence.min(by:)` with resolveGlyph's order: a tie goes smaller at compact, larger at comfortable.
#[test]
fn a_glyph_tie_goes_with_the_family() {
    assert_eq!(tunables::resolve_glyph(&custom(0.0), 13.0, 13.0, None), 12.0);
    assert_eq!(tunables::resolve_glyph(&custom(1.0), 13.0, 13.0, None), 14.0);
    let exact = DensityTokens::new(
        "x",
        "X",
        None,
        0.0,
        1.0,
        None,
        BTreeMap::from([("tabIcon".to_string(), 15.0)]),
    );
    assert_eq!(
        tunables::resolve_glyph(&exact, 14.0, 16.0, Some("tabIcon")),
        15.0,
        "the exact token wins"
    );
    assert_eq!(
        op(
            "settings_resolve_glyph",
            &json!({"tokens": exact, "compact": 14, "comfortable": 16, "token": "tabIcon"})
        ),
        json!(15.0)
    );
}

// MARK: MetricTunables.swift / ChromeTunables.swift

#[test]
fn every_tunable_is_listed_in_order() {
    assert_eq!(METRICS.len(), 27);
    assert_eq!(tunables::chrome_fixed(&Live::default()).len(), 20);
    let all = tunables::all(DensityPreset::Compact.tokens(), &Live::default());
    assert_eq!(all.len(), 27 + 20 + 4);
    assert_eq!(all[0].key, "metrics.sidebarWidth");
    assert_eq!(all[0].code_name.as_deref(), Some("MetricTunables.sidebarWidth"));
    let listed = op("settings_tunables", &json!({"density": "compact"}));
    assert_eq!(listed.as_array().unwrap().len(), all.len());
}

#[test]
fn a_metric_help_notes_both_defaults() {
    let width = &METRICS[0];
    assert_eq!(
        width.help(),
        "Default sidebar width when visible. Default 208 compact, 240 comfortable."
    );
    assert_eq!(width.range(), (120.0, 480.0));
    let titlebar = METRICS.iter().find(|m| m.name == "titlebarHeight").unwrap();
    assert_eq!(titlebar.range(), (0.0, 100.0), "ceil(40 * 2.5)");
    assert_eq!(titlebar.step(), 1.0);
    let dot = METRICS.iter().find(|m| m.name == "roomDotDiameter").unwrap();
    assert_eq!(dot.step(), 0.5);
}

#[test]
fn a_metric_default_reads_the_override_then_the_density() {
    let compact = DensityPreset::Compact.tokens();
    let strip = METRICS.iter().find(|m| m.name == "tabStripHeight").unwrap();
    let tight = Live { compact_tabs: true, ..Live::default() };
    assert_eq!(strip.compact_value(true), 26.0);
    assert_eq!(strip.compact_value(false), 28.0);
    let over = Live {
        overrides: BTreeMap::from([("tabStripHeight".to_string(), 33.0)]),
        ..Live::default()
    };
    assert_eq!(strip.default_value(compact, &over), 33.0);
    assert_eq!(
        strip.default_value(compact, &tight),
        tunables::pick(
            compact,
            &BTreeMap::new(),
            26.0,
            36.0,
            Some("tabStripHeight"),
            Some("tabStripHeight"),
            false
        )
    );
    assert_eq!(
        op(
            "settings_metric_default",
            &json!({"key": "tabStripHeight", "density": "compact", "overrides": {"tabStripHeight": 33}})
        ),
        json!(33.0)
    );
}

#[test]
fn choice_tunables_keep_their_cases() {
    assert_eq!(tunables::border_width("none", 1.0), 0.0);
    assert_eq!(tunables::border_width("default", 1.0), 1.0);
    assert_eq!(op("settings_border_width", &json!({"mode": "none", "width": 2})), json!(0.0));
    assert_eq!(tunables::icon_family_overlay("pack"), None);
    assert_eq!(tunables::icon_family_overlay("custom"), Some("custom"));
    let families = op("settings_icon_families", &json!({}));
    assert_eq!(
        families[2],
        json!({"family": "neko", "title": "Neko", "isShipped": false, "overlay": "neko"})
    );
    let modes = op("settings_updated_card_modes", &json!({}));
    assert_eq!(modes.as_array().unwrap().len(), 5);
    assert_eq!(modes[3]["opensBeside"], json!(false));
    let tunable = op("tunable", &json!({"key": "appearance.borders"}));
    assert_eq!(tunable["key"], json!("appearance.borders"));
    assert!(call("tokens.settings_tunable", &json!({"key": "nope"})).is_err());
}

// MARK: TypeScale.generated.swift / Metrics.swift Typography

#[test]
fn the_type_scale_and_typography() {
    let scale = op("settings_type_scale", &json!({}));
    assert_eq!(scale["sizes"].as_array().unwrap().len(), 6);
    assert_eq!(scale["sceneStyles"].as_array().unwrap().len(), 14);
    let t = op("settings_typography", &json!({"density": "cozy"}));
    assert_eq!(t["pageScale"], json!(1.0), "Default's body over itself");
    assert_eq!(t["styles"].as_array().unwrap().len(), 11);
    assert_eq!(op("type_scale", &json!({"density": "cozy"})), t);
    let big = op("settings_typography", &json!({"density": "cozy", "chromeFontSize": 11}));
    assert_eq!(big["pageScale"], json!(1.0), "never shrinks below Default");
}
