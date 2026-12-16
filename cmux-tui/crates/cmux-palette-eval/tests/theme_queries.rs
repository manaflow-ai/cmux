//! Searching the root command palette for "theme" (and natural variants like "them",
//! "default theme", "global theme", "change theme", "set theme", "switch theme") leads with the
//! global default Theme setting (`setting:appearance.theme`), followed by workspace/space theme
//! actions, never buried behind Customize Appearance.

#[path = "support/catalog.rs"]
mod catalog;

use cmux_palette_ranker::{RankRequest, rank_request};
use serde_json::{Value, json};
use std::collections::HashMap;

const GLOBAL_THEME_KEY: &str = "appearance.theme";
const GLOBAL_THEME_ID: &str = "setting:appearance.theme";
const GLOBAL_THEME_ALIASES: &[&str] = &["set theme", "color theme"];

/// Combined root-palette rows: every palette-visible catalog action plus every cmux-next settings
/// row, built the way `RegistryPaletteProvider` and `SettingsPaletteProvider` build them.
fn root_rows() -> Result<(Vec<String>, Vec<Value>), String> {
    let (mut ids, mut entries) = catalog::rows();
    for entry in &mut entries {
        entry["typingSectionIndex"] = json!(0);
    }
    let path =
        concat!(env!("CARGO_MANIFEST_DIR"), "/../../../schemas/settings/settings-schema.json");
    let text = std::fs::read_to_string(path).map_err(|error| format!("{path}: {error}"))?;
    let schema: Value = serde_json::from_str(&text).map_err(|error| error.to_string())?;
    let text_of = |value: &Value| value["text"].as_str().unwrap_or("").to_owned();
    let section_titles: HashMap<String, String> = schema["sections"]
        .as_array()
        .ok_or("schema has no sections")?
        .iter()
        .map(|section| {
            (section["id"].as_str().unwrap_or("").to_owned(), text_of(&section["title"]))
        })
        .collect();
    for row in schema["rows"].as_array().ok_or("schema has no rows")? {
        let consumers = row["consumers"].as_array().cloned().unwrap_or_default();
        if !consumers.iter().any(|consumer| consumer == "cmux-next") {
            continue;
        }
        let key = row["key"].as_str().unwrap_or("").to_owned();
        let section = row["section"].as_str().unwrap_or("");
        let group = text_of(&row["group"]);
        let accessory = row["choices"].as_array().and_then(|choices| {
            choices
                .iter()
                .find(|choice| choice["value"] == row["default"])
                .map(|choice| text_of(&choice["title"]))
        });
        let mut keywords: Vec<String> = row["keywords"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|word| word.as_str().map(str::to_owned))
            .collect();
        keywords.push(key.clone());
        keywords.push(section_titles.get(section).cloned().unwrap_or_else(|| section.to_owned()));
        keywords.push(group.clone());
        keywords.push("setting".into());
        let is_global_theme = key == GLOBAL_THEME_KEY;
        let aliases: Vec<&str> =
            if is_global_theme { GLOBAL_THEME_ALIASES.to_vec() } else { Vec::new() };
        ids.push(format!("setting:{key}"));
        entries.push(json!({
            "title": text_of(&row["title"]),
            "subtitle": group,
            "accessory": accessory,
            "keywords": keywords,
            "aliases": aliases,
            "frecencyKey": format!("setting:{key}"),
            "isEnabled": true,
            "isVisibleWhenQueryEmpty": false,
            "sectionIndex": 1,
            "typingSectionIndex": 0,
            "demoted": !is_global_theme,
        }));
    }
    Ok((ids, entries))
}

fn ranked_root(query: &str) -> Result<Vec<String>, String> {
    let (ids, entries) = root_rows()?;
    let request: RankRequest = serde_json::from_value(json!({
        "operation": "rank",
        "entries": entries,
        "query": query,
        "sectionOrders": [0, 1],
        "frecency": {},
        "now": 800_000_000.0,
        "showsRecent": false,
        "aliases": catalog::alias_table(),
    }))
    .map_err(|error| error.to_string())?;
    Ok(rank_request(&request)
        .iter()
        .flat_map(|section| section.rows.iter().map(|row| ids[row.index].clone()))
        .collect())
}

#[test]
fn theme_query_leads_with_global_theme_above_workspace_and_customize() -> Result<(), String> {
    let order = ranked_root("theme")?;
    let head: Vec<&str> = order.iter().take(10).map(String::as_str).collect();
    assert_eq!(
        head.get(..4),
        Some(
            [
                GLOBAL_THEME_ID,
                "action:space.setTheme",
                "action:workspace.setTheme",
                "action:browserTheme",
            ]
            .as_slice()
        ),
        "{head:?}"
    );

    let pos = |id: &str| order.iter().position(|row| row == id);
    let customize = pos("action:appearance.customize").ok_or("customize missing")?;
    let browser = pos("action:browserTheme").ok_or("browserTheme missing")?;
    assert!(
        customize > browser,
        "Customize Appearance ({customize}) must rank below Browser Theme ({browser}): {head:?}"
    );
    Ok(())
}

#[test]
fn theme_prefix_and_natural_phrases_lead_with_global_theme() -> Result<(), String> {
    let them = ranked_root("them")?;
    let them_head: Vec<&str> = them.iter().take(6).map(String::as_str).collect();
    assert_eq!(
        them_head.get(..4),
        Some(
            [
                GLOBAL_THEME_ID,
                "action:space.setTheme",
                "action:workspace.setTheme",
                "action:browserTheme",
            ]
            .as_slice()
        ),
        "\"them\": {them_head:?}"
    );
    for query in [
        "default theme",
        "global theme",
        "change theme",
        "set theme",
        "switch theme",
        "color theme",
        "choose theme",
        "pick theme",
        "select theme",
    ] {
        let order = ranked_root(query)?;
        let head: Vec<&str> = order.iter().take(5).map(String::as_str).collect();
        assert_eq!(head.first().copied(), Some(GLOBAL_THEME_ID), "{query:?}: {head:?}");
    }
    Ok(())
}

#[test]
fn workspace_space_customize_and_color_queries_keep_their_first_row() -> Result<(), String> {
    for (query, want) in [
        ("workspace theme", "action:workspace.setTheme"),
        ("space theme", "action:space.setTheme"),
        ("customize appearance", "action:appearance.customize"),
        ("color", "action:palette.workspaceColor"),
    ] {
        let order = ranked_root(query)?;
        let head: Vec<&str> = order.iter().take(5).map(String::as_str).collect();
        assert_eq!(head.first().copied(), Some(want), "{query:?}: {head:?}");
    }
    Ok(())
}
