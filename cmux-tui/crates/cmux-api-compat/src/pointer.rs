//! RFC 6901 JSON pointers, plus one extension: the token `*` matches every
//! array element and every object member.

use crate::CompatError;

/// The wildcard token. A literal member named `*` cannot be addressed.
pub const WILDCARD: &str = "*";

/// Parses an RFC 6901 pointer (`""` is the whole document) into tokens.
pub fn parse(pointer: &str) -> Result<Vec<String>, CompatError> {
    if pointer.is_empty() {
        return Ok(Vec::new());
    }
    let Some(rest) = pointer.strip_prefix('/') else {
        return Err(CompatError::BadPointer(pointer.to_owned()));
    };
    rest.split('/').map(|token| unescape(token, pointer)).collect()
}

fn unescape(token: &str, pointer: &str) -> Result<String, CompatError> {
    if !token.as_bytes().contains(&b'~') {
        return Ok(token.to_owned());
    }
    let mut out = String::with_capacity(token.len());
    let mut chars = token.chars();
    while let Some(c) = chars.next() {
        if c == '~' {
            match chars.next() {
                Some('0') => out.push('~'),
                Some('1') => out.push('/'),
                _ => return Err(CompatError::BadPointer(pointer.to_owned())),
            }
        } else {
            out.push(c);
        }
    }
    Ok(out)
}

fn push_escaped(token: &str, out: &mut String) {
    if !token.bytes().any(|b| b == b'~' || b == b'/') {
        out.push_str(token);
        return;
    }
    for ch in token.chars() {
        match ch {
            '~' => out.push_str("~0"),
            '/' => out.push_str("~1"),
            _ => out.push(ch),
        }
    }
}

/// Escapes one token for use in a pointer.
pub fn escape(token: &str) -> String {
    if !token.bytes().any(|b| b == b'~' || b == b'/') {
        return token.to_owned();
    }
    let mut out = String::with_capacity(token.len().saturating_add(4));
    push_escaped(token, &mut out);
    out
}

/// Joins tokens back into a pointer.
pub fn join(tokens: &[String]) -> String {
    let cap: usize = tokens.iter().map(|t| t.len().saturating_add(1)).sum();
    let mut out = String::with_capacity(cap);
    for token in tokens {
        out.push('/');
        push_escaped(token, &mut out);
    }
    out
}

#[cfg(test)]
#[path = "pointer_api_compat_pointer_tests.rs"]
mod api_compat_pointer_tests;
