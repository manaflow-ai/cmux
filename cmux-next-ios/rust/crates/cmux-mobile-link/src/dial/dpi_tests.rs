use super::*;

fn wireguard(kind: u8, len: usize) -> Vec<u8> {
    let mut message = vec![0u8; len];
    message[0] = kind;
    message
}

#[test]
fn wireguard_is_seen_bare_and_inside_turn_but_stun_is_not() {
    let init = wireguard(1, 148);
    assert!(carries_wireguard(&init));
    assert!(carries_wireguard(&wireguard(4, 32)));
    assert!(!carries_wireguard(&wireguard(5, 148)));
    assert!(!carries_wireguard(&wireguard(4, 31)));
    // ChannelData 0x4001 around a handshake initiation.
    let mut channel = vec![0x40, 0x01, 0x00, 148];
    channel.extend_from_slice(&init);
    assert!(carries_wireguard(&channel));
    // A Send indication (0x0016) with XOR-PEER-ADDRESS, then DATA.
    let mut body = vec![0x00, 0x12, 0x00, 0x08, 0, 1, 0, 0, 1, 2, 3, 4];
    body.extend_from_slice(&[0x00, 0x13, 0x00, 148]);
    body.extend_from_slice(&init);
    let mut send = vec![0x00, 0x16];
    send.extend_from_slice(&(body.len() as u16).to_be_bytes());
    send.extend_from_slice(&[0x21, 0x12, 0xA4, 0x42]);
    send.extend_from_slice(&[7; 12]);
    send.extend_from_slice(&body);
    assert!(carries_wireguard(&send));
    // STUN Binding request and success, TURN Allocate success: not WireGuard.
    let binding = cmux_transport::stun::binding_request([9; 12]);
    assert!(!carries_wireguard(&binding));
    let success = cmux_transport::stun::binding_success([9; 12], "198.51.100.7:4000".parse().unwrap());
    assert!(!carries_wireguard(&success));
    let mut allocate = vec![0x01, 0x03, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42];
    allocate.extend_from_slice(&[1; 12]);
    assert!(!carries_wireguard(&allocate));
    // ChannelData around something else (not this tunnel's).
    assert!(!carries_wireguard(&[0x40, 0x01, 0x00, 0x04, 9, 9, 9, 9]));
}
