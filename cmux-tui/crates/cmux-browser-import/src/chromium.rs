//! Chromium-family profiles (Chrome, Edge, Brave, Arc's Chromium side, ...): `Bookmarks`,
//! `History`, the last session's open tabs, the default search engine and the Web Store
//! extensions (`ChromiumBookmarksParser.swift`, `ChromiumHistoryReader.swift`,
//! `ChromiumSessionReader.swift`, `ChromiumSearchEngineReader.swift`,
//! `ChromiumExtensionsReader.swift`).

use crate::json::{self, Object};
use crate::json_scan::{Cursor, ScanError};
use crate::model::{
    Bookmark, Extension, HistoryEntry, InstalledExtension, ReadError, SearchEngine, Tab,
};
use crate::pickle::{self, Pickle};
use crate::place::Place;
use crate::sqlite;
use crate::{search, time, url};
use std::borrow::Cow;
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::PathBuf;

// MARK: Bookmarks

enum ChromiumKind {
    Url,
    Folder,
    Other,
}

struct ChromiumNode<'a> {
    kind: ChromiumKind,
    name: Option<Cow<'a, str>>,
    url: Option<Cow<'a, str>>,
    date_added: Option<Cow<'a, str>>,
    children: Option<Vec<ChromiumNode<'a>>>,
}

/// A `Bookmarks` file (JSON: `roots.bookmark_bar`, `roots.other`, `roots.synced`, each a folder
/// of `url` and `folder` nodes).
pub fn bookmarks(data: &[u8]) -> Result<Vec<Bookmark>, ReadError> {
    let mut cursor = Cursor::new(data);
    let roots = parse_bookmarks_roots(&mut cursor)
        .map_err(|e| ReadError::Syntax(e.message().to_owned()))?;
    cursor.expect_eof().map_err(|e| ReadError::Syntax(e.message().to_owned()))?;
    let [bookmark_bar, other, synced] = roots.ok_or(ReadError::Shape("notBookmarks"))?;

    let mut result = Vec::new();
    let mut path = Vec::with_capacity(8);
    for (key, folder) in [("bookmark_bar", bookmark_bar), ("other", other), ("synced", synced)] {
        let Some(folder) = folder else { continue };
        let name = folder.name.as_deref().filter(|s| !s.is_empty()).unwrap_or(key);
        path.clear();
        path.push(name.to_owned());
        walk_bookmarks(&folder, &mut path, &mut result);
    }
    Ok(result)
}

fn parse_bookmarks_roots<'a>(
    cursor: &mut Cursor<'a>,
) -> Result<Option<[Option<ChromiumNode<'a>>; 3]>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut roots: Option<[Option<ChromiumNode<'a>>; 3]> = None;
    cursor.for_each_object_entry(|cur, key| {
        if key == "roots" {
            cur.skip_ws();
            if cur.peek() == Some(b'{') {
                let mut slots: [Option<ChromiumNode<'a>>; 3] = [None, None, None];
                cur.for_each_object_entry(|c, k| {
                    let slot = match k.as_ref() {
                        "bookmark_bar" => Some(0usize),
                        "other" => Some(1usize),
                        "synced" => Some(2usize),
                        _ => None,
                    };
                    if let Some(idx) = slot {
                        c.skip_ws();
                        if c.peek() == Some(b'{') {
                            let node = parse_chromium_node(c)?;
                            if let Some(entry) = slots.get_mut(idx) {
                                *entry = Some(node);
                            }
                        } else {
                            if let Some(entry) = slots.get_mut(idx) {
                                *entry = None;
                            }
                            c.skip_value()?;
                        }
                    } else {
                        c.skip_value()?;
                    }
                    Ok(())
                })?;
                roots = Some(slots);
            } else {
                roots = None;
                cur.skip_value()?;
            }
        } else {
            cur.skip_value()?;
        }
        Ok(())
    })?;
    Ok(roots)
}

fn parse_chromium_node<'a>(cursor: &mut Cursor<'a>) -> Result<ChromiumNode<'a>, ScanError> {
    let mut kind = ChromiumKind::Other;
    let mut name = None;
    let mut url = None;
    let mut date_added = None;
    let mut children = None;

    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "type" => {
                kind = match cur.read_opt_str()?.as_deref() {
                    Some("url") => ChromiumKind::Url,
                    Some("folder") => ChromiumKind::Folder,
                    _ => ChromiumKind::Other,
                };
            }
            "name" => name = cur.read_opt_str()?,
            "url" => url = cur.read_opt_str()?,
            "date_added" => date_added = cur.read_opt_str()?,
            "children" => children = parse_chromium_children(cur)?,
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;

    Ok(ChromiumNode { kind, name, url, date_added, children })
}

fn parse_chromium_children<'a>(
    cursor: &mut Cursor<'a>,
) -> Result<Option<Vec<ChromiumNode<'a>>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut all_objects = true;
    let mut list = Vec::new();
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if all_objects && cur.peek() == Some(b'{') {
            list.push(parse_chromium_node(cur)?);
            Ok(())
        } else {
            all_objects = false;
            cur.skip_value()
        }
    })?;
    Ok(all_objects.then_some(list))
}

fn walk_bookmarks<'a>(node: &ChromiumNode<'a>, path: &mut Vec<String>, result: &mut Vec<Bookmark>) {
    let Some(children) = node.children.as_deref() else { return };
    for child in children {
        let name = child.name.as_deref().unwrap_or_default();
        match child.kind {
            ChromiumKind::Url => {
                let Some(text) = child.url.as_deref().and_then(url::importable) else {
                    continue;
                };
                let added = child
                    .date_added
                    .as_deref()
                    .and_then(|t| t.parse::<i64>().ok())
                    .and_then(time::chromium);
                result.push(Bookmark {
                    title: if name.is_empty() { text } else { name }.to_owned(),
                    url: text.to_owned(),
                    folder_path: path.clone(),
                    date_added: added,
                });
            }
            ChromiumKind::Folder => {
                path.push(name.to_owned());
                walk_bookmarks(child, path, result);
                path.pop();
            }
            ChromiumKind::Other => {}
        }
    }
}

// MARK: History

/// A `History` database (`urls`: url, title, visit_count, last_visit_time), newest first.
pub fn history<'a>(file: impl Into<Place<'a>>, limit: i64) -> Result<Vec<HistoryEntry>, ReadError> {
    let database = file.into().database()?;
    let sql = format!(
        "SELECT url, title, visit_count, last_visit_time FROM urls \
         WHERE hidden = 0 AND visit_count > 0 AND {} ORDER BY last_visit_time DESC LIMIT {}",
        url::sql_filter("url"),
        limit.max(0)
    );
    let mut entries = Vec::new();
    database.query(&sql, |row| {
        let text = sqlite::text(row, 0);
        let Some(text) = text.as_deref().and_then(url::importable) else { return true };
        let Some(date) = time::chromium(sqlite::int64(row, 3)) else { return true };
        entries.push(HistoryEntry {
            url: text.to_owned(),
            title: sqlite::text(row, 1).filter(|t| !t.is_empty()),
            visit_count: sqlite::int64(row, 2),
            last_visit: date,
        });
        true
    })?;
    Ok(entries)
}

// MARK: Session

// session_service_commands.cc command ids.
const SET_TAB_WINDOW: u8 = 0;
const SET_TAB_INDEX_IN_WINDOW: u8 = 2;
const UPDATE_TAB_NAVIGATION: u8 = 6;
const SET_SELECTED_NAVIGATION_INDEX: u8 = 7;
const SET_PINNED_STATE: u8 = 12;
const TAB_CLOSED: u8 = 16;
const WINDOW_CLOSED: u8 = 17;

/// The newest `Session_*` file in a profile's `Sessions` folder (by the number after
/// `Session_`; a name without one counts as 0).
pub fn latest_session_file<'a>(sessions: impl Into<Place<'a>>) -> Option<PathBuf> {
    let sessions = sessions.into();
    let mut best: Option<(i64, String)> = None;
    for name in sessions.names() {
        let Some(number) = name.strip_prefix("Session_") else { continue };
        let number = number.parse::<i64>().unwrap_or(0);
        // The first of equal numbers stays (`max(by:)`).
        if best.as_ref().is_none_or(|(top, _)| number > *top) {
            best = Some((number, name));
        }
    }
    best.map(|(_, name)| sessions.join(&name).path())
}

/// The profile's session file: the newest `Sessions/Session_*`, else `Current Session`.
pub fn session_file<'a>(profile: impl Into<Place<'a>>) -> Option<PathBuf> {
    let profile = profile.into();
    latest_session_file(profile.join("Sessions")).or_else(|| {
        let legacy = profile.join("Current Session");
        legacy.exists().then(|| legacy.path())
    })
}

#[derive(Default)]
struct SessionTab {
    window: i32,
    index: i32,
    pinned: bool,
    selected: Option<i32>,
    navigations: HashMap<i32, (String, String)>,
}

/// The open tabs of a session file: an "SNSS" command log (after an 8-byte header, "SNSS" and
/// an int32 version, each command is a uint16 size, a uint8 id and `size - 1` payload bytes).
/// Replaying the tab and window commands gives the tabs that were open, each at its selected
/// navigation. Encrypted session files (versions 2 and 4) give none.
pub fn session(data: &[u8]) -> Vec<Tab> {
    if data.len() < 8 || data.get(..4) != Some(b"SNSS".as_slice()) {
        return Vec::new();
    }
    if !matches!(pickle::uint32(data, 4), Some(1 | 3)) {
        return Vec::new();
    }
    let mut tabs: HashMap<i32, SessionTab> = HashMap::new();
    let mut closed_windows: HashSet<i32> = HashSet::new();
    let mut offset = 8usize;
    while let Some(header) = offset.checked_add(3).and_then(|end| data.get(offset..end)) {
        let (Some(&low), Some(&high), Some(&id)) = (header.first(), header.get(1), header.get(2))
        else {
            break;
        };
        let size = usize::from(u16::from_le_bytes([low, high]));
        let Some(end) = offset.checked_add(2).and_then(|start| start.checked_add(size)) else {
            break;
        };
        if size < 1 || end > data.len() {
            break;
        }
        let payload = data.get(offset.saturating_add(3)..end).unwrap_or_default();
        offset = end;
        apply(id, payload, &mut tabs, &mut closed_windows);
    }
    let mut open: Vec<(&i32, &SessionTab)> =
        tabs.iter().filter(|(_, tab)| !closed_windows.contains(&tab.window)).collect();
    open.sort_by_key(|(id, tab)| (tab.window, tab.index, **id));
    let mut windows: Vec<i32> = open.iter().map(|(_, tab)| tab.window).collect();
    windows.sort_unstable();
    windows.dedup();
    open.into_iter()
        .filter_map(|(_, tab)| {
            let index = tab.selected.or_else(|| tab.navigations.keys().max().copied())?;
            let (text, title) = tab.navigations.get(&index)?;
            let text = url::importable(text)?;
            Some(Tab {
                url: text.to_owned(),
                title: (!title.is_empty()).then(|| title.clone()),
                window: windows.iter().position(|w| *w == tab.window).unwrap_or(0),
                pinned: tab.pinned,
            })
        })
        .collect()
}

fn apply(
    id: u8,
    payload: &[u8],
    tabs: &mut HashMap<i32, SessionTab>,
    closed_windows: &mut HashSet<i32>,
) {
    let mut raw = Pickle::raw(payload);
    match id {
        UPDATE_TAB_NAVIGATION => {
            let Some(mut pickle) = Pickle::new(payload) else { return };
            let (Some(tab), Some(index), Some(url), Some(title)) =
                (pickle.int32(), pickle.int32(), pickle.string(), pickle.string16())
            else {
                return;
            };
            tabs.entry(tab).or_default().navigations.insert(index, (url, title));
        }
        SET_SELECTED_NAVIGATION_INDEX => {
            let (Some(tab), Some(index)) = (raw.int32(), raw.int32()) else { return };
            tabs.entry(tab).or_default().selected = Some(index);
        }
        SET_TAB_WINDOW => {
            let (Some(window), Some(tab)) = (raw.int32(), raw.int32()) else { return };
            tabs.entry(tab).or_default().window = window;
        }
        SET_TAB_INDEX_IN_WINDOW => {
            let (Some(tab), Some(index)) = (raw.int32(), raw.int32()) else { return };
            tabs.entry(tab).or_default().index = index;
        }
        SET_PINNED_STATE => {
            let (Some(tab), Some(pinned)) = (raw.int32(), raw.int32()) else { return };
            tabs.entry(tab).or_default().pinned = pinned & 0xFF != 0;
        }
        TAB_CLOSED => {
            let Some(tab) = raw.int32() else { return };
            tabs.remove(&tab);
        }
        WINDOW_CLOSED => {
            let Some(window) = raw.int32() else { return };
            closed_windows.insert(window);
        }
        _ => {}
    }
}

// MARK: Search engine

/// A profile's default search engine: `Preferences`'
/// `default_search_provider_data.template_url_data` (an engine the person set), else the
/// `keywords` row of `Web Data` whose `sync_guid` is `default_search_provider.guid`. None when
/// the profile keeps the browser's own default.
pub fn search_engine<'a>(profile: impl Into<Place<'a>>) -> Option<SearchEngine> {
    let profile = profile.into();
    let data = profile.join("Preferences").read().ok()?;
    let root = json::object_or_none(&data)?;
    if let Some(template) = json::object(
        json::object(root.get("default_search_provider_data"))
            .and_then(|d| d.get("template_url_data")),
    ) && let Some(engine) = search::engine(
        json::string(template.get("short_name")),
        json::string(template.get("keyword")),
        json::string(template.get("url")),
        json::string(template.get("suggestions_url")),
    ) {
        return Some(engine);
    }
    let guid = json::non_empty(
        json::object(root.get("default_search_provider")).and_then(|p| p.get("guid")),
    )?;
    let database = profile.join("Web Data").database().ok()?;
    let quoted = guid.replace('\'', "''");
    let mut found = None;
    let _ = database.query(
        &format!(
            "SELECT short_name, keyword, url, suggest_url FROM keywords WHERE sync_guid = '{quoted}' LIMIT 1"
        ),
        |row| {
            let (name, keyword, search, suggest) = (
                sqlite::text(row, 0),
                sqlite::text(row, 1),
                sqlite::text(row, 2),
                sqlite::text(row, 3),
            );
            found = search::engine(
                name.as_deref(),
                keyword.as_deref(),
                search.as_deref(),
                suggest.as_deref(),
            );
            false
        },
    );
    found
}

// MARK: Extensions

/// Chrome's own apps that ship with every profile.
const BUILT_INS: [&str; 8] = [
    "nmmhkkegccagdldgiimedpiccmgmieda", // Chrome Web Store Payments
    "pjkljhegncpnkpknbcohdijeoejaedia", // Gmail (legacy app)
    "blpcfgokakmgnkcojhhkbfbldkacnbeo", // YouTube (legacy app)
    "apdfllckaahabafndbhieahigkjlhalf", // Google Drive (legacy app)
    "aapocclcgogkmnckokdopfmhonfmgoek", // Slides
    "aohghmighlieiainnegkcijnfilokake", // Docs
    "felcaaldnbdncclmgdcncolpebgiejap", // Sheets
    "ahfgeienlihckogmohjhadlkjgocpleb", // Web Store app
];

/// Chromium `Manifest::Location` values that can come from the store: INTERNAL (1),
/// EXTERNAL_PREF_DOWNLOAD (6). EXTERNAL_POLICY_DOWNLOAD (7) is policy, left out.
const STORE_LOCATIONS: [i64; 2] = [1, 6];

/// Chromium `Manifest::Location` values of a folder loaded in place: UNPACKED (4, Load Unpacked)
/// and COMMAND_LINE (8, `--load-extension`). Their `path` is the folder, outside the profile.
const UNPACKED_LOCATIONS: [i64; 2] = [4, 8];

struct Manifest<'a> {
    json: Object,
    folder: Place<'a>,
}

/// `extensions.settings` of `Preferences` then `Secure Preferences`, merged per id and field
/// (Secure Preferences wins).
fn extension_settings(profile: &Place<'_>) -> BTreeMap<String, Object> {
    let mut settings: BTreeMap<String, Object> = BTreeMap::new();
    for name in ["Preferences", "Secure Preferences"] {
        let Some(root) = profile.join(name).read().ok().and_then(|d| json::object_or_none(&d))
        else {
            continue;
        };
        let Some(entries) =
            json::object(json::object(root.get("extensions")).and_then(|e| e.get("settings")))
        else {
            continue;
        };
        for (id, value) in entries {
            let Some(entry) = value.as_object() else { continue };
            let merged = settings.entry(id.clone()).or_default();
            for (key, field) in entry {
                merged.insert(key.clone(), field.clone());
            }
        }
    }
    settings
}

/// An unpacked extension's folder: its settings' `path` when that is absolute (a store install's
/// is `<id>/<version>`, relative to `Extensions`).
fn unpacked_folder(entry: &Object) -> Option<String> {
    let location = json::int(entry.get("location"))?;
    if !UNPACKED_LOCATIONS.contains(&location) {
        return None;
    }
    json::non_empty(entry.get("path")).filter(|p| p.starts_with('/')).map(str::to_owned)
}

/// The extensions a profile can bring, by name: Chrome Web Store installs (reinstalled from the
/// store) and unpacked ones (their folder is copied). Sources, merged per id: `Preferences` then
/// `Secure Preferences` (`extensions.settings.<id>`) and the unpacked copies under
/// `Extensions/<id>/<version>/manifest.json` (the name resolving `__MSG_x__` through
/// `_locales/<default_locale>/messages.json`). Component, policy, default-installed and
/// off-store extensions and themes are left out: neither the store nor a folder brings them.
pub fn extensions<'a>(profile: impl Into<Place<'a>>) -> Vec<Extension> {
    let profile = profile.into();
    let settings = extension_settings(&profile);
    let installed = profile.join("Extensions");
    let mut ids: Vec<String> = settings.keys().cloned().collect();
    ids.extend(installed.names());
    ids.sort();
    ids.dedup();
    let empty = Object::new();
    let mut result: Vec<Extension> = ids
        .into_iter()
        .filter(|id| Extension::is_valid_id(id) && !BUILT_INS.contains(&id.as_str()))
        .filter_map(|id| {
            let entry = settings.get(&id).unwrap_or(&empty);
            let unpacked_path = unpacked_folder(entry);
            if let Some(location) = json::int(entry.get("location"))
                && !STORE_LOCATIONS.contains(&location)
                && unpacked_path.is_none()
            {
                return None;
            }
            if json::boolean(entry.get("was_installed_by_default")) == Some(true)
                || json::boolean(entry.get("was_installed_by_oem")) == Some(true)
            {
                return None;
            }
            // An unpacked folder is outside the profile: its settings' copy of the manifest names it.
            let manifest =
                if unpacked_path.is_some() { None } else { latest_manifest(&installed.join(&id)) };
            let pref_manifest = json::object(entry.get("manifest"));
            let name = display_name(manifest.as_ref(), pref_manifest)?;
            let field = |key: &str| {
                manifest
                    .as_ref()
                    .and_then(|m| m.json.get(key))
                    .or_else(|| pref_manifest.and_then(|p| p.get(key)))
            };
            if field("theme").is_some() {
                return None; // Themes are not extensions.
            }
            let from_store = unpacked_path.is_none()
                && json::boolean(entry.get("from_webstore"))
                    .or_else(|| {
                        json::string(manifest.as_ref().and_then(|m| m.json.get("update_url")))
                            .map(|u| u.contains("google.com"))
                    })
                    .unwrap_or(true);
            if !from_store && unpacked_path.is_none() {
                return None; // An off-store package: no store page and no folder to copy.
            }
            let state = json::int(entry.get("state"));
            let disabled =
                state == Some(0) || json::int(entry.get("disable_reasons")).unwrap_or(0) != 0;
            let version = json::string(manifest.as_ref().and_then(|m| m.json.get("version")))
                .or_else(|| json::string(pref_manifest.and_then(|p| p.get("version"))))
                .map(str::to_owned);
            Some(Extension {
                id,
                name,
                version,
                enabled: !disabled,
                from_web_store: from_store,
                unpacked_path,
            })
        })
        .collect();
    result.sort_by_key(|e| e.name.to_lowercase());
    result
}

/// Every extension a profile has, from anywhere (cmux's own Chromium profile, before an import
/// installs into it): the ids in its settings and its `Extensions` folder, with an unpacked
/// one's folder. Sorted by id.
pub fn installed_extensions<'a>(profile: impl Into<Place<'a>>) -> Vec<InstalledExtension> {
    let profile = profile.into();
    let settings = extension_settings(&profile);
    let mut found: BTreeMap<String, Option<String>> = BTreeMap::new();
    for (id, entry) in &settings {
        if Extension::is_valid_id(id) {
            found.insert(id.clone(), unpacked_folder(entry));
        }
    }
    for id in profile.join("Extensions").names() {
        if Extension::is_valid_id(&id) {
            found.entry(id).or_insert(None);
        }
    }
    found.into_iter().map(|(id, path)| InstalledExtension { id, path }).collect()
}

/// The manifest in the highest version folder that has a readable one.
fn latest_manifest<'a>(extension_folder: &Place<'a>) -> Option<Manifest<'a>> {
    let mut versions = extension_folder.names();
    versions.sort_by(|a, b| numeric_compare(b, a));
    versions.into_iter().find_map(|version| {
        let folder = extension_folder.join(&version);
        let data = folder.join("manifest.json").read().ok()?;
        Some(Manifest { json: json::object_or_none(&data)?, folder })
    })
}

/// The extension's name: the manifest's (else the preferences' copy), `__MSG_key__` looked up
/// case-insensitively in the default locale's messages, then `en`, then `en_US`.
fn display_name(manifest: Option<&Manifest<'_>>, pref_manifest: Option<&Object>) -> Option<String> {
    let raw = manifest
        .and_then(|m| m.json.get("name"))
        .or_else(|| pref_manifest.and_then(|p| p.get("name")));
    let raw = json::non_empty(raw)?;
    let Some(key_raw) = raw.strip_prefix("__MSG_").and_then(|s| s.strip_suffix("__")) else {
        return Some(raw.to_owned());
    };
    let Some(manifest) = manifest else {
        return Some(raw.to_owned());
    };
    let key_ascii = key_raw.is_ascii();
    let key_lower = (!key_ascii).then(|| key_raw.to_lowercase());
    let default_locale = json::string(manifest.json.get("default_locale"));
    for locale in default_locale.into_iter().chain(["en", "en_US"]) {
        let file = manifest.folder.join("_locales").join(locale).join("messages.json");
        let Some(messages) = file.read().ok().and_then(|d| json::object_or_none(&d)) else {
            continue;
        };
        // Message keys are case-insensitive.
        let entry = messages
            .iter()
            .find(|(k, _)| {
                if key_ascii {
                    k.eq_ignore_ascii_case(key_raw)
                } else {
                    key_lower.as_deref().is_some_and(|kl| k.to_lowercase() == kl)
                }
            })
            .map(|(_, v)| v);
        if let Some(message) = json::non_empty(json::object(entry).and_then(|e| e.get("message"))) {
            return Some(message.to_owned());
        }
    }
    None
}

/// `String.compare(_:options: .numeric)`: runs of digits compare as numbers, zero heap allocs.
fn numeric_compare(a: &str, b: &str) -> Ordering {
    let mut xa = a;
    let mut xb = b;
    loop {
        let mut ia = xa.chars();
        let mut ib = xb.chars();
        match (ia.next(), ib.next()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let na = xa.bytes().take_while(u8::is_ascii_digit).count();
                let nb = xb.bytes().take_while(u8::is_ascii_digit).count();
                let ra = xa.get(..na).unwrap_or_default().trim_start_matches('0');
                let rb = xb.get(..nb).unwrap_or_default().trim_start_matches('0');
                let order = ra.len().cmp(&rb.len()).then_with(|| ra.cmp(rb));
                if order != Ordering::Equal {
                    return order;
                }
                xa = xa.get(na..).unwrap_or_default();
                xb = xb.get(nb..).unwrap_or_default();
            }
            (Some(c), Some(d)) => {
                if c != d {
                    return c.cmp(&d);
                }
                xa = ia.as_str();
                xb = ib.as_str();
            }
        }
    }
}
