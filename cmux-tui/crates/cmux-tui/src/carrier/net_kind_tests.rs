use super::classify;

#[test]
fn kinds() {
    assert_eq!(classify(Some("en0"), true), "wifi");
    assert_eq!(classify(Some("en5"), false), "wired");
    assert_eq!(classify(Some("pdp_ip0"), false), "cell");
    assert_eq!(classify(Some("utun3"), false), "other");
    assert_eq!(classify(Some("awdl0"), false), "unknown");
    assert_eq!(classify(None, false), "unknown");
    assert_eq!(classify(Some(""), true), "unknown");
}

#[test]
fn current_is_one_of_the_tags() {
    assert!(["wifi", "wired", "cell", "other", "unknown"].contains(&super::current()));
}
