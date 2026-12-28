//! Compile-time string-pool compression for static `&'static str` struct
//! initializers (`packed_struct!`).
//!
//! Walks the struct initializer expression, collects every string literal (normal,
//! raw, `concat!(...)`, and `include_str` calls) into one contiguous UTF-8 byte
//! buffer with a LEB128 byte-length table, compresses the buffer with zstd-19,
//! proves round-trip decompression at compile time, and replaces each string
//! expression with a sequential cursor read (`__cmux_cursor.__next()`).

use proc_macro::{Delimiter, Group, Literal, Punct, Spacing, TokenStream, TokenTree};

use crate::{LEVEL, embedded_path, tokens};

pub(crate) fn expand_packed_struct(input: TokenStream) -> Result<TokenStream, String> {
    let mut collector = Collector::default();
    let rewritten = collector.rewrite_stream(input)?;

    let packed = zstd::bulk::compress(&collector.blob, LEVEL)
        .map_err(|error| format!("packed_struct!: cannot compress string pool: {error}"))?;
    let unpacked = zstd::bulk::decompress(&packed, collector.blob.len())
        .map_err(|error| format!("packed_struct!: cannot inflate string pool: {error}"))?;
    if unpacked != collector.blob {
        return Err("packed_struct!: string pool does not round-trip".to_owned());
    }

    let mut body = TokenStream::new();
    for include_call in collector.include_deps {
        body.extend(tokens("const _: &str ="));
        body.extend(include_call);
        body.extend(tokens(";"));
    }

    body.extend(tokens(
        "static __CMUX_PACKED_STRS: ::cmux_embed::PackedStr = ::cmux_embed::PackedStr::__new",
    ));
    let packed_args = TokenStream::from_iter([
        TokenTree::Literal(Literal::byte_string(&packed)),
        TokenTree::Punct(Punct::new(',', Spacing::Alone)),
        TokenTree::Literal(Literal::usize_suffixed(collector.blob.len())),
    ]);
    body.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, packed_args))]);
    body.extend(tokens("; static __CMUX_PACKED_LENS: &[u8] ="));
    body.extend([TokenTree::Literal(Literal::byte_string(&collector.lens))]);
    body.extend(tokens(
        "; let mut __cmux_cursor = ::cmux_embed::StrCursor::__new(__CMUX_PACKED_STRS.get(), __CMUX_PACKED_LENS);",
    ));
    body.extend(rewritten);
    Ok(TokenStream::from(TokenTree::Group(Group::new(Delimiter::Brace, body))))
}

#[derive(Default)]
struct Collector {
    blob: Vec<u8>,
    lens: Vec<u8>,
    include_deps: Vec<TokenStream>,
}

impl Collector {
    fn push_string(&mut self, text: &str) -> TokenStream {
        self.blob.extend_from_slice(text.as_bytes());
        push_leb128(&mut self.lens, text.len());
        tokens("__cmux_cursor.__next()")
    }

    fn rewrite_stream(&mut self, stream: TokenStream) -> Result<TokenStream, String> {
        let items: Vec<TokenTree> = stream.into_iter().collect();
        let mut out = TokenStream::new();
        let mut i: usize = 0;
        while let Some(item) = items.get(i) {
            let next1 = items.get(i.saturating_add(1));
            let next2 = items.get(i.saturating_add(2));

            // Preserve attributes (`#[...]` and `#![...]`) verbatim so doc comments
            // (`#[doc = "..."]`) and lint attributes are never rewritten.
            if let TokenTree::Punct(p) = item
                && p.as_char() == '#'
            {
                if let Some(t1 @ TokenTree::Group(g)) = next1
                    && g.delimiter() == Delimiter::Bracket
                {
                    out.extend([item.clone(), t1.clone()]);
                    i = i.saturating_add(2);
                    continue;
                }
                if let (Some(t1 @ TokenTree::Punct(bang)), Some(t2 @ TokenTree::Group(g))) =
                    (next1, next2)
                    && bang.as_char() == '!'
                    && g.delimiter() == Delimiter::Bracket
                {
                    out.extend([item.clone(), t1.clone(), t2.clone()]);
                    i = i.saturating_add(3);
                    continue;
                }
            }

            // Pack `include_str` calls calls while keeping an unnamed `const _: &str = ...;`
            // so rustc tracks rebuild dependencies and tree-input checks still see the embed.
            if let (
                TokenTree::Ident(ident),
                Some(t1 @ TokenTree::Punct(bang)),
                Some(t2 @ TokenTree::Group(args)),
            ) = (item, next1, next2)
                && ident.to_string() == "include_str"
                && bang.as_char() == '!'
                && args.delimiter() == Delimiter::Parenthesis
            {
                let call = TokenStream::from_iter([item.clone(), t1.clone(), t2.clone()]);
                let path = embedded_path(call.clone(), "packed_struct!")?;
                let text = std::fs::read_to_string(&path).map_err(|error| {
                    format!("packed_struct!: cannot read {}: {error}", path.display())
                })?;
                self.include_deps.push(call);
                out.extend(self.push_string(&text));
                i = i.saturating_add(3);
                continue;
            }

            // Pack `concat!("a", "b", ...)` string concatenations into one entry.
            if let (
                TokenTree::Ident(ident),
                Some(TokenTree::Punct(bang)),
                Some(TokenTree::Group(args)),
            ) = (item, next1, next2)
                && ident.to_string() == "concat"
                && bang.as_char() == '!'
                && args.delimiter() == Delimiter::Parenthesis
                && let Some(joined) = try_eval_concat(args.stream())?
            {
                out.extend(self.push_string(&joined));
                i = i.saturating_add(3);
                continue;
            }

            match item {
                TokenTree::Literal(lit) => {
                    if let Some(parsed) = parse_str_literal(lit)? {
                        out.extend(self.push_string(&parsed));
                    } else {
                        out.extend([item.clone()]);
                    }
                }
                TokenTree::Group(group) => {
                    let inner = self.rewrite_stream(group.stream())?;
                    let mut rebuilt = Group::new(group.delimiter(), inner);
                    rebuilt.set_span(group.span());
                    out.extend([TokenTree::Group(rebuilt)]);
                }
                _ => out.extend([item.clone()]),
            }
            i = i.saturating_add(1);
        }
        Ok(out)
    }
}

fn push_leb128(out: &mut Vec<u8>, mut value: usize) {
    loop {
        let mut byte = u8::try_from(value & 0x7f).unwrap_or(0);
        value >>= 7;
        if value != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if value == 0 {
            break;
        }
    }
}

fn try_eval_concat(stream: TokenStream) -> Result<Option<String>, String> {
    let items: Vec<TokenTree> = stream.into_iter().collect();
    if items.is_empty() {
        return Ok(Some(String::new()));
    }
    let mut joined = String::new();
    let mut expect_lit = true;
    for item in &items {
        if expect_lit {
            let TokenTree::Literal(lit) = item else {
                return Ok(None);
            };
            let Some(text) = parse_str_literal(lit)? else {
                return Ok(None);
            };
            joined.push_str(&text);
            expect_lit = false;
        } else if let TokenTree::Punct(p) = item
            && p.as_char() == ','
        {
            expect_lit = true;
        } else {
            return Ok(None);
        }
    }
    Ok(Some(joined))
}

/// Parses a Rust string literal (`"..."` or `r#"..."#`) into its exact UTF-8 text.
/// Returns `Ok(None)` for non-string literals (integers, floats, chars, byte strings).
pub(crate) fn parse_str_literal(literal: &Literal) -> Result<Option<String>, String> {
    let source = literal.to_string();
    if let Some(rest) = source.strip_prefix('"') {
        let inner = rest
            .strip_suffix('"')
            .ok_or_else(|| format!("packed_struct!: unterminated string literal {source}"))?;
        return parse_cooked_string(inner).map(Some);
    }
    if let Some(rest) = source.strip_prefix('r') {
        let hashes = rest.bytes().take_while(|&b| b == b'#').count();
        if let Some(after_hashes) = rest.get(hashes..)
            && let Some(after_open) = after_hashes.strip_prefix('"')
        {
            let closing_len = 1usize.saturating_add(hashes);
            if let Some(inner_end) = after_open.len().checked_sub(closing_len)
                && let Some(hash_start) = after_open.len().checked_sub(hashes)
                && after_open.as_bytes().get(inner_end) == Some(&b'"')
                && after_open
                    .as_bytes()
                    .get(hash_start..)
                    .is_some_and(|tail| tail.iter().all(|&b| b == b'#'))
                && let Some(inner) = after_open.get(..inner_end)
            {
                return Ok(Some(inner.replace("\r\n", "\n")));
            }
            return Err(format!("packed_struct!: malformed raw string literal {source}"));
        }
    }
    Ok(None)
}

fn parse_cooked_string(inner: &str) -> Result<String, String> {
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\r' && chars.peek() == Some(&'\n') {
            chars.next();
            out.push('\n');
            continue;
        }
        if ch != '\\' {
            out.push(ch);
            continue;
        }
        let Some(esc) = chars.next() else {
            return Err("packed_struct!: trailing backslash in string literal".to_owned());
        };
        match esc {
            'n' => out.push('\n'),
            'r' => out.push('\r'),
            't' => out.push('\t'),
            '\\' => out.push('\\'),
            '0' => out.push('\0'),
            '\'' => out.push('\''),
            '"' => out.push('"'),
            '\n' => skip_line_continuation(&mut chars),
            '\r' if chars.peek() == Some(&'\n') => {
                chars.next();
                skip_line_continuation(&mut chars);
            }
            'x' => {
                let hi = chars
                    .next()
                    .and_then(|c| c.to_digit(16))
                    .ok_or_else(|| "packed_struct!: invalid \\x escape".to_owned())?;
                let lo = chars
                    .next()
                    .and_then(|c| c.to_digit(16))
                    .ok_or_else(|| "packed_struct!: invalid \\x escape".to_owned())?;
                let byte = (hi << 4) | lo;
                if byte > 0x7f {
                    return Err(format!("packed_struct!: non-ASCII \\x{byte:02x} escape"));
                }
                let ascii = u8::try_from(byte)
                    .map_err(|_| format!("packed_struct!: non-ASCII \\x{byte:02x} escape"))?;
                out.push(char::from(ascii));
            }
            'u' => {
                if chars.next() != Some('{') {
                    return Err("packed_struct!: expected '{' after \\u".to_owned());
                }
                let mut val: u32 = 0;
                let mut digits: usize = 0;
                loop {
                    match chars.next() {
                        Some('}') => break,
                        Some('_') if digits > 0 => {}
                        Some(c) => {
                            let d = c.to_digit(16).ok_or_else(|| {
                                format!("packed_struct!: invalid hex digit '{c}' in \\u escape")
                            })?;
                            val = val
                                .checked_shl(4)
                                .map(|v| v | d)
                                .ok_or_else(|| "packed_struct!: \\u escape overflow".to_owned())?;
                            digits = digits.saturating_add(1);
                        }
                        None => return Err("packed_struct!: unterminated \\u escape".to_owned()),
                    }
                }
                if digits == 0 || digits > 6 {
                    return Err("packed_struct!: invalid \\u escape length".to_owned());
                }
                let decoded = char::from_u32(val)
                    .ok_or_else(|| format!("packed_struct!: invalid Unicode scalar U+{val:X}"))?;
                out.push(decoded);
            }
            other => {
                return Err(format!("packed_struct!: unsupported escape \\{other}"));
            }
        }
    }
    Ok(out)
}

fn skip_line_continuation(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) {
    while let Some(&c) = chars.peek() {
        if matches!(c, ' ' | '\t' | '\n' | '\r') {
            chars.next();
        } else {
            break;
        }
    }
}
