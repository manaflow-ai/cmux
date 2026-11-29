//! Parity with the Swift web theme: WebTheme{ButtonRadius,CaretSelection,ChromeDivider,
//! ReadingBackground,SolidSurface,StatusIndicators,Terminal,WindowTint}Tests,
//! LiquidGlassWebThemeTests, PreviousGlassWebThemeTests, TerminalFontWebThemeTests,
//! ThemeDecorationsTests, WebAppFontTests, WebFontSmoothingTests, ThemePaneArtCacheTests and
//! ThemeFlourishSettingTests case for case, plus golden cases read off the Swift source (each
//! cites its file and line), through `ops::call("theme.*")`.
//!
//! The Swift tests derive tokens with `ThemeTokens.derive` and read the settings singletons;
//! here the tokens and the resolved inputs are given, and each test checks the rule the Swift
//! test checks: which token or input lands in which variable or payload key.

use cmux_design_core::menu::color::{ThemeRgb, css, swift_double};
use cmux_design_core::ops::{OpError, call};
use cmux_design_core::theme::web::css::{app_font_stack, hex, page_smoothing, px};
use cmux_design_core::theme::web::decorations::{self, DecorationToggles};
use cmux_design_core::theme::web::files::{self, PublishAction, PublishInputs};
use cmux_design_core::theme::web::flourishes::{TabClose, pane_art_index};
use cmux_design_core::theme::web::payload::{PushInputs, WebSettings, WebTheme, push_inputs};
use cmux_design_core::theme::web::scripts::{BOOTSTRAP_SCRIPT, user_scripts};
use cmux_design_core::theme::web::vars::{self, DividerOverride, WebResolved, WebTokens};
use serde_json::{Value, json};
use std::collections::BTreeMap;

fn op(name: &str, request: Value) -> Value {
    call(&format!("theme.{name}"), &request).unwrap_or_else(|e| panic!("theme.{name}: {e:?}"))
}

fn rgb(hex: u32) -> ThemeRgb {
    ThemeRgb::hex(hex, 1.0)
}

/// A dark theme on 0x101018 / 0xE8E8F0 (the Swift tests' input), each token a distinct color.
fn tokens() -> WebTokens {
    WebTokens {
        is_dark: true,
        window_background: rgb(0x101018).with_alpha(0.85),
        surface_background: rgb(0x101018).with_alpha(0.6),
        elevated_background: rgb(0x202028),
        text_primary: rgb(0xE8E8F0),
        text_secondary: rgb(0xE8E8F0).with_alpha(0.7),
        text_tertiary: rgb(0xE8E8F0).with_alpha(0.45),
        separator: rgb(0xFFFFFF).with_alpha(0.12),
        hover_fill: rgb(0xFFFFFF).with_alpha(0.06),
        pressed_fill: rgb(0xFFFFFF).with_alpha(0.1),
        selection_fill: rgb(0x3060C0).with_alpha(0.3),
        text_selection: rgb(0x335577),
        caret: rgb(0xFF8800),
        accent: rgb(0x3080FF),
        on_accent: rgb(0xFFFFFF),
        lit_glyph: rgb(0xFFD060),
        scrim: rgb(0x000000).with_alpha(0.4),
        glass_tint: rgb(0x101018),
        ansi: [
            0x606070, 0xFF6060, 0x60FF60, 0xFFFF60, 0x6090FF, 0xFF60FF, 0x60FFFF, 0xC0C0C0,
            0x808090, 0xFF8080, 0x80FF80, 0xFFFF80, 0x80B0FF, 0xFF80FF, 0x80FFFF, 0xFFFFFF,
            0x123456,
        ]
        .into_iter()
        .map(rgb)
        .collect(),
    }
}

/// An opaque window, lines on, the flush corner off, no surface overrides.
fn resolved() -> WebResolved {
    WebResolved {
        page_opaque: true,
        hides_what_is_behind: false,
        window_tint: 0.3,
        surface_fill: None,
        surface_opaque_fill: None,
        sidebar_fill: None,
        split_divider: None,
        popup_surface: rgb(0x181820),
        tooltip_tint: rgb(0x282830),
        tooltip_ink: rgb(0xF0F0F0),
        card_tint: rgb(0x1C1C24).with_alpha(0.9),
        card_rim: rgb(0xFFFFFF).with_alpha(0.08),
        draws_lines: true,
        divider_strength: 1.5,
        corner_flush_on: false,
        chrome_shade: 0.0,
        folder_tab_minimum_shade: 0.02,
        draws_ink_frame: false,
        button_corner_radius: 8.0,
        ui_scale: 1.0,
        app_variables: BTreeMap::new(),
        sidebar_card_variables: BTreeMap::new(),
        sidebar_row_variables: BTreeMap::new(),
        menu_look_variables: BTreeMap::new(),
        wallpaper_light_variables: BTreeMap::new(),
    }
}

fn settings() -> WebSettings {
    serde_json::from_value(json!({"scrollers": "overlay", "workingLook": "breathe"})).unwrap()
}

fn variables(tokens: &WebTokens, resolved: &WebResolved) -> BTreeMap<String, String> {
    let value = op("webVariables", json!({"tokens": tokens, "resolved": resolved}));
    serde_json::from_value(value).unwrap()
}

fn var(vars: &BTreeMap<String, String>, name: &str) -> String {
    vars.get(name).cloned().unwrap_or_else(|| panic!("no {name}"))
}

/// The payload `theme.webTheme` writes, parsed back.
fn payload(tokens: &WebTokens, resolved: &WebResolved, settings: &WebSettings) -> Value {
    let reply =
        op("webTheme", json!({"tokens": tokens, "resolved": resolved, "settings": settings}));
    serde_json::from_str(reply["payloadJson"].as_str().unwrap()).unwrap()
}

fn push(tweak: impl FnOnce(&mut PushInputs)) -> Vec<String> {
    let mut inputs = PushInputs {
        borders: "default".into(),
        font_smoothing: "auto".into(),
        app_font: None,
        liquid_glass: false,
        previous_glass: false,
        menu_look: "MenuLook()".into(),
        divider_strength: 1.5,
        title_area_tone: "oneColor".into(),
        title_area_contrast: 1.0,
        light_chrome_shade: 0.0,
        dark_chrome_shade: 0.0,
    };
    tweak(&mut inputs);
    let reply = op("webPushInputs", serde_json::to_value(&inputs).unwrap());
    assert_eq!(serde_json::from_value::<Vec<String>>(reply).unwrap(), push_inputs(&inputs));
    push_inputs(&inputs)
}

// MARK: WebThemeButtonRadiusTests

/// `pagesReadTheTabCorner`: `--cmux-button-radius` is `px(buttonCornerRadius / max(uiScale, 0.01))`
/// (WebTheme.swift 234) for every density's scale.
#[test]
fn pages_read_the_tab_corner() {
    for (radius, scale, expected) in [
        (8.0, 1.0, "8px"),
        (8.0, 0.9, "8.89px"),
        (10.0, 1.15, "8.7px"),
        (6.0, 1.25, "4.8px"),
        (8.0, 0.0, "800px"),
    ] {
        let mut r = resolved();
        r.button_corner_radius = radius;
        r.ui_scale = scale;
        let vars = variables(&tokens(), &r);
        assert_eq!(var(&vars, "--cmux-button-radius"), px(radius / f64::max(scale, 0.01)));
        assert_eq!(var(&vars, "--cmux-button-radius"), expected, "{radius} / {scale}");
    }
}

/// `SidebarCardMetrics.px` (SidebarRowTokens.swift 199-203): two decimals, `%g`, integral as Int.
#[test]
fn px_writes_two_decimals_without_trailing_zeros() {
    for (value, expected) in [
        (6.0, "6px"),
        (10.5, "10.5px"),
        (10.004, "10px"),
        (0.25, "0.25px"),
        (-3.0, "-3px"),
        (1234.56, "1234.56px"),
        (0.0, "0px"),
    ] {
        assert_eq!(px(value), expected, "{value}");
        assert_eq!(op("webPx", json!({"value": value})), json!(expected));
    }
}

// MARK: WebThemeCaretSelectionTests

#[test]
fn the_selection_and_caret_reach_pages() {
    let t = tokens();
    let vars = variables(&t, &resolved());
    // theConfigsSelectionColorReachesPages, withoutOnePagesSelectLikeTextFields: the token.
    assert_eq!(var(&vars, "--cmux-text-selection"), css(rgb(0x335577)));
    // theCaretDefaultsToTheTextColor / theConfigsCursorColorIsTheCaret: the caret token.
    assert_eq!(var(&vars, "--cmux-caret"), css(rgb(0xFF8800)));
    // codePagesGetTheSameHighlight: the terminal's selection is the same token, as hex.
    let p = payload(&t, &resolved(), &settings());
    assert_eq!(p["terminal"]["selectionBackground"], json!("#335577"));
}

// MARK: WebThemeChromeDividerTests

fn divider(t: &WebTokens, strength: f64) -> String {
    css(t.separator.with_alpha((t.separator.alpha * strength).min(1.0)))
}

#[test]
fn one_color_draws_the_chrome_divider_and_no_tone() {
    let t = tokens();
    let mut r = resolved();
    r.corner_flush_on = true;
    r.chrome_shade = 0.0;
    let vars = variables(&t, &r);
    assert_eq!(var(&vars, "--cmux-chrome-divider"), divider(&t, 1.5));
    assert_eq!(var(&vars, "--cmux-sidebar-line"), divider(&t, 1.5));
    assert_eq!(var(&vars, "--cmux-chrome-tone"), "0");
    assert_eq!(var(&vars, "--cmux-folder-fill"), "transparent");
}

#[test]
fn subtle_tone_tones_the_chrome_and_fills_the_folder_with_the_page() {
    let t = tokens();
    let mut r = resolved();
    r.corner_flush_on = true;
    r.chrome_shade = 0.04;
    let vars = variables(&t, &r);
    let page = css(vars::page_background(&t, &r));
    assert_eq!(var(&vars, "--cmux-chrome-divider"), divider(&t, 1.5));
    assert_eq!(var(&vars, "--cmux-chrome-tone"), "1");
    assert_eq!(var(&vars, "--cmux-folder-fill"), page);
    // At exactly the minimum shade the folder tab draws (WebTheme.swift 562: `>=`).
    r.chrome_shade = r.folder_tab_minimum_shade;
    assert_eq!(var(&variables(&t, &r), "--cmux-chrome-tone"), "1");
}

#[test]
fn a_picked_style_is_no_folder_tab_on_the_page() {
    let mut r = resolved();
    r.corner_flush_on = false;
    r.chrome_shade = 0.1;
    let vars = variables(&tokens(), &r);
    assert_eq!(var(&vars, "--cmux-chrome-tone"), "0");
    assert_eq!(var(&vars, "--cmux-folder-fill"), "transparent");
}

#[test]
fn borders_off_clears_the_dividers() {
    let mut r = resolved();
    r.corner_flush_on = true;
    r.chrome_shade = 0.04;
    r.draws_lines = false;
    r.split_divider = Some(DividerOverride { color: Some(rgb(0xFF0000)), opacity: None });
    let vars = variables(&tokens(), &r);
    for name in
        ["--cmux-chrome-divider", "--cmux-sidebar-line", "--cmux-separator", "--cmux-card-rim"]
    {
        assert_eq!(var(&vars, name), "transparent", "{name}");
    }
}

#[test]
fn the_tone_and_the_strength_are_push_inputs() {
    let one = push(|_| {});
    let subtle = push(|p| p.title_area_tone = "subtleTone".into());
    assert_ne!(one, subtle);
    assert!(one.contains(&swift_double(1.5)));
    assert_eq!(one[6], "1.5");
    assert_eq!(one[8], "1.0", "a whole Double prints as Swift's description does");
}

/// `SurfaceBackgrounds.dividerLine(base:)` (SurfaceBackgrounds.swift 125-130) through the
/// chrome divider (WebTheme.swift 582).
#[test]
fn a_split_divider_override_draws_the_chrome_divider() {
    let t = tokens();
    let base = t.separator.with_alpha((t.separator.alpha * 1.5).min(1.0));
    let cases = [
        (DividerOverride { color: None, opacity: None }, base),
        (
            DividerOverride { color: Some(rgb(0xFF0000).with_alpha(0.5)), opacity: None },
            rgb(0xFF0000).with_alpha(0.5),
        ),
        (DividerOverride { color: None, opacity: Some(0.5) }, base.with_alpha(0.5)),
        (
            DividerOverride { color: Some(rgb(0x00FF00).with_alpha(0.8)), opacity: Some(0.5) },
            rgb(0x00FF00).with_alpha(0.4),
        ),
    ];
    for (over, expected) in cases {
        let mut r = resolved();
        r.split_divider = Some(over);
        assert_eq!(var(&variables(&t, &r), "--cmux-chrome-divider"), css(expected), "{over:?}");
    }
    // The strength never makes the divider more than opaque.
    let mut r = resolved();
    r.divider_strength = 20.0;
    assert_eq!(var(&variables(&t, &r), "--cmux-chrome-divider"), css(t.separator.with_alpha(1.0)));
}

// MARK: WebThemeReadingBackgroundTests

#[test]
fn the_reading_page_is_clear_only_where_the_window_hides_what_is_behind() {
    let t = tokens();
    // overAPictureTheReadingPageIsClear, underWindowGlassTheReadingPageIsClear.
    let mut r = resolved();
    r.hides_what_is_behind = true;
    assert_eq!(
        var(&variables(&t, &r), "--cmux-reading-background"),
        css(t.surface_background.with_alpha(0.0))
    );
    // reduceTransparencyKeepsItOpaque, whereTheDesktopReadsThroughItStaysOpaque.
    r.hides_what_is_behind = false;
    assert_eq!(
        var(&variables(&t, &r), "--cmux-reading-background"),
        css(t.surface_background.with_alpha(1.0))
    );
}

// MARK: WebThemeSolidSurfaceTests

#[test]
fn a_translucent_themes_page_color_is_opaque() {
    let t = tokens();
    assert!(t.surface_background.alpha < 1.0);
    assert_eq!(
        var(&variables(&t, &resolved()), "--cmux-surface-solid"),
        css(t.surface_background.with_alpha(1.0))
    );
}

#[test]
fn a_pages_own_background_is_its_solid_color() {
    let mut r = resolved();
    r.surface_opaque_fill = Some(rgb(0x402030));
    r.surface_fill = Some(rgb(0x402030));
    let vars = variables(&tokens(), &r);
    assert_eq!(var(&vars, "--cmux-surface-solid"), css(rgb(0x402030)));
    assert_eq!(var(&vars, "--cmux-surface-background"), css(rgb(0x402030)));
}

/// `pageBackground` (WebTheme.swift 123-130): the fill override, else the surface opaque in an
/// opaque window and clear over a material.
#[test]
fn the_page_background_follows_the_window() {
    let t = tokens();
    let mut r = resolved();
    let page = |t: &WebTokens, r: &WebResolved| {
        op("webPageBackground", json!({"tokens": t, "resolved": r}))
    };
    assert_eq!(page(&t, &r), json!(t.surface_background.with_alpha(1.0)));
    r.page_opaque = false;
    assert_eq!(page(&t, &r), json!(t.surface_background.with_alpha(0.0)));
    assert_eq!(var(&variables(&t, &r), "--cmux-surface-background"), "rgba(16, 16, 24, 0.0)");
    r.surface_fill = Some(rgb(0x402030));
    assert_eq!(page(&t, &r), json!(rgb(0x402030)));
}

// MARK: WebThemeStatusIndicatorsTests

#[test]
fn the_payload_carries_the_static_look() {
    let t = tokens();
    let mut s = settings();
    assert_eq!(payload(&t, &resolved(), &s)["statusIndicators"], json!("animated"));
    s.status_indicator_static = true;
    assert_eq!(payload(&t, &resolved(), &s)["statusIndicators"], json!("static"));
    s.status_indicator_static = false;
    s.indicators_animate_loops = false; // Reduce Motion
    assert_eq!(payload(&t, &resolved(), &s)["statusIndicators"], json!("static"));
}

#[test]
fn the_bootstrap_sets_the_attributes() {
    // WebThemeStatusIndicatorsTests.theBootstrapSetsTheAttribute.
    assert!(
        BOOTSTRAP_SCRIPT
            .contains("root.setAttribute('data-status-indicators', payload.statusIndicators)")
    );
    // PreviousGlassWebThemeTests.theBootstrapSetsAndClearsTheAttribute.
    assert!(BOOTSTRAP_SCRIPT.contains("root.setAttribute('data-glass-levels', 'previous')"));
    assert!(BOOTSTRAP_SCRIPT.contains("root.removeAttribute('data-glass-levels')"));
    // WebTheme.swift 319 and 548: the script is the one IIFE, nothing around it.
    assert!(BOOTSTRAP_SCRIPT.starts_with("(function () {\n  if (window.cmuxTheme) return;"));
    assert!(BOOTSTRAP_SCRIPT.ends_with("})();"));
    let reply = op("webScripts", json!({}));
    assert_eq!(reply["bootstrapScript"], json!(BOOTSTRAP_SCRIPT));
    // WebTheme+UserScripts.swift: one script, at document start, main frame only, page world.
    assert_eq!(
        reply["userScripts"],
        json!([{"source": BOOTSTRAP_SCRIPT, "injectionTime": "atDocumentStart", "forMainFrameOnly": true, "world": "page"}])
    );
    assert_eq!(user_scripts().len(), 1);
}

// MARK: WebThemeTerminalTests, TerminalFontWebThemeTests

#[test]
fn the_page_payload_carries_the_terminal_palette() {
    let t = tokens();
    let p = payload(&t, &resolved(), &settings());
    let terminal = &p["terminal"];
    assert_eq!(terminal["background"], json!("#101018"));
    assert_eq!(terminal["foreground"], json!("#e8e8f0"));
    assert_eq!(terminal["type"], json!("dark"));
    let sent = terminal["palette"].as_object().unwrap();
    assert_eq!(sent.len(), 16, "only ANSI 0...15 (WebTheme.swift 105, prefix(16))");
    assert_eq!(sent["5"], json!("#ff60ff"));
    assert_eq!(sent["15"], json!("#ffffff"));
    let light = WebTokens { is_dark: false, ..t.clone() };
    assert_eq!(payload(&light, &resolved(), &settings())["terminal"]["type"], json!("light"));
    assert_eq!(payload(&light, &resolved(), &settings())["colorScheme"], json!("light"));
}

#[test]
fn the_terminal_font_rides_the_payload_or_is_null() {
    let t = tokens();
    let mut s = settings();
    assert_eq!(payload(&t, &resolved(), &s)["terminal"]["fontFamily"], Value::Null);
    s.terminal_font_family = Some("JetBrains Mono".into());
    s.terminal_fallback_families = vec!["Symbols Nerd Font".into()];
    let p = payload(&t, &resolved(), &s);
    assert_eq!(p["terminal"]["fontFamily"], json!("JetBrains Mono"));
    assert_eq!(p["terminal"]["fallbackFamilies"], json!(["Symbols Nerd Font"]));
    let reply = op("webTerminal", json!({"tokens": t, "fontFamily": "Menlo"}));
    assert_eq!(reply["fontFamily"], json!("Menlo"));
    assert_eq!(reply["selectionBackground"], json!("#335577"));
}

// MARK: WebThemeWindowTintTests

#[test]
fn a_translucent_window_sends_its_tint() {
    let t = tokens();
    let r = resolved();
    assert_eq!(
        var(&variables(&t, &r), "--cmux-window-tint"),
        css(t.window_background.with_alpha(r.window_tint))
    );
}

// MARK: LiquidGlassWebThemeTests, PreviousGlassWebThemeTests

const LENS_MODES: [&str; 4] = ["lens", "plain", "spectrum", "engine"];

#[test]
fn liquid_glass_off_sends_off_for_every_lens_mode_and_on_sends_the_mode() {
    let t = tokens();
    let mut s = settings();
    s.liquid_glass = true;
    for mode in LENS_MODES {
        s.glass_mode = mode.into();
        assert_eq!(payload(&t, &resolved(), &s)["glass"], json!(mode));
    }
    s.liquid_glass = false;
    for mode in LENS_MODES {
        s.glass_mode = mode.into();
        assert_eq!(payload(&t, &resolved(), &s)["glass"], json!("off"));
    }
    assert_eq!(payload(&t, &resolved(), &settings())["glass"], json!("off"), "off is the default");
    assert_eq!(op("webGlass", json!({"liquidGlass": true}))["glass"], json!("lens"));
    assert_ne!(push(|p| p.liquid_glass = true), push(|p| p.liquid_glass = false));
}

#[test]
fn previous_glass_sends_previous_and_off_sends_current() {
    let t = tokens();
    let mut s = settings();
    assert_eq!(payload(&t, &resolved(), &s)["glassLevels"], json!("current"));
    s.previous_glass = true;
    s.liquid_glass = true;
    for mode in LENS_MODES {
        s.glass_mode = mode.into();
        let sent = payload(&t, &resolved(), &s);
        assert_eq!(sent["glassLevels"], json!("previous"));
        assert_eq!(sent["glass"], json!(mode));
    }
    assert_ne!(push(|p| p.previous_glass = true), push(|_| {}));
}

// MARK: ThemeDecorationsTests

#[test]
fn decorations_are_off_by_default_and_the_toggle_fills_the_updated_card() {
    assert!(decorations::payload(&DecorationToggles::default()).is_empty());
    assert_eq!(op("decorations", json!({})), json!({}));
    assert!(payload(&tokens(), &resolved(), &settings()).get("decorations").is_none());
    assert_eq!(op("decorations", json!({"updateDoodle": true})), json!({"updated-card": "doodle"}));
    // ThemeDecorations.swift 41-44: a look other than the shipped one fills its slot.
    assert_eq!(
        op("decorations", json!({"preview": "quiet", "notesLook": "chips"})),
        json!({"updated-card-preview": "quiet", "updated-notes-look": "chips"})
    );
    assert_eq!(op("decorations", json!({"preview": "beside", "notesLook": "release"})), json!({}));
    let mut s = settings();
    s.decorations =
        decorations::payload(&DecorationToggles { update_doodle: true, ..Default::default() });
    assert_eq!(
        payload(&tokens(), &resolved(), &s)["decorations"],
        json!({"updated-card": "doodle"})
    );
}

// MARK: WebAppFontTests

#[test]
fn the_app_font_stack() {
    assert_eq!(app_font_stack(None), "");
    assert_eq!(app_font_stack(Some("  ")), "");
    assert_eq!(
        app_font_stack(Some(" Avenir Next ")),
        "\"Avenir Next\", -apple-system, BlinkMacSystemFont, system-ui, sans-serif"
    );
    assert_eq!(app_font_stack(Some("Bad\"Name")), "");
    // WebTheme.swift 270-271: a newline or `<` rejects, a backslash is escaped.
    assert_eq!(app_font_stack(Some("A\nB")), "");
    assert_eq!(app_font_stack(Some("<style>")), "");
    assert_eq!(
        app_font_stack(Some("A\\B")),
        "\"A\\\\B\", -apple-system, BlinkMacSystemFont, system-ui, sans-serif"
    );
    assert_eq!(op("webAppFontStack", json!({})), json!(""));
    let mut s = settings();
    s.app_font = Some("Avenir Next".into());
    assert_eq!(
        payload(&tokens(), &resolved(), &s)["appFont"],
        json!(app_font_stack(Some("Avenir Next")))
    );
}

// MARK: WebFontSmoothingTests

#[test]
fn page_smoothing_resolves_auto_to_native() {
    assert_eq!(page_smoothing("auto", true), "subpixel");
    assert_eq!(page_smoothing("auto", false), "antialiased");
    for native in [true, false] {
        assert_eq!(page_smoothing("antialiased", native), "antialiased");
        assert_eq!(page_smoothing("subpixel", native), "subpixel");
    }
    assert_eq!(
        op("webPageSmoothing", json!({"setting": "auto", "nativeSmoothsStems": true})),
        json!("subpixel")
    );
}

/// `motionValue` (WebTheme.swift 286-289).
#[test]
fn motion_is_off_reduced_or_full() {
    assert_eq!(
        op("webMotion", json!({"categoryAnimates": false, "reduceMotion": true})),
        json!("off")
    );
    assert_eq!(
        op("webMotion", json!({"categoryAnimates": true, "reduceMotion": true})),
        json!("reduced")
    );
    assert_eq!(op("webMotion", json!({"categoryAnimates": true})), json!("full"));
}

// MARK: ThemePaneArtCacheTests, ThemeFlourishSettingTests

#[test]
fn pane_art_cycles_and_none_costs_nothing() {
    assert_eq!(pane_art_index(0, 7), None);
    assert_eq!(pane_art_index(2, 0), Some(0));
    assert_eq!(pane_art_index(2, 3), Some(1));
    assert_eq!(pane_art_index(3, -1), Some(2), "ThemeFlourishes.swift 69: a negative index wraps");
    let reply = op("flourishes", json!({"paneArtCount": 2, "index": 3}));
    assert_eq!(reply["paneArtIndex"], json!(1));
    assert_eq!(op("flourishes", json!({}))["paneArtIndex"], Value::Null);
}

/// `Glow.color(dark:)`, `TabClose.to(dark:)` and `isSet` (ThemeFlourishes.swift 26, 45, 47).
#[test]
fn flourish_colors_follow_the_scheme() {
    let glow = json!({"dark": rgb(0xFF0000), "light": rgb(0x0000FF), "radius": 6, "opacity": 0.5});
    assert_eq!(
        op("flourishes", json!({"isDark": true, "glow": glow}))["glowColor"],
        json!(rgb(0xFF0000))
    );
    assert_eq!(
        op("flourishes", json!({"isDark": false, "glow": glow}))["glowColor"],
        json!(rgb(0x0000FF))
    );
    assert!(!TabClose::default().is_set());
    let close = TabClose { from: None, to_dark: Some(rgb(0x111111)), to_light: None };
    assert!(close.is_set());
    assert_eq!(close.to(true), Some(rgb(0x111111)));
    assert_eq!(close.to(false), None);
}

// MARK: Golden cases from WebTheme.swift

/// `hex` (WebTheme.swift 552-555): rounded, clamped, lowercase, alpha dropped.
#[test]
fn hex_rounds_and_clamps() {
    assert_eq!(hex(ThemeRgb::new(1.0, 0.5, 0.0, 0.3)), "#ff8000");
    assert_eq!(hex(rgb(0xABCDEF)), "#abcdef");
    let reply = op("webCss", json!({"color": {"red": 1, "green": 0, "blue": 0, "alpha": 0.5}}));
    assert_eq!(reply["hex"], json!("#ff0000"));
    assert_eq!(reply["css"], json!(css(ThemeRgb::new(1.0, 0.0, 0.0, 0.5))));
}

/// The variable set (WebTheme.swift 152-232): every name, each from its token.
#[test]
fn every_variable_comes_from_its_token() {
    let t = tokens();
    let r = resolved();
    let vars = variables(&t, &r);
    let expect = [
        ("--cmux-surface-token", css(t.surface_background)),
        ("--cmux-elevated-background", css(t.elevated_background)),
        ("--cmux-popup-surface", css(r.popup_surface)),
        ("--cmux-tooltip-tint", css(r.tooltip_tint)),
        ("--cmux-tooltip-ink", css(r.tooltip_ink)),
        ("--cmux-card-tint", css(r.card_tint)),
        ("--cmux-card-rim", css(r.card_rim)),
        ("--cmux-text", css(t.text_primary)),
        ("--cmux-text-secondary", css(t.text_secondary)),
        ("--cmux-text-tertiary", css(t.text_tertiary)),
        ("--cmux-separator", css(t.separator)),
        ("--cmux-hover", css(t.hover_fill)),
        ("--cmux-pressed", css(t.pressed_fill)),
        ("--cmux-selection", css(t.selection_fill)),
        ("--cmux-accent", css(t.accent)),
        ("--cmux-on-accent", css(t.on_accent)),
        ("--cmux-lit-glyph", css(t.lit_glyph)),
        ("--cmux-scrim", css(t.scrim)),
        ("--cmux-menu-clear", vars::menu_clear(&t)),
        ("--cmux-sidebar-surface", "transparent".into()),
    ];
    for (name, value) in expect {
        assert_eq!(var(&vars, name), value, "{name}");
    }
    assert_eq!(vars.len(), 31, "30 own names and the button radius");
}

/// `sidebarSurface` (WebTheme.swift 566-572).
#[test]
fn the_sidebar_surface() {
    let t = tokens();
    let mut r = resolved();
    r.chrome_shade = 0.05;
    assert_eq!(vars::sidebar_surface(&t, &r), css(ThemeRgb::BLACK.with_alpha(0.05)));
    r.draws_ink_frame = true;
    assert_eq!(vars::sidebar_surface(&t, &r), css(t.text_primary.with_alpha(0.05)));
    r.sidebar_fill = Some(rgb(0x334455));
    assert_eq!(vars::sidebar_surface(&t, &r), css(rgb(0x334455)));
    r.sidebar_fill = None;
    r.chrome_shade = 0.0;
    assert_eq!(vars::sidebar_surface(&t, &r), "transparent");
}

/// `merging { own, _ in own }` (WebTheme.swift 233-242): names set before win.
#[test]
fn later_variable_sets_only_add_names() {
    let t = tokens();
    let mut r = resolved();
    r.app_variables = BTreeMap::from([
        ("--cmux-text".into(), "red".into()),
        ("--app-a".into(), "app".into()),
        ("--shared".into(), "app".into()),
    ]);
    r.sidebar_card_variables =
        BTreeMap::from([("--shared".into(), "card".into()), ("--card".into(), "card".into())]);
    r.sidebar_row_variables =
        BTreeMap::from([("--card".into(), "row".into()), ("--row".into(), "row".into())]);
    r.menu_look_variables = BTreeMap::from([
        ("--cmux-button-radius".into(), "99px".into()),
        ("--menu-radius".into(), "12px".into()),
    ]);
    r.wallpaper_light_variables =
        BTreeMap::from([("--menu-radius".into(), "1px".into()), ("--wl-x".into(), "1".into())]);
    let vars = variables(&t, &r);
    assert_eq!(var(&vars, "--cmux-text"), css(t.text_primary));
    assert_eq!(var(&vars, "--app-a"), "app");
    assert_eq!(var(&vars, "--shared"), "app");
    assert_eq!(var(&vars, "--card"), "card");
    assert_eq!(var(&vars, "--row"), "row");
    assert_eq!(var(&vars, "--cmux-button-radius"), "8px");
    assert_eq!(var(&vars, "--menu-radius"), "12px");
    assert_eq!(var(&vars, "--wl-x"), "1");
}

/// `payloadJSON` (WebTheme.swift 298-310): compact, sorted keys, `/` escaped, the optional keys
/// only when set.
#[test]
fn the_payload_json_is_foundations() {
    let t = tokens();
    let mut s = settings();
    s.transition =
        serde_json::from_value(json!({"duration": "0.2s", "easing": "ease-out", "space": "oklab"}))
            .unwrap();
    let reply = op("webTheme", json!({"tokens": t, "resolved": resolved(), "settings": s}));
    let text = reply["payloadJson"].as_str().unwrap();
    assert!(text.starts_with("{\"appFont\":\"\",\"colorScheme\":\"dark\",\"fontSmoothing\":\"antialiased\",\"glass\":\"off\","));
    assert!(!text.contains(": ") && !text.contains('\n'), "compact");
    let parsed: Value = serde_json::from_str(text).unwrap();
    let keys: Vec<&str> = parsed.as_object().unwrap().keys().map(String::as_str).collect();
    assert_eq!(
        keys,
        [
            "appFont",
            "colorScheme",
            "fontSmoothing",
            "glass",
            "glassLevels",
            "motion",
            "scrollers",
            "statusIndicators",
            "terminal",
            "transition",
            "variables",
            "workingLook"
        ]
    );
    assert_eq!(
        parsed["transition"],
        json!({"duration": "0.2s", "easing": "ease-out", "space": "oklab"})
    );
    assert_eq!(
        reply["applyScript"],
        json!(format!("window.cmuxTheme && window.cmuxTheme.apply({text});"))
    );
    assert_eq!(
        op("webApplyScript", json!({"payloadJson": "{}"})),
        json!("window.cmuxTheme && window.cmuxTheme.apply({});")
    );

    s.slots = BTreeMap::from([("composer".into(), "a/b".into())]);
    s.wallpaper_light = true;
    s.experiments = BTreeMap::from([("x".into(), true), ("y".into(), false)]);
    s.terminal_font_family = Some("Tab\tQuote\"Back\\\u{1}é".into());
    let reply = op("webTheme", json!({"tokens": t, "resolved": resolved(), "settings": s}));
    let text = reply["payloadJson"].as_str().unwrap();
    assert!(text.contains("\"slots\":{\"composer\":\"a\\/b\"}"), "{text}");
    assert!(text.contains("\"wallpaperLight\":true"));
    assert!(text.contains("\"experiments\":{\"x\":true,\"y\":false}"));
    assert!(text.contains("\"fontFamily\":\"Tab\\tQuote\\\"Back\\\\\\u0001é\""), "{text}");
    let theme = WebTheme::new(&t, &resolved(), &s);
    assert_eq!(theme.payload_json(), text);
}

#[test]
fn the_window_page_inputs_reach_the_payload() {
    let mut s = settings();
    s.scrollers = "legacy".into();
    s.working_look = "shimmer".into();
    s.web_animates = false;
    let p = payload(&tokens(), &resolved(), &s);
    assert_eq!(p["scrollers"], json!("legacy"));
    assert_eq!(p["workingLook"], json!("shimmer"));
    assert_eq!(p["motion"], json!("off"));
}

// MARK: PromptThemeFile, ThemeFonts

/// `PromptThemeFile.publish` (PromptThemeFile.swift 14-29).
#[test]
fn the_prompt_file_publishes_only_from_the_owning_app() {
    let inputs = |owns_state, under_tests, has_path, enabled| PublishInputs {
        owns_state,
        under_tests,
        has_path,
        enabled,
    };
    assert_eq!(files::publish(&inputs(false, false, true, true)), PublishAction::Write);
    assert_eq!(files::publish(&inputs(false, false, true, false)), PublishAction::Remove);
    assert_eq!(files::publish(&inputs(true, false, true, true)), PublishAction::Skip);
    assert_eq!(files::publish(&inputs(false, true, true, true)), PublishAction::Skip);
    assert_eq!(files::publish(&inputs(false, false, false, false)), PublishAction::Skip);
    let reply =
        op("promptFilePublish", json!({"ownsState": false, "hasPath": true, "enabled": false}));
    assert_eq!(reply, json!("remove"));
}

/// `ThemeFonts.use(_:)` (ThemeFonts.swift 18-33).
#[test]
fn theme_fonts_register_only_the_difference() {
    let reply = op("fontsUse", json!({"registered": ["/a", "/b"], "files": ["/b", "/c", "/d"]}));
    assert_eq!(
        reply,
        json!({"unregister": ["/a"], "register": ["/c", "/d"], "registered": ["/b", "/c", "/d"]})
    );
    let same = op("fontsUse", json!({"registered": ["/a"], "files": ["/a"]}));
    assert_eq!(same, json!({"unregister": [], "register": [], "registered": ["/a"]}));
    // Order matters: the same files in a new order re-run the diff, which then changes nothing.
    let reordered = files::use_fonts(&["/a".into(), "/b".into()], &["/b".into(), "/a".into()]);
    assert!(reordered.register.is_empty() && reordered.unregister.is_empty());
    assert_eq!(reordered.registered, ["/b", "/a"]);
}

#[test]
fn unknown_and_bad_requests() {
    assert_eq!(call("theme.nope", &json!({})), Err(OpError::Unknown));
    assert!(matches!(call("theme.webVariables", &json!({})), Err(OpError::Invalid(_))));
    assert!(matches!(call("theme.webPx", &json!({"value": "x"})), Err(OpError::Invalid(_))));
}
