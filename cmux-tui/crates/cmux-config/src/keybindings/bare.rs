//! Bare first strokes (no cmd, ctrl or opt: `g g`, `] f`) in keybindings.json
//! (K1, plans/cmux-next/customization.md). Only pages that own bare keys (the
//! diff viewer, a read-only markdown page) and a user key mode the person
//! entered (`keyMode.enter`, design/key-modes.md) take them; everywhere else a
//! bare key is typing. An entry whose first stroke is bare binds only when its
//! `when` requires one of [`OWNER_KEYS`] or a key mode ([`MODE_KEY`]` == 'name'`,
//! or `keyMode` for any mode) as an `&&` term and none of [`TEXT_KEYS`]; a
//! top-level `||` proves nothing, so it is refused. The app's
//! loader applies the same rule (`BareKeys` in CmuxNextActions), and
//! `schemas/keybindings/keybinding-vectors.json` pins both.
//!
//! The `when` grammar is the app's (`WhenClauseParser`): `!`, `&&`, `||`,
//! `==`, `!=`, `=~ /regex/`, `in`, `not in`, parentheses, `true`, `false`,
//! context keys and quoted or bare values. This reader only finds the
//! context keys a clause requires; the app still parses and evaluates it.

/// Context keys whose page owns bare keys (`ActionContext.bareKeyOwners`).
pub const OWNER_KEYS: &[&str] = &["diffViewerFocused", "markdownReadOnlyFocused"];

/// The context key naming the user key mode the person is in (`keyMode.enter`
/// sets it, Escape or `keyMode.exit` clears it): a mode owns bare keys in any
/// focus but a text field, so `keyMode == 'resize'` (or `keyMode`) as an `&&`
/// term lets a bare first stroke bind.
pub const MODE_KEY: &str = "keyMode";

/// Context keys that can hold while a text field has the keyboard.
pub const TEXT_KEYS: &[&str] = &[
    "textInputFocus",
    "textBoxFocused",
    "omnibarFocused",
    "terminalFocused",
    "agentPaneFocused",
    "codeEditorFocused",
    "markdownEditorFocused",
    "browserFocused",
];

/// Whether a normalized stroke has none of cmd, ctrl and opt (shift is part
/// of the key).
pub fn is_bare(stroke: &str) -> bool {
    !stroke.split('+').any(|part| matches!(part, "cmd" | "ctrl" | "opt"))
}

/// Bitmask of required key classes across top-level `&&` terms (zero allocation).
#[derive(Clone, Copy, Default)]
struct Reqs(u8);

impl Reqs {
    const NONE: Self = Self(0);
    const OWNER: Self = Self(1);
    const TEXT: Self = Self(2);

    #[inline]
    fn from_key(key: &[u8]) -> Self {
        if key == MODE_KEY.as_bytes() || OWNER_KEYS.iter().any(|owner| owner.as_bytes() == key) {
            Self::OWNER
        } else if TEXT_KEYS.iter().any(|text| text.as_bytes() == key) {
            Self::TEXT
        } else {
            Self::NONE
        }
    }

    #[inline]
    fn merge(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    #[inline]
    fn allows_bare(self) -> bool {
        (self.0 & Self::OWNER.0) != 0 && (self.0 & Self::TEXT.0) == 0
    }
}

/// Whether an entry whose first stroke is bare may bind under `when`.
pub fn may_bind(when: Option<&str>) -> bool {
    let Some(text) = when else {
        return false;
    };
    let mut parser = Parser { bytes: text.as_bytes(), index: 0 };
    let Some(reqs) = parser.or() else {
        return false;
    };
    parser.skip_space();
    parser.index >= parser.bytes.len() && reqs.allows_bare()
}

struct Parser<'a> {
    bytes: &'a [u8],
    index: usize,
}

/// Context key bytes: letters, digits, `.`, `_`, `-`, `:`.
#[inline]
fn is_word_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-' | b':')
}

/// Bare value bytes: key bytes plus `/`, `@`, `+`, `#`.
#[inline]
fn is_value_byte(byte: u8) -> bool {
    is_word_byte(byte) || matches!(byte, b'/' | b'@' | b'+' | b'#')
}

impl<'a> Parser<'a> {
    #[inline]
    fn peek(&self, offset: usize) -> Option<u8> {
        self.index.checked_add(offset).and_then(|pos| self.bytes.get(pos)).copied()
    }

    #[inline]
    fn skip_space(&mut self) {
        while matches!(self.peek(0), Some(b' ' | b'\t')) {
            self.index = self.index.saturating_add(1);
        }
    }

    #[inline]
    fn take(&mut self, token: &[u8]) -> bool {
        self.skip_space();
        if self.bytes.get(self.index..).is_some_and(|rest| rest.starts_with(token)) {
            self.index = self.index.saturating_add(token.len());
            true
        } else {
            false
        }
    }

    /// A keyword followed by a non-word byte (`in` must not eat `inbox`).
    fn take_word(&mut self, word: &str) -> bool {
        let word = word.as_bytes();
        let start = self.index;
        if !self.take(word) {
            return false;
        }
        if self.peek(0).is_some_and(is_word_byte) {
            self.index = start;
            return false;
        }
        true
    }

    fn or(&mut self) -> Option<Reqs> {
        let first = self.and()?;
        let mut alternatives = false;
        while self.take(b"||") {
            self.and()?;
            alternatives = true;
        }
        Some(if alternatives { Reqs::NONE } else { first })
    }

    fn and(&mut self) -> Option<Reqs> {
        let mut combined = self.unary()?;
        while self.take(b"&&") {
            combined = combined.merge(self.unary()?);
        }
        Some(combined)
    }

    fn unary(&mut self) -> Option<Reqs> {
        self.skip_space();
        if self.peek(0) == Some(b'!') && self.peek(1).is_some_and(|byte| byte != b'=') {
            self.index = self.index.saturating_add(1);
            self.unary()?;
            return Some(Reqs::NONE);
        }
        self.primary()
    }

    fn primary(&mut self) -> Option<Reqs> {
        if self.take(b"(") {
            let inner = self.or()?;
            return self.take(b")").then_some(inner);
        }
        if self.take_word("true") || self.take_word("false") {
            return Some(Reqs::NONE);
        }
        let key = self.key()?;
        if self.take(b"==") {
            let named = self.value()?;
            // `keyMode == 'resize'` requires the mode key as `keyMode` does.
            return Some(if key == MODE_KEY.as_bytes() && named {
                Reqs::OWNER
            } else {
                Reqs::NONE
            });
        }
        if self.take(b"!=") {
            self.value()?;
            return Some(Reqs::NONE);
        }
        if self.take(b"=~") {
            self.regex()?;
            return Some(Reqs::NONE);
        }
        let before_not = self.index;
        if self.take_word("not") {
            if !self.take_word("in") {
                self.index = before_not;
                return Some(Reqs::from_key(key));
            }
            self.key()?;
            return Some(Reqs::NONE);
        }
        if self.take_word("in") {
            self.key()?;
            return Some(Reqs::NONE);
        }
        Some(Reqs::from_key(key))
    }

    fn key(&mut self) -> Option<&'a [u8]> {
        self.skip_space();
        let start = self.index;
        while self.peek(0).is_some_and(is_word_byte) {
            self.index = self.index.saturating_add(1);
        }
        if self.index > start { self.bytes.get(start..self.index) } else { None }
    }

    /// A quoted or bare value: whether it is not empty (`''` is), or `None`
    /// when there is none.
    fn value(&mut self) -> Option<bool> {
        self.skip_space();
        let quote = self.peek(0)?;
        if quote == b'\'' || quote == b'"' {
            self.index = self.index.saturating_add(1);
            let start = self.index;
            while self.peek(0)? != quote {
                self.index = self.index.saturating_add(1);
            }
            let named = self.index > start;
            self.index = self.index.saturating_add(1);
            return Some(named);
        }
        let start = self.index;
        while self.peek(0).is_some_and(is_value_byte) {
            self.index = self.index.saturating_add(1);
        }
        (self.index > start).then_some(true)
    }

    fn regex(&mut self) -> Option<()> {
        self.skip_space();
        if self.peek(0)? != b'/' {
            return None;
        }
        self.index = self.index.saturating_add(1);
        while self.peek(0)? != b'/' {
            if self.peek(0) == Some(b'\\') && self.peek(1).is_some() {
                self.index = self.index.saturating_add(1);
            }
            self.index = self.index.saturating_add(1);
        }
        self.index = self.index.saturating_add(1);
        while self.peek(0).is_some_and(is_word_byte) {
            self.index = self.index.saturating_add(1);
        }
        Some(())
    }
}

#[cfg(test)]
#[path = "bare_tests.rs"]
mod tests;
