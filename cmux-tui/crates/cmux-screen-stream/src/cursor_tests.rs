use super::*;
use serde_json::json;

const D: Rect = Rect { x: 0.0, y: 0.0, w: 100.0, h: 100.0 };

#[test]
fn sent_shapes_keep_the_newest_sixty_four() {
    let mut s = SentCursorShapes::default();
    assert!(s.needs_send("a"));
    assert!(!s.needs_send("a"));
    for i in 0..64 {
        s.needs_send(&i.to_string());
    }
    assert!(!s.contains("a"));
    assert_eq!(s.ids().len(), 64);
    assert!(!s.needs_send("0"));
    assert_eq!(s.ids().last().map(String::as_str), Some("0"));
}

#[test]
fn a_shape_is_sent_once_and_retried_when_refused() {
    let mut d = CursorShapeDelivery::new();
    let arrow = json!({"id": "arrow", "png": "AA==", "w": 0.1, "h": 0.1});
    let mut sent = Vec::new();
    assert_eq!(d.current(Some(("arrow", &arrow)), D, |_| false), None);
    assert_eq!(
        d.current(None, D, |t| {
            sent.push(t.to_owned());
            true
        }),
        Some("arrow".into())
    );
    assert_eq!(sent.len(), 1);
    assert!(sent[0].starts_with(r#"{"t":"cursor","cursor":"#));
    assert_eq!(
        d.current(Some(("arrow", &arrow)), D, |_| panic!("no resend")),
        Some("arrow".into())
    );
}

#[test]
fn another_display_forgets_the_shapes() {
    let mut d = CursorShapeDelivery::new();
    let arrow = json!({"id": "arrow"});
    assert_eq!(d.current(Some(("arrow", &arrow)), D, |_| true), Some("arrow".into()));
    let other = Rect { x: 100.0, ..D };
    assert_eq!(d.current(None, other, |_| true), None);
    let mut resent = false;
    d.current(Some(("arrow", &arrow)), other, |_| {
        resent = true;
        true
    });
    assert!(resent);
}
