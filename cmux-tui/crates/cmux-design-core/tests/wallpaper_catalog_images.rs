//! Parity tests for `wallpaper::catalog::{downloads, user_images}`: the pure cases of the Swift
//! suites BackdropArtDownloadsTests, BackdropImportTests and BackdropUserImagesTests, plus golden
//! cases for branches those suites do not reach, each citing the Swift line it holds to.

use cmux_design_core::ops::{OpError, call};
use cmux_design_core::wallpaper::catalog::{art, downloads, user_images as ui};
use serde_json::json;

fn entry(name: &str, modified: Option<f64>) -> ui::Entry {
    ui::Entry { name: name.to_string(), modified, regular: true, symlink: false, size: 10 }
}

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_string()).collect()
}

fn big_len() -> i64 {
    ui::MAXIMUM_IMAGE_BYTES + 1
}

// MARK: BackdropArtDownloads

/// BackdropArtDownloadsTests.swift:33: the link fetched is `<sha256>.avif`.
#[test]
fn a_download_is_fetched_by_its_hash() {
    let sha = "ab".repeat(32);
    let plan = downloads::plan("some-work", &sha).expect("plan");
    assert_eq!(plan.remote.rsplit('/').next(), Some(format!("{sha}.avif").as_str()));
    assert_eq!(plan.remote, format!("https://files.cmux.com/cmux-art/{sha}.avif"));
    // BackdropArtDownloadsTests.swift:31: cached under the id.
    assert_eq!(plan.file, "some-work.avif");
}

/// BackdropArtDownloadsTests.swift:35-37: bytes whose hash is not the manifest's are not kept.
#[test]
fn a_download_is_kept_only_when_its_hash_matches() {
    let sha = "ab".repeat(32);
    assert!(downloads::hash_matches(&sha, &sha));
    assert!(!downloads::hash_matches(&sha, &"0".repeat(64)));
    // BackdropArtDownloads.swift:60: compared lowercased.
    assert!(downloads::hash_matches(&sha.to_uppercase(), &sha));
}

/// BackdropArtDownloads.swift:71-73: an id that would leave the folder or hide names no file.
#[test]
fn a_cache_name_stays_in_the_folder() {
    assert_eq!(
        downloads::cache_name("david-death-of-marat").as_deref(),
        Some("david-death-of-marat.avif")
    );
    for bad in ["", "a/b", ".hidden", "../x"] {
        assert_eq!(downloads::cache_name(bad), None, "{bad}");
        assert_eq!(downloads::plan(bad, "ab"), None, "{bad}");
    }
}

/// BackdropArtDownloads.swift:45-47: a work plans its own id and manifest hash; an unknown id none.
#[test]
fn a_work_plans_its_manifest_hash() {
    let work = art::named("david-death-of-marat").expect("work");
    let plan = downloads::plan_for_art("david-death-of-marat").expect("plan");
    assert_eq!(plan.id, work.id);
    assert_eq!(plan.sha256, work.sha256);
    assert_eq!(plan.remote, downloads::remote_url(&work.sha256));
    assert_eq!(downloads::plan_for_art("no-such-work"), None);
}

#[test]
fn the_download_ops_answer_their_shapes() {
    let sha = "cd".repeat(32);
    let plan = call("wallpaper.downloadPlan", &json!({"id": "w", "sha256": sha})).expect("plan");
    assert_eq!(
        plan,
        json!({"id": "w", "file": "w.avif", "remote": format!("https://files.cmux.com/cmux-art/{sha}.avif"), "sha256": sha})
    );
    assert_eq!(
        call("wallpaper.downloadPlan", &json!({"id": "no-such-work"})).expect("none"),
        json!(null)
    );
    assert_eq!(
        call("wallpaper.downloadVerify", &json!({"digest": sha, "sha256": sha})).expect("ok"),
        json!(true)
    );
    assert!(matches!(call("wallpaper.downloadVerify", &json!({})), Err(OpError::Invalid(_))));
}

// MARK: BackdropUserImages

/// BackdropUserImages.swift:8-9, 29-31: pictures and movies, any case; nothing else.
#[test]
fn an_image_is_a_picture_or_movie_extension() {
    for name in [
        "a.jpg", "a.JPEG", "a.png", "a.heic", "a.heif", "a.avif", "a.webp", "a.tif", "a.tiff",
        "a.gif", "a.mov", "a.MP4", "a.m4v",
    ] {
        assert!(ui::is_image(name), "{name}");
        assert!(ui::is_media(name), "{name}");
    }
    for name in ["a.txt", "a", "png", ".png", "a.png.zip"] {
        assert!(!ui::is_image(name), "{name}");
    }
    assert!(ui::is_video("/x/clip.MOV"));
    assert!(!ui::is_video("/x/still.png"));
    assert_eq!(ui::COLLECTION, "yours");
    assert_eq!(ui::COLLECTION_TITLE, "Your images");
}

/// BackdropUserImagesTests.swift:51-57, BackdropUserImages.swift:96-99: downloaded art, and a
/// download of a work since taken out of the set, is never one of yours.
#[test]
fn downloaded_art_is_not_yours() {
    let first = format!("{}.avif", art::named("david-death-of-marat").expect("work").id);
    assert!(ui::is_downloaded_art(&first));
    assert!(ui::is_downloaded_art("/f/goya-witches-sabbath.AVIF"));
    assert!(!ui::is_downloaded_art("/f/goya-witches-sabbath.png"));
    assert!(!ui::is_downloaded_art("/f/my-photo.avif"));
    let entries = [
        entry(&first, Some(5.0)),
        entry("goya-witches-sabbath.avif", Some(5.0)),
        entry("Harbor at dusk.png", Some(1.0)),
    ];
    assert_eq!(ui::list("/f", &entries), names(&["/f/Harbor at dusk.png"]));
    // BackdropUserImagesTests.swift:60.
    assert!(!ui::contains(
        "/f",
        "/f/goya-witches-sabbath.avif",
        "/f/goya-witches-sabbath.avif",
        true,
        false
    ));
}

/// BackdropUserImages.swift:35-47: newest first, the same time by name, a missing time last,
/// hidden files skipped.
#[test]
fn the_list_is_newest_first_then_by_name() {
    let entries = [
        entry("b.png", Some(10.0)),
        entry("a.png", Some(10.0)),
        entry("old.jpg", None),
        entry("new.mov", Some(20.0)),
        entry("notes.txt", Some(30.0)),
        entry(".hidden.png", Some(40.0)),
    ];
    assert_eq!(
        ui::list("/f/", &entries),
        names(&["/f/new.mov", "/f/a.png", "/f/b.png", "/f/old.jpg"])
    );
}

/// BackdropUserImagesTests.swift:65-68, BackdropUserImages.swift:39, 61-64: a link or a folder
/// named like a picture is not listed; usage counts only what is (BackdropUserImages+Import.swift:122-127).
#[test]
fn links_and_folders_are_not_listed() {
    let mut link = entry("link.png", Some(1.0));
    link.symlink = true;
    let mut folder = entry("dir.png", Some(1.0));
    folder.regular = false;
    let entries = [link, folder, entry("own.png", Some(1.0))];
    assert_eq!(ui::list("/f", &entries), names(&["/f/own.png"]));
    assert_eq!(ui::usage(&entries), 10);
    assert_eq!(ui::usage(&[]), 0);
}

/// BackdropUserImagesTests.swift:59-67, BackdropUserImages.swift:53-58.
#[test]
fn contains_only_the_folders_own_plain_pictures() {
    let own = "/f/Harbor at dusk.png";
    assert!(ui::contains("/f", own, own, true, false));
    // :61 a picture elsewhere.
    assert!(!ui::contains(
        "/f",
        "/elsewhere/Harbor at dusk.png",
        "/elsewhere/Harbor at dusk.png",
        true,
        false
    ));
    // :64 through `..`: resolved, it is not the path asked.
    assert!(!ui::contains("/f", "/f/../Harbor at dusk.png", "/Harbor at dusk.png", true, false));
    // :67 a link in the folder.
    assert!(!ui::contains("/f", "/f/link.png", "/elsewhere/Harbor at dusk.png", true, true));
    // BackdropUserImages.swift:57: not a picture, not a plain file, or not directly in the folder.
    assert!(!ui::contains("/f", "/f/notes.txt", "/f/notes.txt", true, false));
    assert!(!ui::contains("/f", "/f/dir.png", "/f/dir.png", false, false));
    assert!(!ui::contains("/f", "/f/sub/a.png", "/f/sub/a.png", true, false));
}

/// BackdropUserImagesTests.swift:35-48, BackdropUserImages.swift:69-92.
#[test]
fn adopting_the_same_picture_adds_nothing_and_another_gets_a_free_name() {
    let source = "/elsewhere/Harbor at dusk.png";
    let first = ui::adopt("/f", source, true, false, None, &[]);
    assert_eq!(first, ui::Adopt::Copy { path: "/f/Harbor at dusk.png".to_string() });
    // :37 the same picture again: its listed copy.
    let again = ui::adopt(
        "/f",
        source,
        true,
        false,
        Some("/f/Harbor at dusk.png"),
        &names(&["Harbor at dusk.png"]),
    );
    assert_eq!(again, ui::Adopt::Keep { path: "/f/Harbor at dusk.png".to_string() });
    // :47 another picture of the same name.
    let other = ui::adopt(
        "/f",
        "/elsewhere/other/Harbor at dusk.png",
        true,
        false,
        None,
        &names(&["Harbor at dusk.png"]),
    );
    assert_eq!(other, ui::Adopt::Copy { path: "/f/Harbor at dusk 2.png".to_string() });
    // :48 the title is the stem.
    assert_eq!(ui::stem("/f/Harbor at dusk.png"), "Harbor at dusk");
}

/// BackdropUserImages.swift:71-74, 82-89: refusals, one already in the folder, the extension
/// lowercased, and a name that would read as downloaded art is skipped.
#[test]
fn adopt_golden_cases() {
    assert_eq!(ui::adopt("/f", "/x/notes.txt", true, false, None, &[]), ui::Adopt::Refuse);
    assert_eq!(ui::adopt("/f", "/x/dir.png", false, false, None, &[]), ui::Adopt::Refuse);
    assert_eq!(
        ui::adopt("/f", "/f/mine.png", true, false, None, &[]),
        ui::Adopt::Keep { path: "/f/mine.png".to_string() }
    );
    // Downloaded art in the folder is copied out as a picture of its own.
    assert_eq!(
        ui::adopt(
            "/f",
            "/f/goya-witches-sabbath.avif",
            true,
            false,
            None,
            &names(&["goya-witches-sabbath.avif"])
        ),
        ui::Adopt::Copy { path: "/f/goya-witches-sabbath 2.avif".to_string() }
    );
    // Even when the folder does not hold it, the art name itself is never taken.
    assert_eq!(ui::adopt_name("goya-witches-sabbath.avif", &[]), "goya-witches-sabbath 2.avif");
    assert_eq!(ui::adopt_name("Shot.JPG", &[]), "Shot.jpg");
    assert_eq!(ui::adopt_name("a.png", &names(&["a.png", "a 2.png"])), "a 3.png");
}

#[test]
fn the_user_image_ops_answer_their_shapes() {
    let listed = call(
        "wallpaper.userImages",
        &json!({"folder": "/f", "entries": [
            {"name": "a.png", "modified": 2.0, "size": 7},
            {"name": "b.png", "size": 3},
            {"name": "c.png", "symlink": true, "size": 99},
        ]}),
    )
    .expect("list");
    assert_eq!(listed, json!({"paths": ["/f/a.png", "/f/b.png"], "usage": 10}));
    assert_eq!(
        call(
            "wallpaper.userImageContains",
            &json!({"folder": "/f", "path": "/f/a.png", "resolved": "/f/a.png", "regular": true, "symlink": false})
        )
        .expect("contains"),
        json!(true)
    );
    assert_eq!(
        call("wallpaper.userImageAdoptName", &json!({"name": "a.png", "existing": ["a.png"]}))
            .expect("name"),
        json!("a 2.png")
    );
    assert_eq!(
        call(
            "wallpaper.userImageAdopt",
            &json!({"folder": "/f", "source": "/x/a.png", "regular": true, "symlink": false})
        )
        .expect("adopt"),
        json!({"action": "copy", "path": "/f/a.png"})
    );
    assert_eq!(
        call(
            "wallpaper.userImageAdopt",
            &json!({"folder": "/f", "source": "/x/a.txt", "regular": true, "symlink": false})
        )
        .expect("refuse"),
        json!({"action": "refuse"})
    );
    assert_eq!(
        call("wallpaper.userImageCheck", &json!({"path": "/f/goya-witches-sabbath.avif"}))
            .expect("check"),
        json!({"image": true, "video": false, "downloadedArt": true})
    );
}

// MARK: BackdropUserImages+Import

/// BackdropImportTests.swift:50-53, BackdropUserImages+Import.swift:73-75.
#[test]
fn a_link_must_be_https() {
    for link in ["http://example.com/sea.jpg", "file:///etc/hosts", "ftp://example.com/a.png"] {
        assert!(!ui::is_https(link), "{link}");
    }
    assert!(ui::is_https("https://example.com/photo?id=7"));
    assert!(ui::is_https("HTTPS://user:pw@example.com:8443/a.png"));
    assert!(ui::is_https("https://[::1]/a.png"));
    for link in ["https:///a.png", "https:a.png", "not a link", ""] {
        assert!(!ui::is_https(link), "{link}");
    }
}

/// BackdropUserImages+Import.swift:27, 29, 78-80.
#[test]
fn the_cap_follows_the_servers_type() {
    assert_eq!(ui::MAXIMUM_IMAGE_BYTES, 52_428_800);
    assert_eq!(ui::MAXIMUM_VIDEO_BYTES, 524_288_000);
    assert_eq!(ui::cap(Some("image/png")), ui::MAXIMUM_IMAGE_BYTES);
    assert_eq!(ui::cap(Some("IMAGE/JPEG")), ui::MAXIMUM_IMAGE_BYTES);
    assert_eq!(ui::cap(Some("video/mp4")), ui::MAXIMUM_VIDEO_BYTES);
    assert_eq!(ui::cap(Some("application/octet-stream")), ui::MAXIMUM_VIDEO_BYTES);
    assert_eq!(ui::cap(None), ui::MAXIMUM_VIDEO_BYTES);
}

/// BackdropImportTests.swift:75-84, BackdropUserImages+Import.swift:84-92.
#[test]
fn a_link_name_cannot_climb_out_of_the_download_folder() {
    assert_eq!(
        ui::download_name("https://example.com/..%2F..%2Fevil.png", Some("png"), None),
        Ok("evil.png".to_string())
    );
    assert_eq!(ui::safe_stem("https://example.com/...png"), "Background");
    assert_eq!(ui::safe_stem("https://example.com/a%3Ab%5Cc.png"), "a-b-c");
}

/// BackdropUserImages+Import.swift:86-91: golden cases for the branches the suite does not reach.
#[test]
fn safe_stem_golden_cases() {
    // No extension: the whole name. The query is not the name.
    assert_eq!(ui::safe_stem("https://example.com/photo?id=7"), "photo");
    // Cut at the last dot only.
    assert_eq!(ui::safe_stem("https://example.com/a.b.png"), "a.b");
    // Leading dots, dashes and spaces dropped; trailing spaces trimmed.
    assert_eq!(ui::safe_stem("https://example.com/-%20.x%20.png"), "x");
    // Newlines become dashes.
    assert_eq!(ui::safe_stem("https://example.com/a%0Ab.png"), "a-b");
    // At most 80 characters.
    let long = "é".repeat(100);
    assert_eq!(ui::safe_stem(&format!("https://example.com/{long}.png")).chars().count(), 80);
    // No path at all.
    assert_eq!(ui::safe_stem("https://example.com"), "Background");
    assert_eq!(ui::safe_stem("https://example.com/"), "Background");
    // A trailing slash: the folder's name.
    assert_eq!(ui::safe_stem("https://example.com/sea/"), "sea");
}

/// BackdropImportTests.swift:56-70, BackdropUserImages+Import.swift:96-113.
#[test]
fn a_link_is_named_for_its_bytes_and_refused_when_it_is_not_media() {
    // :64 PNG bytes behind a link without an extension.
    assert_eq!(
        ui::download_name("https://example.com/photo?id=7", Some("png"), None),
        Ok("photo.png".to_string())
    );
    // :65-67 an HTML page called .png: no picture type, no movie type, not a movie link.
    assert_eq!(ui::download_name("https://example.com/page.png", None, None), Err(ui::NOT_MEDIA));
    // :68-70 a 404.
    assert_eq!(ui::response_cap(Some(404), Some("text/plain"), 0), Err(ui::DOWNLOAD_FAILED));
}

/// BackdropUserImages+Import.swift:98-107: golden cases for the movie and extension branches.
#[test]
fn download_name_golden_cases() {
    // The picture type wins over the server's movie type.
    assert_eq!(
        ui::download_name("https://e.com/x.mov", Some("JPEG"), Some("mov")),
        Ok("x.jpeg".to_string())
    );
    // The server's movie type.
    assert_eq!(
        ui::download_name("https://e.com/clip", None, Some("mp4")),
        Ok("clip.mp4".to_string())
    );
    // The link's own movie extension.
    assert_eq!(ui::download_name("https://e.com/clip.M4V", None, None), Ok("clip.m4v".to_string()));
    // A picture type the backdrop does not show (ImageIO reads BMP, say).
    assert_eq!(ui::download_name("https://e.com/x.bmp", Some("bmp"), None), Err(ui::NOT_MEDIA));
    // A movie type that is not one of the three.
    assert_eq!(ui::download_name("https://e.com/x.avi", None, Some("avi")), Err(ui::NOT_MEDIA));
}

/// BackdropUserImages+Import.swift:65: the size held to once the file is named.
#[test]
fn a_named_download_is_held_to_its_kinds_cap() {
    assert!(ui::download_size_ok("x.png", ui::MAXIMUM_IMAGE_BYTES));
    assert!(!ui::download_size_ok("x.png", big_len()));
    assert!(ui::download_size_ok("x.mp4", big_len()));
    assert!(!ui::download_size_ok("x.MOV", ui::MAXIMUM_VIDEO_BYTES + 1));
}

/// BackdropImportTests.swift:87-110, BackdropUserImages+Import.swift:202, 212-220, 232-251.
#[test]
fn a_link_stops_at_its_cap_and_never_follows_a_redirect_off_https() {
    // :91-92 declared too long for a picture.
    assert_eq!(ui::response_cap(Some(200), Some("image/png"), big_len()), Err(ui::TOO_LARGE));
    // :94 no length declared: stopped once the count passes a picture's cap.
    let cap = ui::response_cap(Some(200), Some("image/png"), -1).expect("cap");
    let mut count = ui::Count::new(cap);
    assert!(count.add(&[0, 0, 0, 0], ui::MAXIMUM_IMAGE_BYTES));
    assert!(!count.add(&[0], 1));
    // :96 called a video, but a picture's bytes: a picture's cap from the first chunk.
    let cap = ui::response_cap(Some(200), Some("video/mp4"), -1).expect("cap");
    assert_eq!(cap, ui::MAXIMUM_VIDEO_BYTES);
    let mut count = ui::Count::new(cap);
    assert!(!count.add(&[0x89, 0x50, 0x4E, 0x47], 4 + big_len()));
    assert_eq!(count.cap, ui::MAXIMUM_IMAGE_BYTES);
    // :99-100, :107-109 a redirect to http.
    assert!(!ui::is_https("http://example.com/plain.png"));
}

/// BackdropUserImages+Import.swift:213-219, 235-238: golden cases.
#[test]
fn response_and_chunk_golden_cases() {
    // Not HTTP: no status to check.
    assert_eq!(ui::response_cap(None, Some("video/mp4"), -1), Ok(ui::MAXIMUM_VIDEO_BYTES));
    assert_eq!(
        ui::response_cap(Some(299), None, ui::MAXIMUM_VIDEO_BYTES),
        Ok(ui::MAXIMUM_VIDEO_BYTES)
    );
    assert_eq!(ui::response_cap(Some(199), None, 0), Err(ui::DOWNLOAD_FAILED));
    assert_eq!(ui::response_cap(Some(300), None, 0), Err(ui::DOWNLOAD_FAILED));
    // A failed status is reported before a long declared length.
    assert_eq!(ui::response_cap(Some(500), Some("image/png"), big_len()), Err(ui::DOWNLOAD_FAILED));
    // Only the first chunk is sniffed.
    let mut count = ui::Count::new(ui::MAXIMUM_VIDEO_BYTES);
    assert!(count.add(b"\0\0\0\0", 4));
    assert!(count.add(&[0x89, 0x50, 0x4E, 0x47], ui::MAXIMUM_IMAGE_BYTES));
    assert_eq!(count.cap, ui::MAXIMUM_VIDEO_BYTES);
    assert!(count.sniffed);
}

/// BackdropUserImages+Import.swift:191-198: the picture signatures, golden cases.
#[test]
fn looks_like_picture_reads_the_signatures() {
    assert!(ui::looks_like_picture(&[0x89, 0x50, 0x4E, 0x47, 0x0D]));
    assert!(ui::looks_like_picture(&[0xFF, 0xD8, 0xFF]));
    assert!(ui::looks_like_picture(b"GIF89a"));
    assert!(ui::looks_like_picture(b"RIFF\0\0\0\0WEBPVP8 "));
    assert!(!ui::looks_like_picture(b"RIFF\0\0\0\0AVI "));
    assert!(!ui::looks_like_picture(b"RIFF\0\0\0\0WEB"));
    assert!(!ui::looks_like_picture(&[0x89, 0x50, 0x4E]));
    assert!(!ui::looks_like_picture(b"\0\0\0\x18ftypmp42"));
    assert!(!ui::looks_like_picture(&[]));
}

#[test]
fn the_import_ops_answer_their_shapes() {
    assert_eq!(
        call("wallpaper.importCheck", &json!({"link": "http://e.com/a.png"})).expect("check"),
        json!(ui::NOT_HTTPS)
    );
    assert_eq!(
        call("wallpaper.importCheck", &json!({"link": "https://e.com/a.png"})).expect("check"),
        json!(null)
    );
    assert_eq!(
        call("wallpaper.importCap", &json!({"mimeType": "image/gif"})).expect("cap"),
        json!(ui::MAXIMUM_IMAGE_BYTES)
    );
    assert_eq!(
        call("wallpaper.importCap", &json!({})).expect("cap"),
        json!(ui::MAXIMUM_VIDEO_BYTES)
    );
    assert_eq!(
        call("wallpaper.importResponse", &json!({"status": 404})).expect("response"),
        json!({"error": "cmux.settings.backdrop.download_failed"})
    );
    assert_eq!(
        call("wallpaper.importResponse", &json!({"status": 200, "mimeType": "image/png"}))
            .expect("response"),
        json!({"cap": ui::MAXIMUM_IMAGE_BYTES})
    );
    assert_eq!(
        call(
            "wallpaper.importChunk",
            &json!({"count": {"cap": ui::MAXIMUM_VIDEO_BYTES, "written": 0, "sniffed": false}, "head": [0xFF, 0xD8, 0xFF], "len": 3})
        )
        .expect("chunk"),
        json!({"count": {"cap": ui::MAXIMUM_IMAGE_BYTES, "written": 3, "sniffed": true}, "over": false})
    );
    assert_eq!(
        call("wallpaper.importName", &json!({"link": "https://e.com/page.png"})).expect("name"),
        json!({"error": "cmux.settings.backdrop.not_media"})
    );
    assert_eq!(
        call("wallpaper.importName", &json!({"link": "https://e.com/p?x=1", "image": "png"}))
            .expect("name"),
        json!({"name": "p.png"})
    );
    assert_eq!(
        call("wallpaper.importSize", &json!({"name": "a.png", "size": big_len()})).expect("size"),
        json!(ui::TOO_LARGE)
    );
    assert_eq!(
        call("wallpaper.importSize", &json!({"name": "a.mp4", "size": big_len()})).expect("size"),
        json!(null)
    );
    assert_eq!(
        call("wallpaper.safeStem", &json!({"link": "https://e.com/...png"})).expect("stem"),
        json!("Background")
    );
    assert_eq!(
        call("wallpaper.looksLikePicture", &json!({"bytes": [71, 73, 70, 56]})).expect("sniff"),
        json!(true)
    );
    assert!(matches!(call("wallpaper.importChunk", &json!({})), Err(OpError::Invalid(_))));
}
