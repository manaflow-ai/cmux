//! Parity tests for the theme scope and colour rules, ported value for value from the Swift
//! suites in Packages/macOS/CmuxNext/Tests/CmuxNextDesignTests (AppearanceCascadeTests,
//! MachineColorTests, AgentIdentityToneTests, GlassLensTests, GlassBackdropTests,
//! CardNeverOpaqueTests, AttentionSteadyTests), golden cases that cite the Swift source line,
//! and the C ABI round trips.

use cmux_design_core::ffi::*;
use cmux_design_core::theme::colors::*;
use cmux_design_core::theme::scope::*;
use cmux_design_core::tokens::color::Rgb;
use cmux_design_core::tokens::group::{GroupColor, GroupTheme, swatch_rgb, theme_rgb};
use cmux_theme_tokens::{ThemeAccent, ThemeInput, ThemeTokens};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::ptr::null_mut;

fn call(op: &str, request: &str) -> (i32, Option<Value>) {
    let op = CString::new(op).unwrap();
    let mut out = CmuxDesignBytes { ptr: null_mut(), len: 0 };
    let status =
        unsafe { cmux_design_call(op.as_ptr(), request.as_ptr(), request.len(), &mut out) };
    if status != CMUX_DESIGN_OK {
        return (status, None);
    }
    let reply = unsafe { std::slice::from_raw_parts(out.ptr, out.len) };
    let value = serde_json::from_slice(reply).ok();
    unsafe { cmux_design_bytes_free(out) };
    (status, value)
}

fn ok(op: &str, request: Value) -> Value {
    let (status, value) = call(op, &request.to_string());
    assert_eq!(status, CMUX_DESIGN_OK, "{op} {request}");
    value.expect("reply")
}

fn entries(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(k, v)| ((*k).to_string(), (*v).to_string())).collect()
}

fn ghostty() -> ThemeTokens {
    ThemeTokens::derive(&ThemeInput::GHOSTTY_DEFAULT)
}

use AppearanceLevel as L;
use AppearanceProperty as P;

fn cascade(layers: &[(L, &[(P, &str)])]) -> AppearanceCascade {
    let mut c = AppearanceCascade::default();
    for (level, values) in layers {
        for (property, value) in *values {
            c.set(*property, (*value).to_string(), *level);
        }
    }
    c
}

fn resolved(value: &str, source: L) -> Option<Resolved> {
    Some(Resolved { value: value.into(), source })
}

// MARK: AppearanceCascadeTests

/// AppearanceCascadeTests.swift:8-18.
#[test]
fn the_most_specific_level_wins_and_names_its_source() {
    let c = cascade(&[
        (L::App, &[(P::Theme, "Nord"), (P::FontSize, "13")]),
        (L::Workspace, &[(P::Theme, "Rose Pine"), (P::Tint, "blue")]),
        (L::Pane, &[(P::Tint, "red")]),
    ]);
    assert_eq!(c.resolved(P::Theme), resolved("Rose Pine", L::Workspace));
    assert_eq!(c.resolved(P::Tint), resolved("red", L::Pane));
    assert_eq!(c.resolved(P::FontSize), resolved("13", L::App));
    assert_eq!(c.resolved(P::CursorStyle), None);
}

/// AppearanceCascadeTests.swift:20-25.
#[test]
fn a_rule_beats_the_workspace_but_not_the_persons_pane_pick() {
    let mut c = cascade(&[(L::Workspace, &[(P::Tint, "blue")]), (L::Rule, &[(P::Tint, "red")])]);
    assert_eq!(c.resolved(P::Tint).unwrap().source, L::Rule);
    c.set(P::Tint, "green".into(), L::Pane);
    assert_eq!(c.resolved(P::Tint).unwrap().value, "green");
}

/// AppearanceCascadeTests.swift:27-32.
#[test]
fn reset_shows_the_inherited_value_again() {
    let mut c = cascade(&[(L::Window, &[(P::Theme, "Nord")]), (L::Pane, &[(P::Theme, "Vesper")])]);
    c.reset(P::Theme, L::Pane);
    assert_eq!(c.resolved(P::Theme), resolved("Nord", L::Window));
    assert_eq!(c.inherited(P::Theme, L::Window), None);
}

/// AppearanceCascadeTests.swift:34-38.
#[test]
fn inherited_is_what_reset_would_show() {
    let c = cascade(&[
        (L::App, &[(P::FontSize, "13")]),
        (L::Workspace, &[(P::FontSize, "16")]),
        (L::Tab, &[(P::FontSize, "20")]),
    ]);
    assert_eq!(c.inherited(P::FontSize, L::Tab), resolved("16", L::Workspace));
}

/// AppearanceCascadeTests.swift:40-50.
#[test]
fn each_property_is_settable_only_where_it_means_something() {
    for (property, level, allowed) in [
        (P::Blur, L::Pane, false),
        (P::Blur, L::Window, true),
        (P::Background, L::Tab, false),
        (P::Background, L::Pane, true),
        (P::FontSize, L::Tab, true),
        (P::Tint, L::App, false),
    ] {
        assert_eq!(property.levels().contains(&level), allowed, "{property:?} at {level:?}");
    }
}

/// AppearanceCascadeTests.swift:52-62.
#[test]
fn values_are_validated() {
    for (property, value, valid) in [
        (P::FontSize, "14", true),
        (P::FontSize, "5", false),
        (P::FontSize, "big", false),
        (P::CursorStyle, "bar", true),
        (P::CursorStyle, "beam", false),
        (P::Tint, "purple", true),
        (P::Tint, "#12AB34", true),
        (P::Tint, "mauve", false),
        (P::Opacity, "0.5", true),
        (P::Opacity, "1.5", false),
        (P::Background, "inherit", false),
        (P::Background, "daily", true),
        (P::Background, "none", true),
        (P::Theme, "Rose Pine", true),
        (P::Theme, "", false),
        (P::Theme, "a\nb", false),
    ] {
        assert_eq!(property.accepts(value, &[]), valid, "{property:?} {value:?}");
    }
}

/// BackdropSelection.swift:293-315: catalog ids, desktop, system, live and file selections.
#[test]
fn background_selections_decode_like_backdrop_selection() {
    let catalog = vec!["aurora".to_string()];
    assert!(P::Background.accepts("aurora", &catalog));
    assert!(!P::Background.accepts("aurora", &[]));
    assert!(P::Background.accepts("desktop", &[]));
    assert!(P::Background.accepts("system:/Library/Desktop Pictures/a.heic", &[]));
    assert!(!P::Background.accepts("system:relative", &[]));
    assert!(P::Background.accepts("live:waves", &[]));
    assert!(!P::Background.accepts("live:", &[]));
    assert!(!P::Background.accepts("live:two words", &[]));
    assert!(P::Background.accepts("file:/tmp/a.png", &[]));
    assert!(!P::Background.accepts("file:a.png", &[]));
}

/// AppearanceProperty.swift:23-31 and AppearanceLevel.swift: the level names round trip.
#[test]
fn levels_round_trip_their_names() {
    for level in L::ALL {
        assert_eq!(L::from_name(level.name()), Some(level));
    }
    assert_eq!(L::from_name("App"), None);
    assert_eq!(P::Theme.levels(), L::ALL.to_vec());
}

// MARK: PaneTint

/// PaneTint.swift:19-40: names, any case, `#RRGGBB` upper-cased, and nothing else.
#[test]
fn pane_tints_read_names_and_hex() {
    let red = PaneTint::parse(" Red ").unwrap();
    assert_eq!((red.red, red.green, red.blue, red.id.as_str()), (1.0, 0.271, 0.227, "red"));
    let hex = PaneTint::parse("#12ab34").unwrap();
    assert_eq!(hex.id, "#12AB34");
    assert!((hex.red - 18.0 / 255.0).abs() < 1e-12);
    assert!((hex.green - 171.0 / 255.0).abs() < 1e-12);
    assert!((hex.blue - 52.0 / 255.0).abs() < 1e-12);
    for bad in ["mauve", "#12345", "#1234567", "12AB34", "#12AB3G", "", "#"] {
        assert_eq!(PaneTint::parse(bad), None, "{bad:?}");
    }
    // `UInt32(_:radix:)` takes a sign: "+" reads, "-" only before zero.
    assert_eq!(PaneTint::parse("#+12AB3").unwrap().id, "#+12AB3");
    assert_eq!(PaneTint::parse("#-00000").unwrap().red, 0.0);
    assert_eq!(PaneTint::parse("#-00001"), None);
}

// MARK: Scope tree

fn node(level: ThemeLevel, parent: Option<usize>) -> ScopeNode {
    serde_json::from_value(json!({ "level": level, "parent": parent })).unwrap()
}

/// ThemeScope.swift:37-55: a pin on the shown scope wins, then the scope's own, then the
/// parent's; a hidden ancestor hides them all.
#[test]
fn backdrops_follow_pins_and_hiding() {
    let mut nodes = vec![
        node(ThemeLevel::Config, None),
        node(ThemeLevel::Room, Some(0)),
        node(ThemeLevel::Workspace, Some(1)),
        node(ThemeLevel::Terminal, Some(2)),
    ];
    nodes[1].selected = Some("room-art".into());
    assert_eq!(ScopeTree::new(&nodes).unwrap().backdrop_selection(3).as_deref(), Some("room-art"));

    nodes[2].pins_no_backdrop = true;
    assert_eq!(ScopeTree::new(&nodes).unwrap().backdrop_selection(3), None);

    // The terminal shows a scope that pins its own selection.
    nodes.push(node(ThemeLevel::Workspace, Some(1)));
    nodes[4].selected = Some("shown-art".into());
    nodes[4].is_pinned = true;
    nodes[3].shown = Some(4);
    assert_eq!(ScopeTree::new(&nodes).unwrap().backdrop_selection(3).as_deref(), Some("shown-art"));

    nodes[0].backdrops_hidden = true;
    let tree = ScopeTree::new(&nodes).unwrap();
    assert!(tree.hides_backdrops(3));
    assert_eq!(tree.backdrop_selection(3), None);
}

/// ThemeScope.swift:46: the shown scope's pinned tint, the own, then the nearest window tint.
#[test]
fn tint_opacity_prefers_the_shown_pin_then_the_window() {
    let mut nodes = vec![
        node(ThemeLevel::Config, None),
        node(ThemeLevel::Room, Some(0)),
        node(ThemeLevel::Terminal, Some(1)),
    ];
    nodes[0].window_tint = Some(0.3);
    assert_eq!(ScopeTree::new(&nodes).unwrap().backdrop_tint_opacity(2), Some(0.3));
    nodes[2].pinned_tint = Some(0.5);
    assert_eq!(ScopeTree::new(&nodes).unwrap().backdrop_tint_opacity(2), Some(0.5));
    nodes.push(node(ThemeLevel::Workspace, Some(1)));
    nodes[3].pinned_tint = Some(0.7);
    nodes[2].shown = Some(3);
    assert_eq!(ScopeTree::new(&nodes).unwrap().backdrop_tint_opacity(2), Some(0.7));
}

/// ThemeScope.swift:272-307 and 423-428: the spec's source, emphasis and input source.
#[test]
fn source_strength_and_input_follow_the_spec() {
    let mut nodes = vec![
        node(ThemeLevel::Config, None),
        node(ThemeLevel::Room, Some(0)),
        node(ThemeLevel::Workspace, Some(1)),
        node(ThemeLevel::Terminal, Some(2)),
    ];
    let tree = ScopeTree::new(&nodes).unwrap();
    assert_eq!(tree.source(3), ThemeLevel::Config);
    assert_eq!(tree.effective_spec_scope(3), None);
    assert_eq!(tree.input_source(3), InputSource::ConfigInput);
    assert_eq!(tree.input_source(2), InputSource::Store);
    assert_eq!(tree.theme_accent_source(3), AccentSource::Store);
    assert_eq!(tree.full_strength(3), 3);

    nodes[2].has_spec = true;
    nodes[2].has_override_input = true;
    nodes[3].full_emphasis = false;
    let tree = ScopeTree::new(&nodes).unwrap();
    assert_eq!(tree.source(3), ThemeLevel::Workspace);
    assert_eq!(tree.effective_spec_scope(3), Some(2));
    assert_eq!(tree.input_source(3), InputSource::Override { scope: 2 });
    assert_eq!(tree.theme_accent_source(3), AccentSource::Override { scope: 2 });
    assert_eq!(tree.full_strength(3), 2);
}

/// ThemeScope.swift:337-345: a show chain that loops back is refused; bad trees are invalid.
#[test]
fn show_refuses_a_loop_and_bad_trees_are_invalid() {
    let mut nodes = vec![
        node(ThemeLevel::Config, None),
        node(ThemeLevel::Room, Some(0)),
        node(ThemeLevel::Room, Some(0)),
    ];
    nodes[2].shown = Some(1);
    let tree = ScopeTree::new(&nodes).unwrap();
    assert!(!tree.can_show(1, Some(2)));
    assert!(!tree.can_show(1, Some(1)));
    assert!(tree.can_show(2, Some(1)));
    assert!(tree.can_show(1, None));

    nodes[1].shown = Some(2);
    assert!(ScopeTree::new(&nodes).is_err());
    nodes[1].shown = Some(9);
    assert!(ScopeTree::new(&nodes).is_err());
}

/// ThemeScope.swift:108-141, 257, 291-299 and 506-509.
#[test]
fn pins_tints_levels_overrides_and_appearance() {
    assert_eq!(PinState::pin(&BackdropPin::Inherit), PinState::default());
    assert_eq!(
        PinState::pin(&BackdropPin::None),
        PinState { selected: None, pins_no_backdrop: true, is_pinned: false }
    );
    assert_eq!(
        PinState::pin(&BackdropPin::Selection { id: "a".into() }),
        PinState { selected: Some("a".into()), pins_no_backdrop: false, is_pinned: true }
    );
    assert_eq!(clamp_tint(Some(1.5)), Some(1.0));
    assert_eq!(clamp_tint(Some(-0.2)), Some(0.0));
    assert_eq!(clamp_tint(Some(f64::NAN)), None);
    assert_eq!(clamp_tint(None), None);
    assert_eq!(ThemeLevel::for_new_scope(ThemeLevel::Config), ThemeLevel::Room);
    assert_eq!(ThemeLevel::for_new_scope(ThemeLevel::Terminal), ThemeLevel::Terminal);
    assert_eq!(set_override(true, false), (false, false));
    assert_eq!(set_override(true, true), (true, true));
    assert!(!explicit_appearance(None, true));
    assert!(!explicit_appearance(Some(true), true));
    assert!(explicit_appearance(Some(false), true));
}

// MARK: Theme store

/// ThemeStore.swift:99-161: applying the same config moves nothing; a new one counts once.
#[test]
fn the_store_counts_a_change_once() {
    let mut store = ThemeStore::default();
    assert!(!store.apply(ThemeInput::GHOSTTY_DEFAULT));
    assert_eq!(store.generation, 0);

    let mut dark = ThemeInput::GHOSTTY_DEFAULT;
    dark.background = Rgb::hex(0x171717);
    dark.foreground = Rgb::hex(0xFAFAFA);
    let mut light = dark;
    light.background = Rgb::hex(0xFAFAFA);
    light.foreground = Rgb::hex(0x171717);
    assert!(store.apply(light));
    assert_eq!(store.generation, 1);
    assert!(!store.tokens().is_dark);

    // An app theme holds the chrome; a config change under it still bumps the generation.
    assert!(store.set_app_theme(Some(dark)));
    assert_eq!(store.generation, 3);
    assert!(store.tokens().is_dark);
    assert!(!store.set_app_theme(Some(dark)));
    assert!(!store.apply(ThemeInput::GHOSTTY_DEFAULT));
    assert_eq!(store.generation, 4);
    assert!(store.tokens().is_dark);

    // Clearing the app theme falls back to the config's colours.
    assert!(store.set_app_theme(None));
    assert_eq!(store.input, store.config_input);
}

/// ThemeStore.swift:201-259: accent and follows-art change only on a new value.
#[test]
fn accent_and_follows_art_change_only_on_a_new_value() {
    let mut store = ThemeStore::default();
    assert!(!store.set_accent(ThemeAccent::Neutral));
    let other = ThemeAccent::ALL.into_iter().find(|a| *a != ThemeAccent::Neutral).unwrap();
    assert!(store.set_accent(other));
    assert_eq!(store.input.accent, other);
    assert_eq!(store.config_input.accent, other);
    let generation = store.generation;
    assert!(store.set_accent_follows_art(true));
    assert!(!store.set_accent_follows_art(true));
    assert_eq!(store.generation, generation + 1);
}

/// MachineColorTests.swift:61-68.
#[test]
fn the_store_repaints_only_on_a_machine_color_change() {
    let mut store = ThemeStore::default();
    let generation = store.generation;
    assert!(store.set_machine_colors(MachineColorOverrides::new(&entries(&[("big-red", "cyan")]))));
    assert_eq!(store.machine_colors, MachineColorOverrides::new(&entries(&[("Big-Red", "cyan")])));
    assert!(
        !store.set_machine_colors(MachineColorOverrides::new(&entries(&[("big-red", "cyan")])))
    );
    assert_eq!(store.generation, generation + 1);
}

// MARK: MachineColorTests

/// MachineColorTests.swift:12-17.
#[test]
fn machine_colors_match_the_agent_pane_pick() {
    assert_eq!(presence_color("big-red"), GroupColor::Purple);
    assert_eq!(presence_color("air-blue"), GroupColor::Pink);
    assert_eq!(presence_color("cosmic-gray"), GroupColor::Orange);
}

/// MachineColorTests.swift:19-23.
#[test]
fn machine_names_ignore_case_and_surrounding_space() {
    let tokens = ghostty();
    let none = MachineColorOverrides::default();
    assert_eq!(machine_key(" Big-Red "), "big-red");
    assert_eq!(machine_rgb(" Big-Red ", &tokens, &none), machine_rgb("big-red", &tokens, &none));
}

/// MachineColorTests.swift:25-31.
#[test]
fn a_picked_hex_color_wins() {
    let tokens = ghostty();
    let picked = Rgb::hex(0x12AB34);
    let overrides = MachineColorOverrides::new(&entries(&[("big-red", "#12AB34")]));
    assert_eq!(machine_rgb("big-red", &tokens, &overrides).to_hex(), picked.to_hex());
    assert_ne!(
        machine_rgb("big-red", &tokens, &overrides),
        machine_rgb("big-red", &tokens, &MachineColorOverrides::default())
    );
}

/// MachineColorTests.swift:33-38.
#[test]
fn a_picked_accent_follows_the_theme() {
    let tokens = ghostty();
    let theme = GroupTheme::from(&tokens);
    let overrides = MachineColorOverrides::new(&entries(&[("big-red", "cyan")]));
    let cyan =
        theme_rgb(GroupColor::Cyan, &theme).unwrap_or_else(|| swatch_rgb(GroupColor::Cyan, &theme));
    assert_eq!(machine_rgb("big-red", &tokens, &overrides), cyan);
}

/// MachineColorTests.swift:40-45.
#[test]
fn an_unset_machine_keeps_its_automatic_color() {
    let tokens = ghostty();
    let overrides = MachineColorOverrides::new(&entries(&[("big-red", "#12ab34")]));
    let automatic = presence_rgb_of(presence_color("air-blue"), &tokens);
    assert_eq!(machine_rgb("air-blue", &tokens, &overrides), automatic);
    assert_eq!(machine_rgb("air-blue", &tokens, &MachineColorOverrides::default()), automatic);
}

/// MachineColorTests.swift:47-52.
#[test]
fn keys_are_normalized_like_the_name() {
    let tokens = ghostty();
    let picked = Rgb::hex(0x12AB34).to_hex();
    let spaced = MachineColorOverrides::new(&entries(&[("  Big-Red ", "#12ab34")]));
    assert_eq!(machine_rgb("big-red", &tokens, &spaced).to_hex(), picked);
    let plain = MachineColorOverrides::new(&entries(&[("big-red", "#12ab34")]));
    assert_eq!(machine_rgb(" BIG-RED", &tokens, &plain).to_hex(), picked);
}

/// MachineColorTests.swift:54-59.
#[test]
fn a_value_that_is_no_color_is_ignored() {
    let tokens = ghostty();
    let overrides = MachineColorOverrides::new(&entries(&[
        ("big-red", "crimson"),
        ("air-blue", "#12345"),
        ("", "#12ab34"),
    ]));
    assert!(overrides.picks.is_empty());
    assert_eq!(
        machine_rgb("big-red", &tokens, &overrides),
        presence_rgb_of(presence_color("big-red"), &tokens)
    );
}

/// MachineColor.swift:35-42: the text reads at 4.5:1 on every ground it sits on.
#[test]
fn machine_text_reads_on_its_grounds() {
    let tokens = ghostty();
    let none = MachineColorOverrides::default();
    for grounds in [row_grounds(&tokens), card_grounds(&tokens, 0.14, DEFAULT_MINIMUM_OPACITY)] {
        for name in ["big-red", "air-blue", "cosmic-gray", "cmux16"] {
            let text = machine_text_rgb(name, &tokens, &none, &grounds);
            for ground in &grounds {
                assert!(text.contains_contrast(*ground), "{name} on {ground:?}");
            }
        }
    }
}

trait Contrast {
    fn contains_contrast(self, ground: Rgb) -> bool;
}
impl Contrast for Rgb {
    fn contains_contrast(self, ground: Rgb) -> bool {
        self.contrast(ground) >= 4.5 - 1e-9
    }
}

/// AgentPresenceColor.swift:41-48: FNV-1a over the scalars.
#[test]
fn the_presence_index_is_fnv1a() {
    assert_eq!(presence_index("", 8), (2_166_136_261u32 % 8) as usize);
    let a = (2_166_136_261u32 ^ 0x61).wrapping_mul(16_777_619);
    assert_eq!(presence_index("a", 8), (a % 8) as usize);
    assert_eq!(PRESENCE_ORDER[presence_index("big-red", 8)], GroupColor::Purple);
}

/// GroupColor+Theme.swift:110-113.
#[test]
fn group_ink_is_dark_unless_white_reads_better() {
    assert_eq!(ink_on(Rgb::WHITE).to_hex(), 0x1F1F1F);
    assert_eq!(ink_on(Rgb::hex(0x000080)), Rgb::WHITE);
}

// MARK: AgentIdentityToneTests

/// AgentIdentityToneTests.swift:15-27.
#[test]
fn identity_uses_the_shared_palette_and_ink() {
    for dark in [true, false] {
        let mut input = ThemeInput::GHOSTTY_DEFAULT;
        input.background = Rgb::hex(if dark { 0x171717 } else { 0xFAFAFA });
        input.foreground = Rgb::hex(if dark { 0xFAFAFA } else { 0x171717 });
        let t = ThemeTokens::derive(&input);
        for (tone, index) in [2usize, 5, 3, 6, 13].into_iter().enumerate() {
            assert_eq!(
                tone_rgb(Some(tone as i64), t.is_dark, &t.ansi, t.text_primary),
                Some(t.ansi[index].mixed(t.text_primary, if dark { 0.28 } else { 0.42 }))
            );
        }
        for bad in [None, Some(-1), Some(5)] {
            assert_eq!(tone_rgb(bad, t.is_dark, &t.ansi, t.text_primary), None);
        }
    }
}

// MARK: CardNeverOpaqueTests

/// CardNeverOpaqueTests.swift:198-210.
#[test]
fn the_card_falls_back_to_opaque_only_when_no_alpha_keeps_aa() {
    let stuck = CardMaterial::new(
        Rgb::hex(0x808080),
        &[Rgb::hex(0x8C8C8C)],
        DEFAULT_MINIMUM_OPACITY,
        false,
    );
    let fine = CardMaterial::new(
        Rgb::hex(0xFFFFFF),
        &[Rgb::hex(0x111111)],
        DEFAULT_MINIMUM_OPACITY,
        false,
    );
    assert_eq!(stuck.opacity, 1.0);
    assert!(fine.opacity < 1.0);
    assert!(fine.opacity >= DEFAULT_MINIMUM_OPACITY);
    // CardMaterial.swift:47-51: the rim is the first ink at 0.14 light, 0.18 dark.
    assert_eq!(fine.rim.a, 0.14);
    let dark = CardMaterial::new(Rgb::BLACK, &[Rgb::WHITE], DEFAULT_MINIMUM_OPACITY, true);
    assert_eq!(dark.rim.a, 0.18);
    assert_eq!(dark.tint().a, dark.opacity);
}

/// CardNeverOpaqueTests.swift:123-128 for Ghostty's default at the shipped lift
/// (ChromeTunables.swift:63): the card glass stays translucent.
#[test]
fn the_default_themes_card_stays_translucent() {
    let card = CardMaterial::for_tokens(&ghostty(), 0.14, DEFAULT_MINIMUM_OPACITY);
    assert!(card.opacity < 1.0, "{card:?}");
}

// MARK: GlassBackdropTests

fn rect(x: f64) -> GlassBackdropRect {
    GlassBackdropRect { x, y: 0.0, width: 10.0, height: 10.0 }
}

/// GlassBackdropTests.swift:53-71.
#[test]
fn a_push_carries_only_what_changed_and_the_image_only_with_a_new_key() {
    let first = GlassBackdropPayload {
        key: Some("still-1".into()),
        rect: Some(rect(0.0)),
        blur: 12.0,
        tint: "rgba(0, 0, 0, 0.5)".into(),
    };
    let image = "data:image/jpeg;base64,AA";
    let all = first.changes(None, Some(image)).unwrap();
    let keys: Vec<&str> = all.keys().map(String::as_str).collect();
    assert_eq!(keys, ["blur", "image", "key", "rect", "tint"]);
    assert_eq!(all["image"], image);
    assert_eq!(first.changes(Some(&first), Some(image)), None);

    let mut moved = first.clone();
    moved.rect = Some(rect(5.0));
    let rect_only = moved.changes(Some(&first), Some(image)).unwrap();
    assert_eq!(rect_only.keys().collect::<Vec<_>>(), ["rect"]);

    let mut new_art = first.clone();
    new_art.key = Some("still-2".into());
    let art = new_art.changes(Some(&first), Some("data:image/jpeg;base64,BB")).unwrap();
    assert_eq!(art.keys().collect::<Vec<_>>(), ["image", "key"]);

    let gone = GlassBackdropPayload::default().changes(Some(&first), None).unwrap();
    assert!(gone["image"].is_null() && gone["key"].is_null() && gone["rect"].is_null());
    assert_eq!(gone["tint"], "transparent");
}

/// GlassBackdropTests.swift:73-77.
#[test]
fn the_script_calls_the_backdrop_push() {
    let mut fields = serde_json::Map::new();
    fields.insert("key".into(), json!("still-1"));
    fields.insert("image".into(), json!("data:image/jpeg;base64,A/B"));
    fields.insert("blur".into(), json!(4));
    let script = GlassBackdropPayload::script(&fields);
    assert!(script.starts_with(
        "window.cmuxTheme && window.cmuxTheme.backdrop && window.cmuxTheme.backdrop({"
    ));
    assert!(script.contains("\"image\":\"data:image/jpeg;base64,A/B\""));
    assert!(script.ends_with("});"));
}

/// GlassBackdropPayload.swift:30-40: whole numbers write without a fraction, as
/// `JSONSerialization` does.
#[test]
fn whole_numbers_write_as_integers() {
    let payload = GlassBackdropPayload { blur: 12.0, ..Default::default() };
    let fields = payload.changes(None, None).unwrap();
    assert_eq!(fields["blur"].to_string(), "12");
    let half = GlassBackdropPayload { blur: 2.5, ..Default::default() };
    assert_eq!(half.changes(None, None).unwrap()["blur"].to_string(), "2.5");
}

// MARK: GlassLensTests

/// GlassLensTests.swift:12-17.
#[test]
fn the_toggle_turns_the_lens_on_from_plain_and_off_from_either_refracting_mode() {
    assert_eq!(GlassLensMode::Plain.lens_toggled(), GlassLensMode::Lens);
    assert_eq!(GlassLensMode::Lens.lens_toggled(), GlassLensMode::Plain);
    assert_eq!(GlassLensMode::Spectrum.lens_toggled(), GlassLensMode::Plain);
    assert_eq!(GlassLensMode::Plain.lens_toggled().lens_toggled(), GlassLensMode::Plain);
}

/// GlassLensTests.swift:19-27.
#[test]
fn reduce_transparency_and_low_power_mode_draw_plain_glass() {
    for mode in GlassLensMode::ALL {
        assert_eq!(mode.effective(false, false), mode);
        assert_eq!(mode.effective(true, false), GlassLensMode::Plain);
        assert_eq!(mode.effective(false, true), GlassLensMode::Plain);
    }
    assert!(GlassLensMode::Lens.refracts());
    assert!(GlassLensMode::Spectrum.refracts());
    assert!(GlassLensMode::Engine.refracts());
    assert!(!GlassLensMode::Plain.refracts());
    assert_eq!(GlassLensMode::Engine.lens_toggled(), GlassLensMode::Plain);
}

/// GlassLensTests.swift:29-55: the stored choice, both system switches, and plain clears.
#[test]
fn the_current_mode_reads_the_choice_and_both_system_switches() {
    assert_eq!(GlassLensMode::current(None, false, false, true), GlassLensMode::Plain);
    assert_eq!(
        GlassLensMode::current(Some("spectrum"), false, false, true),
        GlassLensMode::Spectrum
    );
    assert_eq!(GlassLensMode::current(Some("spectrum"), true, false, true), GlassLensMode::Plain);
    assert_eq!(GlassLensMode::current(Some("spectrum"), false, true, true), GlassLensMode::Plain);
    // GlassLensMode.swift:51-55: with Liquid Glass off the glass is plain.
    assert_eq!(GlassLensMode::current(Some("lens"), false, false, false), GlassLensMode::Plain);
    assert_eq!(GlassLensMode::current(Some("bogus"), false, false, true), GlassLensMode::Plain);
    assert_eq!(GlassLensMode::Plain.stored_choice(), None);
    assert_eq!(GlassLensMode::Lens.stored_choice(), Some("lens"));
}

// MARK: AttentionSteadyTests and OverlayMaterial

/// AttentionHighlightLook.swift:31-55; AttentionSteadyTests.swift:36,65 read these.
#[test]
fn attention_looks_keep_their_opacities() {
    let subtle = AttentionHighlightLook::Subtle.opacities();
    assert_eq!((subtle.resting, subtle.steady, subtle.peak), (0.4, 0.75, 0.85));
    // AttentionSteadyTests.swift:32: steady rests at 0.65 or more.
    assert!(subtle.steady >= 0.65);
    let flash = AttentionHighlightLook::Flash.opacities();
    assert_eq!((flash.resting, flash.steady), (0.0, 0.0));
    assert_eq!(AttentionHighlightLook::from_stored(Some("strong")), AttentionHighlightLook::Strong);
    assert_eq!(AttentionHighlightLook::from_stored(Some("nope")), AttentionHighlightLook::Subtle);
    assert_eq!(AttentionHighlightLook::from_stored(None), AttentionHighlightLook::Subtle);
}

/// OverlayMaterial.swift:21-24 and 68.
#[test]
fn overlays_go_opaque_under_reduce_transparency() {
    assert_eq!(OverlayMaterial::select(true, false), OverlayMaterial::LiquidGlass);
    assert_eq!(OverlayMaterial::select(false, false), OverlayMaterial::Vibrancy);
    assert_eq!(OverlayMaterial::select(true, true), OverlayMaterial::Opaque);
    assert!(OverlayMaterial::reduce_transparency(None, true));
    assert!(!OverlayMaterial::reduce_transparency(Some(false), true));
}

// MARK: C ABI

#[test]
fn every_theme_op_answers_over_the_c_abi() {
    let r = ok(
        "theme.cascade_resolve",
        json!({"cascade": {"layers": {"app": {"theme": "Nord"}, "pane": {"theme": "Vesper"}}},
               "property": "theme"}),
    );
    assert_eq!(r, json!({"value": "Vesper", "source": "pane"}));
    let r = ok(
        "theme.cascade_resolve",
        json!({"cascade": {"layers": {"app": {"theme": "Nord"}, "pane": {"theme": "Vesper"}}},
               "property": "theme", "below": "pane"}),
    );
    assert_eq!(r, json!({"value": "Nord", "source": "app"}));
    let r = ok("theme.cascade_set", json!({"property": "tint", "level": "rule", "value": "red"}));
    assert_eq!(r["layers"]["rule"]["tint"], "red");
    assert_eq!(
        ok("theme.appearance_accepts", json!({"property": "fontSize", "value": "14"})),
        json!({"accepts": true})
    );
    assert_eq!(
        ok("theme.appearance_property", json!({"property": "blur"}))["levels"],
        json!(["app", "window"])
    );
    assert_eq!(ok("theme.appearance_level", json!({"text": "rule"})), json!("rule"));
    assert_eq!(ok("theme.pane_tint", json!({"text": "#12ab34"}))["id"], "#12AB34");
    assert_eq!(ok("theme.backdrop_id", json!({"id": "desktop"})), json!({"valid": true}));

    let scopes = json!([{"level": "config"}, {"level": "room", "parent": 0, "selected": "art"},
                        {"level": "terminal", "parent": 1}]);
    let r = ok("theme.scope_resolve", json!({"scopes": scopes, "scope": 2}));
    assert_eq!(r["backdropSelection"], "art");
    assert_eq!(r["inputSource"], json!({"kind": "configInput"}));
    assert_eq!(r["source"], "config");
    let r = ok("theme.scope_can_show", json!({"scopes": scopes, "scope": 2, "candidate": 2}));
    assert_eq!(r, json!({"canShow": false}));
    let r = ok("theme.scope_pin", json!({"pin": {"kind": "selection", "id": "a"}}));
    assert_eq!(r["isPinned"], true);
    assert_eq!(ok("theme.scope_tint", json!({"tint": 3.0})), json!({"tint": 1.0}));
    assert_eq!(ok("theme.scope_level", json!({"level": "config"})), json!("room"));
    assert_eq!(
        ok("theme.scope_set_override", json!({"hasSpec": true, "hasInput": false})),
        json!({"hasSpec": false, "hasOverrideInput": false})
    );
    assert_eq!(
        ok("theme.scope_appearance", json!({"parentIsDark": false, "isDark": true})),
        json!({"explicit": true})
    );

    let r = ok(
        "theme.store_step",
        json!({"action": {"kind": "setMachineColors", "entries": {"big-red": "cyan"}}}),
    );
    assert_eq!(r["changed"], true);
    assert_eq!(r["store"]["generation"], 1);
    assert_eq!(r["store"]["machineColors"]["big-red"], "cyan");
    let again = ok(
        "theme.store_step",
        json!({"store": r["store"], "action": {"kind": "setMachineColors", "entries": {"Big-Red": "cyan"}}}),
    );
    assert_eq!(again["changed"], false);
    assert_eq!(again["store"]["machineColors"]["big-red"], "cyan");

    let r = ok(
        "theme.machine_color",
        json!({"name": " Big-Red ", "machineColors": {"big-red": "#12ab34"},
                                             "grounds": {"kind": "row"}}),
    );
    assert_eq!(r["key"], "big-red");
    assert!(r["picked"].is_object() && r["text"].is_object());
    let r = ok("theme.machine_overrides", json!({"entries": {"big-red": "cyan", "x": "nope"}}));
    assert_eq!(r["picks"].as_object().unwrap().len(), 1);
    let r = ok("theme.agent_presence", json!({"key": "big-red"}));
    assert_eq!(r["color"], "purple");
    assert!(ok("theme.group_ink", json!({"fill": {"r": 1, "g": 1, "b": 1}})).is_object());
    let r = ok("theme.agent_tone", json!({"tone": 7}));
    assert!(r["valid"].is_null() && r["rgb"].is_null());
    let r = ok("theme.attention_look", json!({"stored": "flash"}));
    assert_eq!(r["look"], "flash");
    let r = ok("theme.card_material", json!({"tokens": {}, "lift": 0.14}));
    assert!(r["opacity"].as_f64().unwrap() < 1.0);
    let r = ok(
        "theme.overlay_material",
        json!({"liquidGlassAvailable": true, "systemReduceTransparency": true}),
    );
    assert_eq!(r, json!("opaque"));
    let r = ok(
        "theme.glass_lens_mode",
        json!({"stored": "spectrum", "reduceTransparency": false, "lowPowerMode": false}),
    );
    assert_eq!(r["current"], "spectrum");
    assert!(r["toggledStored"].is_null());
    let r = ok("theme.glass_payload", json!({"payload": {"blur": 4, "tint": "transparent"}}));
    assert!(r["script"].as_str().unwrap().contains("\"blur\":4"));
    let r = ok(
        "theme.glass_payload",
        json!({"payload": {"blur": 4, "tint": "transparent"}, "sent": {"blur": 4, "tint": "transparent"}}),
    );
    assert!(r["fields"].is_null() && r["script"].is_null());
}

#[test]
fn unknown_and_invalid_theme_requests_fail() {
    let (status, _) = call("theme.nope", "{}");
    assert_ne!(status, CMUX_DESIGN_OK);
    let (status, _) =
        call("theme.scope_resolve", r#"{"scopes":[{"level":"room","parent":5}],"scope":0}"#);
    assert_ne!(status, CMUX_DESIGN_OK);
    let (status, _) =
        call("theme.store_step", r#"{"action":{"kind":"setAccent","accent":"bogus"}}"#);
    assert_ne!(status, CMUX_DESIGN_OK);
}
