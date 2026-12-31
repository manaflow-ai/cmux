//! A background command whose exit may not be its own (`bg_start`, `hub/bg_tasks.rs`
//! `bg_view`, `bg_run::outcome`). The coordinator, 2026-11-11: "A rule in briefs only helps
//! agents who read it. A check in the tool covers every helper, even one whose brief forgot it."
//! Three times that day a test run failed (exit 1) while its task's end message said exit 0,
//! because the command was `cmux-ci test -- ... > log 2>&1; echo "cmux-ci exit $?" >> log`: the
//! shell's exit is its last stage's, the echo's.
//!
//! [`check`] reads the command string, never runs it, and names one of three shapes:
//!
//! - the top level ends on `echo`, `printf`, `true`, `:` or `exit 0` after an earlier `;` or
//!   newline list ran a real command whose failure nothing handled (no `set -e`, no `|| exit N`);
//! - the last list ends `|| true` (or `|| :`, `|| echo ...`, `|| exit 0`);
//! - a pipeline (`a | b`, `a |& b`) in the last list, or anywhere after `set -e`, with a real
//!   command left of a pipe and no `set -o pipefail` (or `set -euo pipefail`, `bash -o pipefail`)
//!   before it: its exit is the last stage's.
//!
//! A fourth shape: an earlier list ends on `&` and runs a real command, the last list is in the
//! foreground and no `wait` is there: the task ends with the foreground command, not the job.
//!
//! `bash -c '...'` / `sh -c "..."` as the last command is read again: its payload's shape is the
//! command's, with the options before `-c` (`-e`, `-o pipefail`, `-euo pipefail`) as its start.
//!
//! It is conservative: it warns only on a string it parsed. Quotes (`'`, `"`, `$'...'`),
//! backslashes, `$(...)`, backticks, `${...}`, comments and redirections are read; a heredoc's body
//! is skipped up to its delimiter. Anything else it does not follow gives no warning at all: a
//! subshell or `{ ...; }` group, `if`/`for`/`while`/`case`/functions, `[[ ]]`, `!`, `time`, a
//! `bash -c` payload that is not a plain literal (it holds `$` or a backtick), an unbalanced quote
//! or a heredoc with no end. It does not know what a script file or a wrapper (`timeout`, `env`,
//! `cmux-ci test -- bash -c ...`) does with an exit, and it never refuses a command: the task runs
//! as given, and only its start result and its end message carry the warning.

/// The reason a command's exit may not be its own, e.g. `last stage is echo`; `None` when none of
/// the module's shapes is there, or the string is not one it reads with confidence.
pub fn check(command: &str) -> Option<String> {
    check_from(command, State::default(), 0)
}

/// [`check`] for a task that already ended, whose end message and severity it feeds. A command
/// that ends on an `echo` or `printf` of its own status (`echo "exit $?" >> log`) or that writes
/// to a redirection, after an earlier real command, wrote that status down itself: the task's
/// exit 0 is the echo's and the author knows it, so its end is no warning and no `warn` notice.
/// The start of the same command still warns ([`check`]); every other shape is unchanged.
/// (Leo: "we should improve those automated notices and see how useful they are and if we can
/// reduce noise if there is any"; 4,015 end notices in 48 h, about half of them `warn`.)
pub fn check_end(command: &str) -> Option<String> {
    let why = check(command)?;
    if why.starts_with("last stage is ") && records_its_status(command) {
        return None;
    }
    Some(why)
}

/// The last command of the string, at the top level, is an `echo` or `printf` that carries `$?`
/// or a redirection.
fn records_its_status(command: &str) -> bool {
    let Some(lists) = lex(command).and_then(|t| parse(&t)) else { return false };
    let Some(cmd) = lists.last().and_then(|l| l.chain.last()).and_then(|p| p.last()) else {
        return false;
    };
    matches!(cmd.name(), Some("echo" | "printf"))
        && (cmd.redirected || cmd.named_words().iter().any(|w| w.raw.contains("$?")))
}

/// How deep `bash -c` payloads are read.
const DEPTH_MAX: usize = 4;

#[derive(Clone, Copy, Default)]
struct State {
    pipefail: bool,
    errexit: bool,
}

fn check_from(command: &str, mut st: State, depth: usize) -> Option<String> {
    let lists = parse(&lex(command)?)?;
    let (final_list, earlier) = lists.split_last()?;
    if final_list.background {
        return None;
    }
    // `long-wait ... > log 2>&1 &\nsleep 90; tail -5 log` (2026-12-15): the
    // task is the foreground shell, so it ends 0 at the `tail` while the wait it started runs on
    // with its output in the log, and nothing it later prints or exits reaches the task.
    if earlier.iter().any(|l| l.background && l.runs_real())
        && !lists.iter().any(|l| l.chain.iter().flatten().any(|c| c.name() == Some("wait")))
    {
        return Some(
            "a job backgrounded with & is not the task: the task ends with the last foreground \
             command, exit 0 whatever the job does; drop the & (the task is already background)"
                .to_owned(),
        );
    }
    let mut hidden_real = false;
    for list in earlier {
        if let Some(why) = st.walk(list, false) {
            return Some(why);
        }
        if !st.errexit && list.runs_real() && !list.handles_failure() {
            hidden_real = true;
        }
    }
    if let Some(why) = st.walk(final_list, true) {
        return Some(why);
    }
    let [cmd] = final_list.chain.last()?.as_slice() else { return None };
    if final_list.ops.last() == Some(&AndOr::Or)
        && let Some(what) = cmd.masks()
    {
        return Some(format!("|| {what} hides a failure"));
    }
    if final_list.chain.len() == 1
        && hidden_real
        && let Some(what) = cmd.masks()
    {
        return Some(format!("last stage is {what}"));
    }
    if depth < DEPTH_MAX
        && let Some((payload, start)) = cmd.shell_payload()
    {
        return check_from(&payload, start, depth.saturating_add(1));
    }
    None
}

impl State {
    /// Follows a list's `set` commands and names a pipeline whose exit is not its own: one in
    /// the last list, or anywhere under `set -e`.
    fn walk(&mut self, list: &List, last: bool) -> Option<String> {
        for p in &list.chain {
            if let [only] = p.as_slice()
                && only.name() == Some("set")
            {
                self.apply_set(&only.args());
                continue;
            }
            let Some((end, left)) = p.split_last() else { continue };
            if !left.is_empty()
                && !self.pipefail
                && (last || self.errexit)
                && left.iter().any(|c| !c.pipe_source())
            {
                let end = end.name().map_or("the last stage's".to_owned(), |n| format!("{n}'s"));
                return Some(format!("pipeline without pipefail, so the exit is {end}"));
            }
        }
        None
    }

    /// `set -e`, `set -o pipefail`, `set -euo pipefail`, `set +o pipefail`, ...
    fn apply_set(&mut self, args: &[Option<&str>]) {
        let mut it = args.iter();
        while let Some(arg) = it.next() {
            let Some(arg) = arg else { continue };
            let on = arg.starts_with('-');
            if !on && !arg.starts_with('+') {
                continue;
            }
            for c in arg.chars().skip(1) {
                match c {
                    'e' => self.errexit = on,
                    'o' => match it.next().copied().flatten() {
                        Some("pipefail") => self.pipefail = on,
                        Some("errexit") => self.errexit = on,
                        _ => {}
                    },
                    _ => {}
                }
            }
        }
    }
}

// ---- lexing ----

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Word(Word),
    Redir,
    Semi,
    Newline,
    Amp,
    And,
    Or,
    Pipe,
    Paren,
}

#[derive(Debug, Clone, PartialEq)]
struct Word {
    raw: String,
    /// Its value once quotes are removed, when it holds no expansion.
    lit: Option<String>,
}

/// Lookup table: `1` for bytes that are shell metacharacters (` `, `\t`, `\n`, `;`, `&`, `|`,
/// `(`, `)`, `<`, `>`). Every metacharacter is ASCII `< 0x80`.
const META_BYTE: [u8; 256] = [
    0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, // 0x00..0x0F (\t=9, \n=10)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x10..0x1F
    1, 0, 0, 0, 0, 0, 1, 0, 1, 1, 0, 0, 0, 0, 0, 0, // 0x20..0x2F (sp, &, (, ))
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 1, 0, // 0x30..0x3F (;, <, >)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x40..0x4F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x50..0x5F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x60..0x6F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, // 0x70..0x7F (|=0x7C)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x80..0x8F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x90..0x9F
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xA0..0xAF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xB0..0xBF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xC0..0xCF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xD0..0xDF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xE0..0xEF
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xF0..0xFF
];

/// Lookup table: `1` for bytes that are plain unquoted word characters (not metachar, not quote,
/// escape, `$`, or `` ` ``).
const WORD_PLAIN_BYTE: [u8; 256] = [
    1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 1, 1, 1, 1, // 0x00..0x0F (\t=9, \n=10)
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x10..0x1F
    0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, // 0x20..0x2F (sp, ", $, &, ', (, ))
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
fn is_meta_byte(b: u8) -> bool {
    META_BYTE.get(usize::from(b)).copied().unwrap_or(0) != 0
}

#[inline]
fn is_word_plain_byte(b: u8) -> bool {
    WORD_PLAIN_BYTE.get(usize::from(b)).copied().unwrap_or(0) != 0
}

/// A zero-copy byte cursor over the command's UTF-8 text; every read is checked, so no input panics.
struct Src<'a> {
    src: &'a str,
    b: &'a [u8],
    i: usize,
}

impl<'a> Src<'a> {
    #[inline]
    fn at(&self, k: usize) -> Option<u8> {
        self.b.get(self.i.checked_add(k)?).copied()
    }

    #[inline]
    fn peek(&self) -> Option<u8> {
        self.b.get(self.i).copied()
    }

    #[inline]
    fn rest_bytes(&self) -> &'a [u8] {
        self.b.get(self.i..).unwrap_or_default()
    }

    #[inline]
    fn rest_str(&self) -> &'a str {
        self.src.get(self.i..).unwrap_or_default()
    }

    #[inline]
    fn bump(&mut self, n: usize) {
        self.i = self.i.saturating_add(n);
    }

    #[inline]
    fn next_char(&mut self) -> Option<char> {
        let ch = self.rest_str().chars().next()?;
        self.i = self.i.saturating_add(ch.len_utf8());
        Some(ch)
    }

    #[inline]
    fn slice(&self, from: usize) -> &'a str {
        self.src.get(from..self.i).unwrap_or_default()
    }

    #[inline]
    fn text(&self, from: usize) -> String {
        self.slice(from).to_owned()
    }

    /// Past the next `close` byte; `None` when there is none.
    fn past(&mut self, close: u8, escapes: bool) -> Option<()> {
        if !escapes {
            let rel = self.rest_bytes().iter().position(|&c| c == close)?;
            self.i = self.i.saturating_add(rel).saturating_add(1);
            return Some(());
        }
        loop {
            let rel = self.rest_bytes().iter().position(|&c| c == close || c == b'\\')?;
            let hit = self.i.saturating_add(rel);
            let ch = self.b.get(hit).copied()?;
            self.i = hit.saturating_add(1);
            if ch == close {
                return Some(());
            }
            let _ = self.next_char();
        }
    }

    /// One line as a borrowed slice, without its newline (which it steps past).
    fn line_str(&mut self) -> &'a str {
        let from = self.i;
        match self.rest_bytes().iter().position(|&c| c == b'\n') {
            Some(rel) => {
                let end = from.saturating_add(rel);
                self.i = end.saturating_add(1);
                self.src.get(from..end).unwrap_or_default()
            }
            None => {
                self.i = self.b.len();
                self.src.get(from..).unwrap_or_default()
            }
        }
    }
}

/// The command as tokens; `None` for what it does not read (module docs).
fn lex(command: &str) -> Option<Vec<Tok>> {
    let mut src = Src { src: command, b: command.as_bytes(), i: 0 };
    let mut out = Vec::new();
    // Heredocs whose body starts after the next newline: (delimiter, strip leading tabs).
    let mut heredocs: Vec<(String, bool)> = Vec::new();
    let mut want_delim: Option<bool> = None;
    while let Some(c) = src.peek() {
        let next = src.at(1);
        match c {
            b' ' | b'\t' => {
                src.bump(1);
                while matches!(src.peek(), Some(b' ' | b'\t')) {
                    src.bump(1);
                }
            }
            b'\\' if next == Some(b'\n') => src.bump(2),
            b'#' => {
                if let Some(rel) = src.rest_bytes().iter().position(|&b| b == b'\n') {
                    src.bump(rel);
                } else {
                    src.i = src.b.len();
                }
            }
            b'\n' => {
                out.push(Tok::Newline);
                src.bump(1);
                for (delim, strip) in heredocs.drain(..) {
                    loop {
                        src.peek()?;
                        let line = src.line_str();
                        let line = if strip { line.trim_start_matches('\t') } else { line };
                        if line == delim {
                            break;
                        }
                    }
                }
            }
            b';' if matches!(next, Some(b';' | b'&')) => return None,
            b';' => {
                out.push(Tok::Semi);
                src.bump(1);
            }
            b'&' => match next {
                Some(b'&') => {
                    out.push(Tok::And);
                    src.bump(2);
                }
                Some(b'>') => {
                    out.push(Tok::Redir);
                    src.bump(if src.at(2) == Some(b'>') { 3 } else { 2 });
                }
                _ => {
                    out.push(Tok::Amp);
                    src.bump(1);
                }
            },
            b'|' => {
                out.push(if next == Some(b'|') { Tok::Or } else { Tok::Pipe });
                src.bump(if matches!(next, Some(b'|' | b'&')) { 2 } else { 1 });
            }
            b'(' | b')' => {
                out.push(Tok::Paren);
                src.bump(1);
            }
            b'<' | b'>' if next == Some(b'(') => {
                // Process substitution: one opaque word.
                let from = src.i;
                src.bump(1);
                skip_balanced(&mut src)?;
                out.push(Tok::Word(Word { raw: src.text(from), lit: None }));
            }
            b'<' | b'>' => {
                let (len, heredoc) = redir_len(&src);
                if let Some(strip) = heredoc {
                    want_delim = Some(strip);
                }
                out.push(Tok::Redir);
                src.bump(len);
            }
            c if c.is_ascii_digit() && fd_digits(&src).is_some() => {
                // A fd number before a redirection (`2>`): the redirection follows.
                src.bump(fd_digits(&src)?);
            }
            _ => {
                let word = lex_word(&mut src)?;
                if let Some(strip) = want_delim.take() {
                    heredocs.push((word.lit.clone()?, strip));
                }
                out.push(Tok::Word(word));
            }
        }
    }
    if !heredocs.is_empty() || want_delim.is_some() {
        return None;
    }
    Some(out)
}

/// The redirection operator's length at the cursor, and for a heredoc whether it strips tabs.
fn redir_len(src: &Src<'_>) -> (usize, Option<bool>) {
    match (src.at(0), src.at(1), src.at(2)) {
        (Some(b'<'), Some(b'<'), Some(b'<')) => (3, None),
        (Some(b'<'), Some(b'<'), Some(b'-')) => (3, Some(true)),
        (Some(b'<'), Some(b'<'), _) => (2, Some(false)),
        (Some(b'<'), Some(b'>' | b'&'), _) | (Some(b'>'), Some(b'>' | b'&' | b'|'), _) => (2, None),
        _ => (1, None),
    }
}

/// How many digits start here when a redirection follows them (`2>`), else `None`.
fn fd_digits(src: &Src<'_>) -> Option<usize> {
    let mut k = 0;
    while src.at(k).is_some_and(|c| c.is_ascii_digit()) {
        k = k.saturating_add(1);
    }
    matches!(src.at(k), Some(b'<' | b'>')).then_some(k)
}

/// One word: its raw text and its literal value.
fn lex_word(src: &mut Src<'_>) -> Option<Word> {
    let from = src.i;
    // Fast path: pure plain unquoted word (no quotes, escapes, or expansions).
    if let Some(first) = src.peek()
        && is_word_plain_byte(first)
    {
        let mut end = src.i.saturating_add(1);
        while let Some(&nb) = src.b.get(end) {
            if is_word_plain_byte(nb) {
                end = end.saturating_add(1);
            } else {
                break;
            }
        }
        if src.b.get(end).is_none_or(|&nb| is_meta_byte(nb)) {
            src.i = end;
            let raw = src.slice(from);
            return Some(Word { raw: raw.to_owned(), lit: Some(raw.to_owned()) });
        }
    }
    let mut lit = String::new();
    let mut expands = false;
    while let Some(c) = src.peek().filter(|&c| !is_meta_byte(c)) {
        if is_word_plain_byte(c) {
            let start = src.i;
            let mut end = start.saturating_add(1);
            while let Some(&nb) = src.b.get(end) {
                if is_word_plain_byte(nb) {
                    end = end.saturating_add(1);
                } else {
                    break;
                }
            }
            src.i = end;
            lit.push_str(src.slice(start));
            continue;
        }
        match c {
            b'\\' => {
                src.bump(1);
                match src.next_char()? {
                    '\n' => {}
                    ch => lit.push(ch),
                }
            }
            b'\'' => {
                src.bump(1);
                let start = src.i;
                let rel = src.rest_bytes().iter().position(|&b| b == b'\'')?;
                let hit = start.saturating_add(rel);
                if let Some(chunk) = src.src.get(start..hit) {
                    lit.push_str(chunk);
                }
                src.i = hit.saturating_add(1);
            }
            b'"' => {
                src.bump(1);
                loop {
                    let start = src.i;
                    let rel = src
                        .rest_bytes()
                        .iter()
                        .position(|&b| matches!(b, b'"' | b'\\' | b'$' | b'`'))?;
                    let hit = start.saturating_add(rel);
                    if hit > start
                        && let Some(chunk) = src.src.get(start..hit)
                    {
                        lit.push_str(chunk);
                    }
                    src.i = hit;
                    match src.peek()? {
                        b'"' => {
                            src.bump(1);
                            break;
                        }
                        b'\\' => {
                            src.bump(1);
                            let next = src.next_char()?;
                            if !matches!(next, '$' | '`' | '"' | '\\' | '\n') {
                                lit.push('\\');
                            }
                            if next != '\n' {
                                lit.push(next);
                            }
                        }
                        b'$' | b'`' => {
                            expands = true;
                            skip_expansion(src)?;
                        }
                        _ => {}
                    }
                }
            }
            b'$' | b'`' => {
                expands = true;
                skip_expansion(src)?;
            }
            _ => {
                if let Some(ch) = src.next_char() {
                    lit.push(ch);
                }
            }
        }
    }
    Some(Word { raw: src.text(from), lit: (!expands).then_some(lit) })
}

/// Past an expansion at the cursor (`$name`, `$?`, `$(...)`, `$((...))`, `${...}`, `$'...'`,
/// a backtick).
fn skip_expansion(src: &mut Src<'_>) -> Option<()> {
    if src.peek()? == b'`' {
        src.bump(1);
        return src.past(b'`', true);
    }
    match src.at(1) {
        Some(b'(') => {
            src.bump(1);
            skip_balanced(src)
        }
        Some(b'{') => {
            src.bump(2);
            src.past(b'}', false)
        }
        Some(b'\'') => {
            src.bump(2);
            src.past(b'\'', true)
        }
        _ => {
            src.bump(1);
            Some(())
        }
    }
}

/// Past the `)` that closes the `(` at the cursor, minding quotes inside.
fn skip_balanced(src: &mut Src<'_>) -> Option<()> {
    let mut depth = 0usize;
    loop {
        let rel = src
            .rest_bytes()
            .iter()
            .position(|&b| matches!(b, b'(' | b')' | b'\\' | b'\'' | b'"'))?;
        src.i = src.i.saturating_add(rel);
        match src.peek()? {
            b'(' => {
                depth = depth.saturating_add(1);
                src.bump(1);
            }
            b')' => {
                depth = depth.saturating_sub(1);
                src.bump(1);
                if depth == 0 {
                    return Some(());
                }
            }
            b'\\' => {
                src.bump(1);
                let _ = src.next_char();
            }
            b'\'' => {
                src.bump(1);
                src.past(b'\'', false)?;
            }
            b'"' => {
                src.bump(1);
                src.past(b'"', true)?;
            }
            _ => src.bump(1),
        }
    }
}

// ---- parsing ----

#[derive(Debug, PartialEq)]
enum AndOr {
    And,
    Or,
}

/// One simple command's words, redirections and their targets left out.
#[derive(Debug, Default)]
struct Cmd {
    words: Vec<Word>,
    /// A redirection (`>> log`, `2>&1`) was on the command.
    redirected: bool,
}

type Pipeline = Vec<Cmd>;

/// Pipelines joined by `&&` / `||`, ended by `;`, `&` or a newline.
#[derive(Debug, Default)]
struct List {
    chain: Vec<Pipeline>,
    ops: Vec<AndOr>,
    background: bool,
}

const RESERVED: [&str; 22] = [
    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac",
    "function", "select", "{", "}", "[[", "]]", "!", "time", "coproc", "((",
];

/// Ends the command into its pipeline; an empty one (`| |`, `; ;`) is not read.
fn end_cmd(cmd: &mut Cmd, pipe: &mut Pipeline) -> Option<()> {
    if cmd.words.is_empty() {
        return None;
    }
    pipe.push(std::mem::take(cmd));
    Some(())
}

fn parse(toks: &[Tok]) -> Option<Vec<List>> {
    let mut lists = Vec::new();
    let mut list = List::default();
    let mut pipe: Pipeline = Vec::new();
    let mut cmd = Cmd::default();
    let mut target = false;
    // After `&&`, `||` or `|` a newline continues the line.
    let mut continues = false;
    for t in toks {
        if target && !matches!(t, Tok::Word(_)) {
            return None;
        }
        let blank = cmd.words.is_empty() && pipe.is_empty() && list.chain.is_empty();
        match t {
            Tok::Word(_) if target => {
                target = false;
                continues = false;
            }
            Tok::Word(w) => {
                if cmd.words.iter().all(Cmd::assignment)
                    && w.lit.as_deref().is_some_and(|l| RESERVED.contains(&l))
                {
                    return None;
                }
                cmd.words.push(w.clone());
                continues = false;
            }
            Tok::Redir => {
                target = true;
                cmd.redirected = true;
            }
            Tok::Pipe => {
                end_cmd(&mut cmd, &mut pipe)?;
                continues = true;
            }
            Tok::And | Tok::Or => {
                end_cmd(&mut cmd, &mut pipe)?;
                list.chain.push(std::mem::take(&mut pipe));
                list.ops.push(if *t == Tok::And { AndOr::And } else { AndOr::Or });
                continues = true;
            }
            Tok::Newline if continues || blank => {}
            Tok::Semi | Tok::Newline | Tok::Amp => {
                end_cmd(&mut cmd, &mut pipe)?;
                list.chain.push(std::mem::take(&mut pipe));
                list.background = *t == Tok::Amp;
                lists.push(std::mem::take(&mut list));
            }
            Tok::Paren => return None,
        }
    }
    if target || continues {
        return None;
    }
    if !cmd.words.is_empty() {
        end_cmd(&mut cmd, &mut pipe)?;
        list.chain.push(pipe);
        lists.push(list);
    } else if !pipe.is_empty() || !list.chain.is_empty() {
        return None;
    }
    Some(lists)
}

impl Cmd {
    /// `NAME=value` (or `NAME+=value`) before the command's name.
    fn assignment(w: &Word) -> bool {
        let Some((name, _)) = w.raw.split_once('=') else { return false };
        let name = name.strip_suffix('+').unwrap_or(name);
        let mut chars = name.chars();
        chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
            && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
    }

    /// The words from its name on; empty for a command of only assignments.
    fn named_words(&self) -> &[Word] {
        let at = self.words.iter().position(|w| !Self::assignment(w)).unwrap_or(self.words.len());
        self.words.get(at..).unwrap_or_default()
    }

    /// Its name's literal value; `None` for one that expands (`$CMD`) or only assignments.
    fn name(&self) -> Option<&str> {
        self.named_words().first()?.lit.as_deref()
    }

    fn args(&self) -> Vec<Option<&str>> {
        self.named_words().iter().skip(1).map(|w| w.lit.as_deref()).collect()
    }

    /// What it is when it always succeeds and so stands in for the exit before it.
    fn masks(&self) -> Option<String> {
        match self.name()? {
            n @ ("echo" | "printf" | "true" | ":") => Some(n.to_owned()),
            "exit" if self.args() == [Some("0")] => Some("exit 0".to_owned()),
            _ => None,
        }
    }

    /// Setup that is not the work whose exit matters.
    fn setup(&self) -> bool {
        self.named_words().is_empty()
            || matches!(
                self.name(),
                Some(
                    "cd" | "set"
                        | "export"
                        | "unset"
                        | "shopt"
                        | "trap"
                        | "umask"
                        | "alias"
                        | "declare"
                        | "typeset"
                        | "local"
                        | "readonly"
                        | "pushd"
                        | "popd"
                        | "echo"
                        | "printf"
                        | "true"
                        | ":"
                )
            )
    }

    /// A stage left of a pipe whose failure would not matter anyway.
    fn pipe_source(&self) -> bool {
        matches!(self.name(), Some("echo" | "printf" | "cat" | "true" | ":" | "yes"))
    }

    /// `bash -c 'PAYLOAD'` (or `sh`): the payload when it is a plain literal, and the state its
    /// options start it in (`-e`, `-o pipefail`, `-euo pipefail`).
    fn shell_payload(&self) -> Option<(String, State)> {
        let name = self.name()?;
        if !matches!(name.rsplit('/').next(), Some("bash" | "sh")) {
            return None;
        }
        let mut st = State::default();
        let args = self.args();
        let mut it = args.iter();
        while let Some(arg) = it.next() {
            let flags = (*arg)?.strip_prefix('-')?;
            if flags.is_empty() || !flags.chars().all(|c| c.is_ascii_alphabetic()) {
                return None;
            }
            let mut has_c = false;
            for c in flags.chars() {
                match c {
                    'c' => has_c = true,
                    'e' => st.errexit = true,
                    'o' => match it.next().copied().flatten()? {
                        "pipefail" => st.pipefail = true,
                        "errexit" => st.errexit = true,
                        _ => {}
                    },
                    'l' | 'x' | 'u' | 'v' | 'i' => {}
                    _ => return None,
                }
            }
            if has_c {
                return Some((it.next().copied().flatten()?.to_owned(), st));
            }
        }
        None
    }
}

impl List {
    fn runs_real(&self) -> bool {
        self.chain.iter().flatten().any(|c| !c.setup())
    }

    /// It ends `|| exit N` (N not 0) or `|| exit`, which keeps a failure.
    fn handles_failure(&self) -> bool {
        if self.ops.last() != Some(&AndOr::Or) {
            return false;
        }
        let Some([cmd]) = self.chain.last().map(Vec::as_slice) else { return false };
        matches!(cmd.name(), Some("exit" | "return")) && cmd.masks().is_none()
    }
}

#[cfg(test)]
#[path = "bg_exit_masking_tests.rs"]
mod tests;
