//! Rule table and header handling.

use super::proxy::{is_upgrade, spoofable, strip_hop_by_hop};
use super::*;

fn body(vm: &str, port: u32, auth: &str, if_id: Option<&str>) -> PutBody {
    PutBody {
        vm_id: vm.into(),
        port,
        forward_auth_id: auth.into(),
        if_rule_id: if_id.map(str::to_owned),
    }
}

fn ids() -> impl FnMut() -> String {
    let mut n = 0;
    move || {
        n += 1;
        format!("ing_{n}")
    }
}

#[test]
fn put_is_idempotent_conflicts_and_retargets() {
    let mut t = BTreeMap::new();
    let mut next = ids();
    let (a, changed) =
        put_rule(&mut t, "app.example.dev", &body("vm1", 3000, "p", None), true, true, &mut next)
            .unwrap();
    assert!(changed);
    assert_eq!(a.id, "ing_1");
    // Same body: same rule, no write.
    let (again, changed) =
        put_rule(&mut t, "app.example.dev", &body("vm1", 3000, "p", None), true, true, &mut next)
            .unwrap();
    assert_eq!((again, changed), (a, false));
    // Another target without the rule's id: conflict.
    assert_eq!(
        put_rule(&mut t, "app.example.dev", &body("vm2", 3000, "p", None), true, true, &mut next),
        Err(PutError::Conflict)
    );
    assert_eq!(
        put_rule(
            &mut t,
            "app.example.dev",
            &body("vm2", 3000, "p", Some("ing_other")),
            true,
            true,
            &mut next
        ),
        Err(PutError::Conflict)
    );
    // A retarget naming the rule's id: a new id.
    let (b, changed) = put_rule(
        &mut t,
        "app.example.dev",
        &body("vm2", 8080, "p", Some("ing_1")),
        true,
        true,
        &mut next,
    )
    .unwrap();
    assert!(changed);
    assert_eq!((b.id.as_str(), b.vm_id.as_str(), b.port), ("ing_2", "vm2", 8080));
    assert_eq!(t.len(), 1);
}

#[test]
fn put_refuses_unknown_and_invalid() {
    let mut t = BTreeMap::new();
    let mut next = ids();
    let b = body("vm1", 3000, "p", None);
    assert_eq!(put_rule(&mut t, "a.dev", &b, false, true, &mut next), Err(PutError::UnknownVm));
    assert_eq!(put_rule(&mut t, "a.dev", &b, true, false, &mut next), Err(PutError::UnknownAuth));
    for host in ["nodot", "UPPER.dev", "-a.dev", "a..dev", "a.dev-", "a_b.dev"] {
        assert!(
            matches!(put_rule(&mut t, host, &b, true, true, &mut next), Err(PutError::Invalid(_))),
            "{host}"
        );
    }
    for port in [0, 65536] {
        assert!(matches!(
            put_rule(&mut t, "a.dev", &body("vm1", port, "p", None), true, true, &mut next),
            Err(PutError::Invalid(_))
        ));
    }
    assert!(matches!(
        put_rule(&mut t, "a.dev", &body("bad id", 1, "p", None), true, true, &mut next),
        Err(PutError::Invalid(_))
    ));
    assert!(t.is_empty());
}

#[test]
fn spoofed_headers_are_named() {
    let secret = HeaderName::from_static("x-preview-secret");
    for n in [
        "x-forwarded-for",
        "x-forwarded-host",
        "forwarded",
        "x-real-ip",
        "x-freestyle-tls-rule-id",
        "x-cmux-ingress-rule-id",
        "x-preview-secret",
    ] {
        assert!(spoofable(n, &secret), "{n}");
    }
    assert!(!spoofable("authorization", &header::AUTHORIZATION));
    assert!(!spoofable("cookie", &secret));
}

#[test]
fn hop_by_hop_keeps_upgrade_only_for_upgrades() {
    let mut h = HeaderMap::new();
    h.insert(header::CONNECTION, HeaderValue::from_static("upgrade, x-drop"));
    h.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
    h.insert("x-drop", HeaderValue::from_static("1"));
    h.insert("keep-alive", HeaderValue::from_static("timeout=5"));
    assert!(is_upgrade(&h));
    let mut up = h.clone();
    strip_hop_by_hop(&mut up, true);
    assert!(up.contains_key(header::UPGRADE) && up.contains_key(header::CONNECTION));
    assert!(!up.contains_key("x-drop") && !up.contains_key("keep-alive"));
    strip_hop_by_hop(&mut h, false);
    assert!(!h.contains_key(header::UPGRADE) && !h.contains_key(header::CONNECTION));
}
