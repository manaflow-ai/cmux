use super::*;

#[test]
fn a_marker_reads_with_or_without_a_version() {
    let full = r#"{"since":7,"version":"0.1.0+1","busy":"cmux/chat","reason":"x","apply":"y"}"#;
    assert_eq!(parse(full), Some(UpdatePending { version: "0.1.0+1".into(), since: 7 }));
    assert_eq!(
        parse(r#"{"since":7,"busy":"a"}"#),
        Some(UpdatePending { version: String::new(), since: 7 })
    );
    assert_eq!(parse("not json"), None);
    assert_eq!(parse(r#"{"version":"1"}"#), None);
}

#[test]
fn a_marker_of_an_earlier_boot_is_spent() {
    let m = r#"{"since":7,"version":"2","boot_id":"aaa"}"#;
    let want = Some(UpdatePending { version: "2".into(), since: 7 });
    assert_eq!(current(m, Some("aaa\n")), want);
    assert_eq!(current(m, None), want);
    assert_eq!(current(m, Some("bbb")), None);
    assert_eq!(current(r#"{"since":7}"#, Some("bbb")).map(|p| p.since), Some(7));
}
