//! Parity tests for `cmux_design_core::wallpaper::catalog`: the cases of the Swift suites the
//! rules came from (Packages/macOS/CmuxNext/Tests: DailyBackgroundTests, BackdropArtCatalogTests,
//! BackdropTimeOfDayTests, PaneBackdropPlanTests, LiveWallpaperSelectionTests,
//! ShaderWallpaperTests, VideoWallpaperTests), each citing its file and line, plus golden cases
//! for the branches they miss and the `wallpaper.*` ops' JSON shapes.

use cmux_design_core::ops::call;
use cmux_design_core::wallpaper::catalog::art::{self, Rgb};
use cmux_design_core::wallpaper::catalog::daily::{self, Rotation};
use cmux_design_core::wallpaper::catalog::selection::{self, Found, Selection};
use cmux_design_core::wallpaper::catalog::window::{
    self, Backdrop, MARKER_TINT_ALPHA, Material, Mode, Pin, Tokens,
};
use cmux_design_core::wallpaper::shader;
use cmux_design_core::wallpaper::zone::{Transition, Zone};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

/// DailyBackgroundTests.swift:51: 01:40 BST on 14 Oct 2026.
const TODAY: f64 = 1_791_938_451.0;

/// Europe/London across 2026 (DailyBackgroundTests.swift:55).
fn london() -> Zone {
    Zone {
        offset: 0,
        transitions: vec![
            Transition { at: 1_774_746_000.0, offset: 3_600 },
            Transition { at: 1_792_890_000.0, offset: 0 },
        ],
    }
}

fn op(name: &str, request: Value) -> Value {
    match call(&format!("wallpaper.{name}"), &request) {
        Ok(value) => value,
        Err(error) => panic!("wallpaper.{name}: {error:?}"),
    }
}

// MARK: the art set (BackdropArtCatalogTests.swift)

#[test]
fn the_catalog_has_every_manifest_work() {
    assert_eq!(art::works().len(), 178);
    let ids: BTreeSet<&str> = art::works().iter().map(|w| w.id.as_str()).collect();
    assert_eq!(ids.len(), 178);
    assert!(art::works().iter().all(|w| art::COLLECTIONS.contains(&w.collection.as_str())));
}

/// BackdropArtCatalogTests.swift:20.
#[test]
fn the_picker_groups_art_into_five_collections() {
    let mut order: Vec<&str> = Vec::new();
    for work in art::bundled() {
        if order.last() != Some(&work.collection.as_str()) {
            order.push(&work.collection);
        }
    }
    let all: Vec<&str> = art::works().iter().map(|w| w.collection.as_str()).collect();
    let mut every: Vec<&str> = Vec::new();
    for collection in art::COLLECTIONS {
        if all.contains(&collection) {
            every.push(collection);
        }
    }
    assert_eq!(every, ["darkArt", "museumIcons", "calm", "dore", "eastAsian"]);
    // `bundled` keeps each collection's run together, in the picker's order.
    let mut seen = BTreeSet::new();
    assert!(order.iter().all(|c| seen.insert(*c)));
}

/// BackdropArtCatalogTests.swift:30: "Title — Artist", both parts non-empty.
#[test]
fn every_art_choice_is_labelled_title_and_artist() {
    for work in art::works() {
        let label = work.label();
        let parts: Vec<&str> = label.split(" — ").collect();
        assert!(parts.len() == 2 && parts.iter().all(|p| !p.is_empty()), "{}: {label}", work.id);
    }
}

/// BackdropArtCatalogTests.swift:44.
#[test]
fn a_retired_id_still_chooses_art() {
    for (old, new) in art::RETIRED_IDS {
        assert_eq!(art::by_raw(old), None, "{old}");
        assert_eq!(art::named(old).map(|w| w.id.as_str()), Some(new), "{old}");
        assert_eq!(Selection::parse(old), Some(Selection::Art { id: new.to_string() }));
    }
    assert_eq!(art::RETIRED_IDS.len(), 11);
}

/// BackdropArtCatalogTests.swift:57.
#[test]
fn a_removed_work_falls_back_to_the_default_background() {
    for id in ["goya-saturn", "gentileschi-judith", "bocklin-isle-of-the-dead"] {
        assert_eq!(art::named(id), None);
        assert!(!selection::bundled_ids().iter().any(|b| b == id));
        assert_eq!(Selection::parse(id), None);
        assert_eq!(op("art", json!({"id": id})), json!({"removed": true}));
    }
    assert!(art::REMOVED_IDS.iter().all(|id| art::by_raw(id).is_none()));
    assert_eq!(op("art", json!({"id": "no-such-work"})), Value::Null);
}

/// BackdropArtCatalogTests.swift:83: 12 to 24 dark works ship in the app.
#[test]
fn a_starter_set_of_dark_works_ships_in_the_app() {
    let bundled: Vec<_> = art::works().iter().filter(|w| w.bundled).collect();
    assert!((12..=24).contains(&bundled.len()), "{}", bundled.len());
    assert!(bundled.iter().all(|w| w.tone == "dark"));
}

/// BackdropArt+Library `quietZone` and `attribution`.
#[test]
fn a_work_reads_its_quiet_side_and_attribution() {
    let work = art::works().first().expect("a work");
    let zone = work.quiet_zone();
    assert_eq!(zone.x, if work.quiet_left() { 0.02 } else { 0.56 });
    assert_eq!((zone.y, zone.width, zone.height), (0.06, 0.42, 0.88));
    assert!(work.attribution().ends_with(" · Public domain"));
    assert!(work.attribution().starts_with(&format!("{} · {}", work.title, work.artist)));
}

/// BackdropArt+Accent: black and gray never win, the most chroma wins, the first of equals.
#[test]
fn the_accent_hue_is_the_most_colorful_dominant_color() {
    let black = Rgb { r: 10, g: 10, b: 30 };
    let gray = Rgb { r: 120, g: 120, b: 128 };
    let red = Rgb { r: 200, g: 40, b: 40 };
    let blue = Rgb { r: 40, g: 40, b: 200 };
    let vivid = Rgb { r: 255, g: 0, b: 0 };
    assert_eq!(art::accent_hue(&[black, gray]), None);
    assert_eq!(art::accent_hue(&[gray, red, vivid]), Some(vivid));
    assert_eq!(art::accent_hue(&[red, blue]), Some(red));
    assert_eq!(art::accent_hue(&[]), None);
    assert_eq!(
        op("accentHue", json!({"palette": [gray, blue]})),
        json!({"r": 40, "g": 40, "b": 200})
    );
}

#[test]
fn hex_colors_read_their_channels() {
    assert_eq!(art::hex("#FF8800"), Some(0xFF8800));
    assert_eq!(art::hex("FF8800"), Some(0xFF8800));
    assert_eq!(art::hex("#FFF"), None);
    assert_eq!(art::rgb(0x336699), Rgb { r: 0x33, g: 0x66, b: 0x99 });
}

// MARK: Shuffle (DailyBackgroundTests.swift, BackdropTimeOfDayTests.swift)

/// DailyBackgroundTests.swift:116: every work once per cycle, no two days in a row the same, and
/// an hour into the day still the day's work.
#[test]
fn the_rotation_visits_every_work_once_per_cycle() {
    let utc = Zone::fixed(0);
    let start = 1_791_763_200.0; // 2026-10-12 00:00 UTC
    let count = daily::ROTATION.len();
    let works: Vec<&str> = (0..count)
        .map(|day| daily::daily(start + day as f64 * 86_400.0, &utc).expect("a work"))
        .collect();
    assert_eq!(works.iter().collect::<BTreeSet<_>>().len(), count);
    assert!(works.windows(2).all(|pair| pair.first() != pair.get(1)));
    assert_eq!(daily::daily(start + 3_600.0, &utc), works.first().copied());
}

/// DailyBackgroundTests.swift:148: listed by hand, no repeats, every id a work, and every work
/// listed (the East Asian works of #49137 and #47322 were left out until 2026-12-03).
#[test]
fn the_daily_set_is_listed_by_hand() {
    let ids: BTreeSet<&str> = daily::ROTATION.iter().copied().collect();
    assert_eq!(ids.len(), daily::ROTATION.len());
    assert_eq!(daily::rotation().len(), daily::ROTATION.len());
    let order: Vec<&str> =
        art::works().iter().map(|w| w.id.as_str()).filter(|id| ids.contains(id)).collect();
    assert_eq!(order, daily::ROTATION, "the daily set keeps catalog order");
    assert_eq!(ids.len(), art::works().len(), "the daily set is the whole catalog");
}

/// DailyBackgroundTests.swift:55, :83: the day turns at local midnight, not at the era's local
/// mean time, and the next day starts at the next local midnight.
#[test]
fn the_day_turns_at_local_midnight() {
    let zone = london();
    // 14 Oct 2026 in London.
    assert_eq!(daily::day_number(TODAY, &zone), 20_740 + daily::DAY_ONE_1970);
    let midnight = 1_791_932_400.0; // 14 Oct 00:00 BST
    let next = daily::next_day(TODAY, &zone);
    assert_eq!(next, 1_792_018_800.0); // 15 Oct 00:00 BST
    assert_eq!(daily::daily(midnight, &zone), daily::daily(TODAY, &zone));
    assert_eq!(daily::daily(next - 1.0, &zone), daily::daily(TODAY, &zone));
    assert_ne!(daily::daily(next + 60.0, &zone), daily::daily(TODAY, &zone));
    assert_eq!(Rotation::Daily.next_turn(next + 60.0, &zone), daily::next_day(next + 60.0, &zone));
}

/// BackdropTimeOfDayTests.swift:148: every N minutes on the local clock.
#[test]
fn rotation_every_n_minutes() {
    let tokyo = Zone::fixed(32_400);
    let rotation = Rotation::parse("45").expect("45");
    assert_eq!(rotation, Rotation::Minutes(45));
    assert_eq!(Rotation::from_minutes(90.0), Some(Rotation::Minutes(90)));
    assert!(Rotation::parse("0").is_none() && Rotation::parse("1441").is_none());
    assert_eq!(Rotation::parse("15m"), Some(Rotation::QuarterHour));
    let start = 1_778_375_400.0; // 2026-05-10 10:10 JST
    assert_eq!(rotation.next_turn(start, &tokyo), 1_778_376_600.0); // 10:30 JST
    let indices: BTreeSet<i64> =
        (0..4).filter_map(|n| rotation.index(4, start + f64::from(n) * 2_700.0, &tokyo)).collect();
    assert_eq!(indices.len(), 4);
}

/// BackdropRotation's raw values (golden: Swift `Int(_:)` takes a sign, not spaces or decimals).
#[test]
fn rotation_raw_values() {
    assert_eq!(Rotation::parse("hourly"), Some(Rotation::Hourly));
    assert_eq!(Rotation::parse("daily"), Some(Rotation::Daily));
    assert_eq!(Rotation::parse("+30"), Some(Rotation::Minutes(30)));
    assert_eq!(Rotation::parse("-30"), None);
    assert_eq!(Rotation::parse(" 30"), None);
    assert_eq!(Rotation::parse("30.0"), None);
    assert_eq!(Rotation::parse("1440"), Some(Rotation::Minutes(1_440)));
    assert_eq!(Rotation::from_minutes(2.5), Some(Rotation::Minutes(3)));
    assert_eq!(Rotation::from_minutes(0.5), None);
    assert_eq!(Rotation::from_minutes(f64::NAN), None);
    assert_eq!(Rotation::Minutes(7).raw(), "7");
    assert_eq!(daily::CHOICES.map(Rotation::raw), ["15m", "hourly", "daily"]);
    assert_eq!(Rotation::Hourly.index(0, TODAY, &london()), None);
}

/// `dailyStride`: the first prime 97...53 prime to the count.
#[test]
fn the_stride_is_prime_to_the_count() {
    assert_eq!(daily::stride(151), 97);
    assert_eq!(daily::stride(97), 89);
    assert_eq!(daily::stride(97 * 89), 83);
    assert_eq!(daily::stride(1), 97);
}

// MARK: selections (LiveWallpaperSelectionTests, ShaderWallpaperTests, VideoWallpaperTests)

/// LiveWallpaperSelectionTests.swift:8.
#[test]
fn live_ids_round_trip() {
    let live = Selection::parse("live:ink-drift").expect("live");
    assert_eq!(live, Selection::Live { id: "ink-drift".into() });
    assert_eq!(live.id(), "live:ink-drift");
}

/// LiveWallpaperSelectionTests.swift:16.
#[test]
fn malformed_live_ids_are_refused() {
    for id in ["live:", "live: ink", "live:ink drift"] {
        assert_eq!(Selection::parse(id), None, "{id}");
    }
}

/// LiveWallpaperSelectionTests.swift:21, :57.
#[test]
fn a_live_wallpaper_is_no_video_and_groups_by_pack() {
    let live = Selection::Live { id: "ink-drift".into() };
    assert!(!live.is_video());
    assert_eq!(live.follows_appearance(None), Some(false));
    assert_eq!(live.picker_collection(None).as_deref(), Some("live"));
    assert_eq!(live.picker_collection(Some("Ink")).as_deref(), Some("live-pack:Ink"));
}

/// ShaderWallpaperTests.swift:18, :25.
#[test]
fn shader_ids_read_back_and_unknown_shaders_are_no_value() {
    for s in shader::all() {
        let selection = Selection::parse(&s.id).expect("a shader");
        assert_eq!(selection.id(), s.id);
        assert_eq!(selection.picker_collection(None).as_deref(), Some(shader::COLLECTION));
        assert_eq!(selection.follows_appearance(None), Some(true));
        assert_eq!(selection.shader(), Some(s.raw.as_str()));
    }
    assert_eq!(Selection::parse("shader:plasma"), None);
}

/// VideoWallpaperTests.swift:298, :318: a moving wallpaper's light cut lists as a video titled
/// without its cut, follows the appearance, and reads back.
#[test]
fn a_moving_wallpaper_follows_its_cuts() {
    let path =
        "/System/Library/Desktop Pictures/.wallpapers/Sonoma/Sonoma Graphic Light Landscape.mov";
    let moving = Selection::parse(&format!("system:{path}")).expect("system");
    assert!(moving.is_video());
    assert_eq!(moving.picker_collection(None).as_deref(), Some("video"));
    assert_eq!(moving.file_title(&BTreeMap::new()).as_deref(), Some("Sonoma Graphic"));
    assert_eq!(moving.follows_appearance(None), Some(true));
    assert_ne!(moving.variant_id(true, None), moving.variant_id(false, None));
    assert_eq!(moving.variant_id(true, None), Some(format!("system:{path}|dark")));
    let aerial = Selection::System { path: "/Aerials/4KSDR240FPS/A1B2.mov".into() };
    let names = BTreeMap::from([("A1B2".to_string(), "Tahoe Morning".to_string())]);
    assert_eq!(aerial.file_title(&names).as_deref(), Some("Tahoe Morning"));
    assert_eq!(aerial.follows_appearance(None), Some(false));
    assert_eq!(aerial.variant_id(true, None), Some(aerial.id()));
}

/// BackdropSelection `init?(id:)`'s order and refusals (golden).
#[test]
fn ids_parse_in_order() {
    assert_eq!(Selection::parse("desktop"), Some(Selection::Desktop));
    assert_eq!(
        Selection::parse("system:/a/b.heic"),
        Some(Selection::System { path: "/a/b.heic".into() })
    );
    assert_eq!(Selection::parse("system:a/b.heic"), None);
    assert_eq!(
        Selection::parse("file:/x/y.png"),
        Some(Selection::File { path: "/x/y.png".into() })
    );
    assert_eq!(Selection::parse("file:y.png"), None);
    assert_eq!(Selection::parse("appearance:desktop|desktop"), None);
    assert_eq!(Selection::parse(""), None);
    let work = &art::works().first().expect("a work").id;
    assert_eq!(Selection::parse(work), Some(Selection::Art { id: work.clone() }));
}

/// BackdropSelection `id`, `resolved`, `pickerCollection`, `followsAppearance`, `variantID`.
#[test]
fn pairs_and_moments_say_their_sides() {
    let light = Selection::System { path: "/p/Day.heic".into() };
    let dark = Selection::File { path: "/u/Night.png".into() };
    let pair = Selection::Pair { light: Box::new(light.clone()), dark: Box::new(dark.clone()) };
    assert_eq!(pair.id(), "appearance:system:/p/Day.heic|file:/u/Night.png");
    assert_eq!(pair.resolved(true), &dark);
    assert_eq!(pair.resolved(false), &light);
    assert_eq!(pair.picker_collection(None), None);
    assert_eq!(pair.follows_appearance(None), Some(true));
    assert_eq!(pair.variant_id(true, None), Some("file:/u/Night.png".into()));
    assert_eq!(pair.variant_id(false, None), None, "a still's follow is the image's to say");
    assert_eq!(pair.variant_id(false, Some(true)), Some("system:/p/Day.heic|light".into()));
    let same = Selection::Pair { light: Box::new(light.clone()), dark: Box::new(light.clone()) };
    assert_eq!(same.follows_appearance(Some(false)), Some(false));
    assert_eq!(light.picker_collection(None).as_deref(), Some("apple"));
    assert_eq!(dark.picker_collection(None).as_deref(), Some("yours"));
    assert_eq!(
        Selection::File { path: "/u/clip.mov".into() }.picker_collection(None).as_deref(),
        Some("video")
    );
    let moment = Selection::Moment { path: "/p/Sonoma.heic".into(), frame: 3, dark: true };
    assert_eq!(moment.id(), "system:/p/Sonoma.heic|frame:3|dark");
    assert_eq!(moment.pinned_frame(), Some((3, true)));
    assert_eq!(moment.picker_collection(None).as_deref(), Some("apple"));
    assert_eq!(moment.follows_appearance(None), Some(false));
    assert_eq!(Selection::Desktop.picker_collection(None), None);
    assert_eq!(Selection::Desktop.variant_id(true, None), Some("desktop".into()));
}

// MARK: the picker's order (BackdropCatalog, BackdropCatalogStore)

#[test]
fn the_catalog_lists_in_the_pickers_order() {
    let found = Found {
        yours: vec!["file:/u/a.png".into(), "file:/u/b.mov".into(), "nonsense".into()],
        apple: vec!["/S/Sequoia.heic".into()],
        moving: vec!["/S/.wallpapers/M/M Light Landscape.mov".into(), "/A/4K/Z.mov".into()],
        live: vec!["live:ink-drift".into()],
        existing: BTreeSet::from(["/A/4K/Z.mov".to_string()]),
    };
    let choices = selection::choices(&found);
    let bundled = selection::bundled_ids();
    let shaders: Vec<String> = shader::all().into_iter().map(|s| s.id).collect();
    let mut expected = bundled.clone();
    expected.extend(["file:/u/a.png", "desktop", "system:/S/Sequoia.heic"].map(String::from));
    expected.push("system:/S/.wallpapers/M/M Light Landscape.mov".into());
    expected.push("system:/A/4K/Z.mov".into());
    expected.push("file:/u/b.mov".into());
    expected.extend(shaders);
    expected.push("live:ink-drift".into());
    assert_eq!(choices, expected);
    // VideoWallpaperTests.swift:314: every choice reads back.
    assert!(
        choices.iter().all(|id| Selection::parse(id).is_some_and(|s| s.id() == *id)),
        "{choices:?}"
    );
    assert_eq!(
        selection::pending_video_paths(&found),
        BTreeSet::from(["/S/.wallpapers/M/M Light Landscape.mov".to_string()])
    );
    // BackdropCatalog.swift:18: `bundled` is every `BackdropArt` case, by collection.
    assert_eq!(bundled.len(), art::works().len());
}

#[test]
fn the_store_watches_the_folders_pictures_come_from() {
    let folders = selection::watch_folders(
        "/S",
        "/A",
        &["/Assets".to_string()],
        Some("/U"),
        &["system:/A/4K/Z.mov".into(), "system:/S/x.heic".into(), "file:/u/v.mov".into()],
    );
    let expected: BTreeSet<String> =
        ["/S", "/S/.wallpapers", "/A", "/Assets", "/U", "/A/4K"].map(String::from).into();
    assert_eq!(folders, expected);
}

// MARK: window and pane backdrops (PaneBackdropPlanTests.swift)

const ART: &str = "system:/System/Library/Desktop Pictures/Sequoia.heic";

/// PaneBackdropPlanTests.swift:11: a see-through window over `selection` (translucent at 0.7).
fn backdrop(selection: Option<&str>, reduce_transparency: bool) -> Backdrop {
    let mut backdrop =
        Backdrop::new(if selection.is_none() { 1.0 } else { 0.7 }, 0, reduce_transparency, false);
    backdrop.selection = selection.map(String::from);
    backdrop
}

/// PaneBackdropPlanTests.swift:18.
#[test]
fn shared_mode_without_own_background_draws_nothing() {
    let plan = window::pane_plan(
        Mode::Shared,
        &Pin::Inherit,
        None,
        &backdrop(Some(ART), false),
        true,
        None,
    );
    assert_eq!((plan.art.is_none(), plan.cover, plan.tint.is_none()), (true, false, true));
    assert!(!plan.needs_view());
}

/// PaneBackdropPlanTests.swift:24.
#[test]
fn per_pane_mode_draws_its_own_copy_of_the_shared_art() {
    let shared = backdrop(Some(ART), false);
    let plan = window::pane_plan(Mode::PerPane, &Pin::Inherit, None, &shared, true, None);
    let drawn = plan.art.expect("art");
    assert_eq!(drawn.selection.as_deref(), Some(ART));
    assert_eq!(drawn.material, Material::Translucent);
    assert_eq!(drawn.tint_opacity, shared.tint_opacity);
    assert!(!plan.cover);
}

/// PaneBackdropPlanTests.swift:34.
#[test]
fn own_pick_draws_in_shared_mode_too() {
    let own = Pin::Selection(ART.into());
    let plan =
        window::pane_plan(Mode::Shared, &own, None, &backdrop(Some(ART), false), false, None);
    assert_eq!(plan.art.expect("art").selection.as_deref(), Some(ART));
}

/// PaneBackdropPlanTests.swift:39.
#[test]
fn own_none_covers_inherited_art_with_the_plain_background() {
    let plan =
        window::pane_plan(Mode::Shared, &Pin::None, None, &backdrop(None, false), true, None);
    assert!(plan.art.is_none());
    assert!(plan.cover);
}

/// PaneBackdropPlanTests.swift:45.
#[test]
fn own_none_without_inherited_art_needs_no_cover() {
    let plan =
        window::pane_plan(Mode::PerPane, &Pin::None, None, &backdrop(None, false), false, None);
    assert!(!plan.needs_view());
}

/// PaneBackdropPlanTests.swift:50.
#[test]
fn reduce_transparency_draws_no_art_but_keeps_the_marker_tint() {
    let own = Pin::Selection(ART.into());
    let plan = window::pane_plan(
        Mode::PerPane,
        &own,
        Some(json!("red")),
        &backdrop(Some(ART), true),
        true,
        None,
    );
    assert!(plan.art.is_none());
    assert_eq!(plan.tint, Some(json!("red")));
    assert!(plan.needs_view());
}

/// PaneBackdropPlanTests.swift:59.
#[test]
fn tint_alone_is_a_marker_in_an_opaque_window() {
    let plan = window::pane_plan(
        Mode::Shared,
        &Pin::Inherit,
        Some(json!("#3366FF")),
        &backdrop(None, false),
        false,
        None,
    );
    assert!(plan.art.is_none());
    assert_eq!(plan.tint, Some(json!("#3366FF")));
    assert_eq!(plan.tint_alpha, MARKER_TINT_ALPHA);
}

/// PaneBackdropPlan `themeArt`: a theme's art draws per pane over an inherited pick.
#[test]
fn theme_art_draws_per_pane() {
    let shared = backdrop(Some(ART), false);
    let plan =
        window::pane_plan(Mode::Shared, &Pin::Inherit, None, &shared, false, Some("desktop"));
    assert_eq!(plan.art.expect("art").selection.as_deref(), Some("desktop"));
    let own = Pin::None;
    let plan = window::pane_plan(Mode::Shared, &own, None, &shared, true, Some("desktop"));
    assert_eq!(plan.art.expect("own none ignores theme art").selection.as_deref(), Some(ART));
}

/// WindowBackdrop's init: the material from opacity, blur, glass and Reduce Transparency.
#[test]
fn the_window_material_follows_opacity_and_blur() {
    let cases = [
        ((1.0, 0, false, true), Material::Opaque, 1.0, 0),
        ((0.7, 0, false, true), Material::Translucent, 0.7, 0),
        ((0.7, 12, false, true), Material::Frosted, 0.7, 12),
        ((0.7, -1, false, true), Material::GlassRegular, 0.7, 0),
        ((0.7, -2, false, true), Material::GlassClear, 0.7, 0),
        ((0.7, -1, false, false), Material::Frosted, 0.7, 20),
        ((0.7, 0, true, true), Material::Opaque, 1.0, 0),
        ((1.5, 0, false, true), Material::Opaque, 1.0, 0),
        ((-0.5, 0, false, true), Material::Translucent, 0.0, 0),
        ((1.0, -1, false, true), Material::GlassRegular, 1.0, 0),
    ];
    for ((opacity, blur, reduce, glass), material, tint, window_blur) in cases {
        let b = Backdrop::new(opacity, blur, reduce, glass);
        assert_eq!(
            (b.material, b.tint_opacity, b.window_blur_radius),
            (material, tint, window_blur),
            "{opacity} {blur} {reduce} {glass}"
        );
    }
}

/// WindowBackdrop's token init: the art's tint, the workspace tint, glass art and frosted art.
#[test]
fn a_themed_window_tints_its_art() {
    let tokens = |opacity: f64, blur: i64| Tokens {
        background_opacity: opacity,
        background_blur: blur,
        wallpaper_tint_opacity: 0.4,
        reduce_transparency: false,
        liquid_glass: true,
    };
    let plain = Backdrop::themed(&tokens(1.0, 0), None, None, None);
    assert_eq!(plain.material, Material::Opaque);
    let art = Backdrop::themed(&tokens(1.0, 0), Some(ART.into()), None, None);
    assert_eq!((art.material, art.tint_opacity), (Material::Translucent, 0.4));
    assert_eq!(art.selection.as_deref(), Some(ART));
    let seen = Backdrop::themed(&tokens(0.6, 0), None, Some(ART.into()), None);
    assert_eq!(seen.tint_opacity, 0.6);
    let workspace = Backdrop::themed(&tokens(0.6, 0), None, Some(ART.into()), Some(1.7));
    assert_eq!(workspace.material, Material::Opaque);
    let glass = Backdrop::themed(&tokens(0.6, -2), None, Some(ART.into()), None);
    assert_eq!((glass.material, glass.art_opacity), (Material::GlassClear, 0.85));
    let frosted = Backdrop::themed(&tokens(0.6, 9), None, Some(ART.into()), None);
    assert_eq!((frosted.art_blur_radius, frosted.window_blur_radius), (9, 9));
    assert_eq!(window::shown_window_opacity(0.9, Some(&seen)), 0.6);
    assert_eq!(window::shown_window_opacity(0.9, Some(&plain)), 0.9);
    assert_eq!(window::shown_window_opacity(0.9, None), 0.9);
}

#[test]
fn pane_state_and_terminal_image_values() {
    assert!(!window::has_own_values(&Pin::Inherit, None, None));
    assert!(window::has_own_values(&Pin::None, None, None));
    assert!(window::has_own_values(&Pin::Inherit, Some(&json!("red")), None));
    assert!(window::has_own_values(&Pin::Inherit, None, Some(0.5)));
    assert_eq!(window::terminal_image_opacity(1.4), 1.0);
    assert_eq!(window::terminal_image_opacity(-1.0), 0.0);
    assert_eq!(window::terminal_image_opacity(0.25), 0.25);
}

// MARK: op shapes

#[test]
fn the_catalog_ops_answer_through_the_dispatch() {
    let works = op("artWorks", json!({}));
    assert_eq!(works.as_array().map(Vec::len), Some(178));
    let collections = op("artCollections", json!({}));
    assert_eq!(collections.as_array().map(Vec::len), Some(5));
    assert_eq!(collections.pointer("/4/title"), Some(&json!("East Asian Painting")));
    let retired = op("art", json!({"id": "wheat-field-with-cypresses"}));
    assert_eq!(retired.get("id"), Some(&json!("van-gogh-wheat-field-cypresses")));
    let pick = op("dailyPick", json!({"t": TODAY, "zone": london()}));
    assert_eq!(pick.get("dayNumber"), Some(&json!(20_740 + daily::DAY_ONE_1970)));
    assert_eq!(pick.get("nextDay"), Some(&json!(1_792_018_800.0)));
    assert_eq!(pick.get("id"), Some(&json!(daily::daily(TODAY, &london()))));
    assert_eq!(op("dailyRotation", json!({})).as_array().map(Vec::len), Some(151));
    assert_eq!(op("dailyStride", json!({"count": 151})), json!(97));
    assert_eq!(op("rotationParse", json!({"rotation": "45"})), json!("45"));
    assert_eq!(op("rotationParse", json!({"rotation": 90.4})), json!("90"));
    assert_eq!(op("rotationParse", json!({"rotation": "0"})), Value::Null);
    let turn = op("rotationPick", json!({"rotation": "hourly", "t": 3_600.0, "count": 4}));
    assert_eq!(turn.get("period"), Some(&json!(1)));
    assert_eq!(turn.get("nextTurn"), Some(&json!(7_200.0)));
    assert!(call("wallpaper.rotationPick", &json!({"rotation": "never", "t": 0.0})).is_err());
    assert_eq!(
        op("selectionParse", json!({"id": "live:ink-drift"})),
        json!({"kind": "live", "id": "ink-drift"})
    );
    assert_eq!(op("selectionParse", json!({"id": "live:"})), Value::Null);
    let info = op(
        "selectionInfo",
        json!({"selection": "system:/S/.wallpapers/M/M Light Landscape.mov", "dark": true}),
    );
    assert_eq!(
        info.get("variantId"),
        Some(&json!("system:/S/.wallpapers/M/M Light Landscape.mov|dark"))
    );
    assert_eq!(info.get("pickerCollection"), Some(&json!("video")));
    assert_eq!(info.get("fileTitle"), Some(&json!("M")));
    let pair = op(
        "selectionInfo",
        json!({"selection": {"kind": "pair", "light": {"kind": "desktop"}, "dark": {"kind": "shader", "name": shader::all().first().map(|s| s.raw.clone())}}}),
    );
    assert_eq!(pair.get("followsAppearance"), Some(&json!(true)));
    assert_eq!(pair.get("resolved"), Some(&json!({"kind": "desktop"})));
    assert_eq!(op("selectionInfo", json!({"selection": "nope"})), Value::Null);
    let listed = op("catalogChoices", json!({"moving": ["/A/Z.mov"]}));
    assert_eq!(listed.get("pendingVideoPaths"), Some(&json!(["/A/Z.mov"])));
    assert_eq!(op("catalogBundled", json!({})), json!(selection::bundled_ids()));
    let folders = op(
        "catalogWatchFolders",
        json!({"systemDirectory": "/S", "aerials": "/A", "choices": ["system:/A/4K/Z.mov"]}),
    );
    assert_eq!(folders, json!(["/A", "/A/4K", "/S", "/S/.wallpapers"]));
    let window = op("windowBackdrop", json!({"backgroundOpacity": 0.7, "backgroundBlur": 4}));
    assert_eq!(window.get("material"), Some(&json!("frosted")));
    assert!(call("wallpaper.windowBackdrop", &json!({})).is_err());
    let plan = op(
        "panePlan",
        json!({"mode": "perPane", "backdrop": backdrop(Some(ART), false), "inheritedHasArt": true}),
    );
    assert_eq!(plan.get("needsView"), Some(&json!(true)));
    assert_eq!(plan.pointer("/art/material"), Some(&json!("translucent")));
    assert_eq!(op("paneHasOwnValues", json!({"pin": {"kind": "none"}})), json!(true));
    assert_eq!(op("terminalImageOpacity", json!({"opacity": 2.0})), json!(1.0));
    assert_eq!(op("shownWindowOpacity", json!({"inputOpacity": 0.3})), json!(0.3));
}

/// A side-framed work (the painting at full height on the right, over a blurred, darkened copy
/// of itself) records the painting's clear part, which `render_side`'s math gives from its focal
/// x; a work that fills its image records none, and the window shows the whole image.
#[test]
fn a_side_framed_work_records_the_painting_s_part_of_the_image() {
    let side: Vec<&art::Work> = art::works().iter().filter(|w| w.work.is_some()).collect();
    assert_eq!(side.len(), 94);
    for work in &side {
        let rect = work.work_rect();
        assert_eq!(rect, art::side_work_rect(work.focal[0]), "{}", work.id);
        assert!(rect[0] > 0.3 && rect[0] < 0.8, "{}: {rect:?}", work.id);
        assert_eq!(&rect[1..], &[0.0, 1.0, 1.0], "{}", work.id);
    }
    let sunflowers = art::by_raw("van-gogh-sunflowers").expect("sunflowers");
    assert_eq!(sunflowers.work_rect(), art::side_work_rect(sunflowers.focal[0]));
    let starry = art::by_raw("van-gogh-starry-night").expect("starry night");
    assert_eq!(starry.work, None);
    assert_eq!(starry.work_rect(), [0.0, 0.0, 1.0, 1.0]);
    assert_eq!(
        op("art", json!({"id": "van-gogh-starry-night"}))["work"],
        json!([0.0, 0.0, 1.0, 1.0])
    );
}

/// `render_side`'s geometry: a work half the canvas wide (focal x 0.75) starts at x 0.5, its
/// 64-pixel feather and 4 pixels of rounding slack past it.
#[test]
fn the_side_work_rect_skips_the_feathered_edge() {
    assert_eq!(art::side_work_rect(0.75), [0.543, 0.0, 1.0, 1.0]);
    // A narrow work keeps the 8-pixel floor on its feather.
    assert_eq!(art::side_work_rect(0.97), [0.948, 0.0, 1.0, 1.0]);
}
