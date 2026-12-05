//! Seeded secrets (tests/egress_seeded.json): a report's own words ride only in
//! the request body to cmux.com, and the home folder's user name never leaves.

use super::*;

#[test]
fn seeded_report_words_ride_only_in_the_body_and_home_never_leaves() {
    let _ = rustls::crypto::ring::default_provider().install_default();
    cmux_egress::capture::install().unwrap();
    let user = "SEEDfeedbackUser-7c1e";
    let home = format!("/Users/{user}");
    let title = "SEEDfeedbackTitle-91d0";
    let words = "SEEDfeedbackBody-2b94";
    let report = Report {
        title: without_home(&format!("Open fails in {title}"), Some(&home)),
        body: without_home(&format!("ran cmux open {home}/repo: {words}"), Some(&home)),
        kind: "bug",
        email: None,
        version: "0.0.0",
        os: "macos",
        arch: "aarch64",
        agent: None,
    };
    assert_eq!(report.body, format!("ran cmux open ~/repo: {words}"));
    // The capture server answers `200 {}` for every request.
    let (status, _) = post(DEFAULT_URL, &report.to_json()).unwrap();
    assert_eq!(status, 200);

    let sent = cmux_egress::capture::requests_to("cmux.com");
    assert!(sent.iter().any(|r| r.target == "/api/feedback"), "{sent:?}");
    for secret in [title, words] {
        let places = cmux_egress::capture::leaks(secret);
        assert!(!places.is_empty(), "{secret}");
        assert!(places.iter().all(|p| p.ends_with(": body")), "{secret}: {places:?}");
    }
    assert_eq!(cmux_egress::capture::leaks(user), Vec::<String>::new());
}
