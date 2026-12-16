//! DesignSettings live-logic parity: goldens from DesignSettings.swift (`density`, the
//! `effective*` getters, `showsHover*`, `themedPrompts`, `interfaceScaleEnabled`, `pageMetrics`
//! and each property's `didSet`), Borders.swift, CalmMode.swift
//! (CmuxNextDesignTokens/Motion) and MetricTunables.swift (`value`, `explicitValue`).
//! Swift paths are under Packages/macOS/CmuxNext/Sources/CmuxNextDesign unless noted.

use cmux_design_core::ops::call;
use cmux_design_core::tokens::density::DensityPreset;
use cmux_design_core::tokens::density::tokens::Family;
use cmux_design_core::tokens::settings::live::{
    self, BorderMode, Borders, CalmMode, Effect, LiveState,
};
use serde_json::{Value, json};

fn op(name: &str, request: &Value) -> Value {
    call(&format!("tokens.{name}"), request).unwrap()
}

fn derived(state: Value) -> Value {
    op("settings_derived", &state)
}

fn effects(key: &str, old: Value, new: Value, state: Value) -> Vec<Effect> {
    live::change_effects(key, &old, &new, &state)
}

fn effects_op(key: &str, old: Value, new: Value) -> Value {
    op("settings_change_effects", &json!({"key": key, "old": old, "new": new}))
}

fn custom(id: &str, level: f64) -> Value {
    json!({"id": id, "name": format!("Custom {id}"), "level": level})
}

// MARK: density (DesignSettings.swift:79-90)

#[test]
fn density_setter_maps_compact_family_to_compact_and_the_rest_to_comfortable() {
    // DesignSettings.swift:86: `family == .compact ? .compact : .comfortable`.
    assert_eq!(live::preset_for_family(Family::Compact), DensityPreset::Compact);
    assert_eq!(live::preset_for_family(Family::Comfortable), DensityPreset::Comfortable);
    assert_eq!(op("settings_density_for_family", &json!({"family": "compact"}))["id"], "compact");
    assert_eq!(
        op("settings_density_for_family", &json!({"family": "comfortable"}))["id"],
        "comfortable"
    );
}

#[test]
fn density_family_reads_level_under_one_half_as_compact() {
    // DesignSettings.swift:84 (`density` getter returns `densityTokens.family`); DensityTokens.family: level < 0.5.
    assert_eq!(op("settings_density_family", &json!({"density": "cozy"})), "comfortable");
    assert_eq!(op("settings_density_family", &json!({"density": "ultraCompact"})), "compact");
    assert_eq!(op("settings_density_family", &json!({"tokens": custom("a", 0.49)})), "compact");
    assert_eq!(op("settings_density_family", &json!({"tokens": custom("b", 0.5)})), "comfortable");
}

#[test]
fn available_densities_are_built_ins_in_all_cases_order_then_custom() {
    // DesignSettings.swift:79: `DensityPreset.allCases.map(\.tokens) + customDensities`.
    let all =
        op("settings_available_densities", &json!({"customDensities": [custom("mine", 0.3)]}));
    let ids: Vec<&str> =
        all.as_array().unwrap().iter().map(|d| d["id"].as_str().unwrap()).collect();
    assert_eq!(ids, ["ultraCompact", "compact", "cozy", "comfortable", "spacious", "mine"]);
    assert_eq!(op("settings_available_densities", &json!({})).as_array().unwrap().len(), 5);
}

#[test]
fn density_by_id_finds_first_match_so_a_built_in_wins() {
    // DesignSettings.swift:81: `availableDensities.first { $0.id == id }`.
    let r = op(
        "settings_density_by_id",
        &json!({"id": "compact", "customDensities": [custom("compact", 0.9)]}),
    );
    assert_eq!(r["name"], DensityPreset::Compact.tokens().name.as_str());
    let mine = op(
        "settings_density_by_id",
        &json!({"id": "mine", "customDensities": [custom("mine", 0.3)]}),
    );
    assert_eq!(mine["level"], 0.3);
    assert_eq!(op("settings_density_by_id", &json!({"id": "nope"})), Value::Null);
    assert!(call("tokens.settings_density_by_id", &json!({})).is_err());
}

// MARK: CalmMode.swift (CmuxNextDesignTokens/Motion)

#[test]
fn calm_mode_flags() {
    // CalmMode.swift:16 reducesMotion = self != .off; :18 stopsAnimations = self == .still;
    // :20 showsHoverEffects = self == .off.
    let rows = [
        (CalmMode::Off, false, false, true),
        (CalmMode::Calm, true, false, false),
        (CalmMode::Still, true, true, false),
    ];
    for (mode, reduces, stops, hovers) in rows {
        assert_eq!(mode.reduces_motion(), reduces, "{mode:?}");
        assert_eq!(mode.stops_animations(), stops, "{mode:?}");
        assert_eq!(mode.shows_hover_effects(), hovers, "{mode:?}");
    }
}

// MARK: Borders.swift

#[test]
fn borders_current_prefers_the_debug_override() {
    // Borders.swift:49: `tunable.override ?? DesignSettings.shared.borders`.
    assert_eq!(Borders::current(BorderMode::Default, None).mode, BorderMode::Default);
    assert_eq!(Borders::current(BorderMode::None, None).mode, BorderMode::None);
    assert_eq!(
        Borders::current(BorderMode::None, Some(BorderMode::Default)).mode,
        BorderMode::Default
    );
    assert_eq!(
        Borders::current(BorderMode::Default, Some(BorderMode::None)).mode,
        BorderMode::None
    );
}

#[test]
fn borders_none_zeroes_width_and_clears_color() {
    // Borders.swift:30 drawsLines = mode == .default; :33 width -> 0; :38 color -> .clear.
    let on = Borders::current(BorderMode::Default, None);
    assert!(on.draws_lines);
    assert_eq!(on.width(0.5), 0.5);
    assert_eq!(on.alpha(0.12), 0.12);
    let off = Borders::current(BorderMode::None, None);
    assert!(!off.draws_lines);
    assert_eq!(off.width(0.5), 0.0);
    assert_eq!(off.alpha(0.12), 0.0);
    let r = op("settings_borders", &json!({"mode": "none", "width": 1.0, "alpha": 0.4}));
    assert_eq!(r, json!({"mode": "none", "drawsLines": false, "width": 0.0, "alpha": 0.0}));
    let r = op("settings_borders", &json!({"mode": "none", "override": "default", "width": 1.0}));
    assert_eq!(r["drawsLines"], true);
    assert_eq!(r["width"], 1.0);
    assert_eq!(r["alpha"], Value::Null);
}

// MARK: effective getters (DesignSettings.swift)

#[test]
fn defaults_match_a_fresh_design_settings() {
    // A fresh DesignSettings: oneColor (:498), tabs (:509), fade (:511), no font (:396),
    // hover cards on (:317), hover fills on (:319), themedPrompts off (:448), Interface Size
    // off (:98), no page metric overrides (:117), borders drawn (Borders.swift:49).
    assert_eq!(
        derived(json!({})),
        json!({
            "effectiveTitleAreaTone": "oneColor",
            "effectiveFocusIndicator": "tabs",
            "effectiveInactiveTabStyle": "fade",
            "effectiveTerminalFontFamily": null,
            "showsHoverCards": true,
            "showsHoverFills": true,
            "themedPrompts": false,
            "interfaceScaleEnabled": false,
            "pageMetrics": [null, null],
            "borders": {"mode": "default", "drawsLines": true},
        })
    );
}

#[test]
fn gooey_tabs_force_the_subtle_title_area_tone() {
    // DesignSettings.swift:498: `gooeyTabs.isOn ? .subtleTone : titleAreaTone`.
    assert_eq!(derived(json!({"gooeyTabs": "subtle"}))["effectiveTitleAreaTone"], "subtleTone");
    assert_eq!(derived(json!({"gooeyTabs": "full"}))["effectiveTitleAreaTone"], "subtleTone");
    assert_eq!(
        derived(json!({"gooeyTabs": "off", "titleAreaTone": "subtleTone"}))["effectiveTitleAreaTone"],
        "subtleTone"
    );
}

#[test]
fn focus_and_inactive_style_overrides_win() {
    // DesignSettings.swift:509 and :511: `FocusIndicatorTunables.*.override ?? stored`.
    let d = derived(json!({"focusIndicator": "border", "inactiveTabStyle": "dim"}));
    assert_eq!(d["effectiveFocusIndicator"], "border");
    assert_eq!(d["effectiveInactiveTabStyle"], "dim");
    let d = derived(json!({
        "focusIndicator": "border", "focusIndicatorOverride": "both",
        "inactiveTabStyle": "dim", "inactiveTabStyleOverride": "none",
    }));
    assert_eq!(d["effectiveFocusIndicator"], "both");
    assert_eq!(d["effectiveInactiveTabStyle"], "none");
}

#[test]
fn terminal_font_prefers_cmux_json_then_ghostty_config() {
    // DesignSettings.swift:396: `terminalFontFamily ?? terminalConfigFontFamily`.
    assert_eq!(
        derived(json!({"terminalConfigFontFamily": "Menlo"}))["effectiveTerminalFontFamily"],
        "Menlo"
    );
    assert_eq!(
        derived(json!({"terminalFontFamily": "SF Mono", "terminalConfigFontFamily": "Menlo"}))["effectiveTerminalFontFamily"],
        "SF Mono"
    );
}

#[test]
fn calm_mode_hides_hover_cards_and_fills() {
    // DesignSettings.swift:317 showsHoverCards = hoverCardsEnabled && calmMode.showsHoverEffects;
    // :319 showsHoverFills = calmMode.showsHoverEffects.
    let rows = [
        (json!({"hoverCardsEnabled": false}), false, true),
        (json!({"calmMode": "calm"}), false, false),
        (json!({"calmMode": "still", "hoverCardsEnabled": true}), false, false),
        (json!({"calmMode": "off", "hoverCardsEnabled": true}), true, true),
    ];
    for (state, cards, fills) in rows {
        let d = derived(state.clone());
        assert_eq!(d["showsHoverCards"], cards, "{state}");
        assert_eq!(d["showsHoverFills"], fills, "{state}");
    }
}

#[test]
fn themed_prompts_reads_the_experiment_unless_overridden() {
    // DesignSettings.swift:443 experiment = experiments[name] == true; :448 themedPrompts =
    // themedPromptsOverride ?? experiment("themedPrompts").
    let mut map = std::collections::BTreeMap::new();
    assert!(!live::experiment(&map, "themedPrompts"));
    map.insert("themedPrompts".to_string(), false);
    assert!(!live::experiment(&map, "themedPrompts"));
    map.insert("themedPrompts".to_string(), true);
    assert!(live::experiment(&map, "themedPrompts"));
    assert_eq!(derived(json!({"experiments": {"themedPrompts": true}}))["themedPrompts"], true);
    assert_eq!(
        derived(json!({"experiments": {"themedPrompts": true}, "themedPromptsOverride": false}))["themedPrompts"],
        false
    );
    assert_eq!(derived(json!({"themedPromptsOverride": true}))["themedPrompts"], true);
}

#[test]
fn interface_scale_and_page_metrics() {
    // DesignSettings.swift:98 interfaceScaleEnabled = ChromeTunables.interfaceSize.override ?? false;
    // :117 pageMetrics = (overrides[.composerPadding], overrides[.composerMinHeight]).
    assert_eq!(derived(json!({"interfaceSizeOverride": true}))["interfaceScaleEnabled"], true);
    let d = derived(
        json!({"overrides": {"composerPadding": 10, "composerMinHeight": 44, "tabMaxWidth": 200}}),
    );
    assert_eq!(d["pageMetrics"], json!([10.0, 44.0]));
    let d = derived(json!({"overrides": {"composerMinHeight": 40}}));
    assert_eq!(d["pageMetrics"], json!([null, 40.0]));
}

#[test]
fn derived_borders_follow_setting_and_override() {
    // Borders.swift:49 through DesignSettings.borders.
    let s: LiveState = serde_json::from_value(json!({"borders": "none"})).unwrap();
    assert!(!live::derive(&s).borders.draws_lines);
    let s: LiveState =
        serde_json::from_value(json!({"borders": "none", "bordersOverride": "default"})).unwrap();
    assert!(live::derive(&s).borders.draws_lines);
}

// MARK: didSet side effects (DesignSettings.swift)

#[test]
fn motion_keys_post_speed_only_on_change() {
    // DesignSettings.swift:144 animationSpeed, :153 animationsEnabled: `guard old != new`.
    assert_eq!(effects("animationSpeed", json!(1), json!(1.5), json!(null)), [Effect::MotionSpeed]);
    assert_eq!(effects("animationSpeed", json!(1), json!(1.0), json!(null)), []);
    assert_eq!(
        effects("animationsEnabled", json!(true), json!(false), json!(null)),
        [Effect::MotionSpeed]
    );
    assert_eq!(effects("animationsEnabled", json!(true), json!(true), json!(null)), []);
    assert_eq!(effects_op("animationSpeed", json!(1), json!(2)), json!(["motionSpeed"]));
}

#[test]
fn disabled_animation_categories_compare_as_a_set() {
    // DesignSettings.swift:161: a Set<AnimationCategory>, so order and repeats do not count.
    assert_eq!(
        effects(
            "disabledAnimationCategories",
            json!(["tabs", "sidebar"]),
            json!(["sidebar", "tabs"]),
            json!(null)
        ),
        []
    );
    assert_eq!(
        effects(
            "disabledAnimationCategories",
            json!(["tabs"]),
            json!(["tabs", "sidebar"]),
            json!(null)
        ),
        [Effect::MotionSpeed]
    );
}

#[test]
fn window_and_wallpaper_keys_fire_their_store() {
    // DesignSettings.swift:174 inactiveWindowDim, :192 wallpaperTint, :201 wallpaperLighting.
    assert_eq!(
        effects("inactiveWindowDim", json!(0.1), json!(0.2), json!(null)),
        [Effect::InactiveDimDidChange]
    );
    assert_eq!(
        effects("wallpaperTint", json!(false), json!(true), json!(null)),
        [Effect::DesktopTint]
    );
    assert_eq!(
        effects("wallpaperLighting", json!(true), json!(false), json!(null)),
        [Effect::WallpaperLighting]
    );
    assert_eq!(effects("wallpaperLighting", json!(true), json!(true), json!(null)), []);
}

#[test]
fn painted_keys_repaint_all() {
    // DesignSettings.swift:215, :387, :392, :466, :471, :481, :486, :495.
    for key in [
        "agentSignature",
        "officialAgentIcons",
        "terminalConfigFontFamilies",
        "themeSlots",
        "titleAreaContrast",
        "titleAreaTone",
        "cornerFlush",
        "tabShape",
        "gooeyTabs",
    ] {
        assert_eq!(
            effects(key, json!("a"), json!("b"), json!(null)),
            [Effect::RepaintAll],
            "{key}"
        );
        assert_eq!(effects(key, json!({"x": 1}), json!({"x": 1.0}), json!(null)), [], "{key}");
    }
}

#[test]
fn overrides_repaint_only_for_painted_metric_keys() {
    // DesignSettings.swift:252-257: toolbarButtonActiveFill or headerDivider.
    assert_eq!(effects("overrides", json!({}), json!({"tabMaxWidth": 200}), json!(null)), []);
    assert_eq!(
        effects("overrides", json!({}), json!({"headerDivider": 1}), json!(null)),
        [Effect::RepaintAll]
    );
    assert_eq!(
        effects("overrides", json!({"toolbarButtonActiveFill": 0.2}), json!({}), json!(null)),
        [Effect::RepaintAll]
    );
}

#[test]
fn sidebar_sections_sample_the_desktop_when_follows_wallpaper_flips() {
    // DesignSettings.swift:277-282.
    let follows = json!({"groupPalette": {"followsWallpaper": true}});
    assert_eq!(
        effects("sidebarSections", json!({}), follows.clone(), json!(null)),
        [Effect::SamplesForGroups]
    );
    assert_eq!(effects("sidebarSections", follows.clone(), follows, json!(null)), []);
}

#[test]
fn hover_cards_and_calm_mode() {
    // DesignSettings.swift:295 hoverCardsEnabled; :307-314 calmMode posts speed, reduceMotion,
    // hoverCardsDidChange and repaints.
    assert_eq!(
        effects("hoverCardsEnabled", json!(true), json!(false), json!(null)),
        [Effect::HoverCardsDidChange]
    );
    assert_eq!(
        effects("calmMode", json!("off"), json!("still"), json!(null)),
        [
            Effect::MotionSpeed,
            Effect::ReduceMotion,
            Effect::HoverCardsDidChange,
            Effect::RepaintAll
        ]
    );
    assert_eq!(effects("calmMode", json!("calm"), json!("calm"), json!(null)), []);
}

#[test]
fn terminal_font_repaints_only_when_the_effective_face_changes() {
    // DesignSettings.swift:377-384 terminalFontFamily, :403 terminalConfigFontFamily: compare
    // `effectiveTerminalFontFamily` before and after.
    let config = json!({"terminalConfigFontFamily": "Menlo"});
    assert_eq!(effects("terminalFontFamily", json!(null), json!("Menlo"), config.clone()), []);
    assert_eq!(
        effects("terminalFontFamily", json!(null), json!("SF Mono"), config),
        [Effect::RepaintAll]
    );
    let font = json!({"terminalFontFamily": "SF Mono"});
    assert_eq!(effects("terminalConfigFontFamily", json!("Menlo"), json!("Monaco"), font), []);
    assert_eq!(
        effects("terminalConfigFontFamily", json!("Menlo"), json!("Monaco"), json!({})),
        [Effect::RepaintAll]
    );
}

#[test]
fn experiments_publish_the_prompt_theme_when_themed_prompts_flips() {
    // DesignSettings.swift:431-440.
    assert_eq!(
        effects("experiments", json!({}), json!({"themedPrompts": true}), json!(null)),
        [Effect::PublishPromptTheme, Effect::RepaintAll]
    );
    assert_eq!(
        effects(
            "experiments",
            json!({"themedPrompts": true}),
            json!({"themedPrompts": true, "x": true}),
            json!(null)
        ),
        [Effect::RepaintAll]
    );
    assert_eq!(effects("experiments", json!({"a": true}), json!({"a": true}), json!(null)), []);
}

#[test]
fn keys_without_a_side_effect_fire_nothing() {
    assert_eq!(effects_op("tabMaxWidth", json!(1), json!(2)), json!([]));
}

// MARK: MetricTunables.swift

#[test]
fn metric_value_prefers_debug_override_then_pick_and_scales() {
    // MetricTunables.swift:23: `Metrics.scale(override ?? Metrics.pick(...))`.
    let r = op(
        "settings_metric_value",
        &json!({"key": "sidebarWidth", "override": 300, "interfaceScale": 1.25}),
    );
    assert_eq!(r["value"], 375.0);
    assert_eq!(r["explicitValue"], 375.0);
    let r = op(
        "settings_metric_value",
        &json!({"key": "sidebarWidth", "overrides": {"sidebarWidth": 250}, "interfaceScale": 2}),
    );
    assert_eq!(r["value"], 500.0);
    assert_eq!(r["explicitValue"], 500.0);
}

#[test]
fn metric_explicit_value_reads_the_density_token_else_none() {
    // MetricTunables.swift:27-30: override ?? overrides[key] ?? tokens[name], scaled; else nil.
    let with_token = json!({"id": "t", "name": "T", "level": 0.2, "tokens": {"sidebarWidth": 222}});
    let r = op("settings_metric_value", &json!({"key": "sidebarWidth", "tokens": with_token}));
    assert_eq!(r["explicitValue"], 222.0);
    let r =
        op("settings_metric_value", &json!({"key": "sidebarWidth", "tokens": custom("e", 0.2)}));
    assert_eq!(r["explicitValue"], Value::Null);
    assert!(call("tokens.settings_metric_value", &json!({"key": "noSuchMetric"})).is_err());
}
