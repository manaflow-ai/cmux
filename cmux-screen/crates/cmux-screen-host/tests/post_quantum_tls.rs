//! Proves both TLS paths in `cmux-screen-host` (`signal::ice_servers` over `ureq 3` and
//! `signal::connect` over `tokio-tungstenite`) offer `X25519MLKEM768` first in both
//! `supported_groups` and `key_share` and never offer the removed Kyber draft (`0x6399`).

use cmux_screen_proto::Pairing;
use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;

const X25519_MLKEM768: u16 = 0x11ec;
const X25519_KYBER768_DRAFT00: u16 = 0x6399;

struct ClientHelloGroups {
    supported_groups: Vec<u16>,
    key_shares: Vec<u16>,
}

fn parse_client_hello(buf: &[u8]) -> Option<ClientHelloGroups> {
    if buf.len() < 5 || buf[0] != 0x16 {
        return None;
    }
    let mut pos = 0;
    let mut handshake = Vec::new();
    while pos + 5 <= buf.len() && buf[pos] == 0x16 {
        let len = u16::from_be_bytes([buf[pos + 3], buf[pos + 4]]) as usize;
        if pos + 5 + len > buf.len() {
            return None;
        }
        handshake.extend_from_slice(&buf[pos + 5..pos + 5 + len]);
        pos += 5 + len;
        if handshake.len() >= 4 {
            let hs_len = ((handshake[1] as usize) << 16)
                | ((handshake[2] as usize) << 8)
                | (handshake[3] as usize);
            if handshake.len() >= 4 + hs_len {
                break;
            }
        }
    }
    if handshake.len() < 4 || handshake[0] != 0x01 {
        return None;
    }
    let hs_len =
        ((handshake[1] as usize) << 16) | ((handshake[2] as usize) << 8) | (handshake[3] as usize);
    let body = handshake.get(4..4 + hs_len)?;
    let mut i = 2 + 32;
    let sid_len = *body.get(i)? as usize;
    i += 1 + sid_len;
    let cs_len = u16::from_be_bytes([*body.get(i)?, *body.get(i + 1)?]) as usize;
    i += 2 + cs_len;
    let comp_len = *body.get(i)? as usize;
    i += 1 + comp_len;
    let ext_len = u16::from_be_bytes([*body.get(i)?, *body.get(i + 1)?]) as usize;
    i += 2;
    let ext_end = i + ext_len;
    let mut supported_groups = Vec::new();
    let mut key_shares = Vec::new();
    while i + 4 <= ext_end && i + 4 <= body.len() {
        let ext_type = u16::from_be_bytes([body[i], body[i + 1]]);
        let len = u16::from_be_bytes([body[i + 2], body[i + 3]]) as usize;
        i += 4;
        let data = body.get(i..i + len)?;
        i += len;
        if ext_type == 0x000a && data.len() >= 2 {
            let list_len = u16::from_be_bytes([data[0], data[1]]) as usize;
            let mut j = 2;
            while j + 2 <= 2 + list_len && j + 2 <= data.len() {
                supported_groups.push(u16::from_be_bytes([data[j], data[j + 1]]));
                j += 2;
            }
        } else if ext_type == 0x0033 && data.len() >= 2 {
            let shares_len = u16::from_be_bytes([data[0], data[1]]) as usize;
            let mut j = 2;
            while j + 4 <= 2 + shares_len && j + 4 <= data.len() {
                let group = u16::from_be_bytes([data[j], data[j + 1]]);
                let klen = u16::from_be_bytes([data[j + 2], data[j + 3]]) as usize;
                key_shares.push(group);
                j += 4 + klen;
            }
        }
    }
    Some(ClientHelloGroups {
        supported_groups,
        key_shares,
    })
}

async fn accept_client_hello(listener: TcpListener) -> ClientHelloGroups {
    let (mut socket, _) = listener.accept().await.expect("accept");
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        let n = socket.read(&mut chunk).await.expect("read");
        assert!(n > 0, "EOF before complete ClientHello");
        buf.extend_from_slice(&chunk[..n]);
        if let Some(parsed) = parse_client_hello(&buf) {
            return parsed;
        }
    }
}

fn assert_pq_hello(label: &str, hello: &ClientHelloGroups) {
    assert_eq!(
        hello.supported_groups.first().copied(),
        Some(X25519_MLKEM768),
        "{label}: supported_groups must prefer X25519MLKEM768 (0x11ec), got {:04x?}",
        hello.supported_groups
    );
    assert_eq!(
        hello.key_shares.first().copied(),
        Some(X25519_MLKEM768),
        "{label}: key_share must offer X25519MLKEM768 (0x11ec), got {:04x?}",
        hello.key_shares
    );
    assert!(
        !hello.supported_groups.contains(&X25519_KYBER768_DRAFT00),
        "{label}: removed Kyber draft 0x6399 must not be offered"
    );
}

#[tokio::test]
async fn signal_ice_servers_ureq_offers_x25519mlkem768_first() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let server = tokio::spawn(accept_client_hello(listener));

    let pairing =
        Pairing::generate("test", &format!("https://127.0.0.1:{port}"), "stream").expect("pairing");
    let _ = cmux_screen_host::signal::ice_servers(&pairing).await;
    let hello = server.await.expect("server");
    assert_pq_hello("cmux_screen_host::signal::ice_servers", &hello);
}

#[tokio::test]
async fn signal_connect_ws_offers_x25519mlkem768_first() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let server = tokio::spawn(accept_client_hello(listener));

    let pairing =
        Pairing::generate("test", &format!("https://127.0.0.1:{port}"), "stream").expect("pairing");
    let _ = cmux_screen_host::signal::connect(&pairing, "host").await;
    let hello = server.await.expect("server");
    assert_pq_hello("cmux_screen_host::signal::connect", &hello);
}
