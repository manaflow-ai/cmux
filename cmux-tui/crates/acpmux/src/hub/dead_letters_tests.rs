//! `dead_letters.rs`: what a dead letter says.

use super::*;

#[test]
fn a_dead_letter_names_the_target_the_reason_and_the_text() {
    let d: Delivery = serde_json::from_value(json!({
        "id": "d1", "target": "far/lane", "caller": "s1", "state": "failed", "attempts": 4,
        "request": {"sessionId": "far/lane", "prompt": [{"type": "text", "text": "hi"}]},
        "error": "failed attempt 4", "createdAt": 1, "updatedAt": 2
    }))
    .unwrap();
    let line = line(&d);
    assert_eq!(line["deliveryId"], "d1");
    assert_eq!(line["target"], "far/lane");
    assert_eq!(line["sender"], "s1");
    assert_eq!(line["reason"], "failed attempt 4");
    assert_eq!(line["text"], "hi");
    assert_eq!(line["textChars"], 2);
    assert!(line.get("blocks").is_none(), "{line}");
}

/// The dead letter keeps the whole message, so it can be resent from the file; only the waking
/// notice quotes a preview. Before: the line kept 400 characters and `…` of a 4,000-char brief.
#[test]
fn a_dead_letter_keeps_the_whole_text_and_the_notice_a_preview() {
    let long: String = (0..4000).map(|i| char::from(b'a' + (i % 26) as u8)).collect();
    let d: Delivery = serde_json::from_value(json!({
        "id": "d2", "target": "far/lane", "state": "failed", "attempts": 8,
        "request": {"sessionId": "far/lane", "prompt": [
            {"type": "text", "text": long},
            {"type": "image", "mimeType": "image/png", "data": "AAAA",
             "_meta": {"acpmux": {"attachment": {"name": "shot.png"}}}},
            {"type": "text", "text": "tail"}
        ]},
        "error": "the mesh hub refused it", "createdAt": 1, "updatedAt": 2
    }))
    .unwrap();
    let line = line(&d);
    let text = line["text"].as_str().unwrap();
    assert_eq!(text, format!("{long}\ntail"));
    assert_eq!(line["textChars"], 4005);
    assert!(!text.ends_with('…'));
    let blocks = line["blocks"].as_array().unwrap();
    assert_eq!(blocks.len(), 1, "{line}");
    assert_eq!(blocks[0]["type"], "image");
    assert!(blocks[0].get("data").is_none(), "no bytes: {line}");
    let preview = super::preview(text);
    assert_eq!(preview.chars().count(), TEXT_CHARS + 1);
    assert!(preview.ends_with('…'));
    assert_eq!(super::preview("short"), "short");
    assert_eq!(super::preview(&"y".repeat(TEXT_CHARS)), "y".repeat(TEXT_CHARS));
}

/// A `mesh.unknown_recipient` bounce for a target this daemon lists live under another address
/// is an address form the hub did not resolve: the notice names the fields the hub was asked by
/// and the address that is listed, and never sends its reader to look up an owner `acpmux ls`
/// already showed running (leo-relay's two bounces, 2026-11-29). Unlisted, finding it is the
/// step; any other failure keeps its advice.
#[test]
fn an_unknown_recipient_bounce_tells_an_address_form_from_a_session_gone() {
    let reason = "the mesh hub refused it: the hub answered 404 mesh.unknown_recipient";
    let id = "01a223d7-32c8-764b-80b7-10ac52096b06";
    let listed = format!("lane-host-b/{id}");
    let asked = crate::mesh::Target { name: Some(id.into()), ..Default::default() };
    let text = advice(reason, id, Some(&asked), Some(&listed));
    assert!(text.contains(&format!("asked by name `{id}`")), "{text}");
    assert!(text.contains(&format!("lists it live as `{listed}`")), "{text}");
    assert!(text.contains(&format!("Send it again to `{listed}`")), "{text}");
    assert!(!text.contains("who holds it"), "{text}");

    let same = advice(reason, &listed, None, Some(&listed));
    assert!(same.contains("a heartbeat behind"), "{same}");
    assert!(same.contains(&format!("acpmux resolve {listed}")), "{same}");

    let gone = advice(reason, "far/nobody", None, None);
    assert!(gone.contains("show none by it"), "{gone}");
    assert!(gone.contains("acpmux ls"), "{gone}");

    let other = advice("expired", "far/lane", None, None);
    assert!(other.starts_with("Find who holds it now"), "{other}");
}

/// What a bounce reads as listed: the hub-book row a bare id, `HOST/NAME` or an inbox's shown
/// `HOST/NAME (label: ...)` names, as `HOST/ID`.
#[test]
fn a_bounced_target_reads_as_the_hub_row_it_names() {
    let mut config: crate::config::Config = serde_json::from_value(json!({})).unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let id = "01a223d7-32c8-764b-80b7-10ac52096b06";
    let book = crate::mesh::AddressBook {
        asleep: None,
        daemons: vec![crate::mesh::BookDaemon {
            daemon_id: "d-b".into(),
            host: "lane-host-b".into(),
            user: "person-1".into(),
            last_seen_at: 5,
            ..Default::default()
        }],
        sessions: vec![crate::mesh::BookSession {
            name: "start-matrix".into(),
            session_id: id.into(),
            host: "lane-host-b".into(),
            daemon_id: "d-b".into(),
            harness: "claude".into(),
            state: "running".into(),
            ..Default::default()
        }],
    };
    hub.apply_mesh_book(book, "person-1", Some("d-a"));
    let listed = Some(format!("lane-host-b/{id}"));
    assert_eq!(hub.listed_as(id), listed);
    assert_eq!(hub.listed_as("lane-host-b/start-matrix"), listed);
    let shown = "lane-host-b/start-matrix (label: lane-host-b/start-matrix)";
    assert_eq!(hub.listed_as(shown), listed);
    assert_eq!(hub.listed_as("lane-host-b/nobody"), None);
}

#[test]
fn a_burst_of_bounces_about_one_target_wakes_its_sender_once() {
    use crate::prompt_class::PromptClass;
    let mut woke = std::collections::HashMap::new();
    let t0 = 1_000_000;
    assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0), PromptClass::Result);
    for i in 1..60 {
        assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0 + i * 5_000), PromptClass::Fyi);
    }
    // another target, or another sender, is news of its own
    assert_eq!(bounce_class(&mut woke, "s1", "far/b", t0 + 1), PromptClass::Result);
    assert_eq!(bounce_class(&mut woke, "s2", "far/a", t0 + 1), PromptClass::Result);
    // past the window from the waking one, the next bounce wakes again
    assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0 + FOLD_MS), PromptClass::Result);
    assert_eq!(bounce_class(&mut woke, "s1", "far/a", t0 + FOLD_MS + 1), PromptClass::Fyi);
}

#[cfg(unix)]
#[test]
fn dead_letters_rotates_past_cap_and_bounds_disk_usage() {
    use std::os::unix::fs::PermissionsExt;

    let dir = tempfile::tempdir().unwrap();
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let log = dir.path().join(FILE);
    let prev = crate::xhost_audit::previous(&log);
    let cap = 2048u64;
    let payload = "x".repeat(200);
    for i in 0..80 {
        let entry = json!({
            "ts": i,
            "deliveryId": format!("d-{i}"),
            "target": "far/lane",
            "reason": "expired",
            "text": payload,
        });
        append_capped(&log, &entry, cap).unwrap();
    }
    let len = |p: &std::path::Path| std::fs::metadata(p).map_or(0, |m| m.len());
    assert!(prev.exists(), "previous dead-letters.jsonl.1 must exist after rotation");
    let one_line = 320u64;
    assert!(len(&log) <= cap + one_line, "active log {} exceeded cap", len(&log));
    assert!(len(&prev) <= cap + one_line, "rotated log {} exceeded cap", len(&prev));
    let active = std::fs::read_to_string(&log).unwrap();
    assert!(active.contains(r#""deliveryId":"d-79""#), "newest dead letter kept in active file");
}
