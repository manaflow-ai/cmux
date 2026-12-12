use crate::sidebar_snapshot::*;
use serde_json::json;

fn snapshot() -> Snapshot {
    serde_json::from_value(json!({
        "sections": [
            {"machineID": "m1", "machineName": "Mac", "machineKind": "local", "isCollapsed": false, "nodes": [
                {"workspace": {"id": "a", "machineID": "m1", "title": "A", "kind": "terminal", "icon": "symbol:star",
                               "iconTint": "red", "rowKind": "chat", "taskStatus": "done",
                               "directory": "~/a", "lastActivity": 12.5, "progress": 0.5,
                               "reported": {"entries": [{"key": "k", "text": "t"}]}}},
                {"group": {"id": "g", "name": "G", "color": "blue", "isCollapsed": true, "isPinned": false,
                           "workspaces": [
                    {"id": "b", "machineID": "m1", "title": "B", "branch": "main"},
                    {"id": "c", "machineID": "m1", "title": "C"}]}},
                {}
            ]},
            {"isCollapsed": true, "nodes": [
                {"workspace": {"id": "d", "machineID": "m2", "title": "D"}}
            ]}
        ],
        "profiles": [{"id": "p", "name": "Work"}],
        "activeProfileID": "p",
        "drawsDocument": true
    }))
    .expect("snapshot")
}

#[test]
fn ids_and_row_count() {
    let s = snapshot();
    assert_eq!(s.workspace_ids(), ["a", "b", "c", "d"]);
    assert_eq!(s.row_count(), 4);
}

#[test]
fn round_trip_keeps_every_key() {
    let original = serde_json::to_value(snapshot()).expect("value");
    let back: Snapshot = serde_json::from_value(original.clone()).expect("back");
    assert_eq!(serde_json::to_value(back).expect("value"), original);
    assert_eq!(original["drawsDocument"], json!(true));
    assert_eq!(original["sections"][0]["machineName"], json!("Mac"));
    assert_eq!(original["sections"][0]["nodes"][0]["workspace"]["lastActivity"], json!(12.5));
}

#[test]
fn compacting_keeps_what_places_a_row() {
    let compact = serde_json::to_value(snapshot().compacting_rows()).expect("value");
    assert_eq!(
        compact["sections"][0]["nodes"][0]["workspace"],
        json!({"id": "a", "machineID": "m1", "title": "A", "kind": "terminal", "icon": "symbol:star",
               "iconTint": "red", "rowKind": "chat", "taskStatus": "done"})
    );
    assert_eq!(
        compact["sections"][0]["nodes"][1]["group"]["workspaces"][0],
        json!({"id": "b", "machineID": "m1", "title": "B"})
    );
    // Sections and the snapshot's own keys stay.
    assert_eq!(compact["sections"][0]["machineName"], json!("Mac"));
    assert_eq!(compact["activeProfileID"], json!("p"));
    assert_eq!(snapshot().compacting_rows().row_count(), 4);
}

#[test]
fn keeping_first_rows() {
    let s = snapshot();
    assert_eq!(s.keeping_first_rows(0).workspace_ids(), Vec::<String>::new());
    assert_eq!(s.keeping_first_rows(-3).row_count(), 0);
    assert_eq!(s.keeping_first_rows(1).workspace_ids(), ["a"]);
    // A group past the limit keeps its first rows.
    let two = s.keeping_first_rows(2);
    assert_eq!(two.workspace_ids(), ["a", "b"]);
    assert_eq!(two.sections[0].nodes.len(), 2);
    assert!(two.sections[1].nodes.is_empty(), "the section stays, empty");
    assert_eq!(two.sections.len(), 2);
    assert_eq!(s.keeping_first_rows(3).workspace_ids(), ["a", "b", "c"]);
    // The empty node is dropped once a later row is kept.
    assert_eq!(s.keeping_first_rows(3).sections[0].nodes.len(), 2);
    assert_eq!(s.keeping_first_rows(100).workspace_ids(), ["a", "b", "c", "d"]);
}

#[test]
fn keeping_rows_with_an_empty_group_keeps_the_group() {
    let s: Snapshot = serde_json::from_value(json!({"sections": [{"nodes": [
        {"group": {"id": "g", "name": "G", "color": "blue", "isCollapsed": false, "isPinned": true, "workspaces": []}},
        {"workspace": {"id": "a", "machineID": "m", "title": "A"}}
    ]}]}))
    .expect("snapshot");
    let kept = s.keeping_first_rows(1);
    assert_eq!(kept.sections[0].nodes.len(), 2);
    assert_eq!(kept.workspace_ids(), ["a"]);
}

#[test]
fn cut_counts_characters() {
    assert_eq!(cut(None), None);
    assert_eq!(cut(Some("")), None);
    assert_eq!(cut(Some("short")).as_deref(), Some("short"));
    let exact = "x".repeat(TEXT_LIMIT);
    assert_eq!(cut(Some(&exact)).as_deref(), Some(exact.as_str()));
    let long = "é".repeat(TEXT_LIMIT + 5);
    assert_eq!(cut(Some(&long)).map(|t| t.chars().count()), Some(TEXT_LIMIT));
    // A flag is one character, as Swift counts it.
    let flags = "🇫🇷".repeat(TEXT_LIMIT + 1);
    assert_eq!(cut(Some(&flags)), Some("🇫🇷".repeat(TEXT_LIMIT)));
}

#[test]
fn encode_icons() {
    let e = |icon: Icon, page| encode_icon(Some(&icon), page);
    assert_eq!(encode_icon(None, false), SavedIcon::default());
    assert_eq!(
        e(Icon::Symbol { name: "star".into(), tint: Some("red".into()) }, false),
        SavedIcon { icon: Some("symbol:star".into()), tint: Some("red".into()) }
    );
    assert_eq!(
        e(Icon::Swatch { color: "blue".into() }, false).icon.as_deref(),
        Some("swatch:blue")
    );
    assert_eq!(
        e(Icon::Emoji { text: "🚀".into(), chip: Some("green".into()) }, true),
        SavedIcon { icon: Some("emoji:🚀".into()), tint: Some("green".into()) }
    );
    assert_eq!(e(Icon::Favicon, false).icon.as_deref(), Some("symbol:photo"));
    assert_eq!(e(Icon::Favicon, true).icon.as_deref(), Some("page:"));
    assert_eq!(e(Icon::Page { name: "cloud".into() }, false).icon.as_deref(), Some("page:cloud"));
    assert_eq!(e(Icon::PagePlaceholder, false).icon.as_deref(), Some("page:"));
}

#[test]
fn decode_icons() {
    assert_eq!(decode_icon("page:", Some("red")), Some(Icon::PagePlaceholder));
    assert_eq!(decode_icon("nocolon", None), None);
    assert_eq!(decode_icon("other:x", None), None);
    assert_eq!(
        decode_icon("symbol:a:b", Some("red")),
        Some(Icon::Symbol { name: "a:b".into(), tint: Some("red".into()) })
    );
    assert_eq!(
        decode_icon("swatch:blue", Some("red")),
        Some(Icon::Swatch { color: "blue".into() })
    );
    assert_eq!(decode_icon("emoji:🚀", None), Some(Icon::Emoji { text: "🚀".into(), chip: None }));
    assert_eq!(decode_icon("page:cloud", None), Some(Icon::Page { name: "cloud".into() }));
}

#[test]
fn icons_round_trip() {
    for icon in [
        Icon::Symbol { name: "star".into(), tint: Some("red".into()) },
        Icon::Swatch { color: "blue".into() },
        Icon::Emoji { text: "x".into(), chip: None },
        Icon::Page { name: "cloud".into() },
        Icon::PagePlaceholder,
    ] {
        let saved = encode_icon(Some(&icon), false);
        assert_eq!(
            decode_icon(saved.icon.as_deref().unwrap_or_default(), saved.tint.as_deref()),
            Some(icon)
        );
    }
}

fn entries(n: usize) -> Vec<Entry> {
    (0..n).map(|i| Entry { key: format!("k{i}"), text: format!("t{i}") }).collect()
}

#[test]
fn save_reported_keeps_the_drawn_lines() {
    assert_eq!(save_reported(&Status::default(), 3), None);
    let status = Status {
        entries: entries(5),
        log: Some("x".repeat(300)),
        log_level: Some("error".into()),
        progress_label: Some("Building".into()),
    };
    let saved = save_reported(&status, 3).expect("saved");
    assert_eq!(saved.entries, Some(entries(3)));
    assert_eq!(saved.hidden_entries, Some(2));
    assert_eq!(saved.log.map(|l| l.len()), Some(TEXT_LIMIT));
    assert_eq!(saved.log_level.as_deref(), Some("error"));
    assert_eq!(saved.progress_label.as_deref(), Some("Building"));
    // No hidden ones, no count; no log, no level.
    let few = save_reported(
        &Status { entries: entries(2), log_level: Some("error".into()), ..Status::default() },
        3,
    )
    .expect("saved");
    assert_eq!(few.hidden_entries, None);
    assert_eq!(few.log_level, None);
}

#[test]
fn save_reported_caps_hidden_and_cuts_entries() {
    let mut many = entries(2000);
    many[0].key = "k".repeat(250);
    many[0].text = String::new();
    let saved = save_reported(&Status { entries: many, ..Status::default() }, 3).expect("saved");
    assert_eq!(saved.hidden_entries, Some(HIDDEN_ENTRY_LIMIT as i64));
    let first = &saved.entries.as_ref().expect("entries")[0];
    assert_eq!(first.key.len(), TEXT_LIMIT);
    assert_eq!(first.text, "");
}

#[test]
fn save_reported_with_only_an_empty_log_is_none() {
    assert_eq!(save_reported(&Status { log: Some(String::new()), ..Status::default() }, 3), None);
    assert_eq!(
        save_reported(&Status { entries: entries(4), ..Status::default() }, 0)
            .and_then(|r| r.hidden_entries),
        Some(4)
    );
}

#[test]
fn restore_reported() {
    assert_eq!(crate::sidebar_snapshot::restore_reported(&Reported::default()), None);
    let status = crate::sidebar_snapshot::restore_reported(&Reported {
        entries: Some(entries(1)),
        hidden_entries: Some(2),
        log: Some("built".into()),
        log_level: Some("bogus".into()),
        ..Reported::default()
    })
    .expect("status");
    assert_eq!(status.entries.len(), 3);
    assert_eq!(status.entries[2], Entry::default());
    assert_eq!(status.log_level.as_deref(), Some("info"));
    assert_eq!(status.progress_label, None);
    let warn = crate::sidebar_snapshot::restore_reported(&Reported {
        log: Some("w".into()),
        log_level: Some("warning".into()),
        progress_label: Some(" half ".into()),
        ..Reported::default()
    })
    .expect("status");
    assert_eq!(warn.log_level.as_deref(), Some("warning"));
    assert_eq!(warn.progress_label.as_deref(), Some("half"));
    // A blank label is none (`SidebarWorkspaceStatus.init` trims it).
    let blank = Reported { progress_label: Some("  ".into()), ..Reported::default() };
    assert_eq!(crate::sidebar_snapshot::restore_reported(&blank), None);
    // Hidden counts clamp to 0...999.
    let clamp = |n| {
        crate::sidebar_snapshot::restore_reported(&Reported {
            hidden_entries: Some(n),
            ..Reported::default()
        })
    };
    assert_eq!(clamp(-4), None);
    assert_eq!(clamp(5000).map(|s| s.entries.len()), Some(HIDDEN_ENTRY_LIMIT));
}

#[test]
fn machine_kinds() {
    assert_eq!(machine_kind(Some("cloud")), "cloud");
    assert_eq!(machine_kind(Some("ssh")), "ssh");
    assert_eq!(machine_kind(Some("server")), "server");
    assert_eq!(machine_kind(Some("local")), "local");
    assert_eq!(machine_kind(Some("mars")), "local");
    assert_eq!(machine_kind(None), "local");
}

#[test]
fn respond_answers_each_rule() {
    let call = |request: serde_json::Value| {
        let request: Request = serde_json::from_value(request).expect("request");
        serde_json::to_value(respond(request)).expect("reply")
    };
    let snap = serde_json::to_value(snapshot()).expect("value");
    assert_eq!(
        call(json!({"rule": "workspace_ids", "snapshot": snap})),
        json!({"ids": ["a", "b", "c", "d"]})
    );
    assert_eq!(call(json!({"rule": "row_count", "snapshot": snap})), json!({"count": 4}));
    let kept = call(json!({"rule": "keep_first_rows", "snapshot": snap, "limit": 1}));
    assert_eq!(kept["snapshot"]["sections"][0]["nodes"].as_array().map(Vec::len), Some(1));
    let compact = call(json!({"rule": "compact_rows", "snapshot": snap}));
    assert_eq!(compact["snapshot"]["sections"][0]["nodes"][0]["workspace"].get("directory"), None);
    assert_eq!(
        call(json!({"rule": "cut", "texts": ["", null, "a"]})),
        json!({"texts": [null, null, "a"]})
    );
    assert_eq!(
        call(json!({"rule": "encode_icon", "icon": {"type": "favicon"}, "page_row": false})),
        json!({"icon": "symbol:photo", "tint": null})
    );
    assert_eq!(
        call(json!({"rule": "decode_icon", "value": "symbol:x", "tint": "red"})),
        json!({"icon": {"type": "symbol", "name": "x", "tint": "red"}})
    );
    assert_eq!(call(json!({"rule": "decode_icon", "value": "?"})), json!({"icon": null}));
    assert_eq!(
        call(json!({"rule": "save_reported", "status": {"entries": []}, "visible": 3})),
        json!({"reported": null})
    );
    assert_eq!(
        call(json!({"rule": "restore_reported", "reported": {"hiddenEntries": 1}})),
        json!({"status": {"entries": [{"key": "", "text": ""}], "log": null, "log_level": null, "progress_label": null}})
    );
    assert_eq!(call(json!({"rule": "machine_kind", "name": "ssh"})), json!({"kind": "ssh"}));
    assert!(serde_json::from_value::<Request>(json!({"rule": "nope"})).is_err());
}
