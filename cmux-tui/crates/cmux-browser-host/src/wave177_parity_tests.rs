use std::sync::Arc;
use std::time::Instant;

use base64::Engine;
use url::Url;

use crate::egress_scope::EgressRule;
use crate::egress_services::parse_listening;
use crate::provider::{Frame, FrameDecoder, write_frame};
use crate::secrets::Masker;

#[test]
fn literal_refusal_case_insensitive_metadata_and_ip_literals() {
    let rule = EgressRule::new(Vec::new(), Arc::new(|_, _| Vec::new()))
        .with_service_check(Arc::new(|_| None));
    for raw in [
        "http://METADATA.GOOGLE.INTERNAL/computeMetadata/v1/",
        "https://metadata.google.internal./x",
        "http://Metadata.Goog./v1",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.1:8080/",
        "http://[fd00::1]:8080/",
    ] {
        let url = Url::parse(raw).unwrap();
        assert!(rule.literal_refusal(&url).is_some(), "expected refusal for {raw}");
    }
    let ok = Url::parse("https://Example.COM/path").unwrap();
    assert!(rule.literal_refusal(&ok).is_none());
}

#[test]
fn parse_listening_matches_tcp_table_without_vec_alloc() {
    let table = concat!(
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
        "   0: 0100007F:2382 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 123456 1 000\n",
        "   1: 0100007F:2382 0100007F:C001 01 00000000:00000000 00:00000000 00000000  1000        0 999999 1 000\n",
        "   2: 00000000:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 555555 1 000\n",
        "   3: 00000000000000000000000001000000:2382 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 777777 1 000\n",
        "   4: malformed_short_line\n",
    );
    assert_eq!(parse_listening(table, 9090), vec![123456, 777777]);
    assert_eq!(parse_listening(table, 8080), vec![555555]);
    assert!(parse_listening(table, 1234).is_empty());
}

#[test]
fn stream_masker_cow_borrowed_and_owned_utf8_boundaries() {
    let masker = Masker::for_secrets([("TOKEN", "super-secret-value-123")].into_iter());
    let mut stream = masker.stream();
    let mut out = String::new();
    for chunk in [
        "hello 世界 — prefix ",
        "with no secrets yet ",
        "and now super-sec",
        "ret-value-123 tail ✨!",
    ] {
        out.push_str(&stream.write(chunk));
    }
    out.push_str(&stream.finish());
    assert!(!out.contains("super-secret-value-123"));
    assert!(out.contains("<secret:TOKEN>"));
    assert!(out.starts_with("hello 世界 — prefix with no secrets yet and now "));
    assert!(out.ends_with(" tail ✨!"));
}

#[test]
fn frame_decoder_clears_exact_frame_and_drains_pipelined_frames() {
    let f1 = Frame::HelloAck { agent_bundle: "one".into(), agent_bundle_sha: "sha1".into() };
    let f2 = Frame::HelloAck { agent_bundle: "two".into(), agent_bundle_sha: "sha2".into() };
    let mut single = Vec::new();
    write_frame(&mut single, &f1).unwrap();
    let mut dec = FrameDecoder::default();
    dec.push(&single);
    assert!(matches!(
        dec.next_frame().unwrap(),
        Some(Frame::HelloAck { agent_bundle, .. }) if agent_bundle == "one"
    ));
    assert!(dec.next_frame().unwrap().is_none());

    let mut both = Vec::new();
    write_frame(&mut both, &f1).unwrap();
    write_frame(&mut both, &f2).unwrap();
    dec.push(&both);
    assert!(matches!(
        dec.next_frame().unwrap(),
        Some(Frame::HelloAck { agent_bundle, .. }) if agent_bundle == "one"
    ));
    assert!(matches!(
        dec.next_frame().unwrap(),
        Some(Frame::HelloAck { agent_bundle, .. }) if agent_bundle == "two"
    ));
    assert!(dec.next_frame().unwrap().is_none());
}

#[test]
#[ignore = "manual microbenchmark"]
fn bench_wave177_hot_paths() {
    // 1. parse_listening old (Vec<&str> per line) vs new (iterator nth)
    let mut table = String::from(
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n",
    );
    for i in 0..64u32 {
        let port = if i % 8 == 0 { 0x2382 } else { 0x1000 + i };
        let st = if i % 2 == 0 { "0A" } else { "01" };
        table.push_str(&format!(
            "  {i:2}: 0100007F:{port:04X} 00000000:0000 {st} 00000000:00000000 00:00000000 00000000  1000        0 {} 1 000\n",
            100_000 + i
        ));
    }
    let old_parse = |tbl: &str, port: u16| -> Vec<u64> {
        tbl.lines()
            .skip(1)
            .filter_map(|line| {
                let fields: Vec<&str> = line.split_whitespace().collect();
                let local = *fields.get(1)?;
                let local_port = u16::from_str_radix(local.rsplit(':').next()?, 16).ok()?;
                if local_port != port || *fields.get(3)? != "0A" {
                    return None;
                }
                fields.get(9)?.parse().ok()
            })
            .collect()
    };
    let iters = 20_000;
    let t0 = Instant::now();
    let mut acc = 0usize;
    for _ in 0..iters {
        acc = acc.wrapping_add(old_parse(&table, 9090).len());
    }
    let old_parse_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let t1 = Instant::now();
    for _ in 0..iters {
        acc = acc.wrapping_add(parse_listening(&table, 9090).len());
    }
    let new_parse_ms = t1.elapsed().as_secs_f64() * 1000.0;

    // 2. StreamMasker::write on clean chunks (old Cow::into_owned + 2 String allocs vs new Cow::Borrowed)
    let masker =
        Masker::for_secrets([("API_KEY", "dummy-secret-token-0123456789abcdef")].into_iter());
    let chunk = "GET /v1/items?page=1 HTTP/1.1 200 OK content-type: application/json\n";
    let t2 = Instant::now();
    let mut old_pending = String::new();
    for _ in 0..100_000 {
        old_pending.push_str(chunk);
        let keep = 33usize;
        let masked = masker.mask(&old_pending).into_owned();
        let mut cut = masked.len().saturating_sub(keep);
        while !masked.is_char_boundary(cut) {
            cut -= 1;
        }
        old_pending = masked[cut..].to_owned();
        acc = acc.wrapping_add(masked[..cut].to_owned().len());
    }
    let old_stream_ms = t2.elapsed().as_secs_f64() * 1000.0;
    let mut stream = masker.stream();
    let t3 = Instant::now();
    for _ in 0..100_000 {
        acc = acc.wrapping_add(stream.write(chunk).len());
    }
    let new_stream_ms = t3.elapsed().as_secs_f64() * 1000.0;

    // 3. png_size prefix decode: old Vec::with_capacity(24) vs new stack [u8; 24]
    let mut png = [0u8; 32];
    png[..8].copy_from_slice(&[137, 80, 78, 71, 13, 10, 26, 10]);
    png[12..16].copy_from_slice(b"IHDR");
    png[16..20].copy_from_slice(&1920u32.to_be_bytes());
    png[20..24].copy_from_slice(&1080u32.to_be_bytes());
    let encoded = base64::engine::general_purpose::STANDARD.encode(png);
    let old_png_size = |b64: &str| -> Option<(u32, u32)> {
        let prefix = b64.as_bytes().get(..32)?;
        let mut bytes = Vec::with_capacity(24);
        for chunk in prefix.chunks(4) {
            let mut v: u32 = 0;
            for &b in chunk {
                let d = match b {
                    b'A'..=b'Z' => b - b'A',
                    b'a'..=b'z' => b - b'a' + 26,
                    b'0'..=b'9' => b - b'0' + 52,
                    b'+' => 62,
                    b'/' => 63,
                    _ => return None,
                };
                v = (v << 6) | u32::from(d);
            }
            bytes.extend_from_slice(&[(v >> 16) as u8, (v >> 8) as u8, v as u8]);
        }
        if bytes.len() < 24 || &bytes[12..16] != b"IHDR" {
            return None;
        }
        Some((
            u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]),
            u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]),
        ))
    };
    let t4 = Instant::now();
    for _ in 0..500_000 {
        let (w, h) = old_png_size(&encoded).unwrap();
        acc = acc.wrapping_add((w + h) as usize);
    }
    let old_png_ms = t4.elapsed().as_secs_f64() * 1000.0;
    let t5 = Instant::now();
    for _ in 0..500_000 {
        let prefix = encoded.as_bytes().get(..32).unwrap();
        let mut bytes = [0u8; 24];
        for (c, dst) in prefix.chunks_exact(4).zip(bytes.chunks_exact_mut(3)) {
            let mut v: u32 = 0;
            for &b in c {
                let d = match b {
                    b'A'..=b'Z' => b.wrapping_sub(b'A'),
                    b'a'..=b'z' => b.wrapping_sub(b'a').wrapping_add(26),
                    b'0'..=b'9' => b.wrapping_sub(b'0').wrapping_add(52),
                    b'+' => 62,
                    _ => 63,
                };
                v = (v << 6) | u32::from(d);
            }
            dst.copy_from_slice(&[(v >> 16) as u8, (v >> 8) as u8, v as u8]);
        }
        let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        acc = acc.wrapping_add((w + h) as usize);
    }
    let new_png_ms = t5.elapsed().as_secs_f64() * 1000.0;

    // 4. literal_refusal per-request hostname check (old .to_ascii_lowercase() vs new zero-alloc)
    let rule = EgressRule::new(Vec::new(), Arc::new(|_, _| Vec::new()))
        .with_service_check(Arc::new(|_| None));
    let urls: Vec<Url> = [
        "https://api.example.com/v1/users",
        "https://cdn.static.org/assets/app.js",
        "https://docs.example.org/guide/index.html",
        "https://sub.domain.test/page",
    ]
    .into_iter()
    .map(|u| Url::parse(u).unwrap())
    .collect();
    let t6 = Instant::now();
    for _ in 0..500_000 {
        for u in &urls {
            let host = u.host_str().unwrap().trim_end_matches('.').to_ascii_lowercase();
            let hit =
                matches!(host.as_str(), "metadata.google.internal" | "metadata.goog" | "metadata");
            acc = acc.wrapping_add(usize::from(hit));
        }
    }
    let old_meta_ms = t6.elapsed().as_secs_f64() * 1000.0;
    let t7 = Instant::now();
    for _ in 0..500_000 {
        for u in &urls {
            acc = acc.wrapping_add(usize::from(rule.literal_refusal(u).is_some()));
        }
    }
    let new_meta_ms = t7.elapsed().as_secs_f64() * 1000.0;

    println!(
        "BENCH parse_listening: old={old_parse_ms:.2}ms new={new_parse_ms:.2}ms speedup={:.2}x",
        old_parse_ms / new_parse_ms
    );
    println!(
        "BENCH stream_masker_write: old={old_stream_ms:.2}ms new={new_stream_ms:.2}ms speedup={:.2}x",
        old_stream_ms / new_stream_ms
    );
    println!(
        "BENCH png_size_prefix: old={old_png_ms:.2}ms new={new_png_ms:.2}ms speedup={:.2}x",
        old_png_ms / new_png_ms
    );
    println!(
        "BENCH literal_refusal: old={old_meta_ms:.2}ms new={new_meta_ms:.2}ms speedup={:.2}x (acc={acc})",
        old_meta_ms / new_meta_ms
    );
}
