use super::*;

const INERT_CSI_FINALS: &[u8] = b"@ABCDEFGHIJKLMPSTXZ`abdefgm";

#[test]
fn the_inert_final_test_is_the_list() {
    for byte in 0..=u8::MAX {
        assert_eq!(is_inert_csi_final(byte), INERT_CSI_FINALS.contains(&byte), "{byte:#04x}");
    }
}

/// The byte walk, one byte at a time: the definition of the neutral run.
fn walk(data: &[u8], from: usize) -> usize {
    let mut at = from;
    loop {
        while at < data.len() && data[at] != 0x1b && data[at] < 0x80 {
            at += 1;
        }
        if at == data.len() {
            return at;
        }
        let step = match data[at] {
            0x1b => inert_csi_len(data, at),
            _ => utf8_len(data, at),
        };
        if step == 0 {
            return at;
        }
        at += step;
    }
}

/// Every UTF-8 edge (each strict second-byte range, overlongs,
/// surrogates, past U+10FFFF, cut code points) and every ESC form,
/// in random orders, from every start.
#[test]
fn the_escape_to_escape_scan_ends_where_the_byte_walk_ends() {
    const PIECES: &[&[u8]] = &[
        b"ab",
        b" ",
        b"\r\n",
        b"\x00",
        b"\x7f",
        b"\x1b",
        b"\x1b[",
        b"\x1b[0m",
        b"\x1b[38;5;9m",
        b"\x1b[1;2H",
        b"\x1b[?25h",
        b"\x1b[2 q",
        b"\x1b]0;t\x07",
        b"\x1b_G\x1b\\",
        b"\xc2\x80",
        b"\xdf\xbf",
        b"\xc0\xaf",
        b"\xc1\xbf",
        b"\xe0\xa0\x80",
        b"\xe0\x9f\xbf",
        b"\xed\x9f\xbf",
        b"\xed\xa0\x80",
        b"\xef\xbf\xbf",
        b"\xf0\x90\x80\x80",
        b"\xf0\x8f\xbf\xbf",
        b"\xf4\x8f\xbf\xbf",
        b"\xf4\x90\x80\x80",
        b"\xf5\x80\x80\x80",
        b"\x80",
        b"\xbf",
        b"\xe6",
        b"\xe6\x97",
        b"\xf0\x9f",
        b"\xff",
        b"\x9c",
        b"\x90",
    ];
    let mut state: u64 = 571;
    for _ in 0..4000 {
        let mut data = Vec::new();
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let count = 1 + usize::try_from(state >> 60).unwrap_or(0);
        for _ in 0..count {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            data.extend_from_slice(
                PIECES[usize::try_from(state >> 33).unwrap_or(0) % PIECES.len()],
            );
        }
        for from in 0..=data.len() {
            let expected = walk(&data, from);
            assert_eq!(neutral_run_end(&data, from, true), expected, "{data:?} from {from}");
            assert_eq!(escape_to_escape(&data, from), expected, "{data:?} from {from}");
        }
    }
}

/// The form the fused walk replaced (ESC to ESC, `memchr` and
/// `str::from_utf8` a segment), kept to show both end in the same place.
fn escape_to_escape(data: &[u8], from: usize) -> usize {
    let mut at = from;
    loop {
        let rest = data.get(at..).unwrap_or_default();
        let esc = memchr::memchr(0x1b, rest).map_or(data.len(), |offset| at + offset);
        if let Err(error) = std::str::from_utf8(data.get(at..esc).unwrap_or_default()) {
            return at + error.valid_up_to();
        }
        if esc == data.len() {
            return esc;
        }
        let csi = inert_csi_len(data, esc);
        if csi == 0 {
            return esc;
        }
        at = esc + csi;
    }
}

/// The 16-byte scans find the first match at every offset of a block and
/// in the short tail, from every start, against a plain byte search.
#[test]
fn the_wide_scans_find_the_first_match_at_every_position() {
    let mut state: u64 = 52_643;
    for len in 0..48usize {
        for hit in 0..=len {
            for kind in [0x1bu8, 0x80, 0x9c, 0xff, 0xe6] {
                let mut data = vec![0u8; len];
                for byte in &mut data {
                    state =
                        state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                    // ASCII other than ESC: 0x00..=0x7f without 0x1b.
                    let ascii = u8::try_from((state >> 57) & 0x7f).unwrap_or(0);
                    *byte = if ascii == 0x1b { b'a' } else { ascii };
                }
                if hit < len {
                    data[hit] = kind;
                }
                for from in 0..=len {
                    let plain_esc_or_high = data[from..]
                        .iter()
                        .position(|byte| *byte == 0x1b || *byte >= 0x80)
                        .map_or(len, |offset| from + offset);
                    let plain_high = data[from..]
                        .iter()
                        .position(|byte| *byte >= 0x80)
                        .map_or(len, |offset| from + offset);
                    assert_eq!(find_esc_or_high(&data, from), plain_esc_or_high, "{data:?} {from}");
                    assert_eq!(find_high(&data, from), plain_high, "{data:?} {from}");
                }
            }
        }
    }
}

/// Random bytes from ESC, CSI pieces, ASCII and UTF-8 lead, continuation
/// and invalid bytes, from every start: the escape scan ends where the byte
/// walk ends.
#[test]
fn the_escape_scan_matches_the_byte_walk_on_random_bytes() {
    const PICK: &[u8] = &[
        b'a', 0x1b, b'[', b'0', b'm', b';', 0x80, 0xc3, 0xa9, 0xe6, 0xf0, 0x9f, 0xff, 0x9b, b'H',
        b'h',
    ];
    let mut state: u64 = 99;
    for _ in 0..50_000 {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let len = usize::try_from(state >> 57).unwrap_or(0);
        let mut data = Vec::with_capacity(len);
        for _ in 0..len {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            data.push(PICK[usize::try_from(state >> 33).unwrap_or(0) % PICK.len()]);
        }
        for from in 0..=data.len() {
            assert_eq!(
                neutral_run_end(&data, from, true),
                walk(&data, from),
                "{data:?} from {from}"
            );
        }
    }
}

/// The SIMD masks equal the byte-at-a-time reference on random blocks of
/// every byte value.
#[test]
fn the_block_masks_match_the_byte_reference() {
    let mut state: u64 = 7_331;
    for _ in 0..20_000 {
        let mut block = [0u8; 64];
        for byte in &mut block {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            *byte = u8::try_from(state >> 56).unwrap_or(0);
        }
        let simd = block::masks(&block);
        let scalar = block::scalar_masks(&block);
        assert_eq!(simd.esc, scalar.esc, "{block:?}");
        assert_eq!(simd.bracket, scalar.bracket, "{block:?}");
        assert_eq!(simd.param, scalar.param, "{block:?}");
        assert_eq!(simd.final_m, scalar.final_m, "{block:?}");
        assert_eq!(simd.high, scalar.high, "{block:?}");
    }
}

/// Long SGR-dense text, mostly complete inert CSIs so whole 64-byte blocks
/// pass, with every CSI form crossing every block offset and the odd
/// non-inert ESC, byte >= 0x80 or bare `m`/digit: from every start the scan
/// ends where the byte walk ends.
#[test]
fn the_block_scan_matches_the_byte_walk_on_sgr_text() {
    const PIECES: &[&[u8]] = &[
        b"word ",
        b"ab",
        b"m",
        b"[",
        b"0;12",
        b"\x1b[0m",
        b"\x1b[m",
        b"\x1b[38;5;196m",
        b"\x1b[38:2:1:2:3m",
        b"\x1b[1;2H",
        b"\x1b[K",
        b"\x1b[2J",
        b"\x1b[5@",
        b"\x1b[3`",
        b"\x1b[10d",
        b"\x1b[;;;;;;;;;;;;;;;;;;;;m",
        b"\x1b[0000000000000000000001m",
    ];
    const RARE: &[&[u8]] = &[
        b"\x1b",
        b"\x1b[",
        b"\x1b[?25h",
        b"\x1b[2 q",
        b"\x1b[1;2",
        b"\x1b]0;t\x07",
        b"\x1b[1n",
        b"\xc3\xa9",
        b"\xe6\x97",
        b"\xff",
        b"\x1b[\xc3\xa9m",
    ];
    let mut state: u64 = 1_009;
    for round in 0..3_000 {
        let mut data = Vec::new();
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let target = 64 + usize::try_from(state >> 55).unwrap_or(0);
        while data.len() < target {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let pick = usize::try_from(state >> 33).unwrap_or(0);
            if round % 3 != 0 && pick % 29 == 0 {
                data.extend_from_slice(RARE[(pick / 29) % RARE.len()]);
            } else {
                data.extend_from_slice(PIECES[pick % PIECES.len()]);
            }
        }
        for from in 0..=data.len() {
            assert_eq!(
                neutral_run_end(&data, from, true),
                walk(&data, from),
                "{data:?} from {from}"
            );
        }
    }
}

/// One CSI of each kind placed at every offset of a 64-byte block inside
/// plain text: the block pass and the byte walk agree.
#[test]
fn every_csi_at_every_block_offset_matches_the_byte_walk() {
    const CSIS: &[&[u8]] = &[
        b"\x1b[0m",
        b"\x1b[38;5;196m",
        b"\x1b[m",
        b"\x1b[1;2H",
        b"\x1b[?25h",
        b"\x1b[2 q",
        b"\x1b",
        b"\x1b[",
        b"\xc3\xa9",
        b"\xff",
    ];
    for csi in CSIS {
        for offset in 0..130 {
            let mut data = vec![b'x'; offset];
            data.extend_from_slice(csi);
            data.extend(std::iter::repeat_n(b'y', 140));
            for from in [0, 1, offset.saturating_sub(1), offset] {
                assert_eq!(
                    neutral_run_end(&data, from, true),
                    walk(&data, from),
                    "{data:?} from {from}"
                );
            }
        }
    }
}

/// The block scan stops at the same byte as a byte-at-a-time walk, for every
/// byte value at every offset of a long printable run.
#[test]
fn the_printable_run_ends_at_the_first_byte_outside_printable_ascii() {
    let base: Vec<u8> = (0..200u8).map(|i| b'A' + i % 58).collect();
    for byte in 0..=u8::MAX {
        for at in [0, 1, 15, 16, 31, 32, 33, 63, 64, 65, 150, 199] {
            let mut data = base.clone();
            data[at] = byte;
            for from in [0, 1, 7, 32, at.min(40)] {
                let expected = (from..data.len())
                    .find(|&i| !(0x20..=0x7e).contains(&data[i]))
                    .unwrap_or(data.len());
                assert_eq!(
                    printable_run_end(&data, from),
                    expected,
                    "{byte:#04x} at {at} from {from}"
                );
            }
        }
    }
    assert_eq!(printable_run_end(b"", 0), 0);
    assert_eq!(printable_run_end(b"abc", 3), 3);
}

/// Reference byte-at-a-time walk when line ends (LF, VT, FF) are NOT neutral.
fn walk_with_line_ends(data: &[u8], from: usize) -> usize {
    let mut at = from;
    loop {
        while at < data.len() && !matches!(data[at], 0x1b | b'\n' | 0x0b | 0x0c) && data[at] < 0x80
        {
            at += 1;
        }
        if at == data.len() {
            return at;
        }
        let step = match data[at] {
            0x1b => inert_csi_len(data, at),
            byte if byte >= 0x80 => utf8_len(data, at),
            _ => 0,
        };
        if step == 0 {
            return at;
        }
        at += step;
    }
}

/// The SIMD + simdutf8 `!line_ends_neutral` scan stops at the exact same index
/// as the byte-at-a-time walk across line ends, CR/TAB, CSIs, and UTF-8 edges.
#[test]
fn neutral_run_end_without_line_ends_matches_byte_walk() {
    const PIECES: &[&[u8]] = &[
        b"plain ascii text 0123456789 ",
        b"\r\t\x00\x07\x08",
        b"\n",
        b"\x0b",
        b"\x0c",
        b"\x1b[0m",
        b"\x1b[38;5;196m",
        b"\x1b[?25h",
        b"\x1b",
        b"\xc3\xa9",
        b"\xe2\x94\x80",
        b"\xf0\x9f\x9a\x80",
        b"\xe0\x9f\xbf",
        b"\xed\xa0\x80",
        b"\xff",
        b"\xe6\x97",
    ];
    let mut state: u64 = 9_173;
    for _ in 0..2_000 {
        let mut data = Vec::new();
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let count = 1 + usize::try_from(state >> 59).unwrap_or(0);
        for _ in 0..count {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            data.extend_from_slice(
                PIECES[usize::try_from(state >> 33).unwrap_or(0) % PIECES.len()],
            );
        }
        for from in [0, 1, 15, 16, 17, data.len().saturating_sub(1), data.len()] {
            if from <= data.len() {
                assert_eq!(
                    neutral_run_end(&data, from, false),
                    walk_with_line_ends(&data, from),
                    "{data:?} from {from}"
                );
            }
        }
    }
}

/// The zero-ESC pure-ASCII and ASCII-then-high 64-byte fast paths in
/// `block::skip` match the byte walk at every offset.
#[test]
fn block_skip_zero_esc_fast_paths_match_walk() {
    for suffix in [b"".as_slice(), b"\xc3\xa9tail", b"\xff", b"\x1b[0m", b"\x1b[?25h"] {
        for prefix_len in 0..=140 {
            let mut data = vec![b'a'; prefix_len];
            data.extend_from_slice(suffix);
            data.extend_from_slice(b"trailing ascii bytes");
            for from in [0, 1, prefix_len.saturating_sub(1), prefix_len] {
                assert_eq!(
                    neutral_run_end(&data, from, true),
                    walk(&data, from),
                    "prefix_len={prefix_len} suffix={suffix:?} from={from}"
                );
            }
        }
    }
}
