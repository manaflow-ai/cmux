//! cmux server and VM software, pure core (plans/cmux-next/server.md).
//!
//! Every function here is pure: no file system, network, process, clock or
//! random source. Callers pass `now`, random bytes, environment values and
//! probe facts. The I/O crate (`cmux-server`) applies the plans this crate
//! returns: it writes the files, runs the argv lists and posts the feed items.
//!
//! Modules:
//! - [`layout`]: install mode x platform to paths (server.md 4.3).
//! - [`access`]: required owners, modes and ACLs of those paths.
//! - [`ports`]: the install's port block (server.md 8.2).
//! - [`pg`]: the Postgres cluster plan and per-app provisioning (server.md 8).
//! - [`pairing`]: pairing code, fingerprint words and QR payload (server.md 6.2).
//! - [`health`]: facts to alerts and feed posts, fix descriptors (server.md 9).
//! - [`units`]: systemd, launchd and Windows service definitions (server.md 4.3).
//! - [`manifest`]: signed channel manifest verification (server.md 4.2).
//! - [`catalog`]: the `server.*` operations as static data (server.md 13).
//! - [`reexec`]: the one re-exec into a newer staged `cmux` (decision SV-R2).
//! - `install_key`: a Cloud machine's ES256 install key (the caller
//!   passes the random source).
//! - [`role`]: the role trait and lifecycle events `cmux host run`
//!   supervises (lane 1 vm-image.md 6.3).
//! - [`update_pending`]: the Linux package's "update pending" marker and its status field.
//! - [`role_spec`] and [`role_proc`]: process roles from `server.json`
//!   and their restart and health reducer (server.md 5.1).

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit
    )
)]

pub mod access;
pub mod catalog;
pub mod health;
#[cfg(feature = "signing")]
pub mod install_key;
pub mod layout;
pub mod manifest;
pub mod pairing;
pub mod pg;
pub mod platform;
pub mod ports;
pub mod reexec;
pub mod role;
pub mod role_proc;
pub mod role_spec;
pub mod units;
pub mod update_pending;

pub use platform::{HostPath, InstallMode, Platform};

#[cfg(test)]
mod wave38c_parity_tests {
    use base64::Engine as _;
    use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD as B64};
    use hmac::{Hmac, Mac};
    use serde_json::json;
    use sha2::{Digest, Sha256};

    use crate::manifest::{parse_rfc3339_utc_ms, parse_version};
    use crate::pairing::{self, ALPHABET, PairingCode, decode_symbol, encode_bits};
    use crate::pg::{
        AppDb, AppId, ClusterSpec, DbMode, PgPlan, SCRAM_ITERATIONS, admin_pgpass_line,
        password_from_random, pgpass_line, quote_ident, quote_literal, scram_verifier,
    };
    use crate::platform::{HostPath, InstallMode, Platform};

    fn fnv1a(bytes: &[u8]) -> u64 {
        let mut h = 0xcbf29ce484222325u64;
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x100000001b3);
        }
        h
    }

    fn ref_scram_verifier(password: &str, salt: &[u8; 16], iterations: u32) -> Option<String> {
        type HmacSha256 = Hmac<Sha256>;
        if iterations == 0 || !password.bytes().all(|b| (0x20..0x7f).contains(&b)) {
            return None;
        }
        let hmac = |k: &[u8], d: &[u8]| -> [u8; 32] {
            let mut m = HmacSha256::new_from_slice(k).unwrap();
            m.update(d);
            m.finalize().into_bytes().into()
        };
        let mut first = salt.to_vec();
        first.extend_from_slice(&1u32.to_be_bytes());
        let mut u = hmac(password.as_bytes(), &first);
        let mut salted = u;
        for _ in 1..iterations {
            u = hmac(password.as_bytes(), &u);
            for (o, x) in salted.iter_mut().zip(u.iter()) {
                *o ^= x;
            }
        }
        let client_key = hmac(&salted, b"Client Key");
        let stored_key = Sha256::digest(client_key);
        let server_key = hmac(&salted, b"Server Key");
        Some(format!(
            "SCRAM-SHA-256${iterations}:{}${}:{}",
            STANDARD.encode(salt),
            STANDARD.encode(stored_key),
            STANDARD.encode(server_key)
        ))
    }

    #[test]
    fn scram_and_pgpass_parity() {
        let mut hash_fast = 0xcbf29ce484222325u64;
        let mut hash_ref = 0xcbf29ce484222325u64;
        for seed in 0u8..8 {
            let random: [u8; 32] =
                std::array::from_fn(|i| seed.wrapping_mul(31).wrapping_add(i as u8));
            let fast_pw = password_from_random(&random);
            let ref_pw: String = random.iter().map(|b| format!("{b:02x}")).collect();
            assert_eq!(fast_pw, ref_pw);
            hash_fast ^= fnv1a(fast_pw.as_bytes());
            hash_ref ^= fnv1a(ref_pw.as_bytes());

            let salt: [u8; 16] = std::array::from_fn(|i| seed.wrapping_add(i as u8 * 7));
            let iters = if seed == 0 { SCRAM_ITERATIONS } else { u32::from(seed) * 17 };
            let fast_v = scram_verifier(&fast_pw, &salt, iters).unwrap();
            let ref_v = ref_scram_verifier(&ref_pw, &salt, iters).unwrap();
            assert_eq!(fast_v, ref_v);
            hash_fast ^= fnv1a(fast_v.as_bytes());
            hash_ref ^= fnv1a(ref_v.as_bytes());
        }
        assert_eq!(hash_fast, hash_ref);
        assert!(scram_verifier("abc", &[0; 16], 0).is_none());
        assert!(scram_verifier("ab\nc", &[0; 16], 1).is_none());

        for pw in ["plain", r"a\b:c", r"\\::\", ""] {
            assert_eq!(
                admin_pgpass_line(pw),
                format!("*:*:*:cmux_admin:{}\n", pw.replace('\\', "\\\\").replace(':', "\\:"))
            );
            for mode in [DbMode::Database, DbMode::Schema] {
                let app = AppDb { id: AppId::parse("cmux_tasks").unwrap(), mode, tcp: false };
                let esc = |s: &str| s.replace('\\', "\\\\").replace(':', "\\:");
                assert_eq!(
                    pgpass_line(&app, pw),
                    format!("*:*:{}:{}:{}\n", esc(&app.database()), esc(&app.id.role()), esc(pw))
                );
            }
        }
    }

    #[test]
    fn ident_quote_and_url_parity() {
        let cases = [
            "cmux/tasks",
            "0abc/my-app",
            "publisher-with-a-very-long-name-1234567/super-long-app-name-987654321",
            "9publisher-long-name-01234567890123456/long-app-name-0123456789",
            "local/a",
        ];
        for id in cases {
            let fast = AppId::from_manifest_id(id).unwrap();
            let mut expected: String = id
                .to_ascii_lowercase()
                .chars()
                .map(|c| if matches!(c, '/' | '-' | '.') { '_' } else { c })
                .collect();
            if expected.starts_with(|c: char| c.is_ascii_digit()) {
                expected.insert_str(0, "a_");
            }
            if expected.len() > 40 {
                let d = Sha256::digest(id.as_bytes());
                let hex: String = d[..4].iter().map(|b| format!("{b:02x}")).collect();
                expected.truncate(31);
                expected.push('_');
                expected.push_str(&hex);
            }
            assert_eq!(fast.as_str(), expected);
            assert_eq!(fast.role(), format!("app_{expected}"));
            assert_eq!(fast.os_user(), format!("app-{expected}"));
        }

        for s in ["simple", "a\"b\"c", "a'b''c", "with\0nul", ""] {
            let exp_ident = if s.is_empty() || s.contains('\0') {
                None
            } else {
                Some(format!("\"{}\"", s.replace('"', "\"\"")))
            };
            let exp_lit =
                if s.contains('\0') { None } else { Some(format!("'{}'", s.replace('\'', "''"))) };
            assert_eq!(quote_ident(s), exp_ident);
            assert_eq!(quote_literal(s), exp_lit);
        }

        let plan = PgPlan::new(ClusterSpec {
            mode: InstallMode::User,
            platform: Platform::MacOs,
            pg_bin_dir: HostPath::unix_absolute(Platform::MacOs, "/opt/pg/bin".into()),
            data_dir: HostPath::unix_absolute(Platform::MacOs, "/Users/a/Library/pg".into()),
            socket_dir: HostPath::unix_absolute(Platform::MacOs, "/tmp/cmux 1+2".into()),
            port: 5439,
            cmux_bin: HostPath::unix_absolute(Platform::MacOs, "/opt/cmux/bin/cmux".into()),
            service_user: "alice".into(),
            admin_pwfile: Some(HostPath::unix_absolute(Platform::MacOs, "/tmp/pw".into())),
        })
        .unwrap();
        let db_app =
            AppDb { id: AppId::parse("cmux_tasks").unwrap(), mode: DbMode::Database, tcp: false };
        assert_eq!(
            plan.database_url(&db_app),
            "postgresql://app_cmux_tasks@/app_cmux_tasks?host=/tmp/cmux%201%2B2&port=5439"
        );
        let tcp_app =
            AppDb { id: AppId::parse("cmux_tasks").unwrap(), mode: DbMode::Schema, tcp: true };
        assert_eq!(
            plan.database_url(&tcp_app),
            "postgresql://app_cmux_tasks@127.0.0.1:5439/cmux_apps"
        );
    }

    #[test]
    fn pairing_base32_and_enrollment_parity() {
        for b in 0u8..=127 {
            let c = char::from(b);
            let ref_dec = match c {
                'O' => Some(0),
                'I' | 'L' => Some(1),
                'U' => None,
                _ => ALPHABET.iter().position(|s| *s as char == c).map(|p| p as u8),
            };
            assert_eq!(decode_symbol(c), ref_dec, "char {c:?}");
        }
        assert_eq!(decode_symbol('é'), None);

        let key = b"test-public-key-bytes-0123456789";
        let code = PairingCode::from_random([0x3d, 0xaa, 0x49, 0x97, 0x6d]);
        assert_eq!(code.as_str(), encode_bits(&[0x3d, 0xaa, 0x49, 0x97, 0x6d], 8));
        assert_eq!(code.to_string(), code.display());
        let qr = pairing::qr_payload(&code, key);
        assert_eq!(pairing::verify_qr_fp(&qr, key), Ok(code));
        assert_eq!(
            pairing::verify_qr_fp(&qr.to_lowercase().replace('0', "o").replace('1', "l"), key),
            Ok(code)
        );

        let x = B64.encode([0x11u8; 32]);
        let y = B64.encode([0x22u8; 32]);
        let jwk = json!({"kty": "EC", "crv": "P-256", "x": x, "y": y});
        let tp = pairing::enrollment::jwk_thumbprint(&jwk).unwrap();
        let canonical = format!(r#"{{"crv":"P-256","kty":"EC","x":"{x}","y":"{y}"}}"#);
        assert_eq!(tp, B64.encode(Sha256::digest(canonical.as_bytes())));
        assert_eq!(
            pairing::enrollment::fingerprint_words(&tp),
            Some(pairing::fingerprint_words(&B64.decode(&tp).unwrap()))
        );
    }

    #[test]
    fn manifest_time_and_version_parity() {
        let valid_ts = [
            ("1970-01-01T00:00:00Z", 0u64),
            ("2024-02-29T23:59:59.1Z", 1_709_251_199_100),
            ("2024-02-29T23:59:59.12Z", 1_709_251_199_120),
            ("2024-02-29T23:59:59.123456789Z", 1_709_251_199_123),
            ("2100-02-28T00:00:00Z", 4_107_456_000_000),
        ];
        for (s, expected) in valid_ts {
            assert_eq!(parse_rfc3339_utc_ms(s), Some(expected), "{s}");
        }
        for bad in [
            "1969-12-31T23:59:59Z",
            "2023-02-29T00:00:00Z",
            "2100-02-29T00:00:00Z",
            "2024-02-29T00:00:00.Z",
            "2024-02-29T00:00:00.1234567890Z",
            "2024-02-29T00:00:00+00:00",
            "2024/02/29T00:00:00Z",
        ] {
            assert_eq!(parse_rfc3339_utc_ms(bad), None, "{bad}");
        }
        assert_eq!(parse_version("0.71.0"), Some((0, 71, 0)));
        assert_eq!(parse_version("999999999.0.1"), Some((999_999_999, 0, 1)));
        assert_eq!(parse_version("1000000000.0.1"), None);
        assert_eq!(parse_version("1.2"), None);
        assert_eq!(parse_version("1.2.3.4"), None);
    }
}
