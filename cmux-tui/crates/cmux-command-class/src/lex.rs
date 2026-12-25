//! Shell lexer for command classification.
//!
//! Splits a command string into words, redirections and command separators,
//! resolving quoting and pulling out every command and process substitution
//! (`$(...)`, backticks, `<(...)`, `>(...)`, and unquoted heredoc bodies) so
//! the classifier judges them too.
//!
//! It does not execute or expand anything; anything it cannot balance (an
//! unclosed quote, substitution or subshell) is a [`LexError`] and the
//! classifier fails closed.

use std::borrow::Cow;

#[derive(Debug, Clone, Default)]
pub(crate) struct Word<'a> {
    /// Text of the word with quotes removed. Substitutions are left out, with
    /// the text only as a placeholder.
    pub(crate) text: Cow<'a, str>,
    /// The scripts of the command and process substitutions in this word.
    pub(crate) subs: Vec<Cow<'a, str>>,
    quoted: bool,
}

impl<'a> Word<'a> {
    #[inline]
    fn push_slice(&mut self, piece: &'a str) {
        if piece.is_empty() {
            return;
        }
        match &mut self.text {
            Cow::Borrowed("") => self.text = Cow::Borrowed(piece),
            Cow::Borrowed(existing) => {
                let mut owned = String::with_capacity(existing.len().saturating_add(piece.len()));
                owned.push_str(existing);
                owned.push_str(piece);
                self.text = Cow::Owned(owned);
            }
            Cow::Owned(owned) => owned.push_str(piece),
        }
    }

    #[inline]
    fn push_str(&mut self, piece: &str) {
        if piece.is_empty() {
            return;
        }
        self.text.to_mut().push_str(piece);
    }

    #[inline]
    fn push_char(&mut self, ch: char) {
        self.text.to_mut().push(ch);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RedirectKind {
    /// `>`, `>>`, `>|`, `&>`, `&>>`, `<>`: opens the target for writing.
    Write,
    /// `>&`: a file descriptor copy (`2>&1`), or a write when its target is a
    /// file name.
    DupOrWrite,
    /// `<`, `<&`, `<<<`, `<<`: reads, or feeds a heredoc.
    Read,
}

#[derive(Debug, Clone)]
pub(crate) enum Token<'a> {
    Word(Word<'a>),
    Redirect {
        kind: RedirectKind,
        op: &'static str,
        target: Word<'a>,
    },
    /// `|`, `|&`, `&&`, `||`, `;`, `;;`, a newline, `(` or `)`.
    Separator,
    /// `&` ending a command: it runs in the background.
    Background,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LexError;

/// Redirection operators, longest first so a prefix never shadows a longer one.
const REDIRECT_OPS: &[(&str, RedirectKind)] = &[
    ("&>>", RedirectKind::Write),
    ("&>", RedirectKind::Write),
    (">>", RedirectKind::Write),
    (">|", RedirectKind::Write),
    (">&", RedirectKind::DupOrWrite),
    ("<<<", RedirectKind::Read),
    ("<<-", RedirectKind::Read),
    ("<<", RedirectKind::Read),
    ("<>", RedirectKind::Write),
    ("<&", RedirectKind::Read),
    (">", RedirectKind::Write),
    ("<", RedirectKind::Read),
];

struct PendingHeredoc<'a> {
    token: usize,
    delimiter: Cow<'a, str>,
    strip_tabs: bool,
    expands: bool,
}

pub(crate) fn lex(src: &str) -> Result<Vec<Token<'_>>, LexError> {
    let mut lexer = Lexer::new(src);
    lexer.run()?;
    Ok(lexer.tokens)
}

/// The substitutions an unquoted heredoc body or a `${...}` expansion would
/// run. Quotes don't protect anything in a heredoc body, so this looks for
/// `$(` and backticks anywhere; finding too many only raises the class.
fn substitutions_in(text: &str) -> Result<Vec<Cow<'_, str>>, LexError> {
    if !text.as_bytes().iter().any(|&b| b == b'$' || b == b'`') {
        return Ok(Vec::new());
    }
    let mut lexer = Lexer::new(text);
    let mut subs = Vec::new();
    while let Some(b) = lexer.peek_byte() {
        match b {
            b'\\' => {
                lexer.advance_bytes(1);
                let _ = lexer.bump_char();
            }
            b'$' if lexer.peek_byte_at(1) == Some(b'(') => {
                lexer.advance_bytes(2);
                let inner = lexer.balanced(b'(', b')')?;
                // `$((...))` is arithmetic, which runs nothing itself.
                match inner {
                    Cow::Borrowed(borrowed) => match arithmetic_body(borrowed) {
                        Some(arith) => subs.extend(substitutions_in(arith)?),
                        None => subs.push(Cow::Borrowed(borrowed)),
                    },
                    Cow::Owned(owned) => match arithmetic_body(&owned) {
                        Some(arith) => {
                            for sub in substitutions_in(arith)? {
                                subs.push(Cow::Owned(sub.into_owned()));
                            }
                        }
                        None => subs.push(Cow::Owned(owned)),
                    },
                }
            }
            b'`' => {
                lexer.advance_bytes(1);
                subs.push(lexer.backtick()?);
            }
            _ => {
                lexer.advance_bytes(1);
                while lexer
                    .peek_byte()
                    .is_some_and(|next| next != b'\\' && next != b'$' && next != b'`')
                {
                    lexer.advance_bytes(1);
                }
            }
        }
    }
    Ok(subs)
}

/// The expression of `$((expr))`, given what's between `$(` and its `)`:
/// `(expr)` whose first `(` closes at the very end. `$((a); (b))` is a
/// substitution of two subshells, not arithmetic, and anything quoted inside
/// is treated as a substitution too, so it gets classified.
fn arithmetic_body(inner: &str) -> Option<&str> {
    let body = inner.strip_prefix('(')?;
    let mut depth = 1usize;
    for (at, &b) in body.as_bytes().iter().enumerate() {
        match b {
            b'(' => depth = depth.saturating_add(1),
            b')' => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    return (at.checked_add(1) == Some(body.len()))
                        .then(|| body.get(..at))
                        .flatten();
                }
            }
            b'\'' | b'"' | b'`' | b'\\' => return None,
            _ => {}
        }
    }
    None
}

struct Lexer<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
    tokens: Vec<Token<'a>>,
    pending: Vec<PendingHeredoc<'a>>,
    parens: usize,
    saw_case: bool,
}

#[inline]
fn is_word_end_byte(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b';' | b'&' | b'|' | b'(' | b')' | b'<' | b'>')
}

#[inline]
fn is_word_special_byte(b: u8) -> bool {
    is_word_end_byte(b) || matches!(b, b'\'' | b'"' | b'\\' | b'$' | b'`')
}

impl<'a> Lexer<'a> {
    fn new(src: &'a str) -> Self {
        Self {
            src,
            bytes: src.as_bytes(),
            pos: 0,
            tokens: Vec::with_capacity((src.len() / 8).clamp(4, 32)),
            pending: Vec::new(),
            parens: 0,
            saw_case: false,
        }
    }

    #[inline]
    fn peek_byte(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    #[inline]
    fn peek_byte_at(&self, offset: usize) -> Option<u8> {
        self.pos.checked_add(offset).and_then(|at| self.bytes.get(at)).copied()
    }

    #[inline]
    fn advance_bytes(&mut self, n: usize) {
        self.pos = self.pos.saturating_add(n);
    }

    #[inline]
    fn bump_char(&mut self) -> Option<char> {
        let b = self.bytes.get(self.pos).copied()?;
        if b < 0x80 {
            self.pos = self.pos.saturating_add(1);
            Some(char::from(b))
        } else {
            let ch = self.src.get(self.pos..)?.chars().next()?;
            self.pos = self.pos.saturating_add(ch.len_utf8());
            Some(ch)
        }
    }

    #[inline]
    fn slice(&self, start: usize, end: usize) -> &'a str {
        self.src.get(start..end).unwrap_or_default()
    }

    fn run(&mut self) -> Result<(), LexError> {
        while let Some(b) = self.peek_byte() {
            match b {
                b' ' | b'\t' | b'\r' => self.advance_bytes(1),
                b'\n' => {
                    self.advance_bytes(1);
                    self.tokens.push(Token::Separator);
                    if !self.pending.is_empty() {
                        self.read_heredocs()?;
                    }
                }
                b'#' => {
                    while self.peek_byte().is_some_and(|next| next != b'\n') {
                        self.advance_bytes(1);
                    }
                }
                b';' => {
                    self.advance_bytes(1);
                    if matches!(self.peek_byte(), Some(b';' | b'&')) {
                        self.advance_bytes(1);
                    }
                    self.tokens.push(Token::Separator);
                }
                b'&' => match self.peek_byte_at(1) {
                    Some(b'&') => {
                        self.advance_bytes(2);
                        self.tokens.push(Token::Separator);
                    }
                    Some(b'>') => self.redirect()?,
                    _ => {
                        self.advance_bytes(1);
                        self.tokens.push(Token::Background);
                    }
                },
                b'|' => {
                    self.advance_bytes(1);
                    if matches!(self.peek_byte(), Some(b'|' | b'&')) {
                        self.advance_bytes(1);
                    }
                    self.tokens.push(Token::Separator);
                }
                b'(' => {
                    self.advance_bytes(1);
                    self.parens = self.parens.saturating_add(1);
                    self.tokens.push(Token::Separator);
                }
                b')' => {
                    self.advance_bytes(1);
                    match self.parens.checked_sub(1) {
                        Some(open) => self.parens = open,
                        // A case pattern (`a)`) closes nothing; the caller
                        // fails closed on `case` itself.
                        None if self.saw_case => {}
                        None => return Err(LexError),
                    }
                    self.tokens.push(Token::Separator);
                }
                b'<' | b'>' if self.peek_byte_at(1) != Some(b'(') => self.redirect()?,
                _ => {
                    let word = self.word()?;
                    let fd_prefix = !word.quoted
                        && word.subs.is_empty()
                        && word.text.bytes().all(|digit| digit.is_ascii_digit())
                        && matches!(self.peek_byte(), Some(b'<' | b'>'))
                        && self.peek_byte_at(1) != Some(b'(');
                    if fd_prefix {
                        // `2>file`: the digits name the descriptor.
                        self.redirect()?;
                    } else {
                        if !word.quoted && word.text == "case" {
                            self.saw_case = true;
                        }
                        self.tokens.push(Token::Word(word));
                    }
                }
            }
        }
        if self.parens != 0 {
            return Err(LexError);
        }
        Ok(())
    }

    /// Reads one redirection: its operator at `pos`, then its target word.
    fn redirect(&mut self) -> Result<(), LexError> {
        let rest = self.bytes.get(self.pos..).unwrap_or_default();
        let (op, kind) = REDIRECT_OPS
            .iter()
            .copied()
            .find(|(op, _)| rest.starts_with(op.as_bytes()))
            .ok_or(LexError)?;
        self.advance_bytes(op.len());
        while matches!(self.peek_byte(), Some(b' ' | b'\t')) {
            self.advance_bytes(1);
        }
        if self.peek_byte().is_none_or(is_word_end_byte) {
            return Err(LexError);
        }
        let target = self.word()?;
        if op == "<<" || op == "<<-" {
            self.pending.push(PendingHeredoc {
                token: self.tokens.len(),
                delimiter: target.text.clone(),
                strip_tabs: op == "<<-",
                expands: !target.quoted,
            });
        }
        self.tokens.push(Token::Redirect { kind, op, target });
        Ok(())
    }

    /// After a newline, skips the bodies of the heredocs opened on the line
    /// that just ended, keeping the substitutions of each unquoted one.
    fn read_heredocs(&mut self) -> Result<(), LexError> {
        for heredoc in std::mem::take(&mut self.pending) {
            let body_start = self.pos;
            let mut body_end = body_start;
            while self.pos < self.bytes.len() {
                let start = self.pos;
                let rest = self.bytes.get(start..).unwrap_or_default();
                let (line_end, next_pos) = match rest.iter().position(|&b| b == b'\n') {
                    Some(rel) => {
                        (start.saturating_add(rel), start.saturating_add(rel).saturating_add(1))
                    }
                    None => (self.bytes.len(), self.bytes.len()),
                };
                self.pos = next_pos;
                let line = self.slice(start, line_end);
                let check = if heredoc.strip_tabs { line.trim_start_matches('\t') } else { line };
                if check == heredoc.delimiter.as_ref() {
                    break;
                }
                body_end = next_pos;
            }
            if heredoc.expands {
                let body = self.slice(body_start, body_end);
                let subs = substitutions_in(body)?;
                if let Some(Token::Redirect { target, .. }) = self.tokens.get_mut(heredoc.token) {
                    target.subs.extend(subs);
                }
            }
        }
        Ok(())
    }

    /// Reads one word starting at `pos`, up to an unquoted blank or operator.
    fn word(&mut self) -> Result<Word<'a>, LexError> {
        let mut word = Word::default();
        while let Some(b) = self.peek_byte() {
            match b {
                b'<' | b'>' if self.peek_byte_at(1) == Some(b'(') => {
                    self.advance_bytes(2);
                    word.subs.push(self.balanced(b'(', b')')?);
                    word.push_slice("<(...)");
                }
                _ if is_word_end_byte(b) => break,
                b'\'' => {
                    self.advance_bytes(1);
                    word.quoted = true;
                    let start = self.pos;
                    let rest = self.bytes.get(start..).unwrap_or_default();
                    let rel = rest.iter().position(|&ch| ch == b'\'').ok_or(LexError)?;
                    let end = start.saturating_add(rel);
                    word.push_slice(self.slice(start, end));
                    self.pos = end.saturating_add(1);
                }
                b'"' => {
                    self.advance_bytes(1);
                    word.quoted = true;
                    self.double_quoted(&mut word)?;
                }
                b'\\' => {
                    self.advance_bytes(1);
                    match self.bump_char() {
                        None | Some('\n') => {}
                        Some(ch) => {
                            word.quoted = true;
                            word.push_char(ch);
                        }
                    }
                }
                b'$' => self.dollar(&mut word, false)?,
                b'`' => {
                    self.advance_bytes(1);
                    word.subs.push(self.backtick()?);
                    word.push_slice("`...`");
                }
                _ => {
                    let start = self.pos;
                    self.advance_bytes(1);
                    while self.peek_byte().is_some_and(|next| !is_word_special_byte(next)) {
                        self.advance_bytes(1);
                    }
                    word.push_slice(self.slice(start, self.pos));
                }
            }
        }
        Ok(word)
    }

    /// Reads the inside of `"..."`; `pos` is just past the opening quote.
    fn double_quoted(&mut self, word: &mut Word<'a>) -> Result<(), LexError> {
        loop {
            let start = self.pos;
            while self.peek_byte().is_some_and(|b| !matches!(b, b'"' | b'\\' | b'$' | b'`')) {
                self.advance_bytes(1);
            }
            if self.pos > start {
                word.push_slice(self.slice(start, self.pos));
            }
            match self.peek_byte().ok_or(LexError)? {
                b'"' => {
                    self.advance_bytes(1);
                    return Ok(());
                }
                b'\\' => {
                    self.advance_bytes(1);
                    match self.bump_char().ok_or(LexError)? {
                        '\n' => {}
                        ch @ ('$' | '`' | '"' | '\\') => word.push_char(ch),
                        ch => {
                            word.push_char('\\');
                            word.push_char(ch);
                        }
                    }
                }
                b'$' => self.dollar(word, true)?,
                b'`' => {
                    self.advance_bytes(1);
                    word.subs.push(self.backtick()?);
                    word.push_slice("`...`");
                }
                _ => return Err(LexError),
            }
        }
    }

    /// Reads an expansion starting with `$` at `pos`.
    fn dollar(&mut self, word: &mut Word<'a>, in_double_quotes: bool) -> Result<(), LexError> {
        match self.peek_byte_at(1) {
            Some(b'(') => {
                self.advance_bytes(2);
                let inner = self.balanced(b'(', b')')?;
                match inner {
                    // `$((...))` is arithmetic; only a substitution inside it runs.
                    Cow::Borrowed(borrowed) => match arithmetic_body(borrowed) {
                        Some(arith) => word.subs.extend(substitutions_in(arith)?),
                        None => word.subs.push(Cow::Borrowed(borrowed)),
                    },
                    Cow::Owned(owned) => match arithmetic_body(&owned) {
                        Some(arith) => {
                            for sub in substitutions_in(arith)? {
                                word.subs.push(Cow::Owned(sub.into_owned()));
                            }
                        }
                        None => word.subs.push(Cow::Owned(owned)),
                    },
                }
                word.push_slice("$(...)");
            }
            Some(b'{') => {
                self.advance_bytes(2);
                let inner = self.balanced(b'{', b'}')?;
                match &inner {
                    Cow::Borrowed(borrowed) => word.subs.extend(substitutions_in(borrowed)?),
                    Cow::Owned(owned) => {
                        for sub in substitutions_in(owned)? {
                            word.subs.push(Cow::Owned(sub.into_owned()));
                        }
                    }
                }
                word.push_str("${");
                word.push_str(&inner);
                word.push_char('}');
            }
            Some(b'\'') if !in_double_quotes => {
                // `$'...'`: a quoted string with C escapes.
                self.advance_bytes(2);
                word.quoted = true;
                loop {
                    let start = self.pos;
                    while self.peek_byte().is_some_and(|b| b != b'\'' && b != b'\\') {
                        self.advance_bytes(1);
                    }
                    if self.pos > start {
                        word.push_slice(self.slice(start, self.pos));
                    }
                    match self.peek_byte().ok_or(LexError)? {
                        b'\'' => {
                            self.advance_bytes(1);
                            break;
                        }
                        b'\\' => {
                            self.advance_bytes(1);
                            let ch = self.bump_char().ok_or(LexError)?;
                            word.push_char(ch);
                        }
                        _ => return Err(LexError),
                    }
                }
            }
            Some(b'"') if !in_double_quotes => {
                // `$"..."`: a translatable double-quoted string.
                self.advance_bytes(2);
                word.quoted = true;
                self.double_quoted(word)?;
            }
            _ => {
                self.advance_bytes(1);
                word.push_slice("$");
            }
        }
        Ok(())
    }

    /// Reads up to the `close` matching an `open` just before `pos`, and
    /// returns what's between them. Quotes inside are skipped whole, and so
    /// are heredoc bodies, whose lines may hold an unmatched `close`.
    fn balanced(&mut self, open: u8, close: u8) -> Result<Cow<'a, str>, LexError> {
        let start = self.pos;
        let mut flushed = start;
        let mut owned: Option<String> = None;
        let mut depth = 1usize;
        let mut heredocs: Vec<(Cow<'a, str>, bool)> = Vec::new();
        loop {
            let b = self.peek_byte().ok_or(LexError)?;
            match b {
                b'\\' => {
                    self.advance_bytes(1);
                    self.bump_char().ok_or(LexError)?;
                }
                b'\'' => {
                    self.advance_bytes(1);
                    let rest = self.bytes.get(self.pos..).unwrap_or_default();
                    let rel = rest.iter().position(|&ch| ch == b'\'').ok_or(LexError)?;
                    self.pos = self.pos.saturating_add(rel).saturating_add(1);
                }
                b'"' => {
                    self.advance_bytes(1);
                    self.skip_double_quoted()?;
                }
                b'`' => {
                    let bt_open = self.pos;
                    self.advance_bytes(1);
                    let inner_bt = self.backtick()?;
                    if let Cow::Owned(unescaped) = inner_bt {
                        let buf = owned.get_or_insert_with(String::new);
                        buf.push_str(self.slice(flushed, bt_open));
                        buf.push('`');
                        buf.push_str(&unescaped);
                        buf.push('`');
                        flushed = self.pos;
                    }
                }
                b'<' if self.peek_byte_at(1) == Some(b'<')
                    && self.peek_byte_at(2) != Some(b'<') =>
                {
                    self.advance_bytes(2);
                    heredocs.push(self.skip_heredoc_delimiter()?);
                }
                b'\n' => {
                    self.advance_bytes(1);
                    for (delimiter, strip_tabs) in heredocs.drain(..) {
                        self.skip_heredoc_body(&delimiter, strip_tabs)?;
                    }
                }
                _ if b == close => {
                    let close_pos = self.pos;
                    self.advance_bytes(1);
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        return Ok(match owned {
                            None => Cow::Borrowed(self.slice(start, close_pos)),
                            Some(mut buf) => {
                                buf.push_str(self.slice(flushed, close_pos));
                                Cow::Owned(buf)
                            }
                        });
                    }
                }
                _ if b == open => {
                    self.advance_bytes(1);
                    depth = depth.saturating_add(1);
                }
                _ => {
                    self.advance_bytes(1);
                    while self.peek_byte().is_some_and(|next| {
                        !matches!(next, b'\\' | b'\'' | b'"' | b'`' | b'<' | b'\n')
                            && next != open
                            && next != close
                    }) {
                        self.advance_bytes(1);
                    }
                }
            }
        }
    }

    /// Skips `"..."`; `pos` is just past the opening quote.
    fn skip_double_quoted(&mut self) -> Result<(), LexError> {
        loop {
            while self.peek_byte().is_some_and(|b| b != b'\\' && b != b'"') {
                self.advance_bytes(1);
            }
            match self.peek_byte().ok_or(LexError)? {
                b'\\' => {
                    self.advance_bytes(1);
                    self.bump_char().ok_or(LexError)?;
                }
                b'"' => {
                    self.advance_bytes(1);
                    return Ok(());
                }
                _ => return Err(LexError),
            }
        }
    }

    /// Skips a heredoc's `-` and delimiter word after `<<`, returning the
    /// delimiter with its quotes removed and whether tabs are stripped.
    fn skip_heredoc_delimiter(&mut self) -> Result<(Cow<'a, str>, bool), LexError> {
        let strip_tabs = self.peek_byte() == Some(b'-');
        if strip_tabs {
            self.advance_bytes(1);
        }
        while matches!(self.peek_byte(), Some(b' ' | b'\t')) {
            self.advance_bytes(1);
        }
        let mut delimiter = Word::default();
        while let Some(b) = self.peek_byte().filter(|&b| !is_word_end_byte(b)) {
            match b {
                b'\'' | b'"' => {
                    let quote = b;
                    self.advance_bytes(1);
                    let start = self.pos;
                    let rest = self.bytes.get(start..).unwrap_or_default();
                    let rel = rest.iter().position(|&ch| ch == quote).ok_or(LexError)?;
                    let end = start.saturating_add(rel);
                    delimiter.push_slice(self.slice(start, end));
                    self.pos = end.saturating_add(1);
                }
                b'\\' => {
                    self.advance_bytes(1);
                    let ch = self.bump_char().ok_or(LexError)?;
                    delimiter.push_char(ch);
                }
                _ => {
                    let start = self.pos;
                    self.advance_bytes(1);
                    while self.peek_byte().is_some_and(|next| {
                        !is_word_end_byte(next) && !matches!(next, b'\'' | b'"' | b'\\')
                    }) {
                        self.advance_bytes(1);
                    }
                    delimiter.push_slice(self.slice(start, self.pos));
                }
            }
        }
        Ok((delimiter.text, strip_tabs))
    }

    /// Skips a heredoc body up to and including its delimiter line. A body
    /// with no delimiter line can't be told apart from the rest of the
    /// substitution, so it is an error.
    fn skip_heredoc_body(&mut self, delimiter: &str, strip_tabs: bool) -> Result<(), LexError> {
        loop {
            let start = self.pos;
            let rest = self.bytes.get(start..).unwrap_or_default();
            let nl = rest.iter().position(|&b| b == b'\n');
            let line_end = match nl {
                Some(rel) => start.saturating_add(rel),
                None => self.bytes.len(),
            };
            let line = self.slice(start, line_end);
            let check = if strip_tabs { line.trim_start_matches('\t') } else { line };
            if check == delimiter {
                self.pos = line_end;
                return Ok(());
            }
            if nl.is_none() {
                self.pos = self.bytes.len();
                return Err(LexError);
            }
            self.pos = line_end.saturating_add(1);
        }
    }

    /// Reads up to the closing backtick; `pos` is just past the opening one.
    fn backtick(&mut self) -> Result<Cow<'a, str>, LexError> {
        let start = self.pos;
        let mut owned: Option<String> = None;
        loop {
            let run_start = self.pos;
            while self.peek_byte().is_some_and(|b| b != b'`' && b != b'\\') {
                self.advance_bytes(1);
            }
            if let Some(buf) = owned.as_mut() {
                buf.push_str(self.slice(run_start, self.pos));
            }
            match self.peek_byte().ok_or(LexError)? {
                b'`' => {
                    let end = self.pos;
                    self.advance_bytes(1);
                    return Ok(match owned {
                        None => Cow::Borrowed(self.slice(start, end)),
                        Some(buf) => Cow::Owned(buf),
                    });
                }
                b'\\' => {
                    let esc_pos = self.pos;
                    self.advance_bytes(1);
                    let ch = self.bump_char().ok_or(LexError)?;
                    match ch {
                        '`' | '\\' | '$' => {
                            let buf =
                                owned.get_or_insert_with(|| self.slice(start, esc_pos).to_owned());
                            buf.push(ch);
                        }
                        other => {
                            if let Some(buf) = owned.as_mut() {
                                buf.push('\\');
                                buf.push(other);
                            }
                        }
                    }
                }
                _ => return Err(LexError),
            }
        }
    }
}
