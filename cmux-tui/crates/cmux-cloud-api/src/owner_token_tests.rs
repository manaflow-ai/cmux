use super::is_installation_token;

/// cmux#66109: GitHub's newer installation tokens are ~390 bytes and carry `-` and `.`.
#[test]
fn a_newer_format_installation_token_is_taken() {
    assert!(is_installation_token(&format!(
        "ghs_{}.{}-{}",
        "a".repeat(200),
        "B".repeat(120),
        "c9_".repeat(20)
    )));
    assert!(is_installation_token(&format!("ghs_{}", "a".repeat(2044))));
    assert!(!is_installation_token(&format!("ghs_{}", "a".repeat(2045))));
    for bad in ["ghs_", "ghs_a b", "ghs_a/b", "ghp_abc"] {
        assert!(!is_installation_token(bad), "{bad}");
    }
}
