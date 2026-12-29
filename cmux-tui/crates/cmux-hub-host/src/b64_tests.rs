use super::*;

#[test]
fn round_trips_and_reads_url_safe() {
    for case in [&b""[..], b"f", b"fo", b"foo", b"foob", b"fooba", b"foobar"] {
        assert_eq!(decode(&encode(case)).as_deref(), Some(case));
    }
    assert_eq!(encode(b"foobar"), "Zm9vYmFy");
    assert_eq!(encode(b"fo"), "Zm8=");
    assert_eq!(decode("-_8").unwrap(), decode("+/8=").unwrap());
    assert!(decode("a b").is_none());
}

#[test]
fn lut_codec_round_trips_all_lengths_and_rejects_invalid_bytes() {
    for len in 0..=64 {
        let input: Vec<u8> = (0..len).map(|i| (i * 37 + 11) as u8).collect();
        let encoded = encode(&input);
        assert_eq!(decode(&encoded).as_deref(), Some(input.as_slice()));
        let unpadded = encoded.trim_end_matches('=');
        assert_eq!(decode(unpadded).as_deref(), Some(input.as_slice()));
        let url_safe = unpadded.replace('+', "-").replace('/', "_");
        assert_eq!(decode(&url_safe).as_deref(), Some(input.as_slice()));
    }
    assert!(decode("abc!").is_none());
    assert!(decode("!!!!").is_none());
}
