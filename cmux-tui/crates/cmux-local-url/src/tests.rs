use std::sync::LazyLock;

use regex_automata::meta;

use super::*;

static ADDRESS_REF: LazyLock<meta::Regex> = LazyLock::new(|| {
    meta::Regex::new(
        r"(?i)(?P<scheme>https?://)?(?P<host>localhost|127(?:\.\d{1,3}){3}|0\.0\.0\.0|\[::1?\]|\[::ffff:127(?:\.\d{1,3}){3}\]|\*):(?P<port>\d{1,5})\b(?P<path>/[^\s'\x22<>()\[\],]*)?",
    )
    .expect("reference regex compiles")
});

fn candidates_ref(text: &str) -> Vec<Candidate> {
    let address = &*ADDRESS_REF;
    let mut found: Vec<Candidate> = Vec::new();
    let mut cache = address.create_cache();
    let mut capture = address.create_captures();
    let mut input = regex_automata::Input::new(text);
    let group = |capture: &regex_automata::util::captures::Captures, name: &str| {
        capture.get_group_by_name(name).and_then(|span| text.get(span.range()))
    };
    loop {
        address.search_captures_with(&mut cache, &input, &mut capture);
        let Some(whole) = capture.get_match() else { break };
        input.set_start(whole.end().max(whole.start() + 1));
        let Some(Ok(port)) = group(&capture, "port").map(str::parse::<u16>) else {
            continue;
        };
        if port == 0 {
            continue;
        }
        let Some(host) = group(&capture, "host").map(str::to_ascii_lowercase) else { continue };
        let scheme = group(&capture, "scheme").unwrap_or("http://");
        let path = group(&capture, "path").unwrap_or("/");
        let url_host = if host == "*" { "localhost" } else { host.as_str() };
        let url = format!("{}{url_host}:{port}{path}", scheme.to_ascii_lowercase());
        found.retain(|candidate| candidate.port != port);
        found.push(Candidate { port, host, url });
    }
    found.reverse();
    found.truncate(MAX_CANDIDATES);
    found
}

fn strip_ansi_ref(text: &str) -> Cow<'_, str> {
    if !text.contains('\x1b') {
        return Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\x1b' {
            out.push(c);
            continue;
        }
        match chars.next() {
            Some('[') => {
                for c in chars.by_ref() {
                    if ('@'..='~').contains(&c) {
                        break;
                    }
                }
            }
            Some(']' | 'P' | 'X' | '^' | '_') => {
                while let Some(c) = chars.next() {
                    if c == '\x07' {
                        break;
                    }
                    if c == '\x1b' {
                        if chars.peek() == Some(&'\\') {
                            chars.next();
                        }
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    Cow::Owned(out)
}

fn fnv1a_update(hash: &mut u64, bytes: &[u8]) {
    for &b in bytes {
        *hash ^= u64::from(b);
        *hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
}

fn hash_candidates(list: &[Candidate]) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for c in list {
        fnv1a_update(&mut h, &c.port.to_le_bytes());
        fnv1a_update(&mut h, c.host.as_bytes());
        fnv1a_update(&mut h, b"\x1f");
        fnv1a_update(&mut h, c.url.as_bytes());
        fnv1a_update(&mut h, b"\x1e");
    }
    h
}

struct XorShift64(u64);
impl XorShift64 {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    fn pick<'a>(&mut self, items: &[&'a str]) -> &'a str {
        items[(self.next() as usize) % items.len()]
    }
}

#[test]
fn strip_ansi_removes_color_and_title_escapes() {
    let vite = "  \x1b[32m➜\x1b[39m  \x1b[1mLocal\x1b[22m:   \x1b[36mhttp://localhost:\x1b[1m5173\x1b[22m/\x1b[39m";
    assert_eq!(strip_ansi(vite), "  ➜  Local:   http://localhost:5173/");
    assert_eq!(strip_ansi("\x1b]0;title\x07a\x1b]8;;x\x1b\\b\x1b=c"), "abc");
    assert_eq!(strip_ansi("cut \x1b[1"), "cut ");
    // DCS queries and APC graphics drop their payloads too.
    assert_eq!(strip_ansi("ready\x1bP$qm\x1b\\"), "ready");
    assert_eq!(strip_ansi("a\x1b_Gf=100;AAAA\x1b\\b\x1b^pm\x1b\\c"), "abc");
    assert!(matches!(strip_ansi("plain"), Cow::Borrowed("plain")));
}

#[test]
fn candidates_differential_parity_edge_cases_and_fuzz() {
    let cases = [
        "",
        "plain log line without any colons",
        "time 12:34:56 and foo:bar baz: 123",
        "http://localhost:5173/ and https://LOCALHOST:5173/app?a=1#h",
        "HTTP://127.0.0.1:8080/api (pid 1234) [::1]:3000 [::]:4000",
        "HTTPS://[::FFFF:127.0.0.1]:9000/x, http://0.0.0.0:8000/",
        "*:3000 *:00080/path localhost:00081",
        "localhost:0 localhost:65535 localhost:65536 localhost:99999",
        "localhost:123456 localhost:8080a localhost:8080_ localhost:8080é",
        "http://localhost:8080/http://localhost:9090",
        "http://localhost:0/http://localhost:8080",
        "http://localhost:99999/http://localhost:8080",
        "*:127.0.0.1:8080 127.0.0.0.0:8080 1270.0.0.0:8080 0127.0.0.1:8080",
        "xlocalhost:8080 http://http://localhost:8080 https://http://localhost:8081",
        "127.999.999.999:7777 127.0.0.1234:7778 127.0..1:7779",
        "http://localhost:3000/a\x0bb http://localhost:3001/a\x0cb http://localhost:3002/a\u{a0}b",
        "http://localhost:3003/café\u{3000}next (http://127.0.0.1:3004/ok), <http://0.0.0.0:3005/x>",
        "\"http://[::1]:3006/q\" 'http://[::]:3007/p' [http://[::ffff:127.12.34.56]:3008/r]",
    ];
    for case in cases {
        let got = candidates(case);
        let want = candidates_ref(case);
        assert_eq!(got, want, "mismatch on {case:?}");
        assert_eq!(hash_candidates(&got), hash_candidates(&want));
    }

    let mut rng = XorShift64(0x9e37_79b9_7f4a_7c15);
    let schemes = ["", "http://", "https://", "HTTP://", "HTTPS://", "ws://", "foo://"];
    let hosts = [
        "localhost",
        "LOCALHOST",
        "LocalHost",
        "127.0.0.1",
        "127.12.34.56",
        "0.0.0.0",
        "[::1]",
        "[::]",
        "[::ffff:127.0.0.1]",
        "[::FFFF:127.1.2.3]",
        "*",
        "192.168.1.1",
        "example.com",
        "127.0.0.1234",
        "1270.0.0.0",
    ];
    let ports = [
        "0", "1", "80", "00080", "3000", "5173", "8080", "65535", "65536", "123456", "80a", "80_",
        "80é",
    ];
    let paths = [
        "",
        "/",
        "/api/v1?x=1",
        "/foo/localhost:9000",
        "/café",
        "/a(b)",
        "/a,b",
        "/a\u{a0}b",
        "/a\x0bb",
    ];
    let seps = [" ", "\n", "\t", " (", ") ", ", ", " ➜ ", " \"", "\" ", " [", "] ", ":"];

    let mut total_got = 0xcbf2_9ce4_8422_2325u64;
    let mut total_want = 0xcbf2_9ce4_8422_2325u64;
    for _ in 0..200 {
        let mut buf = String::new();
        let count = 5 + (rng.next() as usize % 45);
        for _ in 0..count {
            buf.push_str(rng.pick(&seps));
            buf.push_str(rng.pick(&schemes));
            buf.push_str(rng.pick(&hosts));
            buf.push(':');
            buf.push_str(rng.pick(&ports));
            buf.push_str(rng.pick(&paths));
        }
        let got = candidates(&buf);
        let want = candidates_ref(&buf);
        assert_eq!(got, want, "fuzz mismatch on {buf:?}");
        fnv1a_update(&mut total_got, &hash_candidates(&got).to_le_bytes());
        fnv1a_update(&mut total_want, &hash_candidates(&want).to_le_bytes());
    }
    assert_eq!(total_got, total_want);
}

#[test]
fn strip_ansi_differential_parity_edge_cases_and_fuzz() {
    let cases = [
        "",
        "plain ascii text",
        "plain utf8 ➜ café 日本語",
        "\x1b",
        "a\x1b",
        "a\x1béb",
        "a\x1b[1;32mhi\x1b[0m",
        "a\x1b[unterminated",
        "a\x1b]0;title\x07b",
        "a\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\",
        "a\x1b]0;broken\x1bxstill_visible",
        "a\x1bP$qm\x1b\\b\x1bXsos\x1b\\c\x1b^pm\x1b\\d\x1b_apc\x07e",
        "\x1b[31m\x1b[1m\x1b[4m",
    ];
    for case in cases {
        let got = strip_ansi(case);
        let want = strip_ansi_ref(case);
        assert_eq!(got, want, "strip_ansi mismatch on {case:?}");
        assert_eq!(matches!(got, Cow::Borrowed(_)), matches!(want, Cow::Borrowed(_)));
    }

    let mut rng = XorShift64(0x1234_5678_9abc_def0);
    let pieces = [
        "hello ",
        "➜ ",
        "café",
        "http://localhost:5173/",
        "\x1b[32m",
        "\x1b[1;38;5;208m",
        "\x1b[0m",
        "\x1b]0;window title\x07",
        "\x1b]8;;url\x1b\\",
        "\x1bP$qm\x1b\\",
        "\x1b_Gf=100;AAAA\x1b\\",
        "\x1b=",
        "\x1bé",
        "\x1b[",
    ];
    let mut h_got = 0xcbf2_9ce4_8422_2325u64;
    let mut h_want = 0xcbf2_9ce4_8422_2325u64;
    for _ in 0..200 {
        let mut buf = String::new();
        let n = 1 + (rng.next() as usize % 30);
        for _ in 0..n {
            buf.push_str(rng.pick(&pieces));
        }
        let got = strip_ansi(&buf);
        let want = strip_ansi_ref(&buf);
        assert_eq!(got, want, "strip_ansi fuzz mismatch on {buf:?}");
        fnv1a_update(&mut h_got, got.as_bytes());
        fnv1a_update(&mut h_want, want.as_bytes());
    }
    assert_eq!(h_got, h_want);
}
