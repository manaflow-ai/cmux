//! Bit-exact oracle tests verifying every zero-regex matcher, `global_allow_fast`,
//! `entropy_fast`, and 2-way/4-way ILP `CompactDfa` against the original regex/scalar definitions.

use super::allow::{global_allow_fast, is_hex_or_uuid, is_placeholder_bytes};
use super::dfa::CompactDfa;
use super::fast::{BitSet, entropy_fast, max_impossible_len_for_gt};
use super::matchers::{
    find_cmux_api_key_headers, find_cmux_assignments, find_cmux_auth_headers, find_cmux_bearers,
    find_cmux_private_keys, find_cmux_url_credentials, find_data_uris,
};
use super::*;

#[test]
fn sensitive_field_name_matches_original_regex_oracle() {
    let orig = compile(
        r"(?i)(?:api[_-]?key|secret|token|passw(?:or)?d|credentials?|private[_-]?key|access[_-]?key|auth|cookie|key|pass)",
    )
    .expect("oracle regex compiles");
    let cases = [
        "",
        "a",
        "ab",
        "id",
        "type",
        "content",
        "message",
        "role",
        "model",
        "path",
        "key",
        "KEY",
        "KeY",
        "myKeyName",
        "api_key",
        "API-KEY",
        "apiKey",
        "private_key",
        "private-key",
        "privateKey",
        "access_key",
        "access-key",
        "accessKey",
        "secret",
        "CLIENT_SECRET",
        "token",
        "accessToken",
        "max_tokens",
        "pass",
        "PASS",
        "passwd",
        "password",
        "db_password",
        "bypass",
        "credential",
        "credentials",
        "USER_CREDENTIALS",
        "auth",
        "Authorization",
        "x-auth-header",
        "cookie",
        "Set-Cookie",
        "COOKIES",
        "ke",
        "aut",
        "pas",
        "toke",
        "secre",
        "cooki",
        "credentia",
        "akey",
        "key!",
        "🔑key",
        "étokenü",
        "0123456789",
        "___",
        "---",
        "a\x00key",
        "c\u{0080}ookie",
        "\u{00ff}pass",
    ];
    for case in cases {
        assert_eq!(
            sensitive_field_name(case),
            orig.is_match(case.as_bytes()),
            "mismatch on {case:?}"
        );
    }
}

#[test]
fn global_allow_fast_matches_gitleaks_global_allowlist_oracle() {
    let config: Config = toml::from_str(&GITLEAKS.inflate()).expect("gitleaks parses");
    let oracle = Allow::of(&config.allowlist).expect("global allowlist builds");
    assert!(RULES.fast_global_allow, "vendored gitleaks global allowlist should enable fast path");

    let cases = [
        "",
        "true",
        "TRUE",
        "true12345",
        "false",
        "FALSE",
        "prefixFalseSuffix",
        "null",
        "NULL",
        "1234null",
        "null1234",
        "aaaaaaa",
        "ZZZZ",
        "AaAaAa",
        "********",
        "........",
        "aaaab",
        "$1",
        "$12345",
        "${12}",
        "$FOO_BAR",
        "$foo_bar",
        "$Foo_Bar",
        "${FOO_BAR}",
        "${foo_bar}",
        "${}",
        "${12a}",
        "{{ env }}",
        "{{ foo.bar | baz() }}",
        "{{\t\t}}",
        "${{ secrets.API_KEY }}",
        "${{ env.TOKEN_1 }}",
        "${{ github.token }}",
        "${{ vars.MY_VAR }}",
        "${{ other.FOO }}",
        "%FOO_BAR%",
        "%foo%",
        "%Foo%",
        "%s",
        "%+d",
        "%0x",
        "%-X",
        "%z",
        "{}",
        "{0}",
        "{12}",
        "{123}",
        "@FOO_BAR@",
        "@foo@",
        "@Foo@",
        "/Users/alice/docs/file.txt",
        "/Users/bob123/a-b_c.d",
        "/Users//file",
        "/bin/sh",
        "/etc/hosts",
        "/home/dev/file",
        "/opt/app/bin",
        "/tmp/scratch.txt",
        "/usr/local/bin/rg",
        "/var/log/sys.log",
        "/var/",
        "prefix-014df517-39d1-4453-b7b3-9930c563627c-suffix",
        "xxABCDEFGHIJKLMNOPQRSTUVWXYZyy",
        "ghp_aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jSaZ3k",
        "sk-ant-api03-aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS",
        "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS",
    ];
    for case in cases {
        let b = case.as_bytes();
        assert_eq!(
            global_allow_fast(b),
            oracle.allows(b, b, b),
            "global_allow_fast mismatch on {case:?}"
        );
    }
}

#[test]
fn placeholder_and_id_and_data_uri_match_regex_oracles() {
    let re_ph = compile(
        r"^(?:\$\{\{.*|\$\{?(?:[A-Z_][A-Z0-9_]*|[a-z_][a-z0-9_]*)\}?|#\{[^}]*\}|\[[A-Za-z][A-Za-z .-]*\]?)$",
    )
    .expect("placeholder oracle");
    let re_cp = compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+(?:\(\))?$")
        .expect("code path oracle");
    let orig_placeholder = |value: &str| {
        let v = value.trim_matches(['"', '\'']);
        v.starts_with('<')
            || v.starts_with("&lt;")
            || v.ends_with(':')
            || v.chars().all(|c| c == '*' || c == 'x' || c == 'X')
            || re_ph.is_match(v.as_bytes())
            || re_cp.is_match(v.as_bytes())
    };
    for case in [
        "",
        "\"\"",
        "$TOKEN",
        "${TOKEN}",
        "${token_1}",
        "${Token}",
        "$TOKEN}",
        "${TOKEN",
        "${{ secrets.X }}",
        "${{ a\nb }}",
        "#{password}",
        "#{a}b}",
        "[secret]",
        "[Shopify",
        "[123]",
        "process.env.TOKEN",
        "config.get_token()",
        "a.b.c()",
        "a..b",
        "1a.b",
        "<your key>",
        "&lt;key&gt;",
        "Password:",
        "****xxxxXXXX",
        "$up3rS3cret9",
        "#h4sh-st4rt",
    ] {
        assert_eq!(
            is_placeholder_bytes(case.as_bytes()),
            orig_placeholder(case),
            "is_placeholder mismatch on {case:?}"
        );
    }

    let re_hex = compile(r"^[0-9a-fA-F]{7,128}$").expect("hex oracle");
    let re_uuid =
        compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
            .expect("uuid oracle");
    for case in [
        "".to_string(),
        "abcdef".to_string(),
        "abcdef0".to_string(),
        "a".repeat(128),
        "a".repeat(129),
        "550e8400-e29b-41d4-a716-446655440000".to_string(),
        "550E8400-E29B-41D4-A716-446655440000".to_string(),
        "550e8400xe29b-41d4-a716-446655440000".to_string(),
        "550e8400-e29b-41d4-a716-44665544000g".to_string(),
    ] {
        let b = case.as_bytes();
        assert_eq!(
            is_hex_or_uuid(b),
            re_hex.is_match(b) || re_uuid.is_match(b),
            "is_hex_or_uuid mismatch on {case:?}"
        );
    }

    let re_data =
        compile(r"data:[A-Za-z]+/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+").expect("data uri oracle");
    let sample = "a data:image/png;base64,iVBORw0KGgo== data:bad/x;base64, data:text/plain;base64,SGVsbG8= data:123/x;base64,AA==";
    let expected: Vec<Range<usize>> =
        re_data.find_iter(sample.as_bytes()).map(|m| m.range()).collect();
    assert_eq!(find_data_uris(sample.as_bytes()), expected);
}

#[test]
fn cmux_zero_regex_matchers_match_original_regex_oracles() {
    let run_oracle =
        |re: &Regex, group: usize, bytes: &[u8]| -> Vec<(Range<usize>, Range<usize>)> {
            let mut out = Vec::new();
            let mut locs = re.capture_locations();
            let num_groups = re.captures_len();
            let mut pos = 0;
            while pos <= bytes.len() {
                let Some(whole) = re.captures_read_at(&mut locs, bytes, pos) else { break };
                pos = if whole.end() > pos { whole.end() } else { pos + 1 };
                let wr = whole.range();
                let sr = match group {
                    0 => (1..num_groups)
                        .find_map(|g| locs.get(g).filter(|(s, e)| s < e).map(|(s, e)| s..e))
                        .unwrap_or_else(|| wr.clone()),
                    g => match locs.get(g) {
                        Some((s, e)) if s < e => s..e,
                        _ => continue,
                    },
                };
                out.push((wr, sr));
            }
            out
        };

    let pem_begin = concat!("-----BEGIN ", "RSA PRIVATE KEY-----");
    let pem_end = concat!("-----END ", "RSA PRIVATE KEY-----");
    let pem_re = compile(&format!(
        "{}{}{}",
        concat!("-----BEGIN ", "[A-Z0-9 ]*PRIVATE KEY-----(?s:.*?)"),
        concat!("(?:-----END ", "[A-Z0-9 ]*PRIVATE KEY-----"),
        r"|\z)"
    ))
    .expect("pem oracle");
    let pem_text = format!("x\n{pem_begin}\nAAA\n{pem_end}\ny\n{pem_begin}\ntruncated");
    let mut got = Vec::new();
    find_cmux_private_keys(pem_text.as_bytes(), |w, s| got.push((w, s)));
    assert_eq!(got, run_oracle(&pem_re, 0, pem_text.as_bytes()));

    let auth_re = compile(
        r"(?i)\b(?:proxy-)?authorization\s*[:=]\s*(?:bearer|basic|token|digest)\s+([A-Za-z0-9._~+/-]+=*)",
    )
    .expect("auth oracle");
    let auth_text = "Authorization: Bearer abc123==; Proxy-Authorization = Basic dXNlcjpwYXNz\x0bAuthorization: Digest tok_99 xauthorization: bearer no";
    got.clear();
    find_cmux_auth_headers(auth_text.as_bytes(), |w, s| got.push((w, s)));
    assert_eq!(got, run_oracle(&auth_re, 1, auth_text.as_bytes()));

    let bearer_re = compile(r"(?i)\bbearer\s+([A-Za-z0-9._~+/-]{16,}=*)").expect("bearer oracle");
    let bearer_text = "Bearer 0123456789abcdef== xbearer 0123456789abcdef bearer short123 BEARER\tAbCdEf0123456789";
    got.clear();
    find_cmux_bearers(bearer_text.as_bytes(), |w, s| got.push((w, s)));
    assert_eq!(got, run_oracle(&bearer_re, 1, bearer_text.as_bytes()));

    let ak_re = compile(
        r#"(?i)\b(?:x-api-key|api-key|x-auth-token)["']?\s*[:=]\s*["']?([A-Za-z0-9._~+/-]{8,})"#,
    )
    .expect("api-key-header oracle");
    let ak_text = r#"x-api-key: abcdef12 "API-KEY" = 'xyz987654' X-Auth-Token: short x-auth-token: 1234567890"#;
    got.clear();
    find_cmux_api_key_headers(ak_text.as_bytes(), |w, s| got.push((w, s)));
    assert_eq!(got, run_oracle(&ak_re, 1, ak_text.as_bytes()));

    let url_re =
        compile(r"\b[a-zA-Z][a-zA-Z0-9+.-]*://([^\s/?#@:]+:[^\s/?#@]+)@").expect("url oracle");
    let url_text = "https://u:p@host.com foo+bar://a:b@c 1bad://u:p@h _bad://u:p@h http://noauth/x https://x:y@z:80/p";
    got.clear();
    find_cmux_url_credentials(url_text.as_bytes(), |w, s| got.push((w, s)));
    assert_eq!(got, run_oracle(&url_re, 1, url_text.as_bytes()));

    let assign_re = compile(
        r#"(?i)\b[a-z0-9_-]*(?:api[_-]?key|secret|token|passw(?:or)?d|credentials?|private[_-]?key|access[_-]?key)[a-z0-9_-]*["']?\s*[=:]\s*(?:"([^"\s]{6,})"|'([^'\s]{6,})'|([^\s"',;]{6,}))"#,
    )
    .expect("assignment oracle");
    let assign_text = r#"API_KEY=abc12345 -token="quoted99" db_passwd:'single88' access-key: short privatekey = val_777777; a=b credential=x1y2z3w4"#;
    got.clear();
    find_cmux_assignments(assign_text.as_bytes(), |w, s| got.push((w, s)));
    assert_eq!(got, run_oracle(&assign_re, 0, assign_text.as_bytes()));
}

#[test]
fn entropy_fast_matches_reference_formula_and_min_len_bound() {
    let ref_entropy = |s: &[u8]| -> f64 {
        let mut counts = [0u32; 256];
        for &b in s {
            counts[usize::from(b)] += 1;
        }
        let n = s.len() as f64;
        counts.iter().filter(|&&c| c > 0).map(|&c| f64::from(c) / n).map(|p| -p * p.log2()).sum()
    };
    let long_skewed =
        [b'a'; 200].into_iter().chain(b"0123456789ABCDEF".iter().copied()).collect::<Vec<u8>>();
    let cases: &[&[u8]] = &[
        b"",
        b"a",
        b"aaaaaaaa",
        b"abababab",
        b"01234567",
        b"aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS",
        &long_skewed,
    ];
    for &c in cases {
        let diff = (entropy_fast(c) - ref_entropy(c)).abs();
        assert!(diff < 1e-12, "entropy diff {diff} on len={}", c.len());
    }
    assert_eq!(max_impossible_len_for_gt(3.5), 11);
    assert_eq!(max_impossible_len_for_gt(3.0), 7);
    assert_eq!(max_impossible_len_for_gt(0.0), 0);
}

#[test]
fn compact_dfa_ilp_splits_never_miss_boundary_keywords() {
    let pats = ["secret", "token", "github_pat_", "authorization", "api-key", "x-auth-token"];
    let dfa = CompactDfa::build(&pats).expect("compact dfa builds");
    for total_len in [0usize, 1, 15, 95, 96, 128, 160, 255, 256, 354, 355, 400, 1024] {
        for (pid, pat) in pats.iter().enumerate() {
            if pat.len() > total_len {
                continue;
            }
            // Place `pat` near every split boundary (start, 1/4, 1/2, 3/4, end).
            for &anchor in &[0, total_len / 4, total_len / 2, (total_len * 3) / 4, total_len] {
                let start = anchor.saturating_sub(pat.len() / 2).min(total_len - pat.len());
                let mut buf = vec![b' '; total_len];
                buf[start..start + pat.len()].copy_from_slice(pat.to_ascii_uppercase().as_bytes());
                let mut seen = BitSet::new(pats.len());
                let mut hits = Vec::new();
                dfa.scan_presence(&buf, &mut seen, &mut |id| hits.push(id));
                assert!(
                    hits.contains(&pid),
                    "scan_presence missed {pat:?} at start={start} in len={total_len}: {hits:?}"
                );
                let mut pos_hits = Vec::new();
                dfa.scan_with_positions_unordered(&buf, |id, s, e| pos_hits.push((id, s, e)));
                assert!(
                    pos_hits.contains(&(pid, start, start + pat.len())),
                    "scan_with_positions_unordered missed {pat:?} at start={start} in len={total_len}: {pos_hits:?}"
                );
            }
        }
    }
}
