// MARK: Scanner

pub(super) enum Tag<'a> {
    H3 { add_date: Option<&'a str>, toolbar: Option<&'a str> },
    A { href: Option<&'a str>, add_date: Option<&'a str> },
    Dl,
    CloseDl,
    Other,
}

/// A minimal tag tokenizer over UTF-8 bytes: comments, `<!DOCTYPE>` and `<?...>`
/// are skipped.
pub(super) struct Scanner<'a> {
    text: &'a str,
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Scanner<'a> {
    pub(super) fn new(text: &'a str) -> Self {
        Self { text, bytes: text.as_bytes(), pos: 0 }
    }

    pub(super) fn next_tag(&mut self, skip_attrs: bool) -> Option<Tag<'a>> {
        while let Some(rel) =
            self.bytes.get(self.pos..).and_then(|s| s.iter().position(|&b| b == b'<'))
        {
            self.pos = self.pos.saturating_add(rel);
            if self.starts_with(b"<!--") {
                self.skip_past(b"-->");
                continue;
            }
            self.pos = self.pos.saturating_add(1);
            if matches!(self.bytes.get(self.pos), Some(b'!' | b'?')) {
                self.skip_past(b">");
                continue;
            }
            let name_start = self.pos;
            if self.bytes.get(self.pos) == Some(&b'/') {
                self.pos = self.pos.saturating_add(1);
            }
            while self.bytes.get(self.pos).is_some_and(|&b| is_name_byte(b)) {
                self.pos = self.pos.saturating_add(1);
            }
            let name = self.text.get(name_start..self.pos).unwrap_or("");
            if name.is_empty() || name == "/" {
                continue;
            }
            if !skip_attrs && name.eq_ignore_ascii_case("a") {
                let (href, add_date, _) = self.read_attributes(true, false);
                return Some(Tag::A { href, add_date });
            }
            if !skip_attrs && name.eq_ignore_ascii_case("h3") {
                let (_, add_date, toolbar) = self.read_attributes(false, true);
                return Some(Tag::H3 { add_date, toolbar });
            }
            self.read_attributes(false, false);
            if name.eq_ignore_ascii_case("dl") {
                return Some(Tag::Dl);
            }
            if name.eq_ignore_ascii_case("/dl") {
                return Some(Tag::CloseDl);
            }
            return Some(Tag::Other);
        }
        self.pos = self.bytes.len();
        None
    }

    /// Raw text up to the closing `</name>` (past it), or up to the next tag
    /// that opens an entry, for files that forget to close.
    pub(super) fn text_until(&mut self, closing: &[u8]) -> &'a str {
        let start = self.pos;
        while let Some(rel) =
            self.bytes.get(self.pos..).and_then(|s| s.iter().position(|&b| b == b'<'))
        {
            let lt = self.pos.saturating_add(rel);
            self.pos = lt;
            if self.starts_with_ignore_ascii_case(closing) {
                let slice = self.text.get(start..lt).unwrap_or("");
                self.skip_past(b">");
                return slice;
            }
            if self.starts_with_ignore_ascii_case(b"<dt")
                || self.starts_with_ignore_ascii_case(b"<dl")
                || self.starts_with_ignore_ascii_case(b"</dl")
            {
                return self.text.get(start..lt).unwrap_or("");
            }
            self.pos = lt.saturating_add(1);
        }
        self.pos = self.bytes.len();
        self.text.get(start..).unwrap_or("")
    }

    fn read_attributes(
        &mut self,
        want_href: bool,
        want_toolbar: bool,
    ) -> (Option<&'a str>, Option<&'a str>, Option<&'a str>) {
        let mut href = None;
        let mut add_date = None;
        let mut toolbar = None;
        let capture = want_href || want_toolbar;
        while self.pos < self.bytes.len() {
            self.skip_whitespace();
            let Some(&current) = self.bytes.get(self.pos) else { break };
            if current == b'>' {
                self.pos = self.pos.saturating_add(1);
                break;
            }
            if current == b'/' {
                self.pos = self.pos.saturating_add(1);
                continue;
            }
            let name_start = self.pos;
            while self.bytes.get(self.pos).is_some_and(|&b| is_name_byte(b) || b == b'-') {
                self.pos = self.pos.saturating_add(1);
            }
            if self.pos == name_start {
                self.advance_char();
                continue;
            }
            let attr_name = self.text.get(name_start..self.pos).unwrap_or("");
            self.skip_whitespace();
            let mut val_start = self.pos;
            let mut val_end = self.pos;
            if self.bytes.get(self.pos) == Some(&b'=') {
                self.pos = self.pos.saturating_add(1);
                self.skip_whitespace();
                if let Some(&quote) = self.bytes.get(self.pos).filter(|&&b| b == b'"' || b == b'\'')
                {
                    self.pos = self.pos.saturating_add(1);
                    val_start = self.pos;
                    if let Some(rel) =
                        self.bytes.get(self.pos..).and_then(|s| s.iter().position(|&b| b == quote))
                    {
                        val_end = self.pos.saturating_add(rel);
                        self.pos = val_end.saturating_add(1);
                    } else {
                        val_end = self.bytes.len();
                        self.pos = self.bytes.len();
                    }
                } else {
                    val_start = self.pos;
                    while let Some(&b) = self.bytes.get(self.pos) {
                        if b == b'>' || b.is_ascii_whitespace() {
                            break;
                        }
                        if b >= 0x80
                            && self
                                .text
                                .get(self.pos..)
                                .and_then(|s| s.chars().next())
                                .is_some_and(char::is_whitespace)
                        {
                            break;
                        }
                        self.advance_char();
                    }
                    val_end = self.pos;
                }
            }
            if capture {
                let value = self.text.get(val_start..val_end).unwrap_or("");
                if want_href && attr_name.eq_ignore_ascii_case("href") {
                    href = Some(value);
                } else if attr_name.eq_ignore_ascii_case("add_date") {
                    add_date = Some(value);
                } else if want_toolbar && attr_name.eq_ignore_ascii_case("personal_toolbar_folder")
                {
                    toolbar = Some(value);
                }
            }
        }
        (href, add_date, toolbar)
    }

    fn starts_with(&self, pat: &[u8]) -> bool {
        self.bytes.get(self.pos..self.pos.saturating_add(pat.len())) == Some(pat)
    }

    fn starts_with_ignore_ascii_case(&self, pat: &[u8]) -> bool {
        self.bytes
            .get(self.pos..self.pos.saturating_add(pat.len()))
            .is_some_and(|s| s.eq_ignore_ascii_case(pat))
    }

    fn skip_past(&mut self, terminator: &[u8]) {
        if let Some(first) = terminator.first().copied() {
            while let Some(rel) =
                self.bytes.get(self.pos..).and_then(|s| s.iter().position(|&b| b == first))
            {
                let cand = self.pos.saturating_add(rel);
                if self.bytes.get(cand..cand.saturating_add(terminator.len())) == Some(terminator) {
                    self.pos = cand.saturating_add(terminator.len());
                    return;
                }
                self.pos = cand.saturating_add(1);
            }
        }
        self.pos = self.bytes.len();
    }

    fn skip_whitespace(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if b.is_ascii_whitespace() {
                self.pos = self.pos.saturating_add(1);
            } else if b >= 0x80
                && let Some(c) = self.text.get(self.pos..).and_then(|s| s.chars().next())
                && c.is_whitespace()
            {
                self.pos = self.pos.saturating_add(c.len_utf8());
            } else {
                break;
            }
        }
    }

    fn advance_char(&mut self) {
        if let Some(&b) = self.bytes.get(self.pos) {
            if b < 0x80 {
                self.pos = self.pos.saturating_add(1);
            } else if let Some(c) = self.text.get(self.pos..).and_then(|s| s.chars().next()) {
                self.pos = self.pos.saturating_add(c.len_utf8());
            } else {
                self.pos = self.bytes.len();
            }
        }
    }
}

fn is_name_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}
