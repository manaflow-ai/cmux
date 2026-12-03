use super::*;

const TX: TransactionId = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];

#[test]
fn rfc5769_ipv4_response_vector() {
    // RFC 5769 section 2.2, attributes other than XOR-MAPPED-ADDRESS
    // replaced by nothing: 192.0.2.1:32853.
    let tx = [0xb7, 0xe7, 0xa7, 0x01, 0xbc, 0x34, 0xd6, 0x86, 0xfa, 0x87, 0xdf, 0xae];
    let mut bytes = vec![0x01, 0x01, 0x00, 0x0c, 0x21, 0x12, 0xa4, 0x42];
    bytes.extend_from_slice(&tx);
    bytes.extend_from_slice(&[
        0x00, 0x20, 0x00, 0x08, 0x00, 0x01, 0xa1, 0x47, 0xe1, 0x12, 0xa6, 0x43,
    ]);
    let addr = parse_binding_success(&bytes, &tx).expect("vector parses");
    assert_eq!(addr, "192.0.2.1:32853".parse().expect("address"));
}

#[test]
fn foreign_transactions_are_refused() {
    let response = binding_success(TX, "203.0.113.9:1".parse().expect("address"));
    assert_eq!(parse_binding_success(&response, &[0; 12]), Err(StunError::WrongTransaction));
    assert_eq!(parse_binding_success(&binding_request(TX), &TX), Err(StunError::NotBindingSuccess));
}

#[test]
fn binding_requests_name_their_transaction() {
    assert_eq!(parse_binding_request(&binding_request(TX)), Some(TX));
    // A client's own attributes (here an 8-byte SOFTWARE) are ignored.
    let mut with_software = binding_request(TX);
    with_software[2..4].copy_from_slice(&12u16.to_be_bytes());
    with_software.extend_from_slice(&[0x80, 0x22, 0x00, 0x08]);
    with_software.extend_from_slice(b"cmux-tst");
    assert_eq!(parse_binding_request(&with_software), Some(TX));
}

#[test]
fn only_binding_requests_are_answered() {
    let response = binding_success(TX, "203.0.113.9:1".parse().expect("address"));
    assert_eq!(parse_binding_request(&response), None);
    assert_eq!(parse_binding_request(&[0xC1, 1, 0, 0]), None);
    assert_eq!(parse_binding_request(&[4, 0, 0, 0, 0, 0, 0, 0]), None);
    // A request whose declared body does not match its length is not STUN.
    let mut short = binding_request(TX);
    short[3] = 4;
    assert_eq!(parse_binding_request(&short), None);
}
