//! Proves `cmux-vm-client` (with `default-tls`) offers `X25519MLKEM768` FIRST in both
//! `supported_groups` and `key_share` (1-RTT PQ without silent classical downgrade or HRR)
//! and never offers the removed `X25519Kyber768Draft00` codepoint (`0x6399`).

use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;

const X25519_MLKEM768: u16 = 0x11ec;
const X25519_KYBER768_DRAFT00: u16 = 0x6399;

struct ClientHelloGroups {
    supported_groups: Vec<u16>,
    key_shares: Vec<u16>,
    record_bytes: usize,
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
    let mut i = 2 + 32; // legacy_version + random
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
        record_bytes: pos,
    })
}

#[tokio::test]
async fn cmux_vm_client_default_tls_offers_x25519mlkem768_first() {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();

    let server = tokio::spawn(async move {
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
    });

    let client = cmux_vm_client::Client::new(&format!("https://127.0.0.1:{port}"));
    let _ = client
        .vms_list_vms(None, None, None, None, None, None)
        .await;
    let hello = server.await.expect("server");

    assert_eq!(
        hello.supported_groups.first().copied(),
        Some(X25519_MLKEM768),
        "supported_groups must prefer X25519MLKEM768 (0x11ec), got {:04x?}",
        hello.supported_groups
    );
    assert_eq!(
        hello.key_shares.first().copied(),
        Some(X25519_MLKEM768),
        "key_share must offer X25519MLKEM768 (0x11ec) in ClientHello (1-RTT), got {:04x?}",
        hello.key_shares
    );
    assert!(
        !hello.supported_groups.contains(&X25519_KYBER768_DRAFT00),
        "removed Kyber draft 0x6399 must not be offered"
    );
    assert!(
        hello.record_bytes > 1200,
        "PQ ClientHello should carry the 1216B ML-KEM share"
    );
}

#[tokio::test]
async fn cmux_vm_client_real_handshake_negotiates_x25519mlkem768_and_handles_hrr() {
    use rustls::NamedGroup;
    use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
    use std::io::{Read, Write};
    use std::sync::Arc;

    fn der_tlv(tag: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        if body.len() < 0x80 {
            out.push(body.len() as u8);
        } else if body.len() <= 0xff {
            out.push(0x81);
            out.push(body.len() as u8);
        } else {
            out.push(0x82);
            out.extend_from_slice(&(body.len() as u16).to_be_bytes());
        }
        out.extend_from_slice(body);
        out
    }
    fn der_seq(parts: &[Vec<u8>]) -> Vec<u8> {
        let mut body = Vec::new();
        for p in parts {
            body.extend_from_slice(p);
        }
        der_tlv(0x30, &body)
    }
    fn der_bitstring(bytes: &[u8]) -> Vec<u8> {
        let mut body = Vec::with_capacity(1 + bytes.len());
        body.push(0);
        body.extend_from_slice(bytes);
        der_tlv(0x03, &body)
    }
    fn make_cert(
        provider: &rustls::crypto::CryptoProvider,
        cn: &str,
        ca: Option<(&rustls::sign::CertifiedKey, &[u8])>,
    ) -> (Vec<u8>, PrivateKeyDer<'static>, Vec<u8>) {
        let mut seed = [0u8; 32];
        provider.secure_random.fill(&mut seed).unwrap();
        let mut pkcs8 = vec![
            0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22,
            0x04, 0x20,
        ];
        pkcs8.extend_from_slice(&seed);
        let key_der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(pkcs8));
        let signing = provider
            .key_provider
            .load_private_key(key_der.clone_key())
            .unwrap();
        let spki = signing.public_key().unwrap().as_ref().to_vec();
        let ed25519_alg = der_tlv(0x30, &[0x06, 0x03, 0x2b, 0x65, 0x70]);
        let name = der_seq(&[der_tlv(
            0x31,
            &der_seq(&[
                der_tlv(0x06, &[0x55, 0x04, 0x03]),
                der_tlv(0x0c, cn.as_bytes()),
            ]),
        )]);
        let issuer_name = ca.map_or_else(|| name.clone(), |(_, n)| n.to_vec());
        let validity = der_seq(&[
            der_tlv(0x17, b"200101000000Z"),
            der_tlv(0x18, b"20990101000000Z"),
        ]);
        let is_ca = ca.is_none();
        let mut exts = Vec::new();
        let bc_val = if is_ca {
            der_seq(&[der_tlv(0x01, &[0xff])])
        } else {
            der_seq(&[])
        };
        exts.push(der_seq(&[
            der_tlv(0x06, &[0x55, 0x1d, 0x13]),
            der_tlv(0x01, &[0xff]),
            der_tlv(0x04, &bc_val),
        ]));
        let ku = if is_ca {
            vec![0x03, 0x02, 0x01, 0x06]
        } else {
            vec![0x03, 0x02, 0x07, 0x80]
        };
        exts.push(der_seq(&[
            der_tlv(0x06, &[0x55, 0x1d, 0x0f]),
            der_tlv(0x01, &[0xff]),
            der_tlv(0x04, &ku),
        ]));
        if !is_ca {
            let san = der_seq(&[der_tlv(0x82, b"localhost"), der_tlv(0x87, &[127, 0, 0, 1])]);
            exts.push(der_seq(&[
                der_tlv(0x06, &[0x55, 0x1d, 0x11]),
                der_tlv(0x04, &san),
            ]));
            let eku = der_seq(&[der_tlv(
                0x06,
                &[0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01],
            )]);
            exts.push(der_seq(&[
                der_tlv(0x06, &[0x55, 0x1d, 0x25]),
                der_tlv(0x04, &eku),
            ]));
        }
        let tbs = der_seq(&[
            der_tlv(0xa0, &[0x02, 0x01, 0x02]),
            der_tlv(0x02, &[if is_ca { 1 } else { 2 }]),
            ed25519_alg.clone(),
            issuer_name,
            validity,
            name.clone(),
            spki,
            der_tlv(0xa3, &der_seq(&exts)),
        ]);
        let signer = match ca {
            Some((ca_ck, _)) => ca_ck
                .key
                .choose_scheme(&[rustls::SignatureScheme::ED25519])
                .unwrap(),
            None => signing
                .choose_scheme(&[rustls::SignatureScheme::ED25519])
                .unwrap(),
        };
        let sig = signer.sign(&tbs).unwrap();
        let cert = der_seq(&[tbs, ed25519_alg, der_bitstring(&sig)]);
        (cert, key_der, name)
    }

    let pq = rustls::crypto::aws_lc_rs::default_provider();
    let (ca_der, ca_key, ca_name) = make_cert(&pq, "cmux-vm-test-ca", None);
    let ca_ck = rustls::sign::CertifiedKey::from_der(
        vec![CertificateDer::from(ca_der.clone())],
        ca_key,
        &pq,
    )
    .unwrap();
    let (leaf_der, leaf_key, _) = make_cert(&pq, "localhost", Some((&ca_ck, &ca_name)));

    let reqwest_ca = reqwest::Certificate::from_der(&ca_der).unwrap();
    let http = reqwest::Client::builder()
        .add_root_certificate(reqwest_ca)
        .no_proxy()
        .build()
        .unwrap();

    let mut classical_only = rustls::crypto::aws_lc_rs::default_provider();
    classical_only
        .kx_groups
        .retain(|g| g.name() == NamedGroup::X25519);

    for (server_provider, expected_group) in [
        (
            rustls::crypto::aws_lc_rs::default_provider(),
            NamedGroup::X25519MLKEM768,
        ),
        (classical_only, NamedGroup::X25519),
    ] {
        let server_cfg = Arc::new(
            rustls::ServerConfig::builder_with_provider(Arc::new(server_provider))
                .with_safe_default_protocol_versions()
                .unwrap()
                .with_no_client_auth()
                .with_single_cert(
                    vec![CertificateDer::from(leaf_der.clone())],
                    leaf_key.clone_key(),
                )
                .unwrap(),
        );
        let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = std_listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            let (mut tcp, _) = std_listener.accept().unwrap();
            let mut conn = rustls::ServerConnection::new(server_cfg).unwrap();
            conn.complete_io(&mut tcp).unwrap();
            let group = conn.negotiated_key_exchange_group().map(|g| g.name());
            let mut tls = rustls::Stream::new(&mut conn, &mut tcp);
            let mut req = [0u8; 1024];
            let _ = tls.read(&mut req);
            let body = r#"{"items":[]}"#;
            let reply = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = tls.write_all(reply.as_bytes());
            let _ = tls.flush();
            group
        });

        let client = cmux_vm_client::Client::new_with_client(
            &format!("https://127.0.0.1:{port}"),
            http.clone(),
        );
        let _ = client
            .vms_list_vms(None, None, None, None, None, None)
            .await;
        assert_eq!(server.join().unwrap(), Some(expected_group));
    }
}
