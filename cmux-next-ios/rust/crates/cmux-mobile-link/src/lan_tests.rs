use super::*;

/// The tunnel gives only its link ports the 10 minute TCP timeout a
/// parked phone needs; a phone port left out of that list ends every
/// link a minute after iOS suspends the app.
#[test]
fn the_phone_link_ports_get_the_tunnels_link_timeout() {
    for port in [LAN_LINK_PORT, LAN_LANE_PORT] {
        assert!(cmux_wg::LINK_PORTS.contains(&port), "port {port} is missing from cmux_wg::LINK_PORTS");
    }
}

#[test]
fn identity_round_trips_through_its_file() {
    let dir = std::env::temp_dir().join(format!("cmux-lan-{}", uuid::Uuid::new_v4()));
    let path = dir.join("lan.key");
    let first = LanIdentity::load_or_create(&path).unwrap();
    let again = LanIdentity::load_or_create(&path).unwrap();
    assert_eq!(first.public(), again.public());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn the_address_that_last_worked_on_this_network_goes_first() {
    let mut mac = LanMac {
        mac_key: LanIdentity::generate().public_b64(),
        port: 7421,
        phone_overlay: Ipv4Addr::new(10, 78, 0, 2),
        addresses: vec!["192.168.1.20".into(), "10.0.0.5".into()],
        last_ok: HashMap::new(),
        tailnet: Vec::new(),
    };
    assert_eq!(
        mac.candidates(Some("10.0.0.0/24")),
        vec![
            "192.168.1.20:7421".parse::<SocketAddr>().unwrap(),
            "10.0.0.5:7421".parse::<SocketAddr>().unwrap()
        ]
    );
    mac.last_ok.insert("10.0.0.0/24".into(), "10.0.0.5:7421".into());
    assert_eq!(
        mac.candidates(Some("10.0.0.0/24")),
        vec![
            "10.0.0.5:7421".parse::<SocketAddr>().unwrap(),
            "192.168.1.20:7421".parse::<SocketAddr>().unwrap()
        ]
    );
    // Another network keeps enrollment's order.
    assert_eq!(mac.candidates(Some("172.16.0.0/24"))[0], "192.168.1.20:7421".parse::<SocketAddr>().unwrap());
}

fn reply(tailnet: Option<TailnetHint>) -> LanEnrollReply {
    LanEnrollReply {
        mac_key: LanIdentity::generate().public_b64(),
        port: 7421,
        addresses: vec!["192.168.1.20".into()],
        phone_overlay: "10.78.0.2".into(),
        tailnet,
    }
}

/// The enroll reply as a phone built before T5 parses it.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)]
struct OldReply {
    mac_key: String,
    port: u16,
    addresses: Vec<String>,
    phone_overlay: String,
}

#[test]
fn a_new_phone_reads_no_tailnet_from_an_old_mac() {
    let old_mac = r#"{"macKey":"KEY","port":7421,"addresses":["192.168.1.20"],"phoneOverlay":"10.78.0.2"}"#;
    let mut parsed: LanEnrollReply = serde_json::from_str(old_mac).unwrap();
    assert_eq!(parsed.tailnet, None);
    parsed.mac_key = LanIdentity::generate().public_b64();
    let mac = LanMac::from_reply(&parsed).unwrap();
    assert!(mac.tailnet.is_empty());
    assert_eq!(mac.candidates_with(None, true), vec!["192.168.1.20:7421".parse::<SocketAddr>().unwrap()]);
}

#[test]
fn an_old_phone_ignores_a_new_macs_tailnet_hint() {
    let new_mac = reply(tailnet_hint(true, &["100.101.102.103".parse().unwrap()]));
    let text = serde_json::to_string(&new_mac).unwrap();
    assert!(text.contains(r#""tailnet":{"v":1,"addresses":["100.101.102.103"]}"#), "{text}");
    let old: OldReply = serde_json::from_str(&text).unwrap();
    assert_eq!(old.addresses, vec!["192.168.1.20".to_owned()]);
    assert_eq!(serde_json::from_str::<LanEnrollReply>(&text).unwrap(), new_mac);
}

#[test]
fn a_mac_with_its_setting_off_sends_no_hint() {
    let ip: IpAddr = "100.101.102.103".parse().unwrap();
    assert_eq!(tailnet_hint(false, &[ip]), None);
    assert_eq!(tailnet_hint(true, &[]), None);
    assert_eq!(tailnet_hint(true, &["192.168.1.2".parse().unwrap()]), None, "not a tailnet address");
    let text = serde_json::to_string(&reply(None)).unwrap();
    assert!(!text.contains("tailnet"), "an off Mac's reply is byte-for-byte the old shape: {text}");
}

#[test]
fn the_phone_races_a_tailnet_address_only_with_its_setting_on() {
    let hint = TailnetHint {
        v: TAILNET_HINT_VERSION,
        addresses: vec!["100.101.102.103".into(), "8.8.8.8".into(), "fd7a:115c:a1e0::1".into()],
    };
    let mac = LanMac::from_reply(&reply(Some(hint))).unwrap();
    assert_eq!(mac.tailnet, vec!["100.101.102.103".to_owned()], "only tailnet IPv4 is kept");
    let lan: SocketAddr = "192.168.1.20:7421".parse().unwrap();
    let tailnet: SocketAddr = "100.101.102.103:7421".parse().unwrap();
    assert_eq!(mac.candidates_with(None, false), vec![lan]);
    assert_eq!(mac.candidates_with(None, true), vec![lan, tailnet], "LAN first, then tailnet");
    assert_eq!(mac.candidates(None), vec![lan], "the old call is unchanged");
}

#[test]
fn a_tailnet_address_that_worked_leads_only_while_the_setting_is_on() {
    let hint = TailnetHint { v: TAILNET_HINT_VERSION, addresses: vec!["100.101.102.103".into()] };
    let mut mac = LanMac::from_reply(&reply(Some(hint))).unwrap();
    mac.last_ok.insert("10.0.0.0/24".into(), "100.101.102.103:7421".into());
    let lan: SocketAddr = "192.168.1.20:7421".parse().unwrap();
    let tailnet: SocketAddr = "100.101.102.103:7421".parse().unwrap();
    assert_eq!(mac.candidates_with(Some("10.0.0.0/24"), true), vec![tailnet, lan]);
    assert_eq!(mac.candidates_with(Some("10.0.0.0/24"), false), vec![lan], "off: no tailnet at all");
}

#[test]
fn a_hint_of_an_unknown_version_is_ignored() {
    let hint = TailnetHint { v: TAILNET_HINT_VERSION + 1, addresses: vec!["100.101.102.103".into()] };
    let mac = LanMac::from_reply(&reply(Some(hint))).unwrap();
    assert!(mac.tailnet.is_empty());
}

#[test]
fn memory_written_before_t5_still_loads() {
    let old = r#"{"macKey":"K","port":7421,"phoneOverlay":"10.78.0.2","addresses":["192.168.1.20"]}"#;
    let mac: LanMac = serde_json::from_str(old).unwrap();
    assert!(mac.tailnet.is_empty());
}

#[test]
fn overlay_addresses_are_unique_and_skip_the_mac() {
    let mut phones = Vec::new();
    for n in 0..3 {
        let overlay = free_overlay(&phones).unwrap();
        assert_ne!(overlay, MAC_OVERLAY);
        phones.push(EnrolledPhone { device_id: format!("p{n}"), key: String::new(), overlay });
    }
    assert_eq!(phones[2].overlay, Ipv4Addr::new(10, 78, 0, 4));
}

#[test]
fn only_private_ipv4_counts_as_lan() {
    assert!(lan_address("192.168.1.2".parse().unwrap(), false));
    assert!(lan_address("10.1.2.3".parse().unwrap(), false));
    assert!(!lan_address("100.100.1.1".parse().unwrap(), false));
    assert!(!lan_address("8.8.8.8".parse().unwrap(), false));
    assert!(!lan_address("127.0.0.1".parse().unwrap(), false));
    assert!(lan_address("127.0.0.1".parse().unwrap(), true));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_enrolled_phone_reaches_the_mac_and_a_stranger_does_not() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let host = LanHost::start(LanIdentity::generate(), 0, None, true).await.unwrap();
    let phone = LanIdentity::generate();
    let reply = host.enroll("phone-1", &LanEnrollRequest { phone_key: phone.public_b64() }).await.unwrap();
    let mac = LanMac::from_reply(&reply).unwrap();
    let target: SocketAddr = (Ipv4Addr::LOCALHOST, host.port()).into();
    let timeline = crate::Timeline::default();

    let dialed = dial(&phone, &mac, vec![target], &timeline).await.unwrap();
    assert_eq!(dialed.address, target);
    let mut accepted = tokio::time::timeout(Duration::from_secs(5), host.accept()).await.unwrap().unwrap();
    assert_eq!(accepted.device_id, "phone-1");
    let mut phone_stream = dialed.dialed.stream;
    phone_stream.write_all(b"ping").await.unwrap();
    let mut buf = [0u8; 4];
    accepted.dialed.stream.read_exact(&mut buf).await.unwrap();
    assert_eq!(&buf, b"ping");
    accepted.dialed.stream.write_all(b"pong").await.unwrap();
    phone_stream.read_exact(&mut buf).await.unwrap();
    assert_eq!(&buf, b"pong");
    // The input lane pairs with its link by key.
    let lane = tokio::time::timeout(Duration::from_secs(5), accepted.dialed.lane.take().unwrap()).await;
    assert!(matches!(lane, Ok(Ok(_))));

    // A key the Mac never enrolled gets no answer.
    let stranger = LanIdentity::generate();
    let refused = dial(&stranger, &mac, vec![target], &timeline).await;
    assert!(refused.is_err());

    // Removing the phone closes the door for its key.
    host.remove("phone-1").await;
    assert!(dial(&phone, &mac, vec![target], &timeline).await.is_err());
}

/// Someone on the LAN who recorded an enrolled phone's packets (its
/// handshake and data) and sends them again gets nothing: the Mac answers
/// no replayed datagram and opens no link for it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_replayed_session_gets_no_answer_and_no_link() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::UdpSocket;
    let host = LanHost::start(LanIdentity::generate(), 0, None, true).await.unwrap();
    let phone = LanIdentity::generate();
    let reply = host.enroll("phone-1", &LanEnrollRequest { phone_key: phone.public_b64() }).await.unwrap();
    let mac = LanMac::from_reply(&reply).unwrap();
    let target: SocketAddr = (Ipv4Addr::LOCALHOST, host.port()).into();

    // A tap between phone and Mac that keeps a copy of every phone datagram.
    let front = Arc::new(UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap());
    let back = Arc::new(UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap());
    back.connect(target).await.unwrap();
    let recorded = Arc::new(std::sync::Mutex::new(Vec::<Vec<u8>>::new()));
    let phone_addr = Arc::new(std::sync::Mutex::new(None::<SocketAddr>));
    let tap_up = {
        let (front, back, recorded, phone_addr) =
            (Arc::clone(&front), Arc::clone(&back), Arc::clone(&recorded), Arc::clone(&phone_addr));
        tokio::spawn(async move {
            let mut buf = vec![0u8; 65536];
            while let Ok((n, from)) = front.recv_from(&mut buf).await {
                *phone_addr.lock().unwrap() = Some(from);
                recorded.lock().unwrap().push(buf[..n].to_vec());
                let _ = back.send(&buf[..n]).await;
            }
        })
    };
    let tap_down = {
        let (front, back, phone_addr) = (Arc::clone(&front), Arc::clone(&back), Arc::clone(&phone_addr));
        tokio::spawn(async move {
            let mut buf = vec![0u8; 65536];
            while let Ok(n) = back.recv(&mut buf).await {
                let to = *phone_addr.lock().unwrap();
                if let Some(to) = to {
                    let _ = front.send_to(&buf[..n], to).await;
                }
            }
        })
    };

    let timeline = crate::Timeline::default();
    let dialed = dial(&phone, &mac, vec![front.local_addr().unwrap()], &timeline).await.unwrap();
    let mut accepted = tokio::time::timeout(Duration::from_secs(5), host.accept()).await.unwrap().unwrap();
    let mut phone_stream = dialed.dialed.stream;
    phone_stream.write_all(b"ping").await.unwrap();
    let mut buf = [0u8; 4];
    accepted.dialed.stream.read_exact(&mut buf).await.unwrap();
    assert_eq!(&buf, b"ping");
    tap_up.abort();
    tap_down.abort();
    let packets = recorded.lock().unwrap().clone();
    assert!(packets.len() >= 2, "the tap saw the handshake and data ({} datagrams)", packets.len());
    // Wait out the input lane's own accept, so the next `accept` can only
    // be a replayed link.
    drop(accepted);

    // The replay, from a socket of its own, as an attacker on the LAN would.
    let replayer = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    replayer.connect(target).await.unwrap();
    for packet in &packets {
        replayer.send(packet).await.unwrap();
    }
    let mut answer = vec![0u8; 65536];
    let answered = tokio::time::timeout(Duration::from_secs(2), replayer.recv(&mut answer)).await;
    assert!(answered.is_err(), "the Mac answered a replayed datagram");
    let link = tokio::time::timeout(Duration::from_secs(1), host.accept()).await;
    assert!(link.is_err(), "the Mac opened a link for a replayed session");
}
