//! Temporary Wave 44 interleaved 7-round release A/B benchmark (removed before push).

use std::hint::black_box;
use std::path::{Path, PathBuf};
use std::time::Instant;

use sha2::{Digest as _, Sha256};

use crate::repo_archive::branch_segment;
use crate::s3::{EMPTY_SHA256, Keys, authorization, hmac_sha256, sha256_hex};

fn median_ms(mut samples: Vec<f64>) -> f64 {
    samples.sort_by(|a, b| a.total_cmp(b));
    samples.get(samples.len() / 2).copied().unwrap_or(0.0)
}

fn bench_ab<T: PartialEq + std::fmt::Debug>(
    name: &str,
    rounds: usize,
    mut baseline: impl FnMut() -> T,
    mut optimized: impl FnMut() -> T,
) {
    let b0 = baseline();
    let o0 = optimized();
    assert_eq!(b0, o0, "{name}: parity mismatch");
    let mut base_ms = Vec::with_capacity(rounds);
    let mut opt_ms = Vec::with_capacity(rounds);
    for r in 0..rounds {
        if r % 2 == 0 {
            let t = Instant::now();
            let b = black_box(baseline());
            base_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            let t = Instant::now();
            let o = black_box(optimized());
            opt_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(b, o, "{name}: round {r} parity mismatch");
        } else {
            let t = Instant::now();
            let o = black_box(optimized());
            opt_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            let t = Instant::now();
            let b = black_box(baseline());
            base_ms.push(t.elapsed().as_secs_f64() * 1000.0);
            assert_eq!(b, o, "{name}: round {r} parity mismatch");
        }
    }
    let bm = median_ms(base_ms);
    let om = median_ms(opt_ms);
    let speedup = bm / om.max(1e-9);
    let pct = (1.0 - om / bm.max(1e-9)) * 100.0;
    println!(
        "BENCH {name}: base={bm:.3} ms  opt={om:.3} ms  speedup={speedup:.2}x ({pct:+.1}%)  parity=OK"
    );
}

fn legacy_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn legacy_canonical_path(path: &str) -> String {
    let mut out = String::new();
    for byte in path.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~' | b'/') {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    if out.is_empty() { "/".to_owned() } else { out }
}

fn legacy_authorization(
    keys: &Keys,
    region: &str,
    method: &str,
    path: &str,
    query: &str,
    headers: &[(String, String)],
) -> String {
    let mut sorted: Vec<(String, String)> = headers
        .iter()
        .map(|(name, value)| (name.to_ascii_lowercase(), value.trim().to_owned()))
        .collect();
    sorted.sort();
    let value_of = |wanted: &str| {
        sorted.iter().find(|(name, _)| name == wanted).map(|(_, value)| value.clone())
    };
    let date = value_of("x-amz-date").unwrap_or_default();
    let payload = value_of("x-amz-content-sha256").unwrap_or_else(|| EMPTY_SHA256.to_owned());
    let day = date.get(..8).unwrap_or_default();
    let signed: Vec<&str> = sorted.iter().map(|(name, _)| name.as_str()).collect();
    let signed = signed.join(";");
    let canonical_headers: String =
        sorted.iter().map(|(name, value)| format!("{name}:{value}\n")).collect();
    let canonical = format!(
        "{method}\n{}\n{query}\n{canonical_headers}\n{signed}\n{payload}",
        legacy_canonical_path(path)
    );
    let scope = format!("{day}/{region}/s3/aws4_request");
    let to_sign = format!(
        "AWS4-HMAC-SHA256\n{date}\n{scope}\n{}",
        legacy_hex(&Sha256::digest(canonical.as_bytes()))
    );
    let mut key = hmac_sha256(format!("AWS4{}", keys.secret_access_key).as_bytes(), day.as_bytes());
    for part in [region, "s3", "aws4_request"] {
        key = hmac_sha256(&key, part.as_bytes());
    }
    let signature = legacy_hex(&hmac_sha256(&key, to_sign.as_bytes()));
    format!(
        "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed}, Signature={signature}",
        keys.access_key_id
    )
}

fn legacy_branch_segment(branch: &str) -> String {
    let mut out = String::new();
    for byte in branch.bytes() {
        if byte.is_ascii_alphanumeric()
            || (byte == b'.' && branch.bytes().any(|b| b != b'.'))
            || byte == b'-'
            || byte == b'_'
        {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("~{byte:02X}"));
        }
    }
    out
}

fn legacy_dir_path(root: &Path, key: &[u8; 32]) -> PathBuf {
    let name = legacy_hex(key);
    let fan = name.get(..2).unwrap_or_default().to_owned();
    root.join(fan).join(name)
}

#[test]
fn wave44_ab_benchmarks() {
    let keys = Keys {
        access_key_id: "AKIAIOSFODNN7EXAMPLE".into(),
        secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".into(),
        session_token: None,
    };
    let headers = vec![
        ("host".into(), "bucket.s3.us-east-1.amazonaws.com".into()),
        ("x-amz-content-sha256".into(), EMPTY_SHA256.into()),
        ("x-amz-date".into(), "20261228T020000Z".into()),
        ("x-amz-server-side-encryption".into(), "AES256".into()),
    ];
    let path = "/objects/team-1/my repo/0123456789abcdef0123456789abcdef01234567";

    bench_ab(
        "s3_authorization_50k",
        7,
        || {
            let mut last = String::new();
            for _ in 0..50_000 {
                last = legacy_authorization(&keys, "us-east-1", "GET", path, "", &headers);
            }
            last
        },
        || {
            let mut last = String::new();
            for _ in 0..50_000 {
                last = authorization(&keys, "us-east-1", "GET", path, "", &headers);
            }
            last
        },
    );

    let payloads: [&[u8]; 4] = [
        b"blob payload 0 with representative content",
        b"blob payload 1 with representative content",
        b"blob payload 2 with representative content",
        b"blob payload 3 with representative content",
    ];
    bench_ab(
        "s3_sha256_hex_100k",
        7,
        || {
            let mut acc = 0usize;
            for i in 0..100_000usize {
                let h = legacy_hex(&Sha256::digest(payloads[i & 3]));
                acc = acc.wrapping_add(h.as_bytes().first().copied().unwrap_or(0) as usize);
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for i in 0..100_000usize {
                let h = sha256_hex(payloads[i & 3]);
                acc = acc.wrapping_add(h.as_bytes().first().copied().unwrap_or(0) as usize);
            }
            acc
        },
    );

    let branches = [
        "feat-cmux-next",
        "lane/rust-perf.wave44.v2/with space#1",
        "release/2026.12.28-rc.1",
        "...",
    ];
    bench_ab(
        "repo_archive_branch_segment_100k",
        7,
        || {
            let mut acc = 0usize;
            for i in 0..100_000usize {
                let s = legacy_branch_segment(branches[i & 3]);
                acc = acc.wrapping_add(s.len());
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for i in 0..100_000usize {
                let s = branch_segment(branches[i & 3]);
                acc = acc.wrapping_add(s.len());
            }
            acc
        },
    );

    let root = Path::new("/var/cache/cmux-projection/team-alpha");
    let keys_32: [[u8; 32]; 4] = [
        Sha256::digest(b"a").into(),
        Sha256::digest(b"b").into(),
        Sha256::digest(b"c").into(),
        Sha256::digest(b"d").into(),
    ];
    bench_ab(
        "shared_cas_hex_path_200k",
        7,
        || {
            let mut acc = 0usize;
            for i in 0..200_000usize {
                let p = legacy_dir_path(root, &keys_32[i & 3]);
                acc = acc.wrapping_add(p.as_os_str().len());
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for i in 0..200_000usize {
                let buf = crate::hex_32_buf(&keys_32[i & 3]);
                let name = std::str::from_utf8(&buf).unwrap_or_default();
                let fan = name.get(..2).unwrap_or_default();
                let p = root.join(fan).join(name);
                acc = acc.wrapping_add(p.as_os_str().len());
            }
            acc
        },
    );

    let hex_samples: Vec<String> = keys_32.iter().map(|k| crate::hex_lower(k)).collect();
    bench_ab(
        "overlay_unhex_32_200k",
        7,
        || {
            let mut acc = 0usize;
            for i in 0..200_000usize {
                let s = hex_samples[i & 3].as_str();
                let mut hash = [0u8; 32];
                for (at, byte) in hash.iter_mut().enumerate() {
                    if let Some(pair) = s.get(at * 2..at * 2 + 2)
                        && let Ok(v) = u8::from_str_radix(pair, 16)
                    {
                        *byte = v;
                    }
                }
                acc = acc.wrapping_add(usize::from(hash[0]));
            }
            acc
        },
        || {
            let mut acc = 0usize;
            for i in 0..200_000usize {
                if let Some(hash) = crate::unhex_32(&hex_samples[i & 3]) {
                    acc = acc.wrapping_add(usize::from(hash[0]));
                }
            }
            acc
        },
    );
}
