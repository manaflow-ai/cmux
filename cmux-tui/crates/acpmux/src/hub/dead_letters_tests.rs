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
    let long = "x".repeat(TEXT_CHARS + 5);
    let mut d = d;
    d.request["prompt"][0]["text"] = json!(long);
    assert_eq!(super::text_of(&d).chars().count(), TEXT_CHARS + 1);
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
    let listed = format!("gcp-codex-lane-10/{id}");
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
        daemons: vec![crate::mesh::BookDaemon {
            daemon_id: "d-b".into(),
            host: "gcp-codex-lane-10".into(),
            user: "person-1".into(),
            last_seen_at: 5,
            ..Default::default()
        }],
        sessions: vec![crate::mesh::BookSession {
            name: "start-matrix".into(),
            session_id: id.into(),
            host: "gcp-codex-lane-10".into(),
            daemon_id: "d-b".into(),
            harness: "claude".into(),
            state: "running".into(),
            ..Default::default()
        }],
    };
    hub.apply_mesh_book(book, "person-1", Some("d-a"));
    let listed = Some(format!("gcp-codex-lane-10/{id}"));
    assert_eq!(hub.listed_as(id), listed);
    assert_eq!(hub.listed_as("gcp-codex-lane-10/start-matrix"), listed);
    let shown = "gcp-codex-lane-10/start-matrix (label: gcp-codex-lane-10/start-matrix)";
    assert_eq!(hub.listed_as(shown), listed);
    assert_eq!(hub.listed_as("gcp-codex-lane-10/nobody"), None);
}
