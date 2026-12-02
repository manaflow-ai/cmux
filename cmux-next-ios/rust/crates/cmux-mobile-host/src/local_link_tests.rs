use super::*;

#[test]
fn env_overrides_supervision() {
    // Read-only on the process env: only the default path is checked here.
    if std::env::var_os("CMUX_MOBILE_LOCAL_LINK").is_none() {
        assert!(enabled(true));
        assert!(!enabled(false));
    }
}

#[test]
fn qu_answers_carry_the_askers_interface_addresses() {
    let net = |interface: &str, address: &str, prefix| cmux_transport::LocalNetwork {
        interface: interface.into(),
        address: address.parse().unwrap(),
        prefix,
    };
    let networks = [
        net("lo", "127.0.0.1", 8),
        net("en0", "192.168.1.20", 24),
        net("en1", "10.0.0.5", 8),
        net("en0", "fe80::1", 64),
        net("awdl0", "fe80::2", 64),
    ];
    let index = |name: &str| match name {
        "en0" => 4,
        "awdl0" => 9,
        _ => 0,
    };
    let from = |s: &str| s.parse::<SocketAddr>().unwrap();
    let ips = |list: &[&str]| list.iter().map(|s| s.parse::<IpAddr>().unwrap()).collect::<Vec<_>>();
    assert_eq!(reply_addresses(&networks, from("192.168.1.7:5353"), index), ips(&["192.168.1.20"]));
    assert_eq!(reply_addresses(&networks, from("10.9.9.9:5353"), index), ips(&["10.0.0.5"]));
    assert_eq!(
        reply_addresses(&networks, from("172.16.0.1:5353"), index),
        ips(&["192.168.1.20", "10.0.0.5"]),
        "no subnet holds it: every non-loopback IPv4 address"
    );
    assert_eq!(reply_addresses(&networks, from("[fe80::77%9]:5353"), index), ips(&["fe80::2"]));
    assert_eq!(reply_addresses(&networks, from("[fe80::77%4]:5353"), index), ips(&["fe80::1"]));
}

/// 13e: NWBrowser's first question is QU, from port 5353, so mdns-sd
/// answers it by multicast after its shared-record delay, and drops the
/// answer when it multicast the record within the last second (its
/// announcements, another browser's answer); the phone then waits for
/// its next question, ~1 s later. This emulates the phone (a QU PTR
/// question at once, QM at 1 s and 3 s, as mDNSResponder spaces them;
/// unicast replies on its own `<ip>:5353`, multicast on the group) and
/// times browse start to the first packet carrying the ad, with mdns-sd
/// alone and with [`answer_qu`] beside it, 200 ms after the ad went up
/// (inside its announcements) and at steady state. Skips without a
/// multicast-capable IPv4 interface.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn nwbrowser_qu_question_first_ad_ms() {
    let Some(ip) = cmux_transport::local_networks().into_iter().find_map(|n| match n.address {
        IpAddr::V4(v4) if !v4.is_loopback() && phone_sockets(v4).is_some() => Some(v4),
        _ => None,
    }) else {
        eprintln!("skipped: no multicast-capable IPv4 interface");
        return;
    };
    let mut results = Vec::new();
    for (round, (with_qu, settle)) in
        [(false, 200), (true, 200), (false, 3000), (true, 3000)].into_iter().enumerate()
    {
        let ad = LocalAd {
            device_id: format!(
                "qu{round}{:x}{}",
                std::process::id(),
                std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().subsec_nanos()
            ),
            version: AD_VERSION,
            tag: None,
        };
        let Some(mdns) = advertise(&ad, 40000 + round as u16) else {
            eprintln!("skipped: mDNS daemon did not start");
            return;
        };
        let qu = if with_qu { answer_qu(&ad, 40000 + round as u16) } else { None };
        if with_qu && qu.is_none() {
            eprintln!("skipped: no QU answer socket");
            return;
        }
        tokio::time::sleep(Duration::from_millis(settle)).await;
        let (instance, _) = ad_names(&ad);
        let ms = first_ad_ms(ip, &instance).await;
        let _ = mdns.shutdown();
        drop(qu);
        eprintln!("13e first ad: qu-answer={with_qu} settle={settle}ms -> {ms:?} ms");
        results.push((with_qu, settle, ms));
    }
    for (with_qu, settle, ms) in results {
        if with_qu {
            let ms = ms.unwrap_or_else(|| panic!("no ad with the QU answer (settle {settle} ms)"));
            assert!(ms < 500, "the QU answer took {ms} ms (settle {settle} ms)");
        }
    }
}

/// The phone's two sockets: `<ip>:5353` (its unicast replies) and the
/// group on `ip` (multicast ones), both shared on port 5353.
fn phone_sockets(ip: std::net::Ipv4Addr) -> Option<(tokio::net::UdpSocket, tokio::net::UdpSocket)> {
    use socket2::{Domain, Protocol, Socket, Type};
    let shared = |bind: std::net::Ipv4Addr| -> Option<Socket> {
        let socket = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP)).ok()?;
        socket.set_reuse_address(true).ok()?;
        socket.set_reuse_port(true).ok()?;
        socket.bind(&SocketAddr::from((bind, local_dns::MDNS_PORT)).into()).ok()?;
        socket.set_nonblocking(true).ok()?;
        Some(socket)
    };
    let unicast = shared(ip)?;
    unicast.set_multicast_if_v4(&ip).ok()?;
    unicast.set_multicast_loop_v4(true).ok()?;
    unicast.set_multicast_ttl_v4(255).ok()?;
    let group = shared(local_dns::MDNS_V4)?;
    group.join_multicast_v4(&local_dns::MDNS_V4, &ip).ok()?;
    Some((
        tokio::net::UdpSocket::from_std(unicast.into()).ok()?,
        tokio::net::UdpSocket::from_std(group.into()).ok()?,
    ))
}

async fn first_ad_ms(ip: std::net::Ipv4Addr, instance: &str) -> Option<u128> {
    let (unicast, group) = phone_sockets(ip)?;
    let to = SocketAddr::from((local_dns::MDNS_V4, local_dns::MDNS_PORT));
    let start = std::time::Instant::now();
    let ask = async {
        unicast.send_to(&local_dns::query_with(0, true), to).await.ok()?;
        for at in [1000, 3000] {
            tokio::time::sleep_until(tokio::time::Instant::from_std(start + Duration::from_millis(at))).await;
            unicast.send_to(&local_dns::query_with(0, false), to).await.ok()?;
        }
        std::future::pending::<Option<()>>().await
    };
    let hear = async {
        let (mut a, mut b) = (vec![0u8; 9000], vec![0u8; 9000]);
        loop {
            let packet = tokio::select! {
                Ok((n, _)) = unicast.recv_from(&mut a) => a[..n].to_vec(),
                Ok((n, _)) = group.recv_from(&mut b) => b[..n].to_vec(),
            };
            if local_dns::parse(&packet).iter().any(|f| f.instance.starts_with(instance)) {
                return start.elapsed().as_millis();
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        tokio::select! {
            ms = hear => Some(ms),
            _ = ask => None,
        }
    })
    .await
    .ok()
    .flatten()
}
