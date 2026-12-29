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

#[cfg(feature = "daemon")]
#[test]
fn list_hash_matches_reference_sha256_across_buffer_boundaries() {
    use crate::cloud::additions::list_hash;
    use sha2::{Digest as _, Sha256};

    let reference = |names: &[String]| -> String {
        let mut joined = Vec::new();
        for name in names {
            joined.extend_from_slice(name.as_bytes());
            joined.push(b'\n');
        }
        format!("{:x}", Sha256::digest(&joined))
    };

    // Empty input
    let empty: Vec<String> = Vec::new();
    assert_eq!(list_hash(&empty), reference(&empty));

    // Exact 512-byte buffer boundary (511 bytes + '\n' = 512)
    let exact_512 = vec!["a".repeat(511)];
    assert_eq!(list_hash(&exact_512), reference(&exact_512));

    // Single entry larger than the 512-byte stack buffer
    let over_512 = vec!["b".repeat(600)];
    assert_eq!(list_hash(&over_512), reference(&over_512));

    // Multiple flushes across exact and non-exact boundaries (510 + 1, 511 + 1, 512 + 1)
    let multi_flush: Vec<String> =
        (0..40).map(|i| format!("cargo pkg-{i:02}-{}", "x".repeat(25 + (i % 7)))).collect();
    assert_eq!(list_hash(&multi_flush), reference(&multi_flush));

    // Mix of short lines hitting exact 512 boundary then a long line
    let boundary_then_long =
        vec!["c".repeat(255), "d".repeat(255), "e".repeat(520), "f".to_owned()];
    assert_eq!(list_hash(&boundary_then_long), reference(&boundary_then_long));
}

#[test]
fn intent_for_matches_reference_sha256_across_buffer_boundaries_and_unicode() {
    use crate::cloud::machine_resize::{Apply, ResizeAsk, intent_for};
    use sha2::{Digest as _, Sha256};

    let reference = |ask: &ResizeAsk, machine: &str, from_epoch: u64| -> String {
        let fp = format!(
            "machine={machine}\0epoch={from_epoch}\0size={:?}\0vcpu={:?}\0mem={:?}\0disk={:?}\0apply={:?}\0for={}",
            ask.size, ask.vcpu, ask.mem_gib, ask.disk_gib, ask.apply, ask.why
        );
        format!("machine-resize-{from_epoch}-{:x}", Sha256::digest(fp.as_bytes()))
    };

    // Empty fields + epoch 0
    let empty_ask = ResizeAsk {
        size: None,
        vcpu: None,
        mem_gib: None,
        disk_gib: None,
        apply: None,
        why: String::new(),
    };
    assert_eq!(intent_for(&empty_ask, "", 0).key, reference(&empty_ask, "", 0));

    // Sweep fingerprint lengths across the 256-byte StackSha256 boundary (254..=260) and u64::MAX
    for pad in 150..=190 {
        let ask = ResizeAsk {
            size: Some("xl"),
            vcpu: Some(16),
            mem_gib: Some(32),
            disk_gib: Some(128),
            apply: Some(Apply::Now),
            why: "r".repeat(pad),
        };
        assert_eq!(
            intent_for(&ask, "mach_boundary", u64::MAX).key,
            reference(&ask, "mach_boundary", u64::MAX),
            "mismatch at pad={pad}"
        );
    }

    // Multiple flushes (> 600 bytes) with multi-byte Unicode reason
    let unicode_ask = ResizeAsk {
        size: Some("2xl"),
        vcpu: Some(32),
        mem_gib: Some(64),
        disk_gib: Some(256),
        apply: Some(Apply::Pause),
        why: "über-build 🚀 日本語テスト ".repeat(30),
    };
    assert_eq!(
        intent_for(&unicode_ask, "mach_unicode_42", 99).key,
        reference(&unicode_ask, "mach_unicode_42", 99)
    );
}
