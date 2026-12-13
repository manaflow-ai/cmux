use super::*;

#[test]
fn a_post_keeps_the_page_and_a_one_line_title() {
    let msg = record("<p>hi</p>", Some("  Rollback list  ")).unwrap();
    assert_eq!(msg, json!({"html": "<p>hi</p>", "bytes": 9, "title": "Rollback list"}));
    let untitled = record("<p>hi</p>", Some("   ")).unwrap();
    assert!(untitled.get("title").is_none(), "a blank title is no title");
}

#[test]
fn a_post_refuses_an_empty_or_oversized_page_and_a_bad_title() {
    assert!(record("  \n", None).is_err());
    assert!(record(&"x".repeat(MAX_HTML_BYTES), None).is_ok());
    assert!(record(&"x".repeat(MAX_HTML_BYTES + 1), None).is_err());
    assert!(record("<p>hi</p>", Some("a\nb")).is_err());
    assert!(record("<p>hi</p>", Some(&"t".repeat(MAX_TITLE_CHARS + 1))).is_err());
}
