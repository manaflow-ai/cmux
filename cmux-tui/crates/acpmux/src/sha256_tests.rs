use super::*;

#[test]
fn known_vectors() {
    assert_eq!(sha256_hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    assert_eq!(
        sha256_hex(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(
        sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    );
    // Lengths around the 56- and 64-byte padding boundaries.
    assert_eq!(
        sha256_hex(&[b'a'; 55]),
        "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"
    );
    assert_eq!(
        sha256_hex(&[b'a'; 56]),
        "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"
    );
    assert_eq!(
        sha256_hex(&[b'a'; 64]),
        "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"
    );
    assert_eq!(
        sha256_hex(&vec![b'a'; 1_000_000]),
        "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
    );
}

/// FIPS 180-4 / NIST CAVP examples: the 448-bit and 896-bit messages.
#[test]
fn nist_two_block_vectors() {
    assert_eq!(
        sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    );
    assert_eq!(
        sha256_hex(
            b"abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"
        ),
        "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
    );
}

#[test]
fn hex_lower_matches_format_across_all_bytes_and_chunk_boundaries() {
    let all: Vec<u8> = (0u8..=255).collect();
    for len in [0usize, 1, 16, 32, 63, 64, 65, 127, 128, 129, 256] {
        let slice = all.get(..len).unwrap();
        let expected: String = slice.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex_lower(slice), expected);
        let mut buf = String::from("pre:");
        push_hex_lower(&mut buf, slice);
        assert_eq!(buf, format!("pre:{expected}"));
    }
}

#[test]
fn hunk_summary_prompt_and_sentence_edge_cases() {
    let p_fit = crate::hunk_summary::prompt("src/a.rs", "@@ -1 +1 @@\n-a\n+b\n", 4096);
    assert!(p_fit.contains("File: src/a.rs"));
    assert!(p_fit.ends_with("\n```\n"));
    assert!(!p_fit.contains("the rest of this hunk was cut"));

    let long_patch = "+line\n".repeat(400);
    let p_cut = crate::hunk_summary::prompt("src/a.rs", &long_patch, 520);
    assert!(p_cut.contains("(the rest of this hunk was cut)"));
    assert!(p_cut.ends_with("\n```\n"));

    assert_eq!(
        crate::hunk_summary::sentence("  - \"retries `upload`\x07 once\"  "),
        Some("Retries upload once.".to_string())
    );
    assert_eq!(
        crate::hunk_summary::sentence("übernimmt den Auftrag!"),
        Some("Übernimmt den Auftrag!".to_string())
    );
    assert_eq!(crate::hunk_summary::sentence("   \n  ``  "), None);
}
