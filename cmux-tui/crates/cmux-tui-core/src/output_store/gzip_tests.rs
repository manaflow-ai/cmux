use std::io::{Read, Write};

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;

use super::member;

fn decode(member: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    GzDecoder::new(member).read_to_end(&mut out).expect("a gzip member");
    out
}

fn inputs() -> Vec<Vec<u8>> {
    let frame =
        "\x1b[?2026h\x1b[5A\r\x1b[J\u{280b} Thinking\u{2026} (3s \u{b7} 120 tokens)\r\n\x1b[?2026l";
    let mut noise = Vec::with_capacity(300_000);
    let mut x = 0x2545_f491_u32;
    for _ in 0..300_000 {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        noise.push(x as u8);
    }
    vec![Vec::new(), b"x".to_vec(), frame.repeat(40).into_bytes(), noise, vec![b'y'; 2 << 20]]
}

#[test]
fn members_decode_to_their_input_on_one_reused_state() {
    // Twice over: the second round runs on the state the first left.
    for _ in 0..2 {
        for input in inputs() {
            assert_eq!(decode(&member(&input).unwrap()), input, "{} bytes", input.len());
        }
    }
}

#[test]
fn a_member_has_gz_encoders_header_and_trailer() {
    for input in inputs() {
        let ours = member(&input).unwrap();
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(&input).unwrap();
        let theirs = encoder.finish().unwrap();
        assert_eq!(ours[..10], theirs[..10], "header, {} bytes", input.len());
        assert_eq!(
            ours[ours.len() - 8..],
            theirs[theirs.len() - 8..],
            "trailer, {} bytes",
            input.len()
        );
    }
}
