//! A small shell lexer for [`crate::host_load::for_each_command`]: the simple commands a script
//! runs, read from the words the shell would execute, not from its text. A quoted argument stays
//! one word (`grep -e 'swift build'` runs `grep`), a heredoc's body is data (`cat <<EOF` ...
//! `EOF`), and a `#` comment runs nothing. What a script does run inside its words is read too:
//! `$(...)`, backticks and `<(...)` are scripts of their own ([`Lexed::subs`]), in a word, inside
//! `${...}` and in an unquoted heredoc's body, which the shell expands.
//!
//! Not a full shell parse: it only has to name programs. Input it cannot read (an unclosed quote,
//! substitution or heredoc) is `None`, and the caller falls back to its loose read, which names
//! more, never less.

/// One simple command: its words, quotes removed, and its pipeline: commands joined by `|` share
/// one, and `;`, `&`, `&&`, `||`, a parenthesis or a line end starts the next.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Command {
    pub words: Vec<String>,
    pub pipeline: usize,
}

/// A script's simple commands, the heredoc bodies it feeds (with the pipeline of the command
/// whose `<<` it is), and the scripts its substitutions run.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Lexed {
    pub commands: Vec<Command>,
    pub heredocs: Vec<(usize, String)>,
    pub subs: Vec<String>,
}

/// Lookup table: `1` for bytes that are plain word characters in the main lexer loop (not
/// whitespace, quote, escape, `$`, `` ` ``, `#`, or shell operator). Non-ASCII UTF-8 bytes
/// (`>= 0x80`) are always `1` because every shell metacharacter is ASCII `< 0x80`.
const PLAIN_WORD_BYTE: [u8; 256] = [
    1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 1, 0, 1, 1, // 0x00..0x0F (\t=9, \n=10, \r=13)
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x10..0x1F
    0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, // 0x20..0x2F (sp, ", #, $, &, ', (, ))
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 0, 1, // 0x30..0x3F (;, <, >)
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x40..0x4F
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, // 0x50..0x5F (\=0x5C)
    0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x60..0x6F (`=0x60)
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, // 0x70..0x7F (|=0x7C)
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x80..0x8F
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x90..0x9F
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0xA0..0xAF
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0xB0..0xBF
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0xC0..0xCF
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0xD0..0xDF
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0xE0..0xEF
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0xF0..0xFF
];

#[inline]
fn is_plain_word_byte(b: u8) -> bool {
    PLAIN_WORD_BYTE.get(usize::from(b)).copied().unwrap_or(0) != 0
}

/// Characters that end an unquoted word in a heredoc's delimiter.
#[inline]
fn ends_delimiter(c: char) -> bool {
    c.is_whitespace() || matches!(c, ';' | '|' | '&' | '<' | '>' | '(' | ')')
}

struct Lexer<'a> {
    src: &'a str,
    bytes: &'a [u8],
    i: usize,
    out: Lexed,
    cur: Vec<String>,
    word: Option<String>,
    pipeline: usize,
    /// Heredocs whose bodies start on the next line: (delimiter, strip leading tabs, quoted,
    /// pipeline).
    pending: Vec<(String, bool, bool, usize)>,
}

impl<'a> Lexer<'a> {
    #[inline]
    fn peek_byte(&self, ahead: usize) -> Option<u8> {
        self.bytes.get(self.i.checked_add(ahead)?).copied()
    }

    #[inline]
    fn rest_str(&self) -> &'a str {
        self.src.get(self.i..).unwrap_or_default()
    }

    #[inline]
    fn rest_bytes(&self) -> &'a [u8] {
        self.bytes.get(self.i..).unwrap_or_default()
    }

    /// Consumes one UTF-8 character (used after `\` or for non-ASCII checks).
    #[inline]
    fn next_char(&mut self) -> Option<char> {
        let ch = self.rest_str().chars().next()?;
        self.i = self.i.saturating_add(ch.len_utf8());
        Some(ch)
    }

    #[inline]
    fn peek_char(&self) -> Option<char> {
        self.rest_str().chars().next()
    }

    #[inline]
    fn push(&mut self, c: char) {
        self.word.get_or_insert_with(String::new).push(c);
    }

    #[inline]
    fn push_str(&mut self, s: &str) {
        if let Some(w) = &mut self.word {
            w.push_str(s);
        } else {
            self.word = Some(s.to_owned());
        }
    }

    #[inline]
    fn end_word(&mut self) {
        if let Some(w) = self.word.take() {
            self.cur.push(w);
        }
    }

    #[inline]
    fn end_command(&mut self) {
        self.end_word();
        if !self.cur.is_empty() {
            let words = std::mem::take(&mut self.cur);
            self.out.commands.push(Command { words, pipeline: self.pipeline });
        }
    }

    /// Ends the command and its pipeline.
    #[inline]
    fn end_pipeline(&mut self) {
        self.end_command();
        self.pipeline = self.pipeline.saturating_add(1);
    }

    /// From just past an opening `(`, the text up to its matching `)`, and moves past it.
    fn balanced(&mut self) -> Option<String> {
        let start = self.i;
        let mut depth = 1usize;
        while let Some(b) = self.peek_byte(0) {
            self.i = self.i.saturating_add(1);
            match b {
                b'\\' => {
                    let _ = self.next_char();
                }
                b'\'' => self.skip_to_byte(b'\'')?,
                b'"' => self.skip_double()?,
                b'(' => depth = depth.saturating_add(1),
                b')' => {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        let end = self.i.saturating_sub(1);
                        return Some(self.src.get(start..end)?.to_owned());
                    }
                }
                _ => {}
            }
        }
        None
    }

    #[inline]
    fn skip_to_byte(&mut self, end: u8) -> Option<()> {
        let rel = self.rest_bytes().iter().position(|&b| b == end)?;
        self.i = self.i.saturating_add(rel).saturating_add(1);
        Some(())
    }

    fn skip_double(&mut self) -> Option<()> {
        while let Some(b) = self.peek_byte(0) {
            self.i = self.i.saturating_add(1);
            match b {
                b'\\' => {
                    let _ = self.next_char();
                }
                b'"' => return Some(()),
                _ => {}
            }
        }
        None
    }

    /// From just past an opening backtick, the script up to the closing one.
    fn backtick(&mut self) -> Option<String> {
        let mut text = String::new();
        loop {
            let start = self.i;
            let rest = self.rest_bytes();
            let rel = rest.iter().position(|&b| b == b'\\' || b == b'`')?;
            let hit = start.saturating_add(rel);
            if hit > start
                && let Some(chunk) = self.src.get(start..hit)
            {
                text.push_str(chunk);
            }
            let b = self.bytes.get(hit).copied()?;
            self.i = hit.saturating_add(1);
            if b == b'`' {
                return Some(text);
            }
            let next = self.next_char()?;
            text.push(next);
        }
    }

    /// The `$` forms: `$(...)` runs a script, `$'...'` is a quote, `${...}` one expansion.
    fn dollar(&mut self) -> Option<()> {
        match self.peek_byte(0) {
            Some(b'(') => {
                self.i = self.i.saturating_add(1);
                let sub = self.balanced()?;
                self.out.subs.push(sub);
                self.word.get_or_insert_with(String::new);
            }
            Some(b'\'') => {
                self.i = self.i.saturating_add(1);
                loop {
                    let start = self.i;
                    let rel = self.rest_bytes().iter().position(|&b| b == b'\\' || b == b'\'')?;
                    let hit = start.saturating_add(rel);
                    if hit > start
                        && let Some(chunk) = self.src.get(start..hit)
                    {
                        self.push_str(chunk);
                    }
                    let b = self.bytes.get(hit).copied()?;
                    self.i = hit.saturating_add(1);
                    if b == b'\'' {
                        return Some(());
                    }
                    let next = self.next_char()?;
                    self.push(next);
                }
            }
            Some(b'{') => {
                self.i = self.i.saturating_add(1);
                self.push_str("${");
                let mut depth = 1usize;
                loop {
                    let start = self.i;
                    let rel = self
                        .rest_bytes()
                        .iter()
                        .position(|&b| matches!(b, b'\\' | b'$' | b'`' | b'{' | b'}'))?;
                    let hit = start.saturating_add(rel);
                    if hit > start
                        && let Some(chunk) = self.src.get(start..hit)
                    {
                        self.push_str(chunk);
                    }
                    let b = self.bytes.get(hit).copied()?;
                    self.i = hit.saturating_add(1);
                    match b {
                        b'\\' => {
                            let next = self.next_char()?;
                            self.push(next);
                        }
                        b'$' if self.peek_byte(0) == Some(b'(') => {
                            self.i = self.i.saturating_add(1);
                            let sub = self.balanced()?;
                            self.out.subs.push(sub);
                        }
                        b'$' => self.push('$'),
                        b'`' => {
                            let sub = self.backtick()?;
                            self.out.subs.push(sub);
                        }
                        b'{' => {
                            depth = depth.saturating_add(1);
                            self.push('{');
                        }
                        b'}' => {
                            self.push('}');
                            depth = depth.saturating_sub(1);
                            if depth == 0 {
                                return Some(());
                            }
                        }
                        _ => {}
                    }
                }
            }
            _ => self.push('$'),
        }
        Some(())
    }

    fn double_quoted(&mut self) -> Option<()> {
        self.word.get_or_insert_with(String::new);
        loop {
            let start = self.i;
            let rel =
                self.rest_bytes().iter().position(|&b| matches!(b, b'"' | b'\\' | b'`' | b'$'))?;
            let hit = start.saturating_add(rel);
            if hit > start
                && let Some(chunk) = self.src.get(start..hit)
            {
                self.push_str(chunk);
            }
            let b = self.bytes.get(hit).copied()?;
            self.i = hit.saturating_add(1);
            match b {
                b'"' => return Some(()),
                b'\\' => {
                    let next = self.next_char()?;
                    if !matches!(next, '$' | '`' | '"' | '\\' | '\n') {
                        self.push('\\');
                    }
                    if next != '\n' {
                        self.push(next);
                    }
                }
                b'`' => {
                    let sub = self.backtick()?;
                    self.out.subs.push(sub);
                }
                b'$' if self.peek_byte(0) == Some(b'(') => self.dollar()?,
                b'$' => self.push('$'),
                _ => {}
            }
        }
    }

    /// Past `<<` (or `<<-`): reads the delimiter word, quotes removed, and queues the body.
    fn heredoc(&mut self) -> Option<()> {
        self.end_word();
        let strip = self.peek_byte(0) == Some(b'-');
        if strip {
            self.i = self.i.saturating_add(1);
        }
        while matches!(self.peek_byte(0), Some(b' ' | b'\t')) {
            self.i = self.i.saturating_add(1);
        }
        let mut delim = String::new();
        let mut quoted = false;
        while let Some(c) = self.peek_char() {
            if ends_delimiter(c) {
                break;
            }
            self.i = self.i.saturating_add(c.len_utf8());
            match c {
                '\'' | '"' => {
                    quoted = true;
                    let q_byte = if c == '\'' { b'\'' } else { b'"' };
                    let start = self.i;
                    if let Some(rel) = self.rest_bytes().iter().position(|&b| b == q_byte) {
                        let hit = start.saturating_add(rel);
                        if let Some(chunk) = self.src.get(start..hit) {
                            delim.push_str(chunk);
                        }
                        self.i = hit.saturating_add(1);
                    } else {
                        delim.push_str(self.rest_str());
                        self.i = self.bytes.len();
                    }
                }
                '\\' => {
                    quoted = true;
                    let next = self.next_char()?;
                    delim.push(next);
                }
                _ => delim.push(c),
            }
        }
        if delim.is_empty() {
            return None;
        }
        self.pending.push((delim, strip, quoted, self.pipeline));
        Some(())
    }

    /// Reads the bodies of all heredocs queued on the line just ended.
    fn bodies(&mut self) -> Option<()> {
        let pending = std::mem::take(&mut self.pending);
        for (delim, strip, quoted, pipeline) in pending {
            let mut body = String::new();
            loop {
                if self.i >= self.bytes.len() {
                    return None;
                }
                let start = self.i;
                let line = match self.rest_bytes().iter().position(|&b| b == b'\n') {
                    Some(rel) => {
                        let end = start.saturating_add(rel);
                        self.i = end.saturating_add(1);
                        self.src.get(start..end).unwrap_or_default()
                    }
                    None => {
                        self.i = self.bytes.len();
                        self.src.get(start..).unwrap_or_default()
                    }
                };
                let text = line.strip_suffix('\r').unwrap_or(line);
                let text = if strip { text.trim_start_matches('\t') } else { text };
                if text == delim {
                    break;
                }
                body.push_str(text);
                body.push('\n');
            }
            if !quoted {
                let subs = substitutions(&body)?;
                self.out.subs.extend(subs);
            }
            self.out.heredocs.push((pipeline, body));
        }
        Some(())
    }

    fn run(mut self) -> Option<Lexed> {
        while let Some(b) = self.peek_byte(0) {
            // Fast path: bulk-scan plain unquoted word runs without per-char dispatch.
            if is_plain_word_byte(b) {
                let start = self.i;
                let mut end = start.saturating_add(1);
                while let Some(&nb) = self.bytes.get(end) {
                    if is_plain_word_byte(nb) {
                        end = end.saturating_add(1);
                    } else {
                        break;
                    }
                }
                if let Some(chunk) = self.src.get(start..end) {
                    self.push_str(chunk);
                }
                self.i = end;
                continue;
            }
            self.i = self.i.saturating_add(1);
            match b {
                b' ' | b'\t' | b'\r' => self.end_word(),
                b'\n' => {
                    self.end_command();
                    if !self.pending.is_empty() {
                        self.bodies()?;
                    }
                    self.pipeline = self.pipeline.saturating_add(1);
                }
                b'&' | b'|' | b'>' | b'<' | b'('
                    if self.word.as_deref().is_some_and(|w| w.ends_with(['>', '<'])) =>
                {
                    // A redirection (`2>&1`, `>|`, `<>`) or a process substitution (`<(...)`).
                    if b == b'(' {
                        let sub = self.balanced()?;
                        self.out.subs.push(sub);
                    } else {
                        self.push(char::from(b));
                    }
                }
                b'&' if self.peek_byte(0) == Some(b'>') => self.push('&'),
                b'<' if self.peek_byte(0) == Some(b'<') && self.peek_byte(1) != Some(b'<') => {
                    self.i = self.i.saturating_add(1);
                    self.heredoc()?;
                }
                b'&' if self.peek_byte(0) == Some(b'&') => {
                    self.i = self.i.saturating_add(1);
                    self.end_pipeline();
                }
                b'|' if self.peek_byte(0) == Some(b'|') => {
                    self.i = self.i.saturating_add(1);
                    self.end_pipeline();
                }
                b'|' => self.end_command(),
                b';' | b'&' | b'(' | b')' => self.end_pipeline(),
                b'\'' => {
                    self.word.get_or_insert_with(String::new);
                    let start = self.i;
                    let rel = self.rest_bytes().iter().position(|&q| q == b'\'')?;
                    let hit = start.saturating_add(rel);
                    if hit > start
                        && let Some(chunk) = self.src.get(start..hit)
                    {
                        self.push_str(chunk);
                    }
                    self.i = hit.saturating_add(1);
                }
                b'"' => self.double_quoted()?,
                b'`' => {
                    let sub = self.backtick()?;
                    self.out.subs.push(sub);
                    self.word.get_or_insert_with(String::new);
                }
                b'$' => self.dollar()?,
                b'\\' => match self.next_char() {
                    Some('\n') => {}
                    Some(next) => self.push(next),
                    None => self.push('\\'),
                },
                b'#' if self.word.is_none() => {
                    if let Some(rel) = self.rest_bytes().iter().position(|&c| c == b'\n') {
                        self.i = self.i.saturating_add(rel);
                    } else {
                        self.i = self.bytes.len();
                    }
                }
                _ => self.push(char::from(b)),
            }
        }
        self.end_command();
        if !self.pending.is_empty() {
            return None;
        }
        Some(self.out)
    }
}

fn lexer(text: &str) -> Lexer<'_> {
    Lexer {
        src: text,
        bytes: text.as_bytes(),
        i: 0,
        out: Lexed::default(),
        cur: Vec::new(),
        word: None,
        pipeline: 0,
        pending: Vec::new(),
    }
}

/// The scripts the substitutions in expanded text run (`$(...)` and backticks, as in an unquoted
/// heredoc's body), or None when one is unclosed.
fn substitutions(text: &str) -> Option<Vec<String>> {
    let mut l = lexer(text);
    while let Some(rel) = l.rest_bytes().iter().position(|&b| matches!(b, b'\\' | b'$' | b'`')) {
        let hit = l.i.saturating_add(rel);
        let b = l.bytes.get(hit).copied()?;
        l.i = hit.saturating_add(1);
        match b {
            b'\\' => {
                let _ = l.next_char();
            }
            b'$' if l.peek_byte(0) == Some(b'(') => {
                l.i = l.i.saturating_add(1);
                let sub = l.balanced()?;
                l.out.subs.push(sub);
            }
            b'`' => {
                let sub = l.backtick()?;
                l.out.subs.push(sub);
            }
            _ => {}
        }
    }
    Some(l.out.subs)
}

/// The simple commands of `script`, or None when it cannot be read (an unclosed quote,
/// substitution or heredoc).
pub fn lex(script: &str) -> Option<Lexed> {
    lexer(script).run()
}

#[cfg(test)]
#[path = "shell_words_tests.rs"]
mod tests;

/// `words` as single-quoted shell words (single allocation, zero per-word intermediate strings).
pub fn quoted(words: &[String]) -> String {
    if words.is_empty() {
        return String::new();
    }
    let cap: usize =
        words.iter().map(|w| w.len().saturating_add(3)).fold(0usize, usize::saturating_add);
    let mut out = String::with_capacity(cap);
    for (idx, word) in words.iter().enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        out.push('\'');
        if !word.as_bytes().contains(&b'\'') {
            out.push_str(word);
        } else {
            let mut rest = word.as_str();
            while let Some(pos) = rest.find('\'') {
                if let Some(head) = rest.get(..pos) {
                    out.push_str(head);
                }
                out.push_str("'\\''");
                rest = rest.get(pos.saturating_add(1)..).unwrap_or_default();
            }
            out.push_str(rest);
        }
        out.push('\'');
    }
    out
}
