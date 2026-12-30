use std::hint::black_box;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::time::Instant;

use ip_network::IpNetwork;

use crate::mesh::WgPeer;
use crate::mesh_peers::PeerTable;
use crate::tcp_stack::parse_window;
use crate::udp;
use crate::ultra::UltraMode;
use crate::ultra_auto::UltraChoice;

fn legacy_checksum_add(mut sum: u32, bytes: &[u8]) -> u32 {
    let pairs = bytes.chunks_exact(2);
    let odd = pairs.remainder().first().map_or(0, |last| u32::from(*last) << 8);
    for pair in pairs {
        if let [high, low] = *pair {
            sum += u32::from(u16::from_be_bytes([high, low]));
        }
    }
    sum + odd
}

fn legacy_checksum_finish(mut sum: u32) -> u16 {
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    !(sum as u16)
}

fn legacy_udp_packet(source: SocketAddr, destination: SocketAddr, payload: &[u8]) -> Vec<u8> {
    let udp_len = udp::UDP_HEADER + payload.len();
    let mut u = Vec::with_capacity(udp_len);
    u.extend_from_slice(&source.port().to_be_bytes());
    u.extend_from_slice(&destination.port().to_be_bytes());
    u.extend_from_slice(&(udp_len as u16).to_be_bytes());
    let checksum_at = u.len();
    u.extend_from_slice(&[0, 0]);
    u.extend_from_slice(payload);
    let mut pseudo = 0u32;
    let mut packet = match (source.ip(), destination.ip()) {
        (IpAddr::V4(src), IpAddr::V4(dst)) => {
            let mut header = [0u8; udp::IPV4_HEADER];
            header[0] = 0x45;
            header[2..4].copy_from_slice(&((udp::IPV4_HEADER + udp_len) as u16).to_be_bytes());
            header[8] = 64;
            header[9] = 17;
            header[12..16].copy_from_slice(&src.octets());
            header[16..20].copy_from_slice(&dst.octets());
            let sum = legacy_checksum_finish(legacy_checksum_add(0, &header));
            header[10..12].copy_from_slice(&sum.to_be_bytes());
            pseudo = legacy_checksum_add(pseudo, &header[12..20]);
            header.to_vec()
        }
        (IpAddr::V6(src), IpAddr::V6(dst)) => {
            let mut header = [0u8; udp::IPV6_HEADER];
            header[0] = 0x60;
            header[4..6].copy_from_slice(&(udp_len as u16).to_be_bytes());
            header[6] = 17;
            header[7] = 64;
            header[8..24].copy_from_slice(&src.octets());
            header[24..40].copy_from_slice(&dst.octets());
            pseudo = legacy_checksum_add(pseudo, &header[8..40]);
            header.to_vec()
        }
        _ => return Vec::new(),
    };
    pseudo += 17 + udp_len as u32;
    let sum = match legacy_checksum_finish(legacy_checksum_add(pseudo, &u)) {
        0 => 0xFFFF,
        sum => sum,
    };
    u[checksum_at..checksum_at + 2].copy_from_slice(&sum.to_be_bytes());
    packet.extend_from_slice(&u);
    packet
}

#[test]
fn udp_packet_matches_legacy_bit_for_bit() {
    let v4_src = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 1)), 51820);
    let v4_dst = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 2)), 443);
    let v6_src = SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, 1)), 51820);
    let v6_dst = SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, 2)), 8443);

    for len in [0usize, 1, 2, 3, 7, 8, 9, 15, 16, 17, 63, 64, 65, 511, 1200, 1399] {
        let payload: Vec<u8> = (0..len).map(|i| ((i.wrapping_mul(37)) ^ 0xA5) as u8).collect();
        assert_eq!(
            udp::packet(v4_src, v4_dst, &payload),
            legacy_udp_packet(v4_src, v4_dst, &payload)
        );
        assert_eq!(
            udp::packet(v6_src, v6_dst, &payload),
            legacy_udp_packet(v6_src, v6_dst, &payload)
        );
    }
    // All-0xFF payload tests carry propagation / checksum wrap edge case.
    let ff = vec![0xFFu8; 1024];
    assert_eq!(udp::packet(v4_src, v4_dst, &ff), legacy_udp_packet(v4_src, v4_dst, &ff));
    assert_eq!(udp::packet(v6_src, v6_dst, &ff), legacy_udp_packet(v6_src, v6_dst, &ff));
    // All-zero payload.
    let zz = vec![0u8; 1024];
    assert_eq!(udp::packet(v4_src, v4_dst, &zz), legacy_udp_packet(v4_src, v4_dst, &zz));
    assert_eq!(udp::packet(v6_src, v6_dst, &zz), legacy_udp_packet(v6_src, v6_dst, &zz));
    // IPv6 address pair whose 64-bit word sum equals u64::MAX (tests carry wrap on pseudo-header add).
    let carry_src = SocketAddr::new(IpAddr::V6(Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, 1)), 1);
    let carry_dst = SocketAddr::new(
        IpAddr::V6(Ipv6Addr::new(0xfd00, 0, 0, 0, 0x05ff, 0xffff, 0xffff, 0xfffd)),
        2,
    );
    assert_eq!(
        udp::packet(carry_src, carry_dst, &[]),
        legacy_udp_packet(carry_src, carry_dst, &[])
    );
}

#[test]
fn parse_window_and_ultra_mode_zero_alloc_parity() {
    assert_eq!(parse_window(""), None);
    assert_eq!(parse_window("   "), None);
    assert_eq!(parse_window("256K"), Some(256 * 1024));
    assert_eq!(parse_window("256k"), Some(256 * 1024));
    assert_eq!(parse_window("4M"), Some(4 * 1024 * 1024));
    assert_eq!(parse_window("4m"), Some(4 * 1024 * 1024));

    assert_eq!(UltraMode::parse("OFF"), Some(UltraMode::Off));
    assert_eq!(UltraMode::parse("DUP"), Some(UltraMode::Duplicate { copies: 2 }));
    assert_eq!(UltraMode::parse("DuP:3"), Some(UltraMode::Duplicate { copies: 3 }));
    assert_eq!(UltraMode::parse("FEC:6:2"), Some(UltraMode::Fec { group: 6, parity: 2 }));
    assert_eq!(UltraMode::parse("RS:4:2"), Some(UltraMode::Rs { group: 4, parity: 2 }));
    assert_eq!(UltraChoice::parse("AUTO"), Some(UltraChoice::AUTO));
    assert_eq!(UltraChoice::parse("Always"), Some(UltraChoice::ALWAYS));
    assert_eq!(UltraChoice::parse("ON"), Some(UltraChoice::ALWAYS));
}

#[tokio::test]
async fn peer_table_route_host_and_cidr_longest_prefix() {
    let mut table = PeerTable::new(&[7u8; 32], None);
    let now = tokio::time::Instant::now();

    let key_cidr16 = [1u8; 32];
    let key_cidr24 = [2u8; 32];
    let key_host32 = [3u8; 32];
    let key_v6 = [4u8; 32];

    table.insert(
        WgPeer {
            public_key: key_cidr16,
            preshared_key: None,
            allowed_ips: vec![IpNetwork::new(IpAddr::V4(Ipv4Addr::new(10, 1, 0, 0)), 16).unwrap()],
            route: None,
            candidates: Vec::new(),
            persistent_keepalive: None,
        },
        &[],
        now,
        false,
    );
    table.insert(
        WgPeer {
            public_key: key_cidr24,
            preshared_key: None,
            allowed_ips: vec![IpNetwork::new(IpAddr::V4(Ipv4Addr::new(10, 1, 2, 0)), 24).unwrap()],
            route: None,
            candidates: Vec::new(),
            persistent_keepalive: None,
        },
        &[],
        now,
        false,
    );
    table.insert(
        WgPeer {
            public_key: key_host32,
            preshared_key: None,
            allowed_ips: vec![IpNetwork::new(IpAddr::V4(Ipv4Addr::new(10, 1, 2, 3)), 32).unwrap()],
            route: None,
            candidates: Vec::new(),
            persistent_keepalive: None,
        },
        &[],
        now,
        false,
    );
    let v6_addr = Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, 9);
    table.insert(
        WgPeer {
            public_key: key_v6,
            preshared_key: None,
            allowed_ips: vec![IpNetwork::new(IpAddr::V6(v6_addr), 128).unwrap()],
            route: None,
            candidates: Vec::new(),
            persistent_keepalive: None,
        },
        &[],
        now,
        false,
    );

    assert_eq!(table.route(IpAddr::V4(Ipv4Addr::new(10, 1, 2, 3))), Some(key_host32));
    assert_eq!(table.route(IpAddr::V4(Ipv4Addr::new(10, 1, 2, 4))), Some(key_cidr24));
    assert_eq!(table.route(IpAddr::V4(Ipv4Addr::new(10, 1, 9, 9))), Some(key_cidr16));
    assert_eq!(table.route(IpAddr::V6(v6_addr)), Some(key_v6));
    assert_eq!(table.route(IpAddr::V4(Ipv4Addr::new(192, 168, 1, 1))), None);

    // Removing host route falls back cleanly to /24.
    table.remove(&key_host32);
    assert_eq!(table.route(IpAddr::V4(Ipv4Addr::new(10, 1, 2, 3))), Some(key_cidr24));
}

#[test]
#[ignore = "wave175 microbenchmark (run with --release -- --ignored --nocapture)"]
fn bench_wave175_hot_paths() {
    let v4_src = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 1)), 51820);
    let v4_dst = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 2)), 443);
    let payload: Vec<u8> = (0..1200).map(|i| (i * 13) as u8).collect();
    let iters = 200_000usize;

    let t0 = Instant::now();
    let mut sum_old = 0usize;
    for _ in 0..iters {
        sum_old = sum_old.wrapping_add(
            legacy_udp_packet(black_box(v4_src), black_box(v4_dst), black_box(&payload)).len(),
        );
    }
    let old_udp = t0.elapsed();

    let t1 = Instant::now();
    let mut sum_new = 0usize;
    for _ in 0..iters {
        sum_new = sum_new.wrapping_add(
            udp::packet(black_box(v4_src), black_box(v4_dst), black_box(&payload)).len(),
        );
    }
    let new_udp = t1.elapsed();
    assert_eq!(sum_old, sum_new);
    println!(
        "udp::packet (1200B IPv4): old={:?} new={:?} speedup={:.2}x",
        old_udp,
        new_udp,
        old_udp.as_secs_f64() / new_udp.as_secs_f64()
    );

    // Benchmark PeerTable::route with 64 peers (linear scan vs O(1) host_routes)
    let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
    rt.block_on(async {
        let mut table = PeerTable::new(&[9u8; 32], None);
        let now = tokio::time::Instant::now();
        let mut networks = Vec::new();
        for i in 1u8..=64 {
            let mut key = [0u8; 32];
            key[0] = i;
            let net = IpNetwork::new(IpAddr::V4(Ipv4Addr::new(10, 42, 0, i)), 32).unwrap();
            networks.push((key, net));
            table.insert(
                WgPeer {
                    public_key: key,
                    preshared_key: None,
                    allowed_ips: vec![net],
                    route: None,
                    candidates: Vec::new(),
                    persistent_keepalive: None,
                },
                &[],
                now,
                false,
            );
        }
        let target = IpAddr::V4(Ipv4Addr::new(10, 42, 0, 57));
        let route_iters = 2_000_000usize;
        let t2 = Instant::now();
        let mut old_hits = 0usize;
        for _ in 0..route_iters {
            let dst = black_box(target);
            let mut best: Option<(u8, [u8; 32])> = None;
            for &(key, net) in &networks {
                if net.contains(dst) && best.is_none_or(|(p, _)| net.netmask() > p) {
                    best = Some((net.netmask(), key));
                }
            }
            if best.is_some() {
                old_hits += 1;
            }
        }
        let old_route = t2.elapsed();

        let t3 = Instant::now();
        let mut new_hits = 0usize;
        for _ in 0..route_iters {
            if table.route(black_box(target)).is_some() {
                new_hits += 1;
            }
        }
        let new_route = t3.elapsed();
        assert_eq!(old_hits, new_hits);
        println!(
            "PeerTable::route (64 peers, host /32): old={:?} new={:?} speedup={:.2}x",
            old_route,
            new_route,
            old_route.as_secs_f64() / new_route.as_secs_f64()
        );
    });
}
