use super::*;

#[test]
fn the_cutoff_is_difflibs() {
    // Python: get_close_matches("--wiat", ["--wait", "--days"], 3, 0.75) == ["--wait"]
    assert_eq!(close_matches("--wiat", &["--wait", "--days"], 3, 0.75), ["--wait"]);
    assert!(close_matches("--days", &["--wait"], 3, 0.75).is_empty());
    assert!((ratio("abcd", "bcde") - 0.75).abs() < 1e-9);
}

#[test]
fn quoting_is_shlexs() {
    assert_eq!(shell_join(&["a b", "c", "", "it's"]), "'a b' c '' 'it'\"'\"'s'");
}

#[test]
fn close_matches_handles_unicode_empty_and_long_words() {
    assert!((ratio("", "") - 1.0).abs() < 1e-9);
    assert!((ratio("café", "cafe") - 0.75).abs() < 1e-9);
    let long_a = "a".repeat(80);
    let long_b = format!("{}b", "a".repeat(79));
    assert_eq!(close_matches(&long_a, &[long_b.as_str(), "zzz"], 2, 0.9), [long_b]);
    assert_eq!(close_matches("ab", &["ac", "ad"], 2, 0.5), ["ad", "ac"]);
}
