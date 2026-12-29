//! Firefox profiles: `places.sqlite` bookmarks and history, the session store's open tabs and
//! the default search engine (`FirefoxPlacesReader.swift`, `FirefoxSessionReader.swift`,
//! `FirefoxSearchEngineReader.swift`).

use crate::json::{self, Object};
use crate::json_scan::{Cursor, ScanError};
use crate::model::{Bookmark, HistoryEntry, ReadError, SearchEngine, Tab};
use crate::place::Place;
use crate::sqlite;
use crate::{lz4, search, time, url};
use std::borrow::Cow;
use std::collections::HashMap;
use std::path::PathBuf;

const ROOT_GUID: &str = "root________";
const TAGS_GUID: &str = "tags________";

/// Built-in folders store short internal titles ("toolbar", "menu").
fn root_name(guid: &str) -> Option<&'static str> {
    match guid {
        "toolbar_____" => Some("Bookmarks Toolbar"),
        "menu________" => Some("Bookmarks Menu"),
        "unfiled_____" => Some("Other Bookmarks"),
        "mobile______" => Some("Mobile Bookmarks"),
        _ => None,
    }
}

struct Folder {
    title: String,
    parent: i64,
    guid: String,
}

/// Bookmarks (`moz_bookmarks` joined to `moz_places`, folder titles from the parent chain), in
/// parent then position order. Entries under the tags root are tag assignments, left out.
pub fn bookmarks<'a>(file: impl Into<Place<'a>>) -> Result<Vec<Bookmark>, ReadError> {
    let database = file.into().database()?;
    let mut folders: HashMap<i64, Folder> = HashMap::new();
    database.query("SELECT id, title, parent, guid FROM moz_bookmarks WHERE type = 2", |row| {
        folders.insert(
            sqlite::int64(row, 0),
            Folder {
                title: sqlite::text(row, 1).unwrap_or_default(),
                parent: sqlite::int64(row, 2),
                guid: sqlite::text(row, 3).unwrap_or_default(),
            },
        );
        true
    })?;
    let mut bookmarks = Vec::new();
    let sql = "SELECT p.url, b.title, b.parent, b.dateAdded FROM moz_bookmarks b \
               JOIN moz_places p ON p.id = b.fk WHERE b.type = 1 ORDER BY b.parent, b.position";
    database.query(sql, |row| {
        let text = sqlite::text(row, 0);
        let Some(text) = text.as_deref().and_then(url::importable) else { return true };
        let mut path: Vec<String> = Vec::new();
        let mut parent = sqlite::int64(row, 2);
        let mut depth = 0u32;
        // The root folder ends the chain.
        while let Some(folder) = folders.get(&parent)
            && folder.guid != ROOT_GUID
            && depth < 64
        {
            if folder.guid == TAGS_GUID {
                return true;
            }
            path.insert(
                0,
                root_name(&folder.guid).map_or_else(|| folder.title.clone(), str::to_owned),
            );
            parent = folder.parent;
            depth = depth.saturating_add(1);
        }
        let title =
            sqlite::text(row, 1).filter(|t| !t.is_empty()).unwrap_or_else(|| text.to_owned());
        bookmarks.push(Bookmark {
            title,
            url: text.to_owned(),
            folder_path: path,
            date_added: time::mozilla(sqlite::int64(row, 3)),
        });
        true
    })?;
    Ok(bookmarks)
}

/// History (`moz_places` with visits), newest first.
pub fn history<'a>(file: impl Into<Place<'a>>, limit: i64) -> Result<Vec<HistoryEntry>, ReadError> {
    let database = file.into().database()?;
    let sql = format!(
        "SELECT url, title, visit_count, last_visit_date FROM moz_places \
         WHERE hidden = 0 AND visit_count > 0 AND last_visit_date IS NOT NULL AND {} \
         ORDER BY last_visit_date DESC LIMIT {}",
        url::sql_filter("url"),
        limit.max(0)
    );
    let mut entries = Vec::new();
    database.query(&sql, |row| {
        let text = sqlite::text(row, 0);
        let Some(text) = text.as_deref().and_then(url::importable) else { return true };
        let Some(date) = time::mozilla(sqlite::int64(row, 3)) else { return true };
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

/// The session store a profile has: `recovery.jsonlz4`, else `sessionstore.jsonlz4`, else
/// `previous.jsonlz4`.
pub fn session_file<'a>(profile: impl Into<Place<'a>>) -> Option<PathBuf> {
    let profile = profile.into();
    [
        "sessionstore-backups/recovery.jsonlz4",
        "sessionstore.jsonlz4",
        "sessionstore-backups/previous.jsonlz4",
    ]
    .iter()
    .map(|name| profile.join(name))
    .find(Place::exists)
    .map(|place| place.path())
}

/// The open tabs of a session store (mozLz4 JSON, `windows[].tabs[].entries[]`, `index`
/// 1-based and clamped to the entries).
pub fn session(data: &[u8]) -> Vec<Tab> {
    let Some(json_bytes) = lz4::decompress(data) else {
        return Vec::new();
    };
    let mut cursor = Cursor::new(&json_bytes);
    match parse_session_tabs(&mut cursor) {
        Ok(tabs) if cursor.expect_eof().is_ok() => tabs,
        _ => Vec::new(),
    }
}

fn parse_session_tabs(cursor: &mut Cursor<'_>) -> Result<Vec<Tab>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        cursor.skip_value()?;
        return Ok(Vec::new());
    }
    let mut tabs = Vec::new();
    cursor.for_each_object_entry(|cur, key| {
        if key == "windows" {
            tabs.clear();
            parse_windows(cur, &mut tabs)?;
        } else {
            cur.skip_value()?;
        }
        Ok(())
    })?;
    Ok(tabs)
}

fn parse_windows(cursor: &mut Cursor<'_>, out: &mut Vec<Tab>) -> Result<(), ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return cursor.skip_value();
    }
    let mut all_objects = true;
    let mut window_index = 0usize;
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if all_objects && cur.peek() == Some(b'{') {
            parse_window(cur, window_index, out)?;
            window_index = window_index.saturating_add(1);
            Ok(())
        } else {
            all_objects = false;
            out.clear();
            cur.skip_value()
        }
    })?;
    if !all_objects {
        out.clear();
    }
    Ok(())
}

fn parse_window(
    cursor: &mut Cursor<'_>,
    window_index: usize,
    out: &mut Vec<Tab>,
) -> Result<(), ScanError> {
    let start_len = out.len();
    cursor.for_each_object_entry(|cur, key| {
        if key == "tabs" {
            out.truncate(start_len);
            parse_window_tabs(cur, window_index, out)?;
        } else {
            cur.skip_value()?;
        }
        Ok(())
    })
}

fn parse_window_tabs(
    cursor: &mut Cursor<'_>,
    window_index: usize,
    out: &mut Vec<Tab>,
) -> Result<(), ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return cursor.skip_value();
    }
    let start_len = out.len();
    let mut all_objects = true;
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if all_objects && cur.peek() == Some(b'{') {
            if let Some(tab) = parse_tab(cur, window_index)? {
                out.push(tab);
            }
            Ok(())
        } else {
            all_objects = false;
            out.truncate(start_len);
            cur.skip_value()
        }
    })?;
    if !all_objects {
        out.truncate(start_len);
    }
    Ok(())
}

struct TabEntry<'a> {
    url: Option<Cow<'a, str>>,
    title: Option<Cow<'a, str>>,
}

fn parse_tab(cursor: &mut Cursor<'_>, window_index: usize) -> Result<Option<Tab>, ScanError> {
    let mut entries: Option<Vec<TabEntry<'_>>> = None;
    let mut index: Option<i64> = None;
    let mut pinned: Option<bool> = None;

    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "entries" => entries = parse_tab_entries(cur)?,
            "index" => index = cur.read_swift_int()?,
            "pinned" => pinned = cur.read_swift_bool()?,
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;

    let Some(entries) = entries else { return Ok(None) };
    let count = i64::try_from(entries.len()).unwrap_or(i64::MAX);
    if count == 0 {
        return Ok(None);
    }
    let idx = index.unwrap_or(count).clamp(1, count).saturating_sub(1);
    let Some(entry) = usize::try_from(idx).ok().and_then(|i| entries.get(i)) else {
        return Ok(None);
    };
    let Some(text) = entry.url.as_deref().and_then(url::importable) else {
        return Ok(None);
    };
    Ok(Some(Tab {
        url: text.to_owned(),
        title: entry.title.as_deref().filter(|t| !t.is_empty()).map(str::to_owned),
        window: window_index,
        pinned: pinned.unwrap_or(false),
    }))
}

fn parse_tab_entries<'a>(cursor: &mut Cursor<'a>) -> Result<Option<Vec<TabEntry<'a>>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut all_objects = true;
    let mut entries = Vec::new();
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if all_objects && cur.peek() == Some(b'{') {
            let mut url = None;
            let mut title = None;
            cur.for_each_object_entry(|c, k| {
                match k.as_ref() {
                    "url" => url = c.read_opt_str()?,
                    "title" => title = c.read_opt_str()?,
                    _ => c.skip_value()?,
                }
                Ok(())
            })?;
            entries.push(TabEntry { url, title });
            Ok(())
        } else {
            all_objects = false;
            cur.skip_value()
        }
    })?;
    Ok(all_objects.then_some(entries))
}

/// A profile's default search engine from `search.json.mozlz4`.
pub fn search_engine<'a>(profile: impl Into<Place<'a>>) -> Option<SearchEngine> {
    let data = profile.into().join("search.json.mozlz4").read().ok()?;
    search_engine_json(&lz4::decompress(&data)?)
}

/// The engine `metaData.defaultEngineId` names (`metaData.current`, its name, in files before
/// Firefox 97). An engine the person added keeps its own addresses (`_urls`, the query `params`
/// joined on); one Firefox ships names only its id, so it maps to the well-known engine's
/// address. None when the file names no engine.
pub fn search_engine_json(data: &[u8]) -> Option<SearchEngine> {
    let root = json::object_or_none(data)?;
    let engines = json::objects(root.get("engines"))?;
    let meta = json::object(root.get("metaData"));
    let field = |key: &str| json::non_empty(meta.and_then(|m| m.get(key)));
    let engine = if let Some(id) = field("defaultEngineId") {
        engines.into_iter().find(|e| json::string(e.get("id")) == Some(id))
    } else if let Some(name) = field("current") {
        engines.into_iter().find(|e| json::string(e.get("_name")) == Some(name))
    } else {
        return None;
    }?;
    let name = json::string(engine.get("_name"));
    let urls = json::objects(engine.get("_urls")).unwrap_or_default();
    let page = urls
        .iter()
        .find(|u| json::string(u.get("type")).unwrap_or("text/html") == "text/html")
        .and_then(|u| template(u));
    let Some(page) = page else {
        return search::well_known(&[json::string(engine.get("id")), name]);
    };
    let suggest = urls
        .iter()
        .find(|u| json::string(u.get("type")) == Some("application/x-suggestions+json"))
        .and_then(|u| template(u));
    let keyword = match engine.get("_definedAliases") {
        Some(aliases) => json::strings(Some(aliases)).and_then(|list| list.first().copied()),
        None => None,
    }
    .or_else(|| json::string(engine.get("alias")));
    search::engine(name, keyword, Some(&page), suggest.as_deref())
}

/// An `_urls` entry's address with its `params` (`{"name":"q","value":"{searchTerms}"}`) in the
/// query.
fn template(entry: &Object) -> Option<String> {
    let template = json::string(entry.get("template"))?;
    let Some(raw_params) = entry.get("params").and_then(serde_json::Value::as_array) else {
        return Some(template.to_owned());
    };
    if !raw_params.iter().all(serde_json::Value::is_object) {
        return Some(template.to_owned());
    }
    let mut out: Option<String> = None;
    for value in raw_params {
        let Some(p) = value.as_object() else { continue };
        let (Some(name), Some(val)) = (json::string(p.get("name")), json::string(p.get("value")))
        else {
            continue;
        };
        let buf = match out.as_mut() {
            Some(buf) => {
                buf.push('&');
                buf
            }
            None => {
                let mut buf = String::with_capacity(
                    template
                        .len()
                        .saturating_add(name.len())
                        .saturating_add(val.len())
                        .saturating_add(16),
                );
                buf.push_str(template);
                buf.push(if template.contains('?') { '&' } else { '?' });
                out.insert(buf)
            }
        };
        buf.push_str(name);
        buf.push('=');
        buf.push_str(val);
    }
    Some(out.unwrap_or_else(|| template.to_owned()))
}
