use super::strip_jsonc;

fn strip_jsonc_ref(text: &str) -> String {
    fn keep(output: &mut String, bytes: &[u8], start: usize, end: usize) {
        if let Some(run) = bytes.get(start..end.min(bytes.len())) {
            output.push_str(&String::from_utf8_lossy(run));
        }
    }
    fn skip_string(bytes: &[u8], mut index: usize) -> usize {
        while let Some(&byte) = bytes.get(index) {
            match byte {
                b'\\' => index += 2,
                b'"' => return index + 1,
                _ => index += 1,
            }
        }
        index
    }
    fn drop_comments(text: &str) -> String {
        let bytes = text.as_bytes();
        let mut output = String::with_capacity(text.len());
        let (mut index, mut start) = (0, 0);
        while let Some(&byte) = bytes.get(index) {
            match (byte, bytes.get(index + 1)) {
                (b'"', _) => index = skip_string(bytes, index + 1),
                (b'/', Some(b'/')) => {
                    keep(&mut output, bytes, start, index);
                    while bytes.get(index).is_some_and(|byte| *byte != b'\n') {
                        index += 1;
                    }
                    start = index;
                }
                (b'/', Some(b'*')) => {
                    keep(&mut output, bytes, start, index);
                    index += 2;
                    while index < bytes.len()
                        && !(bytes.get(index) == Some(&b'*') && bytes.get(index + 1) == Some(&b'/'))
                    {
                        index += 1;
                    }
                    index = (index + 2).min(bytes.len());
                    start = index;
                }
                _ => index += 1,
            }
        }
        keep(&mut output, bytes, start, bytes.len());
        output
    }
    fn drop_trailing_commas(text: &str) -> String {
        let bytes = text.as_bytes();
        let mut output = String::with_capacity(text.len());
        let (mut index, mut start) = (0, 0);
        while let Some(&byte) = bytes.get(index) {
            if byte == b'"' {
                index = skip_string(bytes, index + 1);
                continue;
            }
            if byte == b','
                && matches!(
                    bytes
                        .get(index + 1..)
                        .unwrap_or_default()
                        .iter()
                        .find(|byte| !byte.is_ascii_whitespace()),
                    Some(b'}' | b']')
                )
            {
                keep(&mut output, bytes, start, index);
                start = index + 1;
            }
            index += 1;
        }
        keep(&mut output, bytes, start, bytes.len());
        output
    }
    drop_trailing_commas(&drop_comments(text))
}

#[test]
fn comments_and_trailing_commas_go_strings_stay() {
    let text = "{\n  // note é\n  \"a\": \"x // y, }\", /* b */ \"b\": [1, 2,],\n}";
    assert_eq!(strip_jsonc(text), "{\n  \n  \"a\": \"x // y, }\",  \"b\": [1, 2]\n}");
    assert_eq!(strip_jsonc("\"é\\\"\" // tail"), "\"é\\\"\" ");
    assert_eq!(strip_jsonc("[1 /* open"), "[1 ");
    assert_eq!(strip_jsonc("\"unterminated \\"), "\"unterminated \\");
    assert_eq!(strip_jsonc(""), "");
}

#[test]
fn strip_jsonc_differential_parity_edge_cases_and_fuzz() {
    let cases = [
        "",
        "{}",
        "{\"plain\": [1, 2, 3], \"s\": \"no comments\"}",
        "[1,]",
        "[1,,]",
        "[1, /* c */ ]",
        "[1, /* a */ /* b */ ]",
        "[1, // line\n ]",
        "[1, // line\n /* block */ \n ]",
        "[1, /* c */ 2]",
        "[1, /* c */ , ]",
        "[1, /* c */",
        "/* lead */,}",
        "/* \" */ , }",
        "{\"a\": 1, /* * / */ }",
        "{\"a\": 1, // eof",
        "\"\\é\" // comment",
        "\"\\\\\" /* c */ ,]",
        "a/* c *//b",
        "a//* c */\nb",
        "/",
        "/*",
        "/*/",
        "/**/",
        ",",
        ",}",
        ",]",
    ];
    for case in cases {
        assert_eq!(strip_jsonc(case), strip_jsonc_ref(case), "mismatch on {case:?}");
    }

    let mut state = 0xdead_beef_cafe_babeu64;
    let tokens = [
        "{",
        "}",
        "[",
        "]",
        ",",
        " ",
        "\n",
        "\t",
        "\r\n",
        "1",
        "true",
        "\"abc\"",
        "\"a//b/*c*/,}\"",
        "\"\\\"\\\\é\"",
        "// line comment\n",
        "// trailing",
        "/* block */",
        "/* * / ** */",
        "/* \" , } */",
        "/",
        "*",
    ];
    let mut h_got = 0xcbf2_9ce4_8422_2325u64;
    let mut h_want = 0xcbf2_9ce4_8422_2325u64;
    for _ in 0..500 {
        let mut s = String::new();
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        let n = 1 + (state as usize % 24);
        for _ in 0..n {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            s.push_str(tokens[(state as usize) % tokens.len()]);
        }
        let got = strip_jsonc(&s);
        let want = strip_jsonc_ref(&s);
        assert_eq!(got, want, "fuzz mismatch on {s:?}");
        for &b in got.as_bytes() {
            h_got = (h_got ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3);
        }
        for &b in want.as_bytes() {
            h_want = (h_want ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    assert_eq!(h_got, h_want);
}
