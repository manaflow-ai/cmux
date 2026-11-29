use super::*;

#[test]
fn route_reads_the_placement_decision() {
    assert_eq!(route_of(Some(&json!({"autoPlace": true})), false), Route::Auto);
    assert_eq!(route_of(Some(&json!({"placeChoice": "auto"})), false), Route::Auto);
    assert_eq!(route_of(Some(&json!({"placeChoice": "pinned"})), false), Route::Pinned);
    // A peer daemon forwarded it: the decision was made there.
    assert_eq!(route_of(None, true), Route::Pinned);
    assert_eq!(route_of(Some(&json!({"peer": "x", "autoPlace": true})), true), Route::Auto);
    // A bare `ssh HOST acpmux new`.
    assert_eq!(route_of(None, false), Route::Unrouted);
    assert_eq!(route_of(Some(&json!({"name": "a"})), false), Route::Unrouted);
}

#[test]
fn only_an_unplaced_create_is_a_bypass() {
    let (u, p, a) = (Some(Route::Unrouted), Some(Route::Pinned), Some(Route::Auto));
    assert_eq!(bypass(u, false, false, false), Some("unrouted"));
    assert_eq!(bypass(u, false, false, true), Some("unrouted"));
    assert_eq!(bypass(p, false, false, true), Some("pinned_over_cap"));
    assert_eq!(bypass(p, false, false, false), None);
    assert_eq!(bypass(a, false, false, true), None);
    // A person's own start, one the placement moved, and one the ledger does not watch.
    assert_eq!(bypass(u, true, false, true), None);
    assert_eq!(bypass(p, false, true, true), None);
    assert_eq!(bypass(None, false, false, true), None);
}

#[test]
fn why_is_the_launchers_text_else_unrouted() {
    assert_eq!(
        why_of(Some(&json!({"placeWhy": "  reviewer fan-out  "}))).as_deref(),
        Some("reviewer fan-out")
    );
    assert_eq!(why_of(Some(&json!({"placeWhy": " "}))), None);
    assert_eq!(why_of(None), None);
    let long = "x".repeat(1000);
    assert_eq!(why_of(Some(&json!({"placeWhy": long}))).map(|w| w.len()), Some(WHY_MAX));
    let b = Bypass {
        kind: "unrouted",
        route: Route::Unrouted,
        who: "Local connection 7",
        caller: None,
        origin: "Local",
        created_by: None,
        name: Some("rev-1"),
        live: 13,
        max: Some(12),
        why: None,
    };
    let line = b.line(5, "box");
    assert_eq!(line["why"], json!("unrouted"));
    assert_eq!(line["kind"], json!("workaround"));
    assert_eq!(line["live"], json!(13));
    assert_eq!(line["max"], json!(12));
    assert_eq!(line["host"], json!("box"));
}

#[test]
fn the_ledger_reads_back_since_and_per_launcher() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(FILE);
    let line = |at: u64, caller: Option<&str>, who: &str, kind: &str| {
        Bypass {
            kind,
            route: Route::Unrouted,
            who,
            caller,
            origin: "Local",
            created_by: None,
            name: None,
            live: 1,
            max: None,
            why: None,
        }
        .line(at, "h")
    };
    write_to(&path, &line(10, None, "Local connection 1", "unrouted"));
    write_to(&path, &line(20, Some("s1"), "session s1", "unrouted"));
    write_to(&path, &line(30, Some("s1"), "session s1", "pinned_over_cap"));
    std::fs::write(
        previous(&path),
        "{\"at\": 5, \"who\": \"old\", \"bypass\": \"unrouted\"}\nnot json\n",
    )
    .unwrap();
    std::fs::OpenOptions::new().append(true).open(&path).unwrap().write_all(b"{torn").unwrap();
    assert_eq!(read(&path, 0).len(), 4);
    let since = read(&path, 15);
    assert_eq!(since.len(), 2);
    let rows = by_launcher(&read(&path, 0));
    assert_eq!(rows[0]["launcher"], json!("session s1"));
    assert_eq!(rows[0]["count"], json!(2));
    assert_eq!(rows[0]["bypass"], json!({"unrouted": 1, "pinned_over_cap": 1}));
    assert_eq!(rows[0]["last"], json!(30));
    assert_eq!(rows.len(), 3);
    let script =
        json!({"createdBy": {"kind": "script", "launcher": "fan.sh", "via": "ssh", "host": "b"}});
    assert_eq!(launcher(&script), "fan.sh via ssh on b");
    assert_eq!(launcher(&json!({"createdBy": {"kind": "agent", "session": "s2"}})), "session s2");
    assert_eq!(launcher(&json!({"createdBy": {"kind": "person"}, "who": "x"})), "person");
    assert_eq!(launcher(&json!({"who": "Local connection 9"})), "Local connection 9");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
}
