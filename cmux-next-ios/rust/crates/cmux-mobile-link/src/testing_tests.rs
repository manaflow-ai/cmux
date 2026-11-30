use webrtc::turn::relay::RelayAddressGenerator;

use super::*;

#[tokio::test]
async fn a_released_relay_address_is_direct_again_when_reused() {
    let allocated = Arc::new(Mutex::new(Vec::new()));
    let relays = RecordedRelays {
        // struct-literal-ok: inner wraps a webrtc generator with no Default; moved out of testing.rs unchanged
        inner: webrtc::turn::relay::relay_range::RelayAddressGeneratorRanges {
            relay_address: "127.0.0.1".parse().expect("ip"),
            min_port: TEST_RELAY_PORTS_START + 4_500,
            max_port: u16::MAX,
            max_retries: 10,
            address: "127.0.0.1".into(),
            net: Arc::new(webrtc::util::vnet::net::Net::new(None)),
        },
        allocated: Arc::clone(&allocated),
        granted: Arc::default(),
    };
    let (conn, relayed) = relays.allocate_conn(true, 0).await.expect("allocate");
    assert!(is_test_relay(&relayed), "a live allocation is a relay");
    // The allocation is released: its socket closes, and the OS may
    // hand the port to a direct socket.
    conn.close().await.expect("close");
    drop(conn);
    assert!(!is_test_relay(&relayed), "a released allocation is not a relay");
    assert!(allocated.lock().unwrap_or_else(PoisonError::into_inner).is_empty());
    let direct = std::net::UdpSocket::bind(relayed).expect("rebind the released address");
    assert!(!is_test_relay(&direct.local_addr().expect("addr")), "the reused address is direct");
}
