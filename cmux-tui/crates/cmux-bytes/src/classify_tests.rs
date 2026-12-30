use super::*;

#[test]
fn names_compressed_by_magic_even_with_a_text_name() {
    assert_eq!(classify("a.txt", &[0x1f, 0x8b, 8, 0]), Kind::Compressed);
    assert_eq!(classify("objects/pack/x.idx", b"PACK\0\0\0\x02"), Kind::Compressed);
    assert_eq!(classify("v", b"\0\0\0\x20ftypisom"), Kind::Compressed);
}

#[test]
fn groups_text() {
    assert_eq!(classify("a.ts", b"export const"), Kind::Text(TextGroup::Script));
    assert_eq!(classify("Cargo.lock", b"[[package]]"), Kind::Text(TextGroup::Json));
    assert_eq!(classify("LICENSE", b"MIT License"), Kind::Text(TextGroup::Other));
    assert_eq!(classify("a.out", b"\x7fELF\x02\x01\x01\0"), Kind::Binary);
}

#[test]
fn swar_looks_text_matches_scalar_reference() {
    fn scalar_looks_text(head: &[u8]) -> bool {
        let head = &head[..head.len().min(4096)];
        if head.contains(&0) {
            return false;
        }
        let printable = head
            .iter()
            .filter(|&&b| (b >= 0x20 && b != 0x7f) || matches!(b, b'\t' | b'\n' | 0x0c | b'\r'))
            .count();
        head.is_empty() || printable * 10 >= head.len() * 9
    }

    // NUL at every lane 0..16, DEL 0x7f, control bytes, UTF-8 high bytes, and threshold boundaries.
    for len in [0usize, 1, 7, 8, 9, 10, 15, 16, 17, 100, 4096, 5000] {
        let mut buf = vec![b'a'; len];
        assert_eq!(looks_text(&buf), scalar_looks_text(&buf));
        if len > 0 {
            for pos in [0, len / 2, len - 1] {
                buf[pos] = 0;
                assert_eq!(looks_text(&buf), scalar_looks_text(&buf));
                buf[pos] = 0x7f;
                assert_eq!(looks_text(&buf), scalar_looks_text(&buf));
                buf[pos] = b'\n';
                assert_eq!(looks_text(&buf), scalar_looks_text(&buf));
                buf[pos] = 0xc3;
                assert_eq!(looks_text(&buf), scalar_looks_text(&buf));
                buf[pos] = b'a';
            }
        }
    }
    // Exact 90% boundary test (100 bytes: 10 non-printable -> true; 11 -> false)
    let mut boundary = vec![b'x'; 100];
    for b in boundary.iter_mut().take(10) {
        *b = 0x07;
    }
    assert_eq!(looks_text(&boundary), scalar_looks_text(&boundary));
    assert!(looks_text(&boundary));
    boundary[10] = 0x7f;
    assert_eq!(looks_text(&boundary), scalar_looks_text(&boundary));
    assert!(!looks_text(&boundary));
}
