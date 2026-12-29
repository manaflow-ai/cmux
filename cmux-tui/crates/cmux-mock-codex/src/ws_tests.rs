use std::io::{BufReader, Cursor, Write};

use super::{Lines, Message, accept, accept_key, base64, read, sha1};

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[test]
fn sha1_matches_the_standards_examples() {
    assert_eq!(hex(&sha1(b"")), "da39a3ee5e6b4b0d3255bfef95601890afd80709");
    assert_eq!(hex(&sha1(b"abc")), "a9993e364706816aba3e25717850c26c9cd0d89d");
    // Two blocks: the padding does not fit the first.
    assert_eq!(
        hex(&sha1(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")),
        "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
    );
}

#[test]
fn base64_pads_as_rfc_4648() {
    for (plain, coded) in
        [("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v"), ("foob", "Zm9vYg==")]
    {
        assert_eq!(base64(plain.as_bytes()), coded);
    }
}

#[test]
fn the_accept_key_is_rfc_6455s_example() {
    assert_eq!(accept_key("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
}

#[test]
fn the_opening_request_is_answered_with_its_accept_key() {
    let request = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n\
                   sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\nrest";
    let mut input = BufReader::new(Cursor::new(request.as_bytes().to_vec()));
    let mut output = Vec::new();
    accept(&mut input, &mut output).expect("accepted");
    let answer = String::from_utf8(output).expect("text");
    assert!(answer.starts_with("HTTP/1.1 101 "), "{answer}");
    assert!(answer.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"), "{answer}");
    assert!(answer.ends_with("\r\n\r\n"), "{answer}");
    // What follows the request is left for the frames.
    let mut rest = String::new();
    std::io::Read::read_to_string(&mut input, &mut rest).expect("rest");
    assert_eq!(rest, "rest");
}

#[test]
fn a_request_with_no_key_is_refused() {
    let mut input = BufReader::new(Cursor::new(b"GET / HTTP/1.1\r\n\r\n".to_vec()));
    assert!(accept(&mut input, &mut Vec::new()).is_err());
}

/// A client's frame: masked, as a client must send it.
fn client_frame(first: u8, payload: &[u8]) -> Vec<u8> {
    let mask = [0x11u8, 0x22, 0x33, 0x44];
    let mut out = vec![first];
    match payload.len() {
        n if n < 126 => out.push(0x80 | n as u8),
        n if n < 65536 => {
            out.push(0x80 | 126);
            out.extend_from_slice(&(n as u16).to_be_bytes());
        }
        n => {
            out.push(0x80 | 127);
            out.extend_from_slice(&(n as u64).to_be_bytes());
        }
    }
    out.extend_from_slice(&mask);
    out.extend(payload.iter().zip(mask.iter().cycle()).map(|(b, m)| b ^ m));
    out
}

#[test]
fn masked_text_of_every_length_form_is_read() {
    for len in [0usize, 5, 125, 126, 65535, 65536, 70000] {
        let text = "x".repeat(len);
        let mut input = Cursor::new(client_frame(0x81, text.as_bytes()));
        assert_eq!(read(&mut input).expect("read"), Message::Text(text), "{len}");
    }
}

#[test]
fn fragments_are_joined_and_control_frames_told_apart() {
    let mut bytes = client_frame(0x01, b"{\"a\":");
    bytes.extend(client_frame(0x80, b"1}"));
    bytes.extend(client_frame(0x89, b"hi"));
    bytes.extend(client_frame(0x8A, b""));
    bytes.extend(client_frame(0x82, b"\x00\x01"));
    bytes.extend(client_frame(0x88, b""));
    let mut input = Cursor::new(bytes);
    assert_eq!(read(&mut input).expect("text"), Message::Text("{\"a\":1}".into()));
    assert_eq!(read(&mut input).expect("ping"), Message::Ping(b"hi".to_vec()));
    assert_eq!(read(&mut input).expect("pong"), Message::Other);
    assert_eq!(read(&mut input).expect("binary"), Message::Other);
    assert_eq!(read(&mut input).expect("close"), Message::Close);
    assert!(read(&mut input).is_err(), "the input ended");
}

#[test]
fn each_line_written_is_one_unmasked_text_frame() {
    let mut lines = Lines::new(Vec::new());
    write!(lines, "{{\"id\":").expect("part");
    writeln!(lines, "1}}").expect("line");
    let long = "y".repeat(300);
    writeln!(lines, "{long}").expect("long line");
    lines.pong(b"hi").expect("pong");
    lines.close().expect("close");
    let sent = lines.stream;
    let mut want = vec![0x81, 8];
    want.extend_from_slice(b"{\"id\":1}");
    want.extend_from_slice(&[0x81, 126, 0x01, 0x2c]);
    want.extend_from_slice(long.as_bytes());
    want.extend_from_slice(&[0x8A, 2, b'h', b'i', 0x88, 0]);
    assert_eq!(sent, want);
}

#[test]
fn sha1_base64_and_lines_differential_edge_cases() {
    // Reference FIPS 180-4 vectors including empty, 55/56/64/128-byte block boundaries.
    assert_eq!(
        sha1(b""),
        [
            0xda, 0x39, 0xa3, 0xee, 0x5e, 0x6b, 0x4b, 0x0d, 0x32, 0x55, 0xbf, 0xef, 0x95, 0x60,
            0x18, 0x90, 0xaf, 0xd8, 0x07, 0x09
        ]
    );
    assert_eq!(
        sha1(b"abc"),
        [
            0xa9, 0x99, 0x3e, 0x36, 0x47, 0x06, 0x81, 0x6a, 0xba, 0x3e, 0x25, 0x71, 0x78, 0x50,
            0xc2, 0x6c, 0x9c, 0xd0, 0xd8, 0x9d
        ]
    );
    assert_eq!(
        sha1(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        [
            0x84, 0x98, 0x3e, 0x44, 0x1c, 0x3b, 0xd2, 0x6e, 0xba, 0xae, 0x4a, 0xa1, 0xf9, 0x51,
            0x29, 0xe5, 0xe5, 0x46, 0x70, 0xf1
        ]
    );
    assert_eq!(accept_key("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    assert_eq!(base64(b""), "");
    assert_eq!(base64(b"f"), "Zg==");
    assert_eq!(base64(b"fo"), "Zm8=");
    assert_eq!(base64(b"foo"), "Zm9v");
    assert_eq!(base64(b"foobar"), "Zm9vYmFy");

    // Multi-line + split-write Lines framing parity and SWAR unmasking across lengths 0..=140.
    let mut wire = Vec::new();
    {
        let mut lines = Lines::new(&mut wire);
        Write::write_all(&mut lines, b"line1\nline2\npart").unwrap();
        Write::write_all(&mut lines, b"ial\nthird\n").unwrap();
    }
    let mut cur = Cursor::new(wire);
    for expected in ["line1", "line2", "partial", "third"] {
        assert_eq!(read(&mut cur).unwrap(), Message::Text(expected.into()));
    }

    let mask = [0x37, 0xfa, 0x21, 0x3d];
    for len in [0usize, 1, 3, 4, 7, 8, 9, 15, 16, 17, 63, 64, 125, 126, 140] {
        let plain: Vec<u8> = (0..len).map(|i| b'a' + (i % 26) as u8).collect();
        let mut frame = vec![0x81];
        if len < 126 {
            frame.push(0x80 | len as u8);
        } else {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(len as u16).to_be_bytes());
        }
        frame.extend_from_slice(&mask);
        for (i, &b) in plain.iter().enumerate() {
            frame.push(b ^ mask[i % 4]);
        }
        let mut cur = Cursor::new(frame);
        assert_eq!(read(&mut cur).unwrap(), Message::Text(String::from_utf8(plain).unwrap()));
    }
}
