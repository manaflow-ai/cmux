//! macOS's own wallpapers and aerials (Swift `AppleWallpaper`, `AppleWallpaperAssets`,
//! `AppleWallpapers`, `AppleWallpapers+ScreenSaver`): which files in Desktop Pictures the picker
//! lists and in what order, a `.madesktop` description's thumbnails and downloaded picture, the
//! moving wallpapers (shipped, downloaded and listed-but-missing aerials), aerial names from
//! `entries.json`, and the aerial the wallpaper store's index names for the screen saver.
//!
//! The crate reads no files: the app lists the folders (as [`Entry`] trees), says which files exist
//! and sends file contents (property lists as base64, `entries.json` as text).

use crate::ops::{OpError, OpResult, parse, reply};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// `AppleWallpapers.system.desktopPictures`.
pub const SYSTEM_DESKTOP_PICTURES: &str = "/System/Library/Desktop Pictures";
/// `AppleWallpapers.systemAerials`: where idleassetsd keeps the aerials and `entries.json`.
pub const SYSTEM_AERIALS: &str = "/Library/Application Support/com.apple.idleassetsd/Customer";
/// `AppleWallpaperAssets.systemFolders`: where macOS keeps downloaded desktop pictures.
pub const SYSTEM_ASSET_FOLDERS: [&str; 2] = [
    "/System/Library/AssetsV2/com_apple_MobileAsset_DesktopPicture",
    "/private/var/MobileAsset/AssetsV2/com_apple_MobileAsset_DesktopPicture",
];
/// `AppleWallpapers.storeIndex` below the user's Library folder.
pub const STORE_INDEX: &str = "Application Support/com.apple.wallpaper/Store/Index.plist";
/// `AppleWallpapers.settingsURL`.
pub const SETTINGS_URL: &str = "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension";
/// The still wallpapers' picker collection (`AppleWallpapers.collection`).
pub const COLLECTION: &str = "apple";
/// Its English title (`collectionTitle`'s default value).
pub const COLLECTION_TITLE: &str = "Apple Wallpapers";
/// The moving wallpapers' picker collection (`AppleWallpapers.videoCollection`).
pub const VIDEO_COLLECTION: &str = "video";
/// `AppleWallpapers.videoExtensions`.
pub const VIDEO_EXTENSIONS: [&str; 3] = ["mov", "mp4", "m4v"];
/// The aerial folder `videos` names for a missing aerial when none holds a movie yet.
pub const DEFAULT_AERIAL_FOLDER: &str = "4KSDR240FPS";
/// How long `AppleWallpaperAssets.recent` reuses its last listing, in seconds.
pub const ASSETS_REUSE_SECONDS: f64 = 5.0;
/// `collectStrings`' depth limit.
pub const MAX_STRING_DEPTH: usize = 8;

/// `BackdropUserImages.extensions`' still types (the video types are [`VIDEO_EXTENSIONS`]).
pub const IMAGE_EXTENSIONS: [&str; 10] =
    ["jpg", "jpeg", "png", "heic", "heif", "avif", "webp", "tif", "tiff", "gif"];

/// A file or folder as the app listed it: a folder carries its listing.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Entry {
    pub name: String,
    /// The folder's own entries; absent for a file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub children: Option<Vec<Entry>>,
}

impl Entry {
    /// A file.
    pub fn file(name: &str) -> Self {
        Self { name: name.to_string(), children: None }
    }

    /// A folder holding `children`.
    pub fn folder(name: &str, children: Vec<Entry>) -> Self {
        Self { name: name.to_string(), children: Some(children) }
    }

    fn is_folder(&self) -> bool {
        self.children.is_some()
    }

    fn listing(&self) -> &[Entry] {
        self.children.as_deref().unwrap_or_default()
    }
}

/// One macOS wallpaper as the picker lists it (Swift `AppleWallpaper`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Wallpaper {
    /// The listed file: a picture or a `.madesktop` description.
    pub path: String,
    pub title: String,
    pub thumbnail: String,
    pub light_thumbnail: Option<String>,
    pub dark_thumbnail: Option<String>,
    /// The full picture; none until it is downloaded.
    pub full_resolution: Option<String>,
    pub is_dynamic: bool,
}

impl Wallpaper {
    /// `isDownloaded`.
    pub fn is_downloaded(&self) -> bool {
        self.full_resolution.is_some()
    }

    /// `imageURL(for:)`: the full picture, else the appearance's thumbnail, else the thumbnail.
    pub fn image(&self, dark: bool) -> &str {
        if let Some(full) = &self.full_resolution {
            return full;
        }
        let side = if dark { &self.dark_thumbnail } else { &self.light_thumbnail };
        side.as_deref().unwrap_or(&self.thumbnail)
    }

    fn describe(&self) -> Value {
        json!({
            "path": self.path,
            "title": self.title,
            "thumbnail": self.thumbnail,
            "lightThumbnail": self.light_thumbnail,
            "darkThumbnail": self.dark_thumbnail,
            "fullResolution": self.full_resolution,
            "isDynamic": self.is_dynamic,
            "isDownloaded": self.is_downloaded(),
            "lightImage": self.image(false),
            "darkImage": self.image(true),
        })
    }
}

/// What reading one wallpaper needs besides its path: the files that exist, the downloaded
/// pictures by asset name ([`assets`]), and each `.madesktop` file's bytes.
#[derive(Debug, Clone, Copy)]
pub struct Disk<'a> {
    pub exists: &'a BTreeSet<String>,
    pub assets: &'a BTreeMap<String, String>,
    pub descriptions: &'a BTreeMap<String, Vec<u8>>,
}

/// `(path as NSString).lastPathComponent`: the last component, trailing slashes ignored.
pub fn last_component(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return if path.is_empty() { "" } else { "/" };
    }
    trimmed.rsplit_once('/').map_or(trimmed, |(_, last)| last)
}

/// A file name's stem and extension (`deletingPathExtension`, `pathExtension`): no extension
/// for a name with no dot, a leading dot only, or a trailing dot.
fn split_extension(name: &str) -> (&str, &str) {
    match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.is_empty() => (stem, ext),
        _ => (name, ""),
    }
}

/// `pathExtension` of a path.
pub fn path_extension(path: &str) -> &str {
    split_extension(last_component(path)).1
}

/// `URL(fileURLWithPath:).deletingPathExtension().lastPathComponent` of a path.
pub fn stem(path: &str) -> String {
    split_extension(last_component(path)).0.to_string()
}

/// `deletingLastPathComponent().path`.
fn parent(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rsplit_once('/') {
        Some(("", _)) => "/",
        Some((parent, _)) => parent,
        None => ".",
    }
}

/// `appendingPathComponent(name).path`.
pub fn join(folder: &str, name: &str) -> String {
    let base = folder.trim_end_matches('/');
    if base.is_empty() && folder.starts_with('/') {
        return format!("/{name}");
    }
    format!("{base}/{name}")
}

#[inline]
pub(super) fn ext_in(ext: &str, table: &[&str]) -> bool {
    if ext.is_ascii() {
        table.iter().any(|candidate| ext.eq_ignore_ascii_case(candidate))
    } else {
        let lower = ext.to_lowercase();
        table.contains(&lower.as_str())
    }
}

/// `BackdropUserImages.isImage`: a picture or video type the picker reads, by extension.
pub fn is_image(path: &str) -> bool {
    let ext = path_extension(path);
    ext_in(ext, &IMAGE_EXTENSIONS) || ext_in(ext, &VIDEO_EXTENSIONS)
}

/// `AppleWallpapers.isVideo`.
pub fn is_video(path: &str) -> bool {
    ext_in(path_extension(path), &VIDEO_EXTENSIONS)
}

/// `AppleWallpapers.hasCuts`: a movie whose file name has a light and a dark cut.
pub fn has_cuts(path: &str) -> bool {
    let name = last_component(path);
    is_video(path) && (name.contains(" Light ") || name.contains(" Dark "))
}

/// `AppleWallpapers.cut`: the light or dark cut's path, swapped in the file name only.
pub fn cut(path: &str, dark: bool) -> String {
    let name = last_component(path);
    let (needle, replacement) = if dark { (" Light ", " Dark ") } else { (" Dark ", " Light ") };
    if !name.contains(needle) {
        return join(parent(path), name);
    }
    let dir = parent(path);
    let base = dir.trim_end_matches('/');
    let mut out = String::with_capacity(base.len() + 1 + name.len() + 4);
    if !(base.is_empty() && dir.starts_with('/')) {
        out.push_str(base);
    }
    out.push('/');
    let mut rest = name;
    while let Some(pos) = rest.find(needle) {
        if let Some(head) = rest.get(..pos) {
            out.push_str(head);
        }
        out.push_str(replacement);
        rest = rest.get(pos + needle.len()..).unwrap_or("");
    }
    out.push_str(rest);
    out
}

/// `AppleWallpapers.file(for:dark:)`: the appearance's cut when it is there, else the movie.
pub fn video_file(path: &str, dark: bool, exists: &BTreeSet<String>) -> String {
    if has_cuts(path) {
        let cut = cut(path, dark);
        if exists.contains(&cut) {
            return cut;
        }
    }
    path.to_string()
}

/// `AppleWallpapers.isSafeAerialID`: 1 to 64 ASCII letters, digits or `-`.
pub fn is_safe_aerial_id(id: &str) -> bool {
    (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// Whether a selection's path is one [`wallpaper`] describes (`BackdropSelection.appleWallpaper`'s
/// guard): a `.madesktop` file or a file under a Desktop Pictures folder.
pub fn is_apple_wallpaper_path(path: &str) -> bool {
    let is_madesktop = if path.is_ascii() {
        const SUFFIX: &[u8] = b".madesktop";
        path.len() >= SUFFIX.len()
            && path
                .as_bytes()
                .get(path.len() - SUFFIX.len()..)
                .is_some_and(|tail| tail.eq_ignore_ascii_case(SUFFIX))
    } else {
        path.to_lowercase().ends_with(".madesktop")
    };
    is_madesktop || path.contains("/Desktop Pictures/")
}

/// Finder's order (`localizedStandardCompare`): case-insensitive, digit runs compared as
/// numbers, exact text breaking a tie (as cmux-phone-core's `natural::compare`, which that crate
/// keeps private).
pub fn standard_compare(lhs: &str, rhs: &str) -> Ordering {
    let mut l_rest = lhs;
    let mut r_rest = rhs;
    loop {
        match (next_chunk(l_rest), next_chunk(r_rest)) {
            (Some((l_digits, l_part, l_next)), Some((r_digits, r_part, r_next))) => {
                let order = match (l_digits, r_digits) {
                    (true, true) => {
                        let a = l_part.trim_start_matches('0');
                        let b = r_part.trim_start_matches('0');
                        a.len().cmp(&b.len()).then_with(|| a.cmp(b))
                    }
                    (false, false) => cmp_text_lowercase(l_part, r_part),
                    (true, false) => Ordering::Less,
                    (false, true) => Ordering::Greater,
                };
                if order != Ordering::Equal {
                    return order;
                }
                l_rest = l_next;
                r_rest = r_next;
            }
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (None, None) => return lhs.cmp(rhs),
        }
    }
}

/// Next contiguous run of either ASCII digits (`true`) or non-digits (`false`).
/// ASCII digit bytes never appear inside multi-byte UTF-8 sequences, so scanning bytes
/// always lands on valid UTF-8 character boundaries.
#[inline]
fn next_chunk(text: &str) -> Option<(bool, &str, &str)> {
    let bytes = text.as_bytes();
    let &first = bytes.first()?;
    let is_digit = first.is_ascii_digit();
    let split = bytes.iter().position(|b| b.is_ascii_digit() != is_digit).unwrap_or(bytes.len());
    let (head, tail) = text.split_at_checked(split)?;
    Some((is_digit, head, tail))
}

#[inline]
fn cmp_text_lowercase(lhs: &str, rhs: &str) -> Ordering {
    if lhs.is_ascii() && rhs.is_ascii() {
        for (&a, &b) in lhs.as_bytes().iter().zip(rhs.as_bytes().iter()) {
            let ord = a.to_ascii_lowercase().cmp(&b.to_ascii_lowercase());
            if ord != Ordering::Equal {
                return ord;
            }
        }
        return lhs.len().cmp(&rhs.len());
    }
    lhs.chars().flat_map(char::to_lowercase).cmp(rhs.chars().flat_map(char::to_lowercase))
}

/// `standardizedFileURL.pathComponents` without the leading `/`: `.` dropped, `..` taking the
/// component before it (none above the root).
fn standardized_components(path: &str) -> Vec<&str> {
    let mut out: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                out.pop();
            }
            _ => out.push(part),
        }
    }
    out
}

/// `AppleWallpaper.thumbnailFolder`: `.thumbnails` of the Desktop Pictures folder holding the
/// file, read from the standardized path, else of the file's own folder.
pub fn thumbnail_folder(path: &str) -> String {
    let mut components = standardized_components(path);
    components.pop();
    if let Some(at) = components.iter().rposition(|c| *c == "Desktop Pictures") {
        components.truncate(at.saturating_add(1));
    }
    join(&format!("/{}", components.join("/")), ".thumbnails")
}

/// A property list's root, or none when the bytes are not one.
pub fn read_plist(bytes: &[u8]) -> Option<plist::Value> {
    plist::Value::from_reader(std::io::Cursor::new(bytes)).ok()
}

/// A plist value `as? Bool`: a boolean, or a number that is exactly 0 or 1.
fn as_bool(value: &plist::Value) -> Option<bool> {
    match value {
        plist::Value::Boolean(b) => Some(*b),
        plist::Value::Integer(i) => match i.as_signed() {
            Some(0) => Some(false),
            Some(1) => Some(true),
            _ => None,
        },
        plist::Value::Real(r) if *r == 0.0 => Some(false),
        plist::Value::Real(r) if *r == 1.0 => Some(true),
        _ => None,
    }
}

/// The `<stem> <suffix>.<ext>` beside `base` when it exists (`AppleWallpaper.init`'s `variant`).
fn variant(base: &str, suffix: &str, exists: &BTreeSet<String>) -> Option<String> {
    let file = join_variant(base, suffix);
    exists.contains(&file).then_some(file)
}

fn join_variant(base: &str, suffix: &str) -> String {
    let dir = parent(base);
    let trimmed = dir.trim_end_matches('/');
    let name = stem(base);
    let ext = path_extension(base);
    let mut out = String::with_capacity(trimmed.len() + name.len() + suffix.len() + ext.len() + 3);
    if !(trimmed.is_empty() && dir.starts_with('/')) {
        out.push_str(trimmed);
    }
    out.push('/');
    out.push_str(&name);
    out.push(' ');
    out.push_str(suffix);
    out.push('.');
    out.push_str(ext);
    out
}

#[inline]
fn is_madesktop_ext(path: &str) -> bool {
    let ext = path_extension(path);
    if ext.is_ascii() {
        ext.eq_ignore_ascii_case("madesktop")
    } else {
        ext.to_lowercase() == "madesktop"
    }
}

/// `AppleWallpaper(path:assets:)`: none when the file is neither a picture nor a description
/// whose `thumbnailPath` is absolute.
pub fn wallpaper(path: &str, disk: &Disk<'_>) -> Option<Wallpaper> {
    let name = stem(path);
    if is_madesktop_ext(path) {
        let plist = read_plist(disk.descriptions.get(path)?)?;
        let dict = plist.as_dictionary()?;
        let thumbnail = dict.get("thumbnailPath")?.as_string()?;
        if !thumbnail.starts_with('/') {
            return None;
        }
        let is_dynamic = dict.get("isDynamic").and_then(as_bool).unwrap_or(false);
        let asset = dict.get("mobileAssetID").and_then(plist::Value::as_string).unwrap_or(&name);
        Some(Wallpaper {
            path: path.to_string(),
            title: name.clone(),
            thumbnail: thumbnail.to_string(),
            light_thumbnail: if is_dynamic {
                variant(thumbnail, "Light", disk.exists)
            } else {
                None
            },
            dark_thumbnail: if is_dynamic { variant(thumbnail, "Dark", disk.exists) } else { None },
            full_resolution: disk.assets.get(asset).cloned(),
            is_dynamic,
        })
    } else {
        if !is_image(path) {
            return None;
        }
        let small = join(&thumbnail_folder(path), &format!("{name}.heic"));
        Some(Wallpaper {
            path: path.to_string(),
            title: name,
            thumbnail: if disk.exists.contains(&small) { small } else { path.to_string() },
            light_thumbnail: None,
            dark_thumbnail: None,
            full_resolution: Some(path.to_string()),
            is_dynamic: false,
        })
    }
}

/// The files whose existence [`wallpaper`] reads for `path` (with its description's bytes for a
/// `.madesktop`), so the app checks only those.
pub fn probes(path: &str, description: Option<&[u8]>) -> Vec<String> {
    if is_madesktop_ext(path) {
        let thumbnail = description
            .and_then(read_plist)
            .and_then(|p| p.as_dictionary()?.get("thumbnailPath")?.as_string().map(str::to_string));
        return match thumbnail {
            Some(t) if t.starts_with('/') => {
                vec![join_variant(&t, "Light"), join_variant(&t, "Dark")]
            }
            _ => Vec::new(),
        };
    }
    if !is_image(path) {
        return Vec::new();
    }
    vec![join(&thumbnail_folder(path), &format!("{}.heic", stem(path)))]
}

/// `AppleWallpaperAssets(folders:)`: the downloaded pictures by asset name, from the files of
/// each `<folder>/<x>.asset/AssetData` in listing order; the first of a name wins.
pub fn assets(files: &[String]) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for file in files {
        let data = parent(file);
        if last_component(data) != "AssetData"
            || path_extension(parent(data)) != "asset"
            || !is_image(file)
        {
            continue;
        }
        out.entry(stem(file)).or_insert_with(|| file.clone());
    }
    out
}

/// `AppleWallpaperAssets.recent`: whether a listing made at `listed` is reused at `now`.
pub fn assets_reused(listed: f64, now: f64) -> bool {
    now - listed < ASSETS_REUSE_SECONDS && now >= listed
}

/// A listing without hidden files (`contentsOfDirectory(options: .skipsHiddenFiles)`).
fn visible(entries: &[Entry]) -> impl Iterator<Item = &Entry> {
    entries.iter().filter(|e| !e.name.starts_with('.'))
}

/// `AppleWallpapers.pictures`: Desktop Pictures' files, its subfolders' files and the HEIC
/// pictures of each `.wallpapers` folder, read as wallpapers, ranked by `.orderedPictures.plist`
/// (unranked last) and then by title in Finder's order.
pub fn pictures(
    desktop_pictures: &str,
    top: &[Entry],
    wallpapers: &[Entry],
    order: &[String],
    disk: &Disk<'_>,
) -> Vec<Wallpaper> {
    let mut files: Vec<String> = Vec::new();
    files.extend(visible(top).filter(|e| !e.is_folder()).map(|e| join(desktop_pictures, &e.name)));
    for folder in visible(top).filter(|e| e.is_folder()) {
        let base = join(desktop_pictures, &folder.name);
        files.extend(
            visible(folder.listing()).filter(|e| !e.is_folder()).map(|e| join(&base, &e.name)),
        );
    }
    let shipped = join(desktop_pictures, ".wallpapers");
    for folder in visible(wallpapers).filter(|e| e.is_folder()) {
        let base = join(&shipped, &folder.name);
        files.extend(
            visible(folder.listing())
                .filter(|e| ext_in(path_extension(&e.name), &["heic", "heif"]))
                .map(|e| join(&base, &e.name)),
        );
    }
    let mut rank: HashMap<&str, usize> = HashMap::new();
    for (at, name) in order.iter().enumerate() {
        rank.entry(name.as_str()).or_insert(at);
    }
    let mut out: Vec<Wallpaper> = files.iter().filter_map(|f| wallpaper(f, disk)).collect();
    out.sort_by(|a, b| {
        let ra = rank.get(last_component(&a.path)).copied().unwrap_or(usize::MAX);
        let rb = rank.get(last_component(&b.path)).copied().unwrap_or(usize::MAX);
        ra.cmp(&rb).then_with(|| standard_compare(&a.title, &b.title))
    });
    out
}

/// `.orderedPictures.plist`'s names: an array of strings, else none at all.
pub fn ordered_pictures(bytes: &[u8]) -> Vec<String> {
    let Some(plist::Value::Array(items)) = read_plist(bytes) else {
        return Vec::new();
    };
    items
        .iter()
        .map(|v| v.as_string().map(str::to_string))
        .collect::<Option<Vec<_>>>()
        .unwrap_or_default()
}

/// `contentsOfDirectory` of an entry's path for `files(in:)` (hidden files kept, a file: none).
fn files_in(base: &str, entry: &Entry) -> Vec<String> {
    let folder = join(base, &entry.name);
    entry.listing().iter().map(|e| join(&folder, &e.name)).collect()
}

fn by_name(mut paths: Vec<String>) -> Vec<String> {
    paths.sort_by(|a, b| standard_compare(last_component(a), last_component(b)));
    paths
}

/// `AppleWallpapers.aerialFolder`: the first (by name) folder of the aerials holding a movie,
/// else `<aerials>/4KSDR240FPS`.
pub fn aerial_folder(aerials: &str, entries: &[Entry]) -> String {
    let mut folders: Vec<&str> = entries
        .iter()
        .filter(|e| e.listing().iter().any(|f| is_video(&f.name)))
        .map(|e| e.name.as_str())
        .collect();
    folders.sort_unstable();
    join(aerials, folders.first().copied().unwrap_or(DEFAULT_AERIAL_FOLDER))
}

/// `AppleWallpapers.videos` in two parts: `present`, the movies on this Mac (Desktop Pictures'
/// `.wallpapers` ones without portrait cuts or a dark cut whose light one is there, then the
/// downloaded aerials, each by name), and `pending`, every aerial `names` lists that is not
/// downloaded, by its name, in [`aerial_folder`] (`isPending` holds for each). Paths, the
/// `system:` choices' own.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize)]
pub struct Videos {
    pub present: Vec<String>,
    pub pending: Vec<String>,
}

impl Videos {
    /// The picker's list: `present`, then `pending`.
    pub fn all(&self) -> Vec<String> {
        self.present.iter().chain(&self.pending).cloned().collect()
    }
}

/// `AppleWallpapers.videos` (see [`Videos`]).
pub fn videos(
    desktop_pictures: &str,
    wallpapers: &[Entry],
    aerials: &str,
    aerial_entries: &[Entry],
    names: &BTreeMap<String, String>,
    exists: &BTreeSet<String>,
) -> Videos {
    let shipped_root = join(desktop_pictures, ".wallpapers");
    let shipped: Vec<String> = wallpapers
        .iter()
        .flat_map(|e| files_in(&shipped_root, e))
        .filter(|p| is_video(p) && !last_component(p).contains("Portrait"))
        .filter(|p| !last_component(p).contains(" Dark ") || !exists.contains(&cut(p, false)))
        .collect();
    let downloaded: Vec<String> = aerial_entries
        .iter()
        .flat_map(|e| {
            let path = join(aerials, &e.name);
            if is_video(&path) { vec![path] } else { files_in(aerials, e) }
        })
        .filter(|p| is_video(p))
        .collect();
    let mut present = by_name(shipped);
    present.extend(by_name(downloaded));
    let have: BTreeSet<String> = present.iter().map(|p| stem(p)).collect();
    let folder = aerial_folder(aerials, aerial_entries);
    let mut missing: Vec<&String> = names.keys().filter(|id| !have.contains(*id)).collect();
    let name = |id: &String| names.get(id).cloned().unwrap_or_else(|| id.clone());
    missing.sort_by(|a, b| standard_compare(&name(a), &name(b)).then_with(|| a.cmp(b)));
    let pending = missing.iter().map(|id| join(&folder, &format!("{id}.mov"))).collect();
    Videos { present, pending }
}

/// `AppleWallpapers.parseAerialNames`: `entries.json`'s `assets[]` names by safe id, the first
/// of an id winning; none for text that is not that shape.
pub fn aerial_names(text: &str) -> BTreeMap<String, String> {
    let mut names = BTreeMap::new();
    let Ok(Value::Object(root)) = serde_json::from_str::<Value>(text) else {
        return names;
    };
    let Some(Value::Array(assets)) = root.get("assets") else {
        return names;
    };
    for asset in assets {
        let (Some(id), Some(name)) = (
            asset.get("id").and_then(Value::as_str),
            asset.get("accessibilityLabel").and_then(Value::as_str),
        ) else {
            continue;
        };
        if !is_safe_aerial_id(id) || name.is_empty() || names.contains_key(id) {
            continue;
        }
        names.insert(id.to_string(), name.to_string());
    }
    names
}

/// `AppleWallpapers.screenSaverStrings`: the safe aerial ids among the strings of the index's
/// idle choice (`Idle`, else `Linked`) of `AllSpacesAndDisplays`, else of each display in key
/// order; the first scope with any wins.
pub fn screen_saver_ids(index: &[u8]) -> Vec<String> {
    let Some(plist::Value::Dictionary(root)) = read_plist(index) else {
        return Vec::new();
    };
    let mut scopes: Vec<&plist::Dictionary> = Vec::new();
    if let Some(all) = root.get("AllSpacesAndDisplays").and_then(plist::Value::as_dictionary) {
        scopes.push(all);
    }
    if let Some(displays) = root.get("Displays").and_then(plist::Value::as_dictionary) {
        let mut keys: Vec<&String> = displays.keys().collect();
        keys.sort();
        scopes.extend(
            keys.iter()
                .filter_map(|k| displays.get(k.as_str()).and_then(plist::Value::as_dictionary)),
        );
    }
    for scope in scopes {
        let Some(idle) =
            scope.get("Idle").or_else(|| scope.get("Linked")).and_then(plist::Value::as_dictionary)
        else {
            continue;
        };
        let mut found = Vec::new();
        collect_strings(&plist::Value::Dictionary(idle.clone()), &mut found, 0);
        let ids: Vec<String> = found.into_iter().filter(|s| is_safe_aerial_id(s)).collect();
        if !ids.is_empty() {
            return ids;
        }
    }
    Vec::new()
}

/// `AppleWallpapers.collectStrings`: every string, nested data read as a property list,
/// dictionaries in key order; at most [`MAX_STRING_DEPTH`] levels.
pub fn collect_strings(value: &plist::Value, found: &mut Vec<String>, depth: usize) {
    if depth >= MAX_STRING_DEPTH {
        return;
    }
    let next = depth.saturating_add(1);
    match value {
        plist::Value::String(text) => found.push(text.clone()),
        plist::Value::Data(data) => {
            if let Some(nested) = read_plist(data) {
                collect_strings(&nested, found, next);
            }
        }
        plist::Value::Array(items) => {
            items.iter().for_each(|item| collect_strings(item, found, next));
        }
        plist::Value::Dictionary(dict) => {
            let mut keys: Vec<&String> = dict.keys().collect();
            keys.sort();
            for key in keys {
                if let Some(item) = dict.get(key.as_str()) {
                    collect_strings(item, found, next);
                }
            }
        }
        _ => {}
    }
}

/// `AppleWallpapers.screenSaver`: the first of the index's ids that is one of `videos`' movies.
pub fn screen_saver(index: Option<&[u8]>, videos: &[String]) -> Option<String> {
    let ids = screen_saver_ids(index?);
    ids.iter().find_map(|id| videos.iter().find(|p| stem(p) == *id).cloned())
}

fn decode(text: &str) -> Result<Vec<u8>, OpError> {
    base64::engine::general_purpose::STANDARD
        .decode(text)
        .map_err(|e| OpError::Invalid(format!("not base64: {e}")))
}

fn decode_opt(text: Option<&String>) -> Result<Option<Vec<u8>>, OpError> {
    text.map(|t| decode(t)).transpose()
}

/// The shared reading inputs of the wallpaper ops.
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct DiskRequest {
    /// Files that exist (the `.thumbnails` listing, light and dark variants, movie cuts).
    #[serde(default)]
    exists: BTreeSet<String>,
    /// Downloaded pictures by asset name (the `appleAssets` reply).
    #[serde(default)]
    assets: BTreeMap<String, String>,
    /// Each `.madesktop` file's bytes, base64, by path; a missing one is unreadable.
    #[serde(default)]
    descriptions: BTreeMap<String, String>,
}

impl DiskRequest {
    fn descriptions(&self) -> Result<BTreeMap<String, Vec<u8>>, OpError> {
        self.descriptions.iter().map(|(k, v)| Ok((k.clone(), decode(v)?))).collect()
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VideosRequest {
    #[serde(default = "system_desktop_pictures")]
    desktop_pictures: String,
    /// `.wallpapers`' entries (folders with their movies).
    #[serde(default)]
    wallpapers: Vec<Entry>,
    #[serde(default = "system_aerials")]
    aerials: String,
    /// The aerials folder's entries (movie folders, `entries.json`).
    #[serde(default)]
    aerial_entries: Vec<Entry>,
    /// Aerial names by id (the `aerialNames` reply).
    #[serde(default)]
    names: BTreeMap<String, String>,
    #[serde(default)]
    exists: BTreeSet<String>,
}

fn system_desktop_pictures() -> String {
    SYSTEM_DESKTOP_PICTURES.to_string()
}

fn system_aerials() -> String {
    SYSTEM_AERIALS.to_string()
}

impl VideosRequest {
    fn videos(&self) -> Videos {
        videos(
            &self.desktop_pictures,
            &self.wallpapers,
            &self.aerials,
            &self.aerial_entries,
            &self.names,
            &self.exists,
        )
    }
}

/// Runs the Apple wallpaper ops:
///
/// - `appleFolders` (`{}`): the system folders, the store index below Library, the collections.
/// - `appleWallpaper` (`{path, exists, assets, descriptions}`): the wallpaper at `path` with its
///   `lightImage` and `darkImage`, or null.
/// - `appleWallpaperProbes` (`{path, description?}`, description base64): the paths whose
///   existence `appleWallpaper` reads.
/// - `appleAssets` (`{files}`: every file of `<folder>/*.asset/AssetData`, in listing order):
///   asset name to path. `appleAssetsReused` (`{listed, now}`): whether the 5 s listing is reused.
/// - `applePictures` (`{desktopPictures?, top, wallpapers, orderedPictures?, exists, assets,
///   descriptions}`; `top` is Desktop Pictures' listing as [`Entry`]s with subfolders' listings,
///   `wallpapers` the `.wallpapers` folder's, `orderedPictures` the plist's bytes, base64):
///   the wallpapers in the picker's order.
/// - `appleVideos` (`{desktopPictures?, wallpapers, aerials?, aerialEntries, names, exists}`):
///   `{videos, present, pending, aerialFolder}` (`pending`: listed aerials not downloaded).
/// - `aerialNames` (`{text}`: entries.json): id to name. `aerialIdSafe` (`{id}`).
/// - `videoInfo` (`{path, exists?}`): `{isVideo, hasCuts, lightCut, darkCut, lightFile, darkFile}`.
/// - `screenSaverIds` (`{index}`: Index.plist bytes, base64): the idle choice's aerial ids.
/// - `screenSaver` (`{index?, videos}` or `{index?, ...appleVideos request}`): the movie path, or null.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "appleFolders" => reply(&json!({
            "desktopPictures": SYSTEM_DESKTOP_PICTURES,
            "aerials": SYSTEM_AERIALS,
            "assetFolders": SYSTEM_ASSET_FOLDERS,
            "storeIndex": STORE_INDEX,
            "settingsUrl": SETTINGS_URL,
            "collection": COLLECTION,
            "collectionTitle": COLLECTION_TITLE,
            "videoCollection": VIDEO_COLLECTION,
            "videoExtensions": VIDEO_EXTENSIONS,
            "defaultAerialFolder": DEFAULT_AERIAL_FOLDER,
        })),
        "appleWallpaper" => {
            #[derive(Deserialize)]
            struct R {
                path: String,
                #[serde(flatten)]
                disk: DiskRequest,
            }
            let r: R = parse(request)?;
            let descriptions = r.disk.descriptions()?;
            let disk = Disk {
                exists: &r.disk.exists,
                assets: &r.disk.assets,
                descriptions: &descriptions,
            };
            reply(&wallpaper(&r.path, &disk).map(|w| w.describe()))
        }
        "appleWallpaperProbes" => {
            #[derive(Deserialize)]
            struct R {
                path: String,
                description: Option<String>,
            }
            let r: R = parse(request)?;
            let bytes = decode_opt(r.description.as_ref())?;
            reply(&probes(&r.path, bytes.as_deref()))
        }
        "appleAssets" => {
            #[derive(Deserialize)]
            struct R {
                files: Vec<String>,
            }
            let r: R = parse(request)?;
            reply(&assets(&r.files))
        }
        "appleAssetsReused" => {
            #[derive(Deserialize)]
            struct R {
                listed: f64,
                now: f64,
            }
            let r: R = parse(request)?;
            reply(&assets_reused(r.listed, r.now))
        }
        "applePictures" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                #[serde(default = "system_desktop_pictures")]
                desktop_pictures: String,
                #[serde(default)]
                top: Vec<Entry>,
                #[serde(default)]
                wallpapers: Vec<Entry>,
                ordered_pictures: Option<String>,
                #[serde(flatten)]
                disk: DiskRequest,
            }
            let r: R = parse(request)?;
            let descriptions = r.disk.descriptions()?;
            let disk = Disk {
                exists: &r.disk.exists,
                assets: &r.disk.assets,
                descriptions: &descriptions,
            };
            let order = decode_opt(r.ordered_pictures.as_ref())?
                .map(|b| ordered_pictures(&b))
                .unwrap_or_default();
            let list = pictures(&r.desktop_pictures, &r.top, &r.wallpapers, &order, &disk);
            reply(&list.iter().map(Wallpaper::describe).collect::<Vec<_>>())
        }
        "appleVideos" => {
            let r: VideosRequest = parse(request)?;
            let found = r.videos();
            reply(&json!({
                "videos": found.all(),
                "present": found.present,
                "pending": found.pending,
                "aerialFolder": aerial_folder(&r.aerials, &r.aerial_entries),
            }))
        }
        "aerialNames" => {
            #[derive(Deserialize)]
            struct R {
                text: String,
            }
            let r: R = parse(request)?;
            reply(&aerial_names(&r.text))
        }
        "aerialIdSafe" => {
            #[derive(Deserialize)]
            struct R {
                id: String,
            }
            let r: R = parse(request)?;
            reply(&is_safe_aerial_id(&r.id))
        }
        "videoInfo" => {
            #[derive(Deserialize)]
            struct R {
                path: String,
                #[serde(default)]
                exists: BTreeSet<String>,
            }
            let r: R = parse(request)?;
            reply(&json!({
                "isVideo": is_video(&r.path),
                "hasCuts": has_cuts(&r.path),
                "lightCut": cut(&r.path, false),
                "darkCut": cut(&r.path, true),
                "lightFile": video_file(&r.path, false, &r.exists),
                "darkFile": video_file(&r.path, true, &r.exists),
            }))
        }
        "screenSaverIds" => {
            #[derive(Deserialize)]
            struct R {
                index: String,
            }
            let r: R = parse(request)?;
            reply(&screen_saver_ids(&decode(&r.index)?))
        }
        "screenSaver" => {
            #[derive(Deserialize)]
            struct R {
                index: Option<String>,
                videos: Option<Vec<String>>,
                #[serde(flatten)]
                listing: Value,
            }
            let r: R = parse(request)?;
            let index = decode_opt(r.index.as_ref())?;
            let videos = match r.videos {
                Some(videos) => videos,
                None => parse::<VideosRequest>(&r.listing)?.videos().all(),
            };
            reply(&screen_saver(index.as_deref(), &videos))
        }
        _ => Err(OpError::Unknown),
    }
}
