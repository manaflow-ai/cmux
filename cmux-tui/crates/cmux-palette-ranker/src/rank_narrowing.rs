//! Incremental query-narrowing state across keystrokes.

use std::collections::VecDeque;

/// How many narrowed queries a ranker keeps: a backspace returns to the one it extends.
const STEPS_KEPT: usize = 32;

/// The candidate rows of recent queries, newest last, each query extending the one before.
#[derive(Default)]
pub(super) struct Steps(VecDeque<Step>);

struct Step {
    tokens: Vec<Vec<char>>,
    /// Sorted rows, every row the query or one that extends it can match.
    rows: Vec<usize>,
}

/// Whether `query` extends `shorter`: the same tokens but the last, which `query`'s token at
/// that place starts with, and maybe more tokens after it. Typing on, pasting onto the end or a
/// trailing space extend a query; a backspace or an edit before the end does not.
fn extends(shorter: &[Vec<char>], query: &[Vec<char>]) -> bool {
    let Some((last, before)) = shorter.split_last() else { return false };
    query.get(..before.len()) == Some(before)
        && query.get(before.len()).is_some_and(|token| token.starts_with(last))
}

impl Steps {
    /// The rows of the newest kept query that `tokens` extends; the newer ones it does not
    /// extend are dropped.
    pub(super) fn base(&mut self, tokens: &[Vec<char>]) -> Option<&[usize]> {
        while self.0.back().is_some_and(|step| !extends(&step.tokens, tokens)) {
            self.0.pop_back();
        }
        self.0.back().map(|step| step.rows.as_slice())
    }

    /// Keeps `rows` for `tokens`, which extend the newest kept query ([`Steps::base`] first).
    pub(super) fn push(&mut self, tokens: &[Vec<char>], rows: Vec<usize>) {
        if self.0.back().is_some_and(|step| step.tokens == tokens) {
            self.0.pop_back();
        }
        if self.0.len() >= STEPS_KEPT {
            self.0.pop_front();
        }
        self.0.push_back(Step { tokens: tokens.to_vec(), rows });
    }
}

/// What a ranker remembers between keystrokes so a keystroke that extends the query scores only
/// the rows the shorter query could still lead to, not every row.
///
/// Why the narrowed rows are every row the longer query can match:
/// - The strict pass keeps each row that matched (any tier) or may stem-match
///   ([`tier::may_stem_match`]). Every tier but four implies each token is a title, keyword,
///   subtitle or accessory match on its own (the substring tier's test), and a start of such a
///   token still is, so a longer query matches by them only rows the shorter one matched. A
///   stem match needs every token's head to start a title word, which holds for a start of the
///   token too. The four others, a whole title or scope keyword, a handle and an action id, the
///   query names: their rows come from prepared maps every keystroke ([`Prepared::named_rows`]).
/// - The typo pass keeps each row that may typo-match ([`tier::may_typo_match`]), whose test a
///   start of a token passes whenever the token does, and adds the strict rows and named rows.
///   It is kept only when a keystroke runs the typo pass, and extends from the newest typo step
///   the query extends.
#[derive(Default)]
pub(crate) struct Narrowing {
    pub(super) strict: Steps,
    pub(super) typo: Steps,
}

/// Merges two sorted lists of rows, each row once.
pub(super) fn merged(a: &[usize], b: &[usize]) -> Vec<usize> {
    if b.is_empty() {
        return a.to_vec();
    }
    if a.is_empty() {
        return b.to_vec();
    }
    let mut rows = Vec::with_capacity(a.len().saturating_add(b.len()));
    let (mut a, mut b) = (a.iter().copied().peekable(), b.iter().copied().peekable());
    loop {
        let next = match (a.peek().copied(), b.peek().copied()) {
            (Some(x), Some(y)) if x == y => {
                b.next();
                a.next()
            }
            (Some(x), Some(y)) if x < y => a.next(),
            (_, Some(_)) => b.next(),
            (Some(_), None) => a.next(),
            (None, None) => None,
        };
        let Some(next) = next else { break };
        rows.push(next);
    }
    rows
}

/// The rows a pass scores, in catalog order: every row, or a narrowed list.
pub(super) enum Candidates {
    All(usize),
    Rows(Vec<usize>),
}

impl Candidates {
    #[inline]
    pub(super) fn len(&self) -> usize {
        match self {
            Candidates::All(count) => *count,
            Candidates::Rows(rows) => rows.len(),
        }
    }

    pub(super) fn iter(&self) -> impl Iterator<Item = usize> + '_ {
        let (all, rows) = match self {
            Candidates::All(count) => (0..*count, &[][..]),
            Candidates::Rows(rows) => (0..0, rows.as_slice()),
        };
        all.chain(rows.iter().copied())
    }
}
