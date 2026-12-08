//! Parity tests for `wallpaper::catalog::apple`: the Swift suites AppleWallpapersTests and
//! AppleWallpapersScreenSaverTests case by case (paths under Packages/macOS/CmuxNext/Tests/
//! CmuxNextDesignTests/), plus golden cases for the rules in Sources/CmuxNextDesign/
//! AppleWallpaper.swift, AppleWallpapers.swift and AppleWallpapers+ScreenSaver.swift.
//!
//! The Swift fixtures write files to a temporary folder; here the same tree is the listing, the
//! existence set and the bytes the app would send.

use base64::Engine as _;
use cmux_design_core::ops::{OpError, call};
use cmux_design_core::wallpaper::catalog::apple::{self, Disk, Entry};
use serde_json::{Value, json};
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet};

const PICTURES: &str = "/fixture/Desktop Pictures";
const ASSETS: &str = "/fixture/Assets";
const AERIALS: &str = "/fixture/aerials";
/// AppleWallpapersScreenSaverTests.swift:21, entries.json.
const ENTRIES: &str = r#"{"assets":[{"id":"A1-B2","accessibilityLabel":"Iceland Dusk"},{"id":"C3","accessibilityLabel":"Tahoe"}]}"#;

fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(format!("{}/tests/fixtures/wallpaper_catalog/{name}", env!("CARGO_MANIFEST_DIR")))
        .unwrap()
}

fn b64(bytes: &[u8]) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn set(paths: &[&str]) -> BTreeSet<String> {
    paths.iter().map(|p| p.to_string()).collect()
}

fn pic(name: &str) -> String {
    format!("{PICTURES}/{name}")
}

/// AppleWallpapersTests.swift:44 `description(_:dynamic:thumbnail:)`, as XML.
fn description(name: &str, dynamic: bool, thumbnail: Option<&str>) -> Vec<u8> {
    let mut dict = plist::Dictionary::new();
    dict.insert("isDynamic".into(), plist::Value::Boolean(dynamic));
    dict.insert("isSolar".into(), plist::Value::Boolean(false));
    dict.insert("mobileAssetID".into(), plist::Value::String(name.into()));
    dict.insert("width".into(), plist::Value::Integer(6016.into()));
    dict.insert("height".into(), plist::Value::Integer(6016.into()));
    let path = thumbnail.map_or_else(|| pic(&format!(".thumbnails/{name}.heic")), str::to_string);
    dict.insert("thumbnailPath".into(), plist::Value::String(path));
    let mut out = Vec::new();
    plist::Value::Dictionary(dict).to_writer_xml(&mut out).unwrap();
    out
}

fn binary(value: plist::Value) -> Vec<u8> {
    let mut out = Vec::new();
    value.to_writer_binary(&mut out).unwrap();
    out
}

/// AppleWallpapersTests.swift:13 `Fixture`: Desktop Pictures shaped like macOS 26's and an
/// Assets folder.
struct Fixture {
    top: Vec<Entry>,
    wallpapers: Vec<Entry>,
    exists: BTreeSet<String>,
    assets: BTreeMap<String, String>,
    descriptions: BTreeMap<String, Vec<u8>>,
    order: Vec<String>,
}

impl Fixture {
    fn new() -> Self {
        let thumbnails = [
            ".thumbnails/Sonoma.heic",
            ".thumbnails/Grid.heic",
            ".thumbnails/Grid Light.heic",
            ".thumbnails/Grid Dark.heic",
            ".thumbnails/Coast.heic",
        ];
        let top = vec![
            Entry::file("Sonoma.heic"),
            Entry::folder(
                ".thumbnails",
                thumbnails
                    .iter()
                    .map(|t| Entry::file(t.trim_start_matches(".thumbnails/")))
                    .collect(),
            ),
            Entry::folder("Solid Colors", vec![Entry::file("Blue.heic")]),
            Entry::folder(".wallpapers", vec![]),
            Entry::file("Grid.madesktop"),
            Entry::file("Coast.madesktop"),
            Entry::file("Broken.madesktop"),
            Entry::file(".orderedPictures.plist"),
        ];
        let wallpapers = vec![Entry::folder(
            "Horizon",
            vec![Entry::file("Horizon.heic"), Entry::file("Horizon Landscape.mov")],
        )];
        let mut exists: BTreeSet<String> = thumbnails.iter().map(|t| pic(t)).collect();
        exists.extend([
            pic("Sonoma.heic"),
            pic("Solid Colors/Blue.heic"),
            pic(".wallpapers/Horizon/Horizon.heic"),
        ]);
        let assets = apple::assets(&[format!("{ASSETS}/1f.asset/AssetData/Coast.heic")]);
        let descriptions = BTreeMap::from([
            (pic("Grid.madesktop"), description("Grid", true, None)),
            (pic("Coast.madesktop"), description("Coast", false, None)),
            (pic("Broken.madesktop"), description("Broken", false, Some("relative.heic"))),
        ]);
        let order_bytes =
            binary(plist::Value::Array(vec!["Coast.madesktop".into(), "Sonoma.heic".into()]));
        Fixture {
            top,
            wallpapers,
            exists,
            assets,
            descriptions,
            order: apple::ordered_pictures(&order_bytes),
        }
    }

    fn disk(&self) -> Disk<'_> {
        Disk { exists: &self.exists, assets: &self.assets, descriptions: &self.descriptions }
    }
}

// AppleWallpapersTests.swift:95 everyWallpaperIsListedInTheWallpaperPanesOrder
#[test]
fn every_wallpaper_is_listed_in_the_wallpaper_panes_order() {
    let f = Fixture::new();
    let list = apple::pictures(PICTURES, &f.top, &f.wallpapers, &f.order, &f.disk());
    let titles: Vec<&str> = list.iter().map(|w| w.title.as_str()).collect();
    assert_eq!(titles, ["Coast", "Sonoma", "Blue", "Grid", "Horizon"]);
    let by = |t: &str| list.iter().find(|w| w.title == t).unwrap();
    assert!(by("Coast").is_downloaded());
    assert!(!by("Grid").is_downloaded());
    assert_eq!(by("Sonoma").thumbnail, pic(".thumbnails/Sonoma.heic"));
    assert_eq!(by("Blue").thumbnail, pic("Solid Colors/Blue.heic"));
}

// AppleWallpapersTests.swift:95, through the op with the bytes the app sends.
#[test]
fn the_pictures_op_takes_listings_and_bytes() {
    let f = Fixture::new();
    let order = binary(plist::Value::Array(vec!["Coast.madesktop".into(), "Sonoma.heic".into()]));
    let descriptions: BTreeMap<&String, String> =
        f.descriptions.iter().map(|(k, v)| (k, b64(v))).collect();
    let reply = call(
        "wallpaper.applePictures",
        &json!({
            "desktopPictures": PICTURES,
            "top": f.top,
            "wallpapers": f.wallpapers,
            "orderedPictures": b64(&order),
            "exists": f.exists,
            "assets": f.assets,
            "descriptions": descriptions,
        }),
    )
    .unwrap();
    let titles: Vec<&str> =
        reply.as_array().unwrap().iter().map(|w| w["title"].as_str().unwrap()).collect();
    assert_eq!(titles, ["Coast", "Sonoma", "Blue", "Grid", "Horizon"]);
    assert_eq!(reply[0]["isDownloaded"], true);
    assert_eq!(reply[0]["darkImage"], format!("{ASSETS}/1f.asset/AssetData/Coast.heic"));
    assert_eq!(reply[3]["lightImage"], pic(".thumbnails/Grid Light.heic"));
}

// AppleWallpapersTests.swift:109 aWallpaperThatIsNotDownloadedShowsItsThumbnailForTheAppearance
// (lines 120-121, the selection's thumbnail and title, are BackdropSelection's: selection.rs).
#[test]
fn a_wallpaper_that_is_not_downloaded_shows_its_thumbnail_for_the_appearance() {
    let f = Fixture::new();
    let grid = apple::wallpaper(&pic("Grid.madesktop"), &f.disk()).unwrap();
    assert!(grid.is_dynamic);
    assert_eq!(apple::last_component(grid.image(false)), "Grid Light.heic");
    assert_eq!(apple::last_component(grid.image(true)), "Grid Dark.heic");
    let coast = apple::wallpaper(&pic("Coast.madesktop"), &f.disk()).unwrap();
    assert_eq!(coast.image(true), format!("{ASSETS}/1f.asset/AssetData/Coast.heic"));
}

// AppleWallpapersTests.swift:125 aPathWithDotDotResolves (line 131 is BackdropSelection's).
#[test]
fn a_path_with_dot_dot_resolves() {
    let f = Fixture::new();
    let none = BTreeMap::new();
    let disk = Disk { assets: &none, ..f.disk() };
    let sonoma = apple::wallpaper(&pic("Solid Colors/../Sonoma.heic"), &disk).unwrap();
    assert_eq!(sonoma.thumbnail, pic(".thumbnails/Sonoma.heic"));
    assert_eq!(apple::wallpaper("/a/../b.madesktop", &disk), None);
    // The picture is its own thumbnail, by the path as given.
    let y = apple::wallpaper("/x/Desktop Pictures/sub/../y.jpg", &disk).unwrap();
    assert_eq!(y.thumbnail, "/x/Desktop Pictures/sub/../y.jpg");
    assert_eq!(
        apple::thumbnail_folder("/x/Desktop Pictures/sub/../y.jpg"),
        "/x/Desktop Pictures/.thumbnails"
    );
}

// AppleWallpapersTests.swift:134 aDynamicPictureFollowsTheAppearance and :152 decode HEIC frames
// and draw views: image work that stays in Swift.

/// AppleWallpapersScreenSaverTests.swift:9 `Fixture`: aerials with entries.json, an empty
/// Desktop Pictures, and `4KSDR240FPS` holding `movies`.
fn saver_videos(movies: &[&str]) -> Vec<String> {
    let entries = vec![
        Entry::folder("4KSDR240FPS", movies.iter().map(|m| Entry::file(m)).collect()),
        Entry::file("entries.json"),
    ];
    apple::videos(PICTURES, &[], AERIALS, &entries, &apple::aerial_names(ENTRIES), &BTreeSet::new())
        .all()
}

/// AppleWallpapersScreenSaverTests.swift:29 `writeIndex(key:assetID:provider:)`.
fn index(key: &str, asset: &str, provider: &str) -> Vec<u8> {
    let mut config = plist::Dictionary::new();
    config.insert("assetID".into(), asset.into());
    let mut choice = plist::Dictionary::new();
    choice.insert("Provider".into(), provider.into());
    choice.insert("Configuration".into(), plist::Value::Data(binary(config.into())));
    choice.insert("Files".into(), plist::Value::Array(vec![]));
    let mut content = plist::Dictionary::new();
    content.insert("Choices".into(), plist::Value::Array(vec![choice.into()]));
    content.insert("Shuffle".into(), "$null".into());
    let mut inner = plist::Dictionary::new();
    inner.insert("Content".into(), content.into());
    let mut scope = plist::Dictionary::new();
    scope.insert(key.into(), inner.into());
    scope.insert("Type".into(), "idle".into());
    let mut root = plist::Dictionary::new();
    root.insert("AllSpacesAndDisplays".into(), scope.into());
    binary(root.into())
}

const AERIAL_PROVIDER: &str = "com.apple.wallpaper.choice.aerials";

// AppleWallpapersScreenSaverTests.swift:38 theIdleAerialIsItsMovingWallpaper
#[test]
fn the_idle_aerial_is_its_moving_wallpaper() {
    let videos = saver_videos(&["A1-B2.mov"]);
    let built = index("Idle", "A1-B2", AERIAL_PROVIDER);
    let saver = apple::screen_saver(Some(&built), &videos).unwrap();
    assert_eq!(apple::last_component(&saver), "A1-B2.mov");
    // The checked-in fixture is the same index, as Python's plistlib writes it.
    assert_eq!(apple::screen_saver(Some(&fixture("index-idle.plist")), &videos), Some(saver));
}

// AppleWallpapersScreenSaverTests.swift:48 aScreenSaverLinkedToTheWallpaperIsFoundEvenBeforeItIsDownloaded
#[test]
fn a_screen_saver_linked_to_the_wallpaper_is_found_even_before_it_is_downloaded() {
    let entries = vec![Entry::folder("4KSDR240FPS", vec![]), Entry::file("entries.json")];
    let found = apple::videos(
        PICTURES,
        &[],
        AERIALS,
        &entries,
        &apple::aerial_names(ENTRIES),
        &BTreeSet::new(),
    );
    let saver =
        apple::screen_saver(Some(&index("Linked", "C3", AERIAL_PROVIDER)), &found.all()).unwrap();
    assert!(saver.ends_with("/C3.mov"));
    // isPending (AppleWallpapers.swift:104): a movie not on disk, which `pending` lists.
    assert!(apple::is_video(&saver));
    assert!(found.pending.contains(&saver));
    assert!(found.present.is_empty());
}

// AppleWallpapersScreenSaverTests.swift:58 aScreenSaverThatIsNotAnAerialIsNone
#[test]
fn a_screen_saver_that_is_not_an_aerial_is_none() {
    let videos = saver_videos(&[]);
    let flurry = index("Idle", "Flurry", "com.apple.NeptuneOneExtension");
    assert_eq!(apple::screen_saver(Some(&flurry), &videos), None);
    // No index at all (the store not written yet).
    assert_eq!(apple::screen_saver(None, &videos), None);
}

// AppleWallpapers+ScreenSaver.swift:52: the displays in key order, a non-dictionary display
// dropped, a scope with neither Idle nor Linked skipped.
#[test]
fn displays_are_read_in_key_order_after_all_spaces() {
    assert_eq!(apple::screen_saver_ids(&fixture("index-displays-linked.plist")), ["C3"]);
}

// AppleWallpapers+ScreenSaver.swift:55: an Idle that is not a dictionary hides Linked
// (`(Idle ?? Linked) as? [String: Any]`).
#[test]
fn an_idle_that_is_not_a_dictionary_hides_linked() {
    let mut scope = plist::Dictionary::new();
    scope.insert("Idle".into(), "Gone".into());
    let mut linked = plist::Dictionary::new();
    linked.insert("assetID".into(), "C3".into());
    scope.insert("Linked".into(), linked.into());
    let mut root = plist::Dictionary::new();
    root.insert("AllSpacesAndDisplays".into(), scope.into());
    assert!(apple::screen_saver_ids(&binary(root.into())).is_empty());
    assert!(apple::screen_saver_ids(b"not a plist").is_empty());
}

// AppleWallpapers+ScreenSaver.swift:65 collectStrings: depth 8, dictionaries by key, data nested.
#[test]
fn collect_strings_stops_at_eight_levels() {
    let mut value = plist::Value::String("deep".into());
    for _ in 0..7 {
        value = plist::Value::Array(vec![value]);
    }
    let mut found = Vec::new();
    apple::collect_strings(&value, &mut found, 0);
    assert_eq!(found, ["deep"]);
    let mut found = Vec::new();
    apple::collect_strings(&plist::Value::Array(vec![value]), &mut found, 0);
    assert!(found.is_empty());
    let mut dict = plist::Dictionary::new();
    dict.insert("b".into(), "second".into());
    dict.insert("a".into(), "first".into());
    dict.insert("c".into(), plist::Value::Data(binary("nested".into())));
    dict.insert("d".into(), plist::Value::Integer(4.into()));
    let mut found = Vec::new();
    apple::collect_strings(&dict.into(), &mut found, 0);
    assert_eq!(found, ["first", "second", "nested"]);
}

// AppleWallpapers.swift:127 parseAerialNames and :141 isSafeAerialID.
#[test]
fn aerial_names_keep_safe_ids_and_the_first_name() {
    let text = r#"{"assets":[{"id":"A1-B2","accessibilityLabel":"Iceland Dusk"},{"id":"A1-B2","accessibilityLabel":"Later"},
        {"id":"../x","accessibilityLabel":"Escape"},{"id":"C3","accessibilityLabel":""},{"id":"D4"},"junk"]}"#;
    assert_eq!(
        apple::aerial_names(text),
        BTreeMap::from([("A1-B2".to_string(), "Iceland Dusk".to_string())])
    );
    assert!(apple::aerial_names("[]").is_empty());
    assert!(apple::aerial_names("{").is_empty());
    assert!(apple::is_safe_aerial_id(&"a".repeat(64)));
    assert!(!apple::is_safe_aerial_id(&"a".repeat(65)));
    assert!(!apple::is_safe_aerial_id(""));
    assert!(!apple::is_safe_aerial_id("com.apple"));
    assert!(!apple::is_safe_aerial_id("é"));
}

// AppleWallpapers.swift:146 isVideo, :151 hasCuts, :158 file(for:dark:), :164 cut.
#[test]
fn movie_cuts_swap_in_the_file_name_only() {
    assert!(apple::is_video("/a/B.MOV"));
    assert!(!apple::is_video("/a/B.heic"));
    let light = "/a/ Dark /Sky Light 1.mov";
    assert!(apple::has_cuts(light));
    assert!(!apple::has_cuts("/a/Sky Light 1.heic"));
    assert!(!apple::has_cuts("/a/ Light /Sky.mov"));
    assert_eq!(apple::cut(light, true), "/a/ Dark /Sky Dark 1.mov");
    assert_eq!(apple::cut("/a/ Dark /Sky Dark 1.mov", false), light);
    let exists = set(&["/a/ Dark /Sky Dark 1.mov"]);
    assert_eq!(apple::video_file(light, true, &exists), "/a/ Dark /Sky Dark 1.mov");
    assert_eq!(apple::video_file(light, false, &exists), light);
    assert_eq!(apple::video_file("/a/Sky Light 2.mov", true, &exists), "/a/Sky Light 2.mov");
}

// AppleWallpapers.swift:109 presentVideos: no portrait cuts, a dark cut only without its light
// one, shipped then downloaded each by name; :80 videos: missing aerials by name; :95 aerialFolder.
#[test]
fn videos_list_shipped_then_downloaded_then_missing() {
    let wallpapers = vec![
        Entry::folder(
            "Sky",
            vec![
                Entry::file("Sky Light 10.mov"),
                Entry::file("Sky Dark 10.mov"),
                Entry::file("Sky Portrait.mov"),
                Entry::file("Sky.heic"),
            ],
        ),
        Entry::folder("Lake", vec![Entry::file("Lake Dark 2.mov"), Entry::file("Lake 9.mov")]),
        Entry::file("loose.mov"),
    ];
    let exists = set(&[&pic(".wallpapers/Sky/Sky Light 10.mov")]);
    let aerials = vec![
        Entry::folder("Z", vec![Entry::file("zz.mov")]),
        Entry::folder("B", vec![Entry::file("A1-B2.mov"), Entry::file("notes.txt")]),
        Entry::file("top.m4v"),
        Entry::file("entries.json"),
    ];
    let names = BTreeMap::from([
        ("A1-B2".to_string(), "Iceland Dusk".to_string()),
        ("Q2".to_string(), "tahoe 10".to_string()),
        ("Q1".to_string(), "Tahoe 9".to_string()),
    ]);
    let found = apple::videos(PICTURES, &wallpapers, AERIALS, &aerials, &names, &exists);
    assert_eq!(
        found.present,
        [
            pic(".wallpapers/Lake/Lake 9.mov"),
            pic(".wallpapers/Lake/Lake Dark 2.mov"),
            pic(".wallpapers/Sky/Sky Light 10.mov"),
            format!("{AERIALS}/B/A1-B2.mov"),
            format!("{AERIALS}/top.m4v"),
            format!("{AERIALS}/Z/zz.mov"),
        ]
    );
    assert_eq!(found.pending, [format!("{AERIALS}/B/Q1.mov"), format!("{AERIALS}/B/Q2.mov")]);
    assert_eq!(apple::aerial_folder(AERIALS, &aerials), format!("{AERIALS}/B"));
    assert_eq!(apple::aerial_folder(AERIALS, &[]), format!("{AERIALS}/4KSDR240FPS"));
}

// AppleWallpaper.swift:100 AppleWallpaperAssets(folders:) and :122 recent.
#[test]
fn assets_take_asset_data_pictures_first_one_winning() {
    let files: Vec<String> = [
        "/f/1.asset/AssetData/Coast.heic",
        "/f/2.asset/AssetData/Coast.jpg",
        "/f/3.notasset/AssetData/Hill.heic",
        "/f/4.asset/Other/Hill.heic",
        "/f/5.asset/AssetData/readme.txt",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    assert_eq!(apple::assets(&files), BTreeMap::from([("Coast".to_string(), files[0].clone())]));
    assert!(apple::assets_reused(100.0, 104.9));
    assert!(!apple::assets_reused(100.0, 105.0));
    assert!(!apple::assets_reused(100.0, 99.0));
}

// AppleWallpaper.swift:41 init: isDynamic `as? Bool` takes 0 and 1; mobileAssetID names the
// download, else the file's name; the variants are read only for a dynamic wallpaper.
#[test]
fn a_description_reads_its_flags_and_asset() {
    let grid = fixture("grid.madesktop");
    let exists = set(&[
        "/fixture/Desktop Pictures/.thumbnails/Grid Light.heic",
        "/fixture/Desktop Pictures/.thumbnails/Grid Dark.heic",
    ]);
    let assets = BTreeMap::from([("Grid".to_string(), "/dl/Grid.heic".to_string())]);
    let mut dict =
        plist::Value::from_reader(std::io::Cursor::new(&grid)).unwrap().into_dictionary().unwrap();
    dict.insert("isDynamic".into(), plist::Value::Integer(1.into()));
    dict.remove("mobileAssetID");
    let descriptions = BTreeMap::from([
        ("/fixture/Desktop Pictures/Grid.madesktop".to_string(), grid.clone()),
        ("/elsewhere/Grid.MADESKTOP".to_string(), binary(dict.into())),
    ]);
    let disk = Disk { exists: &exists, assets: &assets, descriptions: &descriptions };
    let a = apple::wallpaper("/fixture/Desktop Pictures/Grid.madesktop", &disk).unwrap();
    let b = apple::wallpaper("/elsewhere/Grid.MADESKTOP", &disk).unwrap();
    for w in [&a, &b] {
        assert!(w.is_dynamic);
        assert_eq!(
            w.dark_thumbnail.as_deref(),
            Some("/fixture/Desktop Pictures/.thumbnails/Grid Dark.heic")
        );
        assert_eq!(w.full_resolution.as_deref(), Some("/dl/Grid.heic"));
    }
    assert_eq!(
        apple::probes("/fixture/Desktop Pictures/Grid.madesktop", Some(&grid)),
        exists.iter().rev().cloned().collect::<Vec<_>>()
    );
    // Not a picture, or a description with no bytes: none.
    assert_eq!(apple::wallpaper("/fixture/Desktop Pictures/notes.txt", &disk), None);
    assert_eq!(apple::wallpaper("/fixture/Desktop Pictures/Other.madesktop", &disk), None);
}

// localizedStandardCompare (AppleWallpapers.swift:76 and :177): Finder's order.
#[test]
fn titles_compare_as_finder_does() {
    assert_eq!(apple::standard_compare("Tahoe 9", "tahoe 10"), Ordering::Less);
    assert_eq!(apple::standard_compare("blue", "Coast"), Ordering::Less);
    assert_eq!(apple::standard_compare("a2", "a02"), Ordering::Greater);
    assert_eq!(apple::standard_compare("Iceland Dusk", "Tahoe"), Ordering::Less);
}

// The ops' names and errors; names not Apple's fall through (catalog/mod.rs).
#[test]
fn ops_answer_their_shapes() {
    let ids =
        call("wallpaper.screenSaverIds", &json!({"index": b64(&fixture("index-idle.plist"))}))
            .unwrap();
    assert_eq!(ids, json!(["A1-B2"]));
    let saver = call(
        "wallpaper.screenSaver",
        &json!({
            "index": b64(&fixture("index-idle.plist")),
            "aerials": AERIALS,
            "aerialEntries": [{"name": "4KSDR240FPS", "children": [{"name": "A1-B2.mov"}]}],
            "names": apple::aerial_names(ENTRIES),
        }),
    )
    .unwrap();
    assert_eq!(saver, json!(format!("{AERIALS}/4KSDR240FPS/A1-B2.mov")));
    let videos =
        call("wallpaper.appleVideos", &json!({"aerials": AERIALS, "names": {"C3": "Tahoe"}}))
            .unwrap();
    assert_eq!(videos["pending"], json!([format!("{AERIALS}/4KSDR240FPS/C3.mov")]));
    assert_eq!(videos["videos"], videos["pending"]);
    let info = call("wallpaper.videoInfo", &json!({"path": "/a/Sky Light 1.mov"})).unwrap();
    assert_eq!(info["darkCut"], "/a/Sky Dark 1.mov");
    assert_eq!(info["darkFile"], "/a/Sky Light 1.mov");
    assert_eq!(call("wallpaper.aerialIdSafe", &json!({"id": "A1"})).unwrap(), true);
    assert_eq!(call("wallpaper.aerialNames", &json!({"text": ENTRIES})).unwrap()["C3"], "Tahoe");
    assert_eq!(
        call("wallpaper.appleAssetsReused", &json!({"listed": 0.0, "now": 1.0})).unwrap(),
        true
    );
    let folders = call("wallpaper.appleFolders", &json!({})).unwrap();
    assert_eq!(folders["collectionTitle"], "Apple Wallpapers");
    assert_eq!(
        call("wallpaper.appleWallpaper", &json!({"path": "/x/y.txt"})).unwrap(),
        Value::Null
    );
    assert!(matches!(
        call("wallpaper.screenSaverIds", &json!({"index": "!!"})),
        Err(OpError::Invalid(_))
    ));
    assert!(matches!(apple::call("notApple", &json!({})), Err(OpError::Unknown)));
}
