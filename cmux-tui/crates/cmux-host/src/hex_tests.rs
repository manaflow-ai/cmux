use super::*;

#[test]
fn hex_lower_32_matches_format() {
    let digest: [u8; 32] = std::array::from_fn(|i| (i as u8).wrapping_mul(9).wrapping_add(3));
    let expected: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(hex_lower_32(&digest).as_slice(), expected.as_bytes());
}

#[cfg(feature = "daemon")]
#[test]
fn hex_lower_matches_format_across_chunk_boundaries() {
    let all: Vec<u8> = (0u8..=255).collect();
    for len in [0usize, 1, 32, 63, 64, 65, 127, 128, 129, 256] {
        let slice = all.get(..len).unwrap();
        let expected: String = slice.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex_lower(slice), expected);
    }
}

#[test]
fn contains_ascii_ignore_case_handles_edges() {
    assert!(contains_ascii_ignore_case(b"anything", b""));
    assert!(!contains_ascii_ignore_case(b"ab", b"abc"));
    assert!(contains_ascii_ignore_case(b"My.GHE.Com/org/repo", b".ghe.com"));
    assert!(contains_ascii_ignore_case(b"GHE.COM:443/org/repo", b"ghe.com:"));
    assert!(!contains_ascii_ignore_case(b"github.com/org/repo", b".ghe.com"));
    assert!(contains_ascii_ignore_case("über-GHE.COM".as_bytes(), b"ghe.com"));
}

#[cfg(feature = "daemon")]
#[test]
fn looks_secret_and_repos_path_and_resize_edges() {
    use crate::cloud::{github_repos, github_status, machine_resize, sender::Answer};

    for secret in [
        "GHP_123",
        "gho_abc",
        "GHU_1",
        "gHs_x",
        "ghr_9",
        "GitHub_Pat_foo",
        "prefix V1.token",
        "Header: BEARER abc",
        "my ToKeN",
        &"a".repeat(32),
    ] {
        assert!(github_status::looks_secret(secret), "expected secret: {secret}");
    }
    for clean in [
        "https://avatars.githubusercontent.com/u/1?v=4",
        "Jane Dev (Team Lead)",
        &"a".repeat(31),
        &format!("{}é{}", "a".repeat(20), "b".repeat(20)),
    ] {
        assert!(!github_status::looks_secret(clean), "unexpected secret: {clean}");
    }

    let ask = github_repos::ReposAsk {
        query: Some("a/b + café~_.-".to_owned()),
        cursor: Some("c=1&d=2".to_owned()),
    };
    let mut got = String::new();
    let _ = github_repos::answer(&ask, "team 1", |p| {
        got = p.to_owned();
        Answer::Transport
    });
    assert_eq!(
        got,
        "/v1/integrations/github/repos?team=team%201&query=a%2Fb%20%2B%20caf%C3%A9~_.-&cursor=c%3D1%26d%3D2"
    );

    assert_eq!(machine_resize::size_named("  2XL ").map(|s| s.name), Some("2xl"));
    assert_eq!(machine_resize::size_named("X-Large").map(|s| s.name), Some("xl"));
    assert_eq!(machine_resize::size_named("unknown"), None);
}
