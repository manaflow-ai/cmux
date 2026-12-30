use super::super::{Callbacks, Terminal};

/// Pieces every pre-parse step reacts to, plus the neutral bytes the
/// fused scan skips: SGR and other inert CSIs, modes, OSC 133 marks,
/// color and palette OSCs, empty and real Kitty APCs, 8-bit C1 forms,
/// complete, split and invalid UTF-8, line ends and lone controls.
const PIECES: &[&[u8]] = &[
    b"cargo build",
    b" ",
    b"ok",
    b"\r\n",
    b"\n",
    b"\x0b",
    b"\x0c",
    b"\t",
    b"\x07",
    b"\x1b[31m",
    b"\x1b[38;5;200m",
    b"\x1b[0m",
    b"\x1b[2J",
    b"\x1b[H",
    b"\x1b[3;4H",
    b"\x1b[?1000h",
    b"\x1b[?1000l",
    b"\x1b[?1006h",
    b"\x1b[?1006l",
    b"\x1b[?2004h",
    b"\x1b[s",
    b"\x1b[u",
    b"\x1b[2 q",
    b"\x1b[c",
    b"\x1b[>4;1m",
    b"\x1b[?1049h",
    b"\x1b[?1049l",
    b"\x1b]133;A\x07",
    b"\x1b]133;B\x1b\\",
    b"\x1b]133;C\x07",
    b"\x1b]133;D;0\x07",
    b"\x1b]133;P;k=i\x07",
    b"\x1b]0;title\x07",
    b"\x1b]10;#ff0000\x07",
    b"\x1b]11;rgb:00/00/ff\x1b\\",
    b"\x1b]4;1;rgb:00/ff/00\x1b\\",
    b"\x1b]104\x07",
    b"\x1b]110\x07",
    b"\x1b]112\x07",
    b"\x1b]12;#00ff00\x07",
    b"\x1b]7;file://h/tmp\x07",
    b"\x1b_G\x1b\\",
    b"\x1b_Ga=q,i=1;AAAA\x1b\\",
    b"\x9fG\x9c",
    b"\x9d0;x\x9c",
    b"\x90q\x9c",
    b"\x9b",
    b"\x1bP+q544e\x1b\\",
    "é".as_bytes(),
    "日本語".as_bytes(),
    "🙂".as_bytes(),
    b"\xe6",
    b"\x80",
    b"\xed\xa0\x80",
    b"\xc0\xaf",
    b"\xf4\x90\x80\x80",
    b"\x1b",
    b"\x18",
    b"\x1a",
    b"\x1b[",
    b"\x1b]",
];

fn stream(seed: u64, pieces: usize) -> Vec<u8> {
    let mut state = seed;
    let mut out = Vec::new();
    for _ in 0..pieces {
        state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let index = usize::try_from(state >> 33).unwrap_or(0) % PIECES.len();
        out.extend_from_slice(PIECES[index]);
    }
    out
}

fn state(term: &Terminal) -> impl PartialEq + std::fmt::Debug {
    (
        term.vt_stream_is_ground(),
        term.vt_replay_resumes_stream(),
        term.mouse_mode_bits,
        term.color_overrides(),
        term.c1_normalizer.utf8_remaining,
    )
}

/// The fused pre-parse scan accepts the same bytes, leaves the same
/// tracker state and builds the same replay as the byte-at-a-time
/// reference, for streams cut into frames at every kind of boundary.
#[test]
fn the_fused_pre_parse_scan_matches_the_byte_at_a_time_reference() {
    for seed in 0..300u64 {
        let bytes = stream(seed, 400);
        let mut fast = Terminal::new(30, 6, 4096, Callbacks::default()).unwrap();
        let mut reference = Terminal::new(30, 6, 4096, Callbacks::default()).unwrap();
        let mut cut_state = seed ^ 0x9e37_79b9;
        let mut at = 0;
        while at < bytes.len() {
            cut_state =
                cut_state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            let len = 1 + usize::try_from(cut_state >> 33).unwrap_or(0) % 97;
            let frame = &bytes[at..(at + len).min(bytes.len())];
            let accepted = fast.vt_write_with_normalized(frame).into_owned();
            let expected = reference.vt_write_with_normalized_reference(frame).into_owned();
            assert_eq!(accepted, expected, "seed {seed} at {at}");
            assert_eq!(state(&fast), state(&reference), "seed {seed} at {at}");
            at += frame.len();
        }
        assert_eq!(fast.vt_replay_bytes().ok(), reference.vt_replay_bytes().ok(), "seed {seed}");
    }
}

/// `cat` output: long plain lines, SGR-colored words and runs of non-ASCII
/// text, with now and then a sequence the trackers act on. Cut into frames
/// from 1 byte to 4 KiB, a cut lands inside a code point, a CSI and an OSC,
/// and between two 16-byte scan blocks; every frame must give the same
/// bytes and state as the byte-at-a-time reference.
#[test]
fn plain_and_colored_frames_match_the_reference_at_every_cut() {
    const WORDS: &[&[u8]] = &[
        b"cargo",
        b"warning:",
        b"src/main.rs:42:7",
        "日本語".as_bytes(),
        "│─┼".as_bytes(),
        "é→✓".as_bytes(),
        "🙂".as_bytes(),
        b"0123456789abcdef0123456789abcdef",
    ];
    const RARE: &[&[u8]] =
        &[b"\x1b]133;A\x07", b"\x1b[?25l", b"\x1b[?25h", b"\x1b]0;t\x07", b"\x1b_G\x1b\\", b"\x9c"];
    let mut seed: u64 = 3;
    let mut next = move |n: usize| {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        usize::try_from(seed >> 33).unwrap_or(0) % n
    };
    let mut bytes = Vec::new();
    for line in 0..300 {
        for word in 0..1 + next(30) {
            if word > 0 {
                bytes.push(b' ');
            }
            let text = WORDS[next(WORDS.len())];
            if line % 4 == 0 {
                bytes.extend_from_slice(format!("\x1b[38;5;{}m", next(256)).as_bytes());
                bytes.extend_from_slice(text);
                bytes.extend_from_slice(b"\x1b[0m");
            } else {
                bytes.extend_from_slice(text);
            }
        }
        if line % 97 == 13 {
            bytes.extend_from_slice(RARE[next(RARE.len())]);
        }
        bytes.extend_from_slice(b"\r\n");
    }
    for frame_len in [1, 2, 3, 7, 15, 16, 17, 31, 33, 64, 255, 1024, 4096] {
        let mut fast = Terminal::new(80, 24, 1 << 20, Callbacks::default()).unwrap();
        let mut reference = Terminal::new(80, 24, 1 << 20, Callbacks::default()).unwrap();
        for (index, frame) in bytes.chunks(frame_len).enumerate() {
            let accepted = fast.vt_write_with_normalized(frame).into_owned();
            let expected = reference.vt_write_with_normalized_reference(frame).into_owned();
            assert_eq!(accepted, expected, "frames of {frame_len}, frame {index}");
            assert_eq!(state(&fast), state(&reference), "frames of {frame_len}, frame {index}");
        }
        assert_eq!(fast.vt_replay_bytes().ok(), reference.vt_replay_bytes().ok(), "{frame_len}");
    }
}

/// `step_if_unchanged` agrees with the normalizer on every byte from every
/// code point state: it steps exactly the bytes the normalizer copies, to
/// the same state, and refuses the ones it replaces.
#[test]
fn the_unchanged_step_matches_the_normalizer_on_every_byte() {
    use super::super::vt_boundary::C1Normalizer;
    for remaining in 0..=3u8 {
        for byte in 0..=u8::MAX {
            let mut stepped = C1Normalizer { utf8_remaining: remaining };
            let mut normalized = C1Normalizer { utf8_remaining: remaining };
            let unchanged = normalized.normalize_reference(&[byte]).as_ref() == [byte];
            assert_eq!(stepped.step_if_unchanged(byte), unchanged, "{remaining} {byte:#04x}");
            if unchanged {
                assert_eq!(
                    stepped.utf8_remaining, normalized.utf8_remaining,
                    "{remaining} {byte:#04x}"
                );
            } else {
                assert_eq!(stepped.utf8_remaining, remaining, "{remaining} {byte:#04x}");
            }
        }
    }
}

/// Frames cut inside an SGR's parameters or a code point resume the
/// neutral scan after finishing the cut sequence, and still match the
/// reference byte for byte.
#[test]
fn frames_that_start_inside_a_cut_sequence_match_the_reference() {
    let mut bytes = Vec::new();
    for line in 0..200 {
        bytes.extend_from_slice(format!("\x1b[38;5;{}mword{line} ", line % 256).as_bytes());
        bytes.extend_from_slice("日本→🙂".as_bytes());
        bytes.extend_from_slice(b"\x1b[0m\r\n");
    }
    for frame_len in [3, 5, 7, 11, 13, 64, 65, 127] {
        let mut fast = Terminal::new(30, 6, 4096, Callbacks::default()).unwrap();
        let mut reference = Terminal::new(30, 6, 4096, Callbacks::default()).unwrap();
        for (index, frame) in bytes.chunks(frame_len).enumerate() {
            let accepted = fast.vt_write_with_normalized(frame).into_owned();
            let expected = reference.vt_write_with_normalized_reference(frame).into_owned();
            assert_eq!(accepted, expected, "len {frame_len} frame {index}");
            assert_eq!(state(&fast), state(&reference), "len {frame_len} frame {index}");
        }
        assert_eq!(
            fast.vt_replay_bytes().ok(),
            reference.vt_replay_bytes().ok(),
            "len {frame_len}"
        );
    }
}

/// Kitty graphics the way doom-kitty draws them (cmux#83876, the
/// throughput bench's `--payload kitty`): each frame homes the cursor and
/// uploads one image as `a=T` in 4096-byte base64 chunks with `m=1` until
/// the last. `frames` whole frames of `width` x `height` RGB pixels.
fn kitty_frames(frames: usize, width: usize, height: usize) -> Vec<u8> {
    use base64::Engine as _;
    let mut out = Vec::new();
    for k in 0..frames {
        let pixels: Vec<u8> =
            (0..width * height * 3).map(|i| ((i * 7 + k * 32) & 255) as u8).collect();
        let b64 = base64::engine::general_purpose::STANDARD.encode(pixels);
        let parts: Vec<&[u8]> = b64.as_bytes().chunks(4096).collect();
        out.extend_from_slice(b"\x1b[H");
        for (n, part) in parts.iter().enumerate() {
            let more = if n + 1 < parts.len() { 1 } else { 0 };
            out.extend_from_slice(b"\x1b_G");
            if n == 0 {
                out.extend_from_slice(
                    format!("a=T,f=24,s={width},v={height},i=1,p=1,q=2,C=1,m={more}").as_bytes(),
                );
            } else {
                out.extend_from_slice(format!("m={more}").as_bytes());
            }
            out.push(b';');
            out.extend_from_slice(part);
            out.extend_from_slice(b"\x1b\\");
        }
    }
    out
}

/// Feeds `bytes` to a fast and a reference terminal cut into the frames
/// `cuts` gives, and requires the same accepted bytes and tracker state
/// after every frame and the same replay (Kitty prefix and pending bytes
/// included) every `replay_every` frames and at the end.
fn assert_matches_reference(
    bytes: &[u8],
    inflight_limit: Option<u64>,
    replay_every: usize,
    mut cuts: impl FnMut() -> usize,
    label: &str,
) {
    let mut fast = Terminal::new(40, 10, 4096, Callbacks::default()).unwrap();
    let mut reference = Terminal::new(40, 10, 4096, Callbacks::default()).unwrap();
    if let Some(limit) = inflight_limit {
        fast.set_kitty_inflight_storage_limit(limit);
        reference.set_kitty_inflight_storage_limit(limit);
    }
    let mut at = 0;
    let mut index = 0;
    while at < bytes.len() {
        let frame = &bytes[at..(at + cuts().max(1)).min(bytes.len())];
        let accepted = fast.vt_write_with_normalized(frame).into_owned();
        let expected = reference.vt_write_with_normalized_reference(frame).into_owned();
        assert_eq!(accepted, expected, "{label}: frame {index} at {at}");
        assert_eq!(state(&fast), state(&reference), "{label}: frame {index} at {at}");
        assert_eq!(
            fast.kitty_upload_in_progress(),
            reference.kitty_upload_in_progress(),
            "{label}: frame {index} at {at}"
        );
        if index % replay_every == 0 {
            assert_eq!(
                fast.vt_replay_bytes().ok(),
                reference.vt_replay_bytes().ok(),
                "{label}: frame {index} at {at}"
            );
        }
        at += frame.len();
        index += 1;
    }
    assert_eq!(fast.vt_replay_bytes().ok(), reference.vt_replay_bytes().ok(), "{label}: end");
}

/// Kitty uploads take the printable-run path through their base64 bodies
/// and still match the byte-at-a-time reference byte for byte: frames cut
/// at fixed sizes on both sides of the 4096-byte chunk, so cuts land inside
/// a chunk's keys, its base64, its ST and between two chunks of one upload,
/// and the upload's retained prefix is compared through the replay.
#[test]
fn kitty_uploads_match_the_reference_at_every_cut() {
    let bytes = kitty_frames(3, 64, 40);
    for frame_len in [1, 2, 3, 5, 31, 32, 33, 1000, 4095, 4096, 4097, 4103, 8192, 65536] {
        let replay_every = if frame_len < 64 { 509 } else { 1 };
        assert_matches_reference(&bytes, None, replay_every, || frame_len, &format!("{frame_len}"));
    }
}

/// Uploads mixed with text, SGR, OSCs, DCS, non-Kitty APCs and the pieces
/// that end or abort a control string inside a body (CAN, SUB, a lone ESC,
/// 8-bit ST, BEL, UTF-8), cut at random lengths: the printable-run path
/// stops exactly where the per-byte steps would act.
#[test]
fn control_string_bodies_mixed_with_other_output_match_the_reference() {
    let upload = kitty_frames(1, 24, 20);
    let pieces: &[&[u8]] = &[
        &upload,
        b"\x1b_Ga=t,i=7,m=1;QUJD",
        b"REVG",
        b"\x1b\\",
        b"\x1b_Gm=0;R0hJ\x1b\\",
        b"\x9fGa=T,i=3;QUJD\x9c",
        b"\x1b_Xnot kitty at all\x1b\\",
        b"\x1bPq#0;2;0;0;0#0~~@@\x1b\\",
        b"\x1b]0;a title with spaces\x07",
        b"\x1b]11;rgb:00/00/ff\x1b\\",
        b"\x1b]133;A\x07",
        b"\x1b[?1000h",
        b"\x1b[31mred\x1b[0m",
        b"plain text ",
        "日本語".as_bytes(),
        b"\x18",
        b"\x1a",
        b"\x1b",
        b"\x07",
        b"\x9c",
        b"\x7f",
        b"\r\n",
    ];
    for seed in 0..120u64 {
        let mut state_seed = seed;
        let mut next = move |n: usize| {
            state_seed =
                state_seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            usize::try_from(state_seed >> 33).unwrap_or(0) % n
        };
        let mut bytes = Vec::new();
        for _ in 0..40 {
            bytes.extend_from_slice(pieces[next(pieces.len())]);
        }
        let mut cut_seed = seed ^ 0x5bd1_e995;
        let cuts = move || {
            cut_seed = cut_seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            1 + usize::try_from(cut_seed >> 33).unwrap_or(0) % 5000
        };
        assert_matches_reference(&bytes, None, 1, cuts, &format!("seed {seed}"));
    }
}

/// An upload larger than the in-flight limit overflows at the same byte on
/// both paths, inside a chunk and across the retained prefix, and both
/// report the same unreplayable state.
#[test]
fn kitty_uploads_past_the_inflight_limit_overflow_like_the_reference() {
    let bytes = kitty_frames(2, 64, 40);
    for limit in [0, 2, 3, 100, 4096, 4100, 9000, 12_000] {
        for frame_len in [7, 4096, 4097, 100_000] {
            assert_matches_reference(
                &bytes,
                Some(limit),
                1,
                || frame_len,
                &format!("limit {limit} frames of {frame_len}"),
            );
        }
    }
}

/// Throughput of Doom-sized Kitty frames (320x200, about 256 KB each)
/// through the pre-parse steps alone, the whole write and the
/// byte-at-a-time reference. Run on a quiet host:
/// `cargo test --release -p ghostty-vt kitty_frame_throughput -- --ignored --nocapture`.
#[test]
#[ignore = "a measurement, not a check"]
fn kitty_frame_throughput() {
    let frame = kitty_frames(1, 320, 200);
    let rounds = 400;
    let mb = (frame.len() * rounds) as f64 / 1e6;
    let mut prepare = Terminal::new(80, 24, 1 << 20, Callbacks::default()).unwrap();
    let started = std::time::Instant::now();
    for _ in 0..rounds {
        std::hint::black_box(prepare.prepare_write(&frame));
    }
    let prepare_s = started.elapsed().as_secs_f64();
    let mut full = Terminal::new(80, 24, 1 << 20, Callbacks::default()).unwrap();
    let started = std::time::Instant::now();
    for _ in 0..rounds {
        std::hint::black_box(full.vt_write_with_normalized(&frame));
    }
    let full_s = started.elapsed().as_secs_f64();
    let mut reference = Terminal::new(80, 24, 1 << 20, Callbacks::default()).unwrap();
    let started = std::time::Instant::now();
    for _ in 0..rounds {
        std::hint::black_box(reference.vt_write_with_normalized_reference(&frame));
    }
    let reference_s = started.elapsed().as_secs_f64();
    println!(
        "KITTY-FRAME-THROUGHPUT frame_bytes={} rounds={rounds} prepare_mb_s={:.0} prepare_fps={:.0} \
         write_mb_s={:.0} write_fps={:.0} reference_write_mb_s={:.0} reference_write_fps={:.0}",
        frame.len(),
        mb / prepare_s,
        rounds as f64 / prepare_s,
        mb / full_s,
        rounds as f64 / full_s,
        mb / reference_s,
        rounds as f64 / reference_s,
    );
}

#[test]
fn empty_kitty_probe_filter_bulk_strip_matches_reference() {
    use crate::terminal::EmptyKittyProbeFilter;
    use std::borrow::Cow;
    let cases: &[&[u8]] = &[
        b"",
        b"plain ascii without probes",
        b"\x1b_G\x1b\\",
        b"\x1b_G\x1b\\\x1b_G\x1b\\",
        b"lead\x1b_G\x1b\\mid\x1b_G\x1b\\tail",
        b"\x1b_G\x1b\x1b_G\x1b\\after\x1b_Ga=t;AAAA\x1b\\",
    ];
    for &case in cases {
        let mut fast = EmptyKittyProbeFilter;
        let mut reference = EmptyKittyProbeFilter;
        let fast_out = fast.write(Cow::Borrowed(case));
        let ref_out = reference.write_reference(Cow::Borrowed(case));
        assert_eq!(fast_out.as_ref(), ref_out.as_ref(), "case={case:?}");
    }
    let mut big = Vec::new();
    for i in 0..64 {
        big.extend_from_slice(b"hello world \x1b[38;5;196mcolored\x1b[0m ");
        if i % 5 == 0 {
            big.extend_from_slice(b"\x1b_G\x1b\\");
        }
    }
    let mut fast = EmptyKittyProbeFilter;
    let mut reference = EmptyKittyProbeFilter;
    assert_eq!(
        fast.write(Cow::Borrowed(&big)).as_ref(),
        reference.write_reference(Cow::Borrowed(&big)).as_ref()
    );
}

#[test]
fn kitty_inflight_replay_max_bytes_matches_u64_formula() {
    assert_eq!(
        crate::kitty::KITTY_INFLIGHT_REPLAY_MAX_BYTES as u64,
        crate::kitty::kitty_inflight_replay_limit_for_image_bytes(
            crate::kitty::MAX_KITTY_IMAGE_BYTES as u64
        )
    );
}
