//! The reply length gate, shared by every Chief engine (Lawrence: "currently
//! i think the responses are generally too long"; a prompt rule alone did not
//! move the median reply). The send tool checks a reply's length: the first
//! send of a turn over the limit is refused with its word count, so Chief cuts
//! it itself (no other model touches its facts); a second send in that turn
//! posts as is, so a long answer the user asked for still goes out.
//!
//! Words are counted as the person reads them (Nov 12-19: 112 refusals, most
//! of them a status list of short lines or a table of pictures): a table row,
//! a picture and a code span are no prose, and a list is read line by line,
//! so its total is not judged, only each line.
//!
//! Dec 5 (Lawrence: "respond more like a human; so much shorter responses"):
//! at 45 words the cap was the length Chief wrote to (median 37 words over
//! his last 300 replies, 83% of them with PR numbers, shas or other ids), so
//! the cap is 30 and a reply that names work by two or more ids comes back
//! too, to be named in the person's words.

/// The most prose words a reply may have before its first send is refused.
/// A link counts as its text, not its URL. 0 turns the gate off.
pub const REPLY_MAX_WORDS: usize = 30;

/// The most ids (PR numbers, shas, workspace or tab ids) a reply's prose and
/// link texts may hold before its first send is refused. Code spans, URLs and
/// tables do not count, nor subagent ids (the app shows them as links).
pub const REPLY_MAX_IDS: usize = 1;

/// The most words of one list line, for `limit` prose words (23 for 30).
pub fn line_max_words(limit: usize) -> usize {
    limit * 7 / 9
}

/// `text` as the person reads it: a Markdown link `[t](url)` is `t`, a
/// picture `![alt](path)` and a table row are dropped, a code span is one word.
fn shown(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for line in text.lines() {
        if line.trim_start().starts_with('|') {
            out.push('\n');
            continue;
        }
        let mut rest = line;
        while !rest.is_empty() {
            let picture = rest.find("![");
            let link = rest.find("](");
            let code = rest.find('`');
            let next = [picture, link, code].into_iter().flatten().min();
            let Some(at) = next else {
                out.push_str(rest);
                break;
            };
            if Some(at) == picture
                && let Some(end) = rest[at..].find("](")
                && let Some(close) = rest[at + end + 2..].find(')')
            {
                out.push_str(&rest[..at]);
                out.push(' ');
                rest = &rest[at + end + 2 + close + 1..];
            } else if Some(at) == link
                && let Some(close) = rest[at + 2..].find(')')
            {
                out.push_str(&rest[..at]);
                out.push(' ');
                rest = &rest[at + 2 + close + 1..];
            } else if Some(at) == code
                && let Some(close) = rest[at + 1..].find('`')
            {
                out.push_str(&rest[..at]);
                out.push_str(" code ");
                rest = &rest[at + 1 + close + 1..];
            } else {
                out.push_str(&rest[..at + 1]);
                rest = &rest[at + 1..];
            }
        }
        out.push('\n');
    }
    out
}

fn count(text: &str) -> usize {
    text.split_whitespace()
        .filter(|w| w.chars().any(char::is_alphanumeric))
        .count()
}

/// A list line: `- `, `* `, `+ ` or `1. ` / `1) ` after any indent.
fn list_line(line: &str) -> bool {
    let t = line.trim_start();
    if let Some(rest) = t.strip_prefix(['-', '*', '+']) {
        return rest.starts_with(' ');
    }
    let digits = t.chars().take_while(char::is_ascii_digit).count();
    digits > 0 && {
        let rest = &t[digits..];
        (rest.starts_with(". ") || rest.starts_with(") ")) && digits < 4
    }
}

/// `text` as the person reads it, with code spans dropped: what
/// [`reply_ids`] looks in.
fn shown_without_code(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut code = false;
    for c in text.chars() {
        if c == '`' {
            code = !code;
            out.push(' ');
        } else if !code {
            out.push(c);
        }
    }
    shown(&out)
}

/// A PR or issue number (`#74916`, `hq#49086`), a sha or sha range
/// (`3e1f0a2`, `3e1f0a2..9b7c4d1`) or a cmux object id (`ws_9f3a…`).
fn is_id(token: &str) -> bool {
    if let Some((_, number)) = token.rsplit_once('#') {
        return number.len() >= 2 && number.bytes().all(|b| b.is_ascii_digit());
    }
    if ["ws_", "tab_", "pane_", "bld_", "bg_", "term_"]
        .iter()
        .any(|p| token.starts_with(p) && token.len() > p.len() + 5)
    {
        return true;
    }
    token.split("..").filter(|p| !p.is_empty()).all(|part| {
        let part = part.trim_start_matches('.');
        (7..=40).contains(&part.len())
            && part
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            && part.bytes().any(|b| b.is_ascii_digit())
            && part.bytes().any(|b| b.is_ascii_alphabetic())
    }) && !token.trim_matches('.').is_empty()
}

/// The ids in `text` as the person reads it (link texts included, code spans,
/// URLs and tables not).
pub fn reply_ids(text: &str) -> Vec<String> {
    shown_without_code(text)
        .split(|c: char| c.is_whitespace() || ",;:()[]\"'!?".contains(c))
        .map(|t| t.trim_end_matches('.'))
        .filter(|t| is_id(t))
        .map(str::to_owned)
        .collect()
}

/// The prose words of `text` and the words of each list line (an indented
/// line after a list line continues it).
fn parts(text: &str) -> (usize, Vec<usize>) {
    let mut prose = String::new();
    let mut lines: Vec<String> = Vec::new();
    for line in shown(text).lines() {
        if list_line(line) {
            lines.push(line.to_owned());
        } else if let Some(last) = lines.last_mut()
            && line.starts_with([' ', '\t'])
            && !line.trim().is_empty()
        {
            last.push(' ');
            last.push_str(line);
        } else {
            prose.push_str(line);
            prose.push('\n');
        }
    }
    (count(&prose), lines.iter().map(|l| count(l)).collect())
}

/// The words of `text` as the person reads them: links count as their text;
/// tables and pictures count nothing; a code span counts as one word.
pub fn reply_words(text: &str) -> usize {
    count(&shown(text))
}

/// The refusal for `text` when its prose is over `limit` words, one list
/// line is over [`line_max_words`] or it names work by more than
/// [`REPLY_MAX_IDS`] ids, and this turn has not been refused yet
/// (`refused_before`); None when it may post.
pub fn length_check(text: &str, limit: usize, refused_before: bool) -> Option<String> {
    if limit == 0 || refused_before {
        return None;
    }
    let (prose, lines) = parts(text);
    let line_limit = line_max_words(limit).max(1);
    let what = if prose > limit {
        format!("its prose is {prose} words and the limit is {limit}")
    } else if let Some((k, words)) = lines
        .iter()
        .enumerate()
        .find(|(_, words)| **words > line_limit)
    {
        format!(
            "list line {} is {words} words and the limit is {line_limit} a line",
            k + 1
        )
    } else {
        let ids = reply_ids(text);
        if ids.len() <= REPLY_MAX_IDS {
            return None;
        }
        return Some(format!(
            "send: refused, nothing was posted: it names work by {} ids ({}). \
Name each piece of work in the user's words and make that the link text (\"[the ⌘I fix](url)\", not \"[#74916](url)\"); \
keep a number only when the user asked for it or must type it (put that in a code span). \
Then send again; a second send this turn posts as is.",
            ids.len(),
            ids.join(", ")
        ));
    };
    Some(format!(
        "send: refused, nothing was posted: {what}. Tables, pictures and code spans do not count, \
and a list counts line by line. \
Text it like a colleague: the outcome in plain words and its link, one point per message; \
no steps, cause, tests or ids unless the user asked. \
Then send again; a second send this turn posts as is, for an answer the user asked to be long (or send it with `long: true` the first time)."
    ))
}
