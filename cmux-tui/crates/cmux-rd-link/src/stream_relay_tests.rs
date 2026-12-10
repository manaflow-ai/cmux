use super::*;

fn stun(kind: u8, body: usize) -> Vec<u8> {
    let mut m = vec![0u8; 20 + body];
    m[0] = kind;
    m[1] = 0x01;
    m[2..4].copy_from_slice(&u16::try_from(body).unwrap().to_be_bytes());
    for (i, b) in m[20..].iter_mut().enumerate() {
        *b = i as u8;
    }
    m
}

fn channel_data(number: u16, payload: &[u8]) -> Vec<u8> {
    let mut m = number.to_be_bytes().to_vec();
    m.extend_from_slice(&u16::try_from(payload.len()).unwrap().to_be_bytes());
    m.extend_from_slice(payload);
    m
}

fn drain(d: &mut Deframer) -> Result<Vec<Vec<u8>>, Desync> {
    let mut out = Vec::new();
    while let Some(m) = d.next_frame()? {
        out.push(m.to_vec());
    }
    Ok(out)
}

#[test]
fn channel_data_is_padded_to_four_on_the_stream_and_stun_is_left_alone() {
    let mut out = Vec::new();
    frame(&channel_data(0x4001, &[7; 5]), &mut out);
    assert_eq!(out.len(), 12, "4-byte header + 5 bytes, padded to 12");
    assert_eq!(&out[9..], &[0, 0, 0]);
    let mut aligned = Vec::new();
    frame(&channel_data(0x4001, &[7; 8]), &mut aligned);
    assert_eq!(aligned.len(), 12, "already aligned: no padding");
    let mut message = Vec::new();
    frame(&stun(0x01, 8), &mut message);
    assert_eq!(message, stun(0x01, 8));
}

#[test]
fn messages_split_at_every_byte_come_out_whole_and_without_padding() {
    let messages = vec![
        stun(0x01, 12),
        channel_data(0x4000, &[1, 2, 3]),
        channel_data(0x4FFF, &[]),
        channel_data(0x4002, &[9; 1001]),
        stun(0x01, 0),
        channel_data(0x4003, &[5; 4]),
    ];
    let mut wire = Vec::new();
    for m in &messages {
        frame(m, &mut wire);
    }
    // One byte at a time: the worst split a stream can make.
    let mut d = Deframer::default();
    let mut got = Vec::new();
    for byte in &wire {
        d.push(std::slice::from_ref(byte));
        got.extend(drain(&mut d).unwrap());
    }
    assert_eq!(got, messages);
    // Every two-piece split, the header itself cut included.
    for cut in 0..=wire.len() {
        let mut d = Deframer::default();
        d.push(&wire[..cut]);
        let mut got = drain(&mut d).unwrap();
        d.push(&wire[cut..]);
        got.extend(drain(&mut d).unwrap());
        assert_eq!(got, messages, "split at {cut}");
    }
}

#[test]
fn a_channel_data_message_waits_for_its_padding() {
    let mut wire = Vec::new();
    frame(&channel_data(0x4000, &[1, 2, 3, 4, 5]), &mut wire);
    let mut d = Deframer::default();
    d.push(&wire[..9]);
    assert_eq!(d.next_frame().unwrap(), None, "payload whole, padding not yet");
    d.push(&wire[9..11]);
    assert_eq!(d.next_frame().unwrap(), None);
    d.push(&wire[11..]);
    assert_eq!(d.next_frame().unwrap(), Some(&channel_data(0x4000, &[1, 2, 3, 4, 5])[..]));
    assert_eq!(d.next_frame().unwrap(), None);
}

#[test]
fn a_stream_that_is_not_turn_framing_is_refused() {
    let mut d = Deframer::default();
    d.push(&[0x16, 0x03, 0x01, 0x00]);
    assert_eq!(d.next_frame(), Err(Desync(0x16)), "a TLS record on a plain TCP relay");
    let mut d = Deframer::default();
    let mut bad = stun(0x01, 4);
    bad[3] = 3;
    d.push(&bad);
    assert_eq!(d.next_frame(), Err(Desync(0x01)), "a STUN length that is not aligned");
}

#[test]
fn a_connect_to_a_closed_port_fails_the_relay() {
    // A listener bound then dropped: its port refuses connections.
    let addr = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    // Loopback may refuse at once; that is the same failure, earlier.
    let Ok(mut relay) = StreamRelay::connect(addr, None, 0) else { return };
    // Windows retries the SYN after a refusal and a failed nonblocking connect may not
    // wake WSAPoll or set SO_ERROR (net_windows.rs), so there the relay's connect
    // deadline ends it ("connect timed out"): the poll gets the real clock, and the test
    // waits past CONNECT_US. Run 46188133816 polled at 0 and never reached the deadline;
    // run 46206345480 reached it, but getpeername said connected, so the relay went Open
    // (sys::stream_connected now asks SO_CONNECT_TIME there).
    let start = std::time::Instant::now();
    let bound = std::time::Duration::from_micros(CONNECT_US) + std::time::Duration::from_secs(5);
    let failed = loop {
        sys::wait_ready(&[(relay.raw(), relay.wants_write())], 50);
        let now_us = u64::try_from(start.elapsed().as_micros()).unwrap_or(u64::MAX);
        if let Err(why) = relay.poll(now_us) {
            break why;
        }
        assert!(start.elapsed() < bound, "never failed");
    };
    assert!(failed.starts_with("connect"), "{failed}");
    if let Ok(mut late) = StreamRelay::connect(addr, None, 0) {
        assert_eq!(late.poll(CONNECT_US).map_err(|e| e.contains("connect")), Err(true));
    }
}

#[test]
fn a_tcp_relay_writes_framed_messages_and_reads_split_ones() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let mut relay = StreamRelay::connect(listener.local_addr().unwrap(), None, 0).unwrap();
    let (mut server, _) = listener.accept().unwrap();
    let start = std::time::Instant::now();
    while !relay.is_ready() {
        sys::wait_ready(&[(relay.raw(), relay.wants_write())], 50);
        relay.poll(1).unwrap();
        assert!(start.elapsed() < std::time::Duration::from_secs(5), "never connected");
    }
    assert_eq!(relay.send(&channel_data(0x4000, &[1, 2, 3])), Some(8));
    let mut got = [0u8; 8];
    server.read_exact(&mut got).unwrap();
    assert_eq!(got, [0x40, 0x00, 0x00, 0x03, 1, 2, 3, 0]);
    // The server's two messages arrive in three writes, cut mid-header.
    let mut wire = Vec::new();
    frame(&stun(0x01, 4), &mut wire);
    frame(&channel_data(0x4000, &[8; 6]), &mut wire);
    server.write_all(&wire[..2]).unwrap();
    server.flush().unwrap();
    let mut seen = Vec::new();
    relay.read(|m| seen.push(m.to_vec())).unwrap();
    server.write_all(&wire[2..27]).unwrap();
    server.write_all(&wire[27..]).unwrap();
    let start = std::time::Instant::now();
    while seen.len() < 2 && start.elapsed() < std::time::Duration::from_secs(5) {
        sys::wait_ready(&[(relay.raw(), false)], 50);
        relay.read(|m| seen.push(m.to_vec())).unwrap();
    }
    assert_eq!(seen, vec![stun(0x01, 4), channel_data(0x4000, &[8; 6])]);
    drop(server);
    let start = std::time::Instant::now();
    let ended = loop {
        sys::wait_ready(&[(relay.raw(), false)], 50);
        if let Err(why) = relay.read(|_| {}) {
            break why;
        }
        assert!(start.elapsed() < std::time::Duration::from_secs(5), "close never seen");
    };
    assert!(ended.contains("closed"), "{ended}");
}

#[test]
fn a_tls_stream_relay_negotiates_x25519mlkem768_and_handles_hrr() {
    use rustls::NamedGroup;
    use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};

    // Minimal DER helpers for a runtime-generated self-signed Ed25519 X.509v3 test certificate
    // (no static key in git, no rcgen dev-dependency added to cmux-rd-host).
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
    fn generate_ed25519_cert(
        provider: &rustls::crypto::CryptoProvider,
        cn: &str,
        ca: Option<(&rustls::sign::CertifiedKey, &[u8])>,
    ) -> (Vec<u8>, PrivateKeyDer<'static>, Vec<u8>) {
        // Generate an Ed25519 key through rustls's aws-lc-rs key provider? We only need a test
        // cert signed by a fresh key: derive a valid Ed25519 PKCS#8 key from getrandom bytes.
        // Wait: rustls-aws-lc-rs exposes SigningKey; build a deterministic-free 32-byte seed.
        let mut seed = [0u8; 32];
        provider.secure_random.fill(&mut seed).unwrap();
        // RFC 8410 Ed25519 PKCS#8 v1 wrapper around 32-byte seed.
        let mut pkcs8 = vec![
            0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22,
            0x04, 0x20,
        ];
        pkcs8.extend_from_slice(&seed);
        let key_der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(pkcs8));
        let signing = provider.key_provider.load_private_key(key_der.clone_key()).unwrap();
        let spki = signing.public_key().unwrap().as_ref().to_vec();
        let ed25519_alg = der_tlv(0x30, &[0x06, 0x03, 0x2b, 0x65, 0x70]);
        let name = der_seq(&[der_tlv(
            0x31,
            &der_seq(&[der_tlv(0x06, &[0x55, 0x04, 0x03]), der_tlv(0x0c, cn.as_bytes())]),
        )]);
        let issuer_name = ca.map_or_else(|| name.clone(), |(_, n)| n.to_vec());
        let validity =
            der_seq(&[der_tlv(0x17, b"200101000000Z"), der_tlv(0x18, b"20990101000000Z")]);
        let is_ca = ca.is_none();
        let mut exts = Vec::new();
        // BasicConstraints (critical)
        let bc_val = if is_ca { der_seq(&[der_tlv(0x01, &[0xff])]) } else { der_seq(&[]) };
        exts.push(der_seq(&[
            der_tlv(0x06, &[0x55, 0x1d, 0x13]),
            der_tlv(0x01, &[0xff]),
            der_tlv(0x04, &bc_val),
        ]));
        // KeyUsage (critical): keyCertSign+cRLSign for CA, digitalSignature for leaf
        let ku = if is_ca { vec![0x03, 0x02, 0x01, 0x06] } else { vec![0x03, 0x02, 0x07, 0x80] };
        exts.push(der_seq(&[
            der_tlv(0x06, &[0x55, 0x1d, 0x0f]),
            der_tlv(0x01, &[0xff]),
            der_tlv(0x04, &ku),
        ]));
        if !is_ca {
            // SAN: DNS:localhost, IP:127.0.0.1
            let san = der_seq(&[der_tlv(0x82, b"localhost"), der_tlv(0x87, &[127, 0, 0, 1])]);
            exts.push(der_seq(&[der_tlv(0x06, &[0x55, 0x1d, 0x11]), der_tlv(0x04, &san)]));
            // EKU: serverAuth
            let eku = der_seq(&[der_tlv(0x06, &[0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])]);
            exts.push(der_seq(&[der_tlv(0x06, &[0x55, 0x1d, 0x25]), der_tlv(0x04, &eku)]));
        }
        let tbs = der_seq(&[
            der_tlv(0xa0, &[0x02, 0x01, 0x02]), // v3
            der_tlv(0x02, &[if is_ca { 1 } else { 2 }]),
            ed25519_alg.clone(),
            issuer_name,
            validity,
            name.clone(),
            spki,
            der_tlv(0xa3, &der_seq(&exts)),
        ]);
        let signer = match ca {
            Some((ca_ck, _)) => {
                ca_ck.key.choose_scheme(&[rustls::SignatureScheme::ED25519]).unwrap()
            }
            None => signing.choose_scheme(&[rustls::SignatureScheme::ED25519]).unwrap(),
        };
        let sig = signer.sign(&tbs).unwrap();
        let cert = der_seq(&[tbs, ed25519_alg, der_bitstring(&sig)]);
        (cert, key_der, name)
    }

    let pq_provider = rustls::crypto::aws_lc_rs::default_provider();
    let (ca_der, ca_key, ca_name) = generate_ed25519_cert(&pq_provider, "cmux-rd-test-ca", None);
    let ca_ck = rustls::sign::CertifiedKey::from_der(
        vec![CertificateDer::from(ca_der.clone())],
        ca_key,
        &pq_provider,
    )
    .unwrap();
    let (leaf_der, leaf_key, _) =
        generate_ed25519_cert(&pq_provider, "localhost", Some((&ca_ck, &ca_name)));

    let mut roots = rustls::RootCertStore::empty();
    roots.add(CertificateDer::from(ca_der)).unwrap();
    let client_cfg = client_config_with_roots(roots).unwrap();

    let mut classical_only = rustls::crypto::aws_lc_rs::default_provider();
    classical_only.kx_groups.retain(|g| g.name() == NamedGroup::X25519);

    for (server_provider, expected_group) in [
        (rustls::crypto::aws_lc_rs::default_provider(), NamedGroup::X25519MLKEM768),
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
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        let server_thread = std::thread::spawn(move || {
            let (mut tcp, _) = listener.accept().unwrap();
            let mut conn = rustls::ServerConnection::new(server_cfg).unwrap();
            conn.complete_io(&mut tcp).unwrap();
            let group = conn.negotiated_key_exchange_group().map(|g| g.name());
            let mut tls = rustls::Stream::new(&mut conn, &mut tcp);
            let mut buf = [0u8; 8];
            tls.read_exact(&mut buf).unwrap();
            tls.write_all(&buf).unwrap();
            tls.flush().unwrap();
            // Keep the TLS stream open until the nonblocking client finishes reading the echo.
            let _ = done_rx.recv();
            group
        });

        let mut relay =
            StreamRelay::connect_with(addr, Some("localhost"), Some(client_cfg.clone()), 0)
                .unwrap();
        let start = std::time::Instant::now();
        while !relay.is_ready() {
            sys::wait_ready(&[(relay.raw(), relay.wants_write())], 50);
            relay.poll(1).unwrap();
            relay.read(|_| {}).unwrap();
            assert!(start.elapsed() < std::time::Duration::from_secs(5), "TLS handshake timed out");
        }
        let client_group =
            relay.tls.as_ref().unwrap().negotiated_key_exchange_group().map(|g| g.name());
        assert_eq!(relay.send(&channel_data(0x4000, &[1, 2, 3])), Some(8));
        let mut echoed = Vec::new();
        while echoed.is_empty() && start.elapsed() < std::time::Duration::from_secs(5) {
            sys::wait_ready(&[(relay.raw(), relay.wants_write())], 50);
            relay.poll(1).unwrap();
            relay.read(|m| echoed.push(m.to_vec())).unwrap();
        }
        let _ = done_tx.send(());
        assert_eq!(echoed, vec![channel_data(0x4000, &[1, 2, 3])]);
        let server_group = server_thread.join().unwrap();
        assert_eq!(client_group, Some(expected_group));
        assert_eq!(server_group, Some(expected_group));
    }
}
