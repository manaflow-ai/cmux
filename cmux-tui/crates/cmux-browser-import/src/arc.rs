//! Arc's `StorableSidebar.json` (`ArcSidebarReader.swift`). Arc keeps its bookmarks in the
//! sidebar, not in Chromium's `Bookmarks` file: each space has a pinned container (tabs and
//! nested folders, called lists), and each profile has a Favorites row (top apps). Unpinned
//! tabs are open tabs, not bookmarks.
//!
//! Shape (the first of `sidebar.containers` with `items` or `spaces`): `items` and `spaces` are
//! flat arrays that alternate an id string and the object; items link through `parentID` /
//! `childrenIds`. A space names its profile as `{"default": true}` or
//! `{"custom": {"_0": {"directoryBasename": "Profile 1"}}}` and lists `containerIDs` as
//! `["unpinned", id, "pinned", id]`; `topAppsContainerIDs` alternates a profile and a container
//! id the same way.

use crate::json;
use crate::json_scan::{Cursor, ScanError};
use crate::model::{Bookmark, ReadError};
use crate::{time, url};
use serde_json::Value;
use std::borrow::Cow;
use std::collections::HashMap;

struct ArcTab<'a> {
    saved_url: Option<Cow<'a, str>>,
    saved_title: Option<Cow<'a, str>>,
}

struct ArcItem<'a> {
    title: Option<Cow<'a, str>>,
    created_at: Option<f64>,
    children_ids: Option<Vec<Cow<'a, str>>>,
    tab: Option<ArcTab<'a>>,
    is_container: bool,
}

struct ArcSpace<'a> {
    profile: Option<Cow<'a, str>>,
    title: Option<Cow<'a, str>>,
    pinned_ids: Vec<Cow<'a, str>>,
}

struct ArcContainer<'a> {
    has_items_or_spaces: bool,
    items: HashMap<Cow<'a, str>, ArcItem<'a>>,
    top_apps: Vec<(Cow<'a, str>, Cow<'a, str>)>,
    spaces: Vec<ArcSpace<'a>>,
}

/// Bookmarks of the profile in folder `profile_directory` ("Default", "Profile 1"): Favorites
/// first, then each space's pinned items under the space's name.
pub fn bookmarks(data: &[u8], profile_directory: &str) -> Result<Vec<Bookmark>, ReadError> {
    let mut cursor = Cursor::new(data);
    let container = parse_sidebar_container(&mut cursor)
        .map_err(|e| ReadError::Syntax(e.message().to_owned()))?;
    cursor.expect_eof().map_err(|e| ReadError::Syntax(e.message().to_owned()))?;
    let Some(container) = container.ok_or(ReadError::Shape("notSidebar"))? else {
        return Ok(Vec::new());
    };

    let mut result = Vec::new();
    let mut path = Vec::with_capacity(8);

    // Favorites: the profile's top-apps container.
    for (profile, id) in &container.top_apps {
        if profile.as_ref() == profile_directory {
            path.clear();
            path.push("Favorites".to_owned());
            walk(id.as_ref(), &container.items, &mut path, 0, &mut result);
        }
    }

    for space in &container.spaces {
        if space.profile.as_deref() != Some(profile_directory) {
            continue;
        }
        let title = space.title.as_deref().filter(|t| !t.is_empty()).unwrap_or("Space");
        for pinned in &space.pinned_ids {
            path.clear();
            path.push(title.to_owned());
            walk(pinned.as_ref(), &container.items, &mut path, 0, &mut result);
        }
    }
    Ok(result)
}

/// Returns `Ok(None)` when root/sidebar/containers shape is invalid (`notSidebar`),
/// `Ok(Some(None))` when containers is a valid object array with no matching container,
/// and `Ok(Some(Some(container)))` for the first container with `items` or `spaces`.
fn parse_sidebar_container<'a>(
    cursor: &mut Cursor<'a>,
) -> Result<Option<Option<ArcContainer<'a>>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut result: Option<Option<ArcContainer<'a>>> = None;
    cursor.for_each_object_entry(|cur, key| {
        if key == "sidebar" {
            result = parse_sidebar(cur)?;
        } else {
            cur.skip_value()?;
        }
        Ok(())
    })?;
    Ok(result)
}

fn parse_sidebar<'a>(
    cursor: &mut Cursor<'a>,
) -> Result<Option<Option<ArcContainer<'a>>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut result: Option<Option<ArcContainer<'a>>> = None;
    cursor.for_each_object_entry(|cur, key| {
        if key == "containers" {
            result = parse_containers(cur)?;
        } else {
            cur.skip_value()?;
        }
        Ok(())
    })?;
    Ok(result)
}

fn parse_containers<'a>(
    cursor: &mut Cursor<'a>,
) -> Result<Option<Option<ArcContainer<'a>>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut all_objects = true;
    let mut matched: Option<ArcContainer<'a>> = None;
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if cur.peek() != Some(b'{') {
            all_objects = false;
            return cur.skip_value();
        }
        if matched.is_some() || !all_objects {
            return cur.skip_value();
        }
        let candidate = parse_container(cur)?;
        if candidate.has_items_or_spaces {
            matched = Some(candidate);
        }
        Ok(())
    })?;
    if !all_objects {
        return Ok(None);
    }
    Ok(Some(matched))
}

fn parse_container<'a>(cursor: &mut Cursor<'a>) -> Result<ArcContainer<'a>, ScanError> {
    let mut out = ArcContainer {
        has_items_or_spaces: false,
        items: HashMap::new(),
        top_apps: Vec::new(),
        spaces: Vec::new(),
    };
    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "items" => {
                out.has_items_or_spaces = true;
                out.items.clear();
                parse_items_array(cur, &mut out.items)?;
            }
            "spaces" => {
                out.has_items_or_spaces = true;
                out.spaces.clear();
                parse_spaces_array(cur, &mut out.spaces)?;
            }
            "topAppsContainerIDs" => {
                out.top_apps.clear();
                parse_top_apps(cur, &mut out.top_apps)?;
            }
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;
    Ok(out)
}

fn parse_items_array<'a>(
    cursor: &mut Cursor<'a>,
    items: &mut HashMap<Cow<'a, str>, ArcItem<'a>>,
) -> Result<(), ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return cursor.skip_value();
    }
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if cur.peek() != Some(b'{') {
            return cur.skip_value();
        }
        let (id, item) = parse_item(cur)?;
        if let Some(id) = id {
            items.entry(id).or_insert(item);
        }
        Ok(())
    })
}

fn parse_item<'a>(
    cursor: &mut Cursor<'a>,
) -> Result<(Option<Cow<'a, str>>, ArcItem<'a>), ScanError> {
    let mut id = None;
    let mut title = None;
    let mut created_at = None;
    let mut children_ids = None;
    let mut tab = None;
    let mut is_container = false;

    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "id" => id = cur.read_opt_str()?,
            "title" => title = cur.read_opt_str()?,
            "createdAt" => created_at = cur.read_swift_double()?,
            "childrenIds" => children_ids = parse_opt_strings(cur)?,
            "data" => {
                let (parsed_tab, parsed_container) = parse_item_data(cur)?;
                tab = parsed_tab;
                is_container = parsed_container;
            }
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;

    Ok((id, ArcItem { title, created_at, children_ids, tab, is_container }))
}

fn parse_opt_strings<'a>(cursor: &mut Cursor<'a>) -> Result<Option<Vec<Cow<'a, str>>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut all_strings = true;
    let mut list = Vec::new();
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if all_strings && cur.peek() == Some(b'"') {
            list.push(cur.read_str()?);
            Ok(())
        } else {
            all_strings = false;
            cur.skip_value()
        }
    })?;
    Ok(all_strings.then_some(list))
}

fn parse_item_data<'a>(cursor: &mut Cursor<'a>) -> Result<(Option<ArcTab<'a>>, bool), ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        cursor.skip_value()?;
        return Ok((None, false));
    }
    let mut tab = None;
    let mut is_container = false;
    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "tab" => {
                cur.skip_ws();
                if cur.peek() == Some(b'{') {
                    let mut saved_url = None;
                    let mut saved_title = None;
                    cur.for_each_object_entry(|c, k| {
                        match k.as_ref() {
                            "savedURL" => saved_url = c.read_opt_str()?,
                            "savedTitle" => saved_title = c.read_opt_str()?,
                            _ => c.skip_value()?,
                        }
                        Ok(())
                    })?;
                    tab = Some(ArcTab { saved_url, saved_title });
                } else {
                    tab = None;
                    cur.skip_value()?;
                }
            }
            "list" | "itemContainer" => {
                is_container = true;
                cur.skip_value()?;
            }
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;
    Ok((tab, is_container))
}

fn parse_profile_dir<'a>(cursor: &mut Cursor<'a>) -> Result<Option<Cow<'a, str>>, ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'{') {
        cursor.skip_value()?;
        return Ok(None);
    }
    let mut is_default = false;
    let mut custom_dir: Option<Cow<'a, str>> = None;
    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "default" => {
                is_default = true;
                cur.skip_value()?;
            }
            "custom" => {
                cur.skip_ws();
                if cur.peek() == Some(b'{') {
                    custom_dir = None;
                    cur.for_each_object_entry(|c, k| {
                        if k == "_0" {
                            c.skip_ws();
                            if c.peek() == Some(b'{') {
                                custom_dir = None;
                                c.for_each_object_entry(|c2, k2| {
                                    if k2 == "directoryBasename" {
                                        custom_dir = c2.read_opt_str()?.filter(|s| !s.is_empty());
                                    } else {
                                        c2.skip_value()?;
                                    }
                                    Ok(())
                                })?;
                            } else {
                                custom_dir = None;
                                c.skip_value()?;
                            }
                        } else {
                            c.skip_value()?;
                        }
                        Ok(())
                    })?;
                } else {
                    custom_dir = None;
                    cur.skip_value()?;
                }
            }
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;
    if is_default { Ok(Some(Cow::Borrowed("Default"))) } else { Ok(custom_dir) }
}

fn parse_top_apps<'a>(
    cursor: &mut Cursor<'a>,
    out: &mut Vec<(Cow<'a, str>, Cow<'a, str>)>,
) -> Result<(), ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return cursor.skip_value();
    }
    // Elements pair as `(profile_obj, id_str)`; if an element is a profile object and the next
    // is a string, emit the pair and consume both; otherwise advance by one.
    let mut pending_profile: Option<Cow<'a, str>> = None;
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        match cur.peek() {
            Some(b'"') => {
                if let Some(profile) = pending_profile.take() {
                    let id = cur.read_str()?;
                    out.push((profile, id));
                } else {
                    cur.skip_string()?;
                }
            }
            Some(b'{') => {
                pending_profile = parse_profile_dir(cur)?;
            }
            _ => {
                pending_profile = None;
                cur.skip_value()?;
            }
        }
        Ok(())
    })
}

fn parse_spaces_array<'a>(
    cursor: &mut Cursor<'a>,
    spaces: &mut Vec<ArcSpace<'a>>,
) -> Result<(), ScanError> {
    cursor.skip_ws();
    if cursor.peek() != Some(b'[') {
        return cursor.skip_value();
    }
    cursor.for_each_array_elem(|cur| {
        cur.skip_ws();
        if cur.peek() != Some(b'{') {
            return cur.skip_value();
        }
        spaces.push(parse_space(cur)?);
        Ok(())
    })
}

fn parse_space<'a>(cursor: &mut Cursor<'a>) -> Result<ArcSpace<'a>, ScanError> {
    let mut profile = None;
    let mut title = None;
    let mut pinned_ids = Vec::new();
    cursor.for_each_object_entry(|cur, key| {
        match key.as_ref() {
            "profile" => profile = parse_profile_dir(cur)?,
            "title" => title = cur.read_opt_str()?,
            "containerIDs" => {
                pinned_ids.clear();
                cur.skip_ws();
                if cur.peek() == Some(b'[') {
                    let mut prev_was_pinned = false;
                    cur.for_each_array_elem(|c| {
                        c.skip_ws();
                        if c.peek() == Some(b'"') {
                            let s = c.read_str()?;
                            if prev_was_pinned {
                                pinned_ids.push(s.clone());
                            }
                            prev_was_pinned = s == "pinned";
                        } else {
                            prev_was_pinned = false;
                            c.skip_value()?;
                        }
                        Ok(())
                    })?;
                } else {
                    cur.skip_value()?;
                }
            }
            _ => cur.skip_value()?,
        }
        Ok(())
    })?;
    Ok(ArcSpace { profile, title, pinned_ids })
}

fn walk<'a>(
    id: &str,
    items: &HashMap<Cow<'a, str>, ArcItem<'a>>,
    path: &mut Vec<String>,
    depth: usize,
    result: &mut Vec<Bookmark>,
) {
    if depth >= 64 {
        return;
    }
    let Some(node) = items.get(id) else { return };
    let Some(children) = node.children_ids.as_deref() else { return };
    for child_id in children {
        let Some(child) = items.get(child_id.as_ref()) else { continue };
        if let Some(tab) = &child.tab {
            let Some(text) = tab.saved_url.as_deref().and_then(url::importable) else {
                continue;
            };
            let title = [child.title.as_deref(), tab.saved_title.as_deref()]
                .into_iter()
                .flatten()
                .find(|t| !t.is_empty())
                .unwrap_or(text);
            let created = child.created_at.and_then(time::cocoa);
            result.push(Bookmark {
                title: title.to_owned(),
                url: text.to_owned(),
                folder_path: path.clone(),
                date_added: created,
            });
        } else if child.is_container {
            let pushed = if let Some(name) = child.title.as_deref().filter(|t| !t.is_empty()) {
                path.push(name.to_owned());
                true
            } else {
                false
            };
            walk(child_id.as_ref(), items, path, depth.saturating_add(1), result);
            if pushed {
                path.pop();
            }
        }
    }
}

/// "Default" for `{"default": ...}`, the folder name for a custom profile.
pub fn profile_directory(value: Option<&Value>) -> Option<String> {
    let profile = json::object(value)?;
    if profile.contains_key("default") {
        return Some("Default".to_owned());
    }
    let inner = json::object(json::object(profile.get("custom")).and_then(|c| c.get("_0")));
    json::non_empty(inner.and_then(|i| i.get("directoryBasename"))).map(str::to_owned)
}
