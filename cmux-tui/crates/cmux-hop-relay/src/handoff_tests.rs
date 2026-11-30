use super::*;

#[test]
fn allocation_state_round_trips() {
    let mut phone_leg = LegResume { next_seq: u32::MAX, highest: Some(12), ..Default::default() };
    phone_leg.srtt = Some(31.5);
    phone_leg.clock_ms = 9;
    let state = AllocationState {
        session: b"s-1".to_vec(),
        generation: 7,
        phone: "10.0.0.1:4000".parse().unwrap(),
        mac: Some("10.0.0.2:51820".parse().unwrap()),
        relayed: "203.0.113.9:40001".parse().unwrap(),
        phone_leg,
        mac_leg: Some(LegResume { next_seq: 3, ..Default::default() }),
    };
    assert_eq!(AllocationState::from_json(&state.to_json()).unwrap(), state);
    let plain = AllocationState { mac: None, mac_leg: None, ..state };
    assert_eq!(AllocationState::from_json(&plain.to_json()).unwrap(), plain);
}

#[test]
fn a_frame_carries_its_descriptor() {
    let (a, b) = UnixStream::pair().unwrap();
    let udp = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let want = udp.local_addr().unwrap();
    send_frame(&a, &header(2), &udp).unwrap();
    let (body, fd) = receive_frame(&b).unwrap();
    assert_eq!(read_header(&body).unwrap(), 2);
    assert_eq!(std::net::UdpSocket::from(fd).local_addr().unwrap(), want);
}
