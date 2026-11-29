use super::*;
use cmux_mobile_link::zstd_stream::{HEADER_BYTES, StreamEncoder, header};

#[test]
fn decodes_a_stream_and_refuses_a_wrong_length() {
    let mut encoder = StreamEncoder::new();
    let decoder = ZstdStreamDecoder::new();
    for i in 0..50 {
        let text = format!(r#"{{"jsonrpc":"2.0","method":"session/update","params":{{"n":{i}}}}}"#);
        let envelope = encoder.envelope(text.as_bytes()).unwrap();
        let (text_len, _) = header(&envelope).unwrap();
        let out = decoder.decode(envelope[HEADER_BYTES..].to_vec(), text_len as u32).unwrap();
        assert_eq!(out, text.as_bytes());
    }
    let envelope = encoder.envelope(b"{\"a\":1}").unwrap();
    assert!(decoder.decode(envelope[HEADER_BYTES..].to_vec(), 6).is_err());
    // The context is lost: the right length fails now too.
    assert!(decoder.decode(envelope[HEADER_BYTES..].to_vec(), 7).is_err());
    assert!(ZstdStreamDecoder::new().decode(vec![1, 2, 3, 4, 5], 10).is_err());
    assert!(ZstdStreamDecoder::new().decode(Vec::new(), u32::MAX).is_err());
}
