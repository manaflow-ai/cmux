use super::*;

#[test]
fn attempts_shrink_to_the_deadline() {
    assert_eq!(attempt_timeout(0.0), 30.0);
    assert_eq!(attempt_timeout(20.0), 25.0);
    assert_eq!(attempt_timeout(44.5), 1.0);
    assert_eq!(attempt_timeout(100.0), 1.0);
    assert!(gives_up(3, 3, 0.0));
    assert!(!gives_up(2, 3, 45.0));
    assert!(gives_up(0, 3, 45.1));
}

#[test]
fn encodings_have_names() {
    assert_eq!(encoding_name(16), "ZRLE");
    assert_eq!(encoding_name(-239), "#-239");
}
