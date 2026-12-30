//! Strict RFC 8259 JSON whitespace minifier for `minified_json_str!`.
//!
//! Zero external dependencies: validates the JSON grammar while copying every
//! non-whitespace token (strings, escapes, numbers, literals, punctuation)
//! verbatim and dropping only insignificant structural whitespace.

const MAX_DEPTH: usize = 512;

/// Validates `input` as RFC 8259 JSON and returns it with all insignificant
/// whitespace removed. Every string literal, escape sequence, number spelling,
/// and object key order is preserved verbatim.
pub(crate) fn minify_json(input: &str) -> Result<String, String> {
    let mut parser =
        Parser { input, bytes: input.as_bytes(), pos: 0, out: String::with_capacity(input.len()) };
    parser.skip_ws();
    parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(format!("trailing byte at offset {}", parser.pos));
    }
    Ok(parser.out)
}

struct Parser<'a> {
    input: &'a str,
    bytes: &'a [u8],
    pos: usize,
    out: String,
}

impl Parser<'_> {
    #[inline]
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn advance(&mut self, n: usize) {
        self.pos = self.pos.saturating_add(n);
    }

    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.advance(1);
            } else {
                break;
            }
        }
    }

    fn parse_value(&mut self, depth: usize) -> Result<(), String> {
        if depth > MAX_DEPTH {
            return Err(format!("JSON nesting depth exceeded {MAX_DEPTH} at offset {}", self.pos));
        }
        match self.peek() {
            Some(b'{') => self.parse_object(depth.saturating_add(1)),
            Some(b'[') => self.parse_array(depth.saturating_add(1)),
            Some(b'"') => self.parse_string(),
            Some(b'-' | b'0'..=b'9') => self.parse_number(),
            Some(b't') => self.parse_keyword("true"),
            Some(b'f') => self.parse_keyword("false"),
            Some(b'n') => self.parse_keyword("null"),
            Some(b) => Err(format!("unexpected byte 0x{b:02x} at offset {}", self.pos)),
            None => Err(format!("unexpected EOF at offset {}", self.pos)),
        }
    }

    fn parse_object(&mut self, depth: usize) -> Result<(), String> {
        self.advance(1);
        self.out.push('{');
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.advance(1);
            self.out.push('}');
            return Ok(());
        }
        loop {
            if self.peek() != Some(b'"') {
                return Err(format!("expected object key string at offset {}", self.pos));
            }
            self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(format!("expected ':' at offset {}", self.pos));
            }
            self.advance(1);
            self.out.push(':');
            self.skip_ws();
            self.parse_value(depth)?;
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.advance(1);
                    self.out.push(',');
                    self.skip_ws();
                }
                Some(b'}') => {
                    self.advance(1);
                    self.out.push('}');
                    return Ok(());
                }
                _ => return Err(format!("expected ',' or '}}' at offset {}", self.pos)),
            }
        }
    }

    fn parse_array(&mut self, depth: usize) -> Result<(), String> {
        self.advance(1);
        self.out.push('[');
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.advance(1);
            self.out.push(']');
            return Ok(());
        }
        loop {
            self.parse_value(depth)?;
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.advance(1);
                    self.out.push(',');
                    self.skip_ws();
                }
                Some(b']') => {
                    self.advance(1);
                    self.out.push(']');
                    return Ok(());
                }
                _ => return Err(format!("expected ',' or ']' at offset {}", self.pos)),
            }
        }
    }

    fn parse_string(&mut self) -> Result<(), String> {
        let start = self.pos;
        self.advance(1); // opening '"'
        while let Some(b) = self.peek() {
            match b {
                b'"' => {
                    self.advance(1);
                    let slice = self
                        .input
                        .get(start..self.pos)
                        .ok_or_else(|| format!("string slice out of bounds at offset {start}"))?;
                    self.out.push_str(slice);
                    return Ok(());
                }
                b'\\' => {
                    self.advance(1);
                    match self.peek() {
                        Some(b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't') => {
                            self.advance(1);
                        }
                        Some(b'u') => {
                            self.advance(1);
                            for _ in 0..4 {
                                match self.peek() {
                                    Some(h) if h.is_ascii_hexdigit() => self.advance(1),
                                    _ => {
                                        return Err(format!(
                                            "invalid \\u escape at offset {}",
                                            self.pos
                                        ));
                                    }
                                }
                            }
                        }
                        _ => return Err(format!("invalid escape at offset {}", self.pos)),
                    }
                }
                0x00..=0x1F => {
                    return Err(format!(
                        "unescaped control byte 0x{b:02x} in string at offset {}",
                        self.pos
                    ));
                }
                _ => self.advance(1),
            }
        }
        Err(format!("unterminated string starting at offset {start}"))
    }

    fn parse_number(&mut self) -> Result<(), String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.advance(1);
        }
        match self.peek() {
            Some(b'0') => self.advance(1),
            Some(b'1'..=b'9') => {
                self.advance(1);
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.advance(1);
                }
            }
            _ => return Err(format!("invalid number at offset {start}")),
        }
        if self.peek() == Some(b'.') {
            self.advance(1);
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(format!("expected digit after '.' at offset {}", self.pos));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.advance(1);
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.advance(1);
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.advance(1);
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(format!("expected exponent digit at offset {}", self.pos));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.advance(1);
            }
        }
        let slice = self
            .input
            .get(start..self.pos)
            .ok_or_else(|| format!("number slice out of bounds at offset {start}"))?;
        self.out.push_str(slice);
        Ok(())
    }

    fn parse_keyword(&mut self, kw: &str) -> Result<(), String> {
        if self.bytes.get(self.pos..self.pos.saturating_add(kw.len())) != Some(kw.as_bytes()) {
            return Err(format!("unexpected token at offset {}", self.pos));
        }
        self.out.push_str(kw);
        self.advance(kw.len());
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::minify_json;

    #[test]
    fn strips_structural_whitespace_and_preserves_strings() {
        let raw = "{\n  \"a\": 1,\n  \"b\": \"hello   world\\n\\\"quoted\\\" \\\\ — ünïcode\",\n  \"c\": [true, false, null, -0.25e+3, {} , [] ]\n}\n";
        assert_eq!(
            minify_json(raw).unwrap(),
            r#"{"a":1,"b":"hello   world\n\"quoted\" \\ — ünïcode","c":[true,false,null,-0.25e+3,{},[]]}"#
        );
    }

    #[test]
    fn rejects_invalid_json() {
        assert!(minify_json("").is_err());
        assert!(minify_json("{ \"a\": 1, }").is_err());
        assert!(minify_json("{ \"a\": \"unterminated }").is_err());
        assert!(minify_json("{ \"a\": 01 }").is_err());
        assert!(minify_json("1 2").is_err());
        assert!(minify_json("\"bad\nnewline\"").is_err());
        assert!(minify_json("\"\\u123\"").is_err());
        assert!(minify_json("tru").is_err());
    }

    #[test]
    fn enforces_max_depth_and_preserves_utf8_escapes() {
        let ok_depth =
            format!("{}{}", "[".repeat(super::MAX_DEPTH + 1), "]".repeat(super::MAX_DEPTH + 1));
        assert_eq!(minify_json(&ok_depth).unwrap(), ok_depth);
        let too_deep =
            format!("{}{}", "[".repeat(super::MAX_DEPTH + 2), "]".repeat(super::MAX_DEPTH + 2));
        assert!(minify_json(&too_deep).is_err());
        assert_eq!(
            minify_json(" { \"日本語\" : \"\\u00e9 🚀\" , \"n\" : 0 } ").unwrap(),
            "{\"日本語\":\"\\u00e9 🚀\",\"n\":0}"
        );
    }
}
