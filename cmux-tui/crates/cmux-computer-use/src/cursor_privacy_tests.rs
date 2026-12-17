use super::*;

#[test]
fn cursor_debug_output_omits_desktop_content() {
    let events = [
        CursorEvent::Typing {
            session: "fixture".into(),
            label: "synthetic-label".into(),
            at: Some(Point { x: 123.0, y: 456.0 }),
            text: "synthetic-private-text".into(),
        },
        CursorEvent::Keys {
            session: "fixture".into(),
            label: "synthetic-label".into(),
            at: None,
            keys: "synthetic-private-keys".into(),
        },
        CursorEvent::Refused {
            session: "fixture".into(),
            label: "synthetic-label".into(),
            at: None,
            reason: "synthetic-private-reason".into(),
            ends: true,
        },
    ];
    for (event, kind) in events.iter().zip(["Typing", "Keys", "Refused"]) {
        for diagnostic in [format!("{event:?}"), format!("{event:#?}")] {
            assert!(diagnostic.contains(kind));
            assert!(diagnostic.contains("fixture"));
            assert!(!diagnostic.contains("synthetic-"));
            assert!(!diagnostic.contains("123"));
            assert!(!diagnostic.contains("456"));
        }
    }
}

#[test]
fn cursor_debug_redaction_preserves_overlay_event_serialization() {
    let event = CursorEvent::Typing {
        session: "fixture".into(),
        label: "fixture-label".into(),
        at: None,
        text: "fixture-caption".into(),
    };
    let value = serde_json::to_value(&event).unwrap();
    assert_eq!(value["kind"], "typing");
    assert_eq!(value["text"], "fixture-caption");
    assert_eq!(serde_json::from_value::<CursorEvent>(value).unwrap(), event);
    assert!(!format!("{event:?}").contains("fixture-caption"));
}
