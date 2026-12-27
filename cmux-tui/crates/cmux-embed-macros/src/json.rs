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
        Parser { bytes: input.as_bytes(), pos: 0, out: String::with_capacity(input.len()) };
    parser.skip_ws();
    parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(format!("trailing byte at offset {}", parser.pos));
    }
    Ok(parser.out)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
    out: String,
}

impl Parser<'_> {
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            if matches!(b, b' ' | b'\t' | b'\n' | b'\r') {
                self.pos += 1;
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
            Some(b'{') => self.parse_object(depth + 1),
            Some(b'[') => self.parse_array(depth + 1),
            Some(b'"') => self.parse_string(),
            Some(b'-' | b'0'..=b'9') => self.parse_number(),
            Some(b't') => self.parse_keyword(b"true"),
            Some(b'f') => self.parse_keyword(b"false"),
            Some(b'n') => self.parse_keyword(b"null"),
            Some(b) => Err(format!("unexpected byte 0x{b:02x} at offset {}", self.pos)),
            None => Err(format!("unexpected EOF at offset {}", self.pos)),
        }
    }

    fn parse_object(&mut self, depth: usize) -> Result<(), String> {
        self.pos += 1;
        self.out.push('{');
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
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
            self.pos += 1;
            self.out.push(':');
            self.skip_ws();
            self.parse_value(depth)?;
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                    self.out.push(',');
                    self.skip_ws();
                }
                Some(b'}') => {
                    self.pos += 1;
                    self.out.push('}');
                    return Ok(());
                }
                _ => return Err(format!("expected ',' or '}}' at offset {}", self.pos)),
            }
        }
    }

    fn parse_array(&mut self, depth: usize) -> Result<(), String> {
        self.pos += 1;
        self.out.push('[');
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            self.out.push(']');
            return Ok(());
        }
        loop {
            self.parse_value(depth)?;
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                    self.out.push(',');
                    self.skip_ws();
                }
                Some(b']') => {
                    self.pos += 1;
                    self.out.push(']');
                    return Ok(());
                }
                _ => return Err(format!("expected ',' or ']' at offset {}", self.pos)),
            }
        }
    }

    fn parse_string(&mut self) -> Result<(), String> {
        let start = self.pos;
        self.pos += 1; // opening '"'
        while let Some(b) = self.peek() {
            match b {
                b'"' => {
                    self.pos += 1;
                    let raw = self
                        .bytes
                        .get(start..self.pos)
                        .ok_or_else(|| format!("string slice out of bounds at offset {start}"))?;
                    let slice = std::str::from_utf8(raw)
                        .map_err(|e| format!("invalid UTF-8 in string at offset {start}: {e}"))?;
                    self.out.push_str(slice);
                    return Ok(());
                }
                b'\\' => {
                    self.pos += 1;
                    match self.peek() {
                        Some(b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't') => {
                            self.pos += 1;
                        }
                        Some(b'u') => {
                            self.pos += 1;
                            for _ in 0..4 {
                                match self.peek() {
                                    Some(h) if h.is_ascii_hexdigit() => self.pos += 1,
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
                _ => self.pos += 1,
            }
        }
        Err(format!("unterminated string starting at offset {start}"))
    }

    fn parse_number(&mut self) -> Result<(), String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(format!("invalid number at offset {start}")),
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(format!("expected digit after '.' at offset {}", self.pos));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(format!("expected exponent digit at offset {}", self.pos));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        let raw = self
            .bytes
            .get(start..self.pos)
            .ok_or_else(|| format!("number slice out of bounds at offset {start}"))?;
        let slice = std::str::from_utf8(raw)
            .map_err(|e| format!("invalid UTF-8 in number at offset {start}: {e}"))?;
        self.out.push_str(slice);
        Ok(())
    }

    fn parse_keyword(&mut self, kw: &[u8]) -> Result<(), String> {
        if self.bytes.get(self.pos..self.pos + kw.len()) != Some(kw) {
            return Err(format!("unexpected token at offset {}", self.pos));
        }
        let slice = std::str::from_utf8(kw).map_err(|e| e.to_string())?;
        self.out.push_str(slice);
        self.pos += kw.len();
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
    }
}
