//! Compile-time embed macros for `cmux-embed`:
//! - `packed_str!`: compresses an `include_str!` file with zstd-19 at compile
//!   time into a `cmux_embed::PackedStr`.
//! - `minified_json_str!`: strips insignificant RFC 8259 JSON whitespace from
//!   an `include_str!` file at compile time into a plain `&'static str`.
//!
//! Both macros keep the original `include_str!` call inside an unnamed
//! constant: rustc then records the file as a rebuild dependency, and
//! `scripts/ci/check_cmux_tui_tree_inputs.py` still discovers the embed.
//! Nothing reads that constant, so its raw bytes are omitted from the binary.

mod json;
mod packed_files;
mod packed_struct;

use std::path::PathBuf;

use proc_macro::{Delimiter, Group, Literal, Punct, Spacing, Span, TokenStream, TokenTree};

/// zstd's highest level short of `--ultra`: the catalogs are a few MB, so a
/// build pays well under a second for them, and inflating does not get slower.
const LEVEL: i32 = 19;

/// `packed_str!(include_str!("path"))`,
/// `packed_str!` over `concat("a", "b", ...)`, or
/// `packed_str!(include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/path")))`.
#[proc_macro]
pub fn packed_str(input: TokenStream) -> TokenStream {
    match expand_packed(input) {
        Ok(tokens) => tokens,
        Err(message) => error(&message),
    }
}

/// `minified_json_str!(include_str!("path"))` (same path forms as
/// `packed_str!`): validates the file as RFC 8259 JSON, strips insignificant
/// structural whitespace at compile time, and expands to a plain `&'static str`.
///
/// Use this when callers borrow slices directly from the static text across
/// processes (sharing clean read-only binary pages without heap inflation) or
/// when the public API exposes `&'static str`.
#[proc_macro]
pub fn minified_json_str(input: TokenStream) -> TokenStream {
    match expand_minified_json(input) {
        Ok(tokens) => tokens,
        Err(message) => error(&message),
    }
}

/// `packed_struct!({ ... })`: compresses every string literal (normal, raw,
/// `concat!(...)`, and `include_str` calls) inside a struct initializer into
/// one zstd-19 string pool decoded lazily via `cmux_embed::StrCursor`.
#[proc_macro]
pub fn packed_struct(input: TokenStream) -> TokenStream {
    match packed_struct::expand_packed_struct(input) {
        Ok(tokens) => tokens,
        Err(message) => error(&message),
    }
}

/// `packed_files!([("key", include_str_call), ...])`: compresses a table of embedded
/// UTF-8 files into one solid zstd-19 `cmux_embed::PackedFiles` bundle sorted by
/// extension/path for cross-file dictionary sharing while preserving entry order.
#[proc_macro]
pub fn packed_files(input: TokenStream) -> TokenStream {
    match packed_files::expand_packed_files(input) {
        Ok(tokens) => tokens,
        Err(message) => error(&message),
    }
}

fn expand_packed(input: TokenStream) -> Result<TokenStream, String> {
    let path = embedded_path(input.clone(), "packed_str!")?;
    let text = std::fs::read_to_string(&path)
        .map_err(|error| format!("packed_str!: cannot read {}: {error}", path.display()))?;
    let packed = zstd::bulk::compress(text.as_bytes(), LEVEL)
        .map_err(|error| format!("packed_str!: cannot compress {}: {error}", path.display()))?;
    // The runtime inflates without a fallible path of its own to report on;
    // prove here, once per build, that these bytes give the text back.
    let unpacked = zstd::bulk::decompress(&packed, text.len())
        .map_err(|error| format!("packed_str!: cannot inflate {}: {error}", path.display()))?;
    if unpacked != text.as_bytes() {
        return Err(format!("packed_str!: {} does not round-trip", path.display()));
    }

    let mut body = TokenStream::new();
    body.extend(tokens("const _: &str ="));
    body.extend(input);
    body.extend(tokens("; ::cmux_embed::PackedStr::__new"));
    let args = TokenStream::from_iter([
        TokenTree::Literal(Literal::byte_string(&packed)),
        TokenTree::Punct(Punct::new(',', Spacing::Alone)),
        TokenTree::Literal(Literal::usize_suffixed(text.len())),
    ]);
    body.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, args))]);
    Ok(TokenStream::from(TokenTree::Group(Group::new(Delimiter::Brace, body))))
}

fn expand_minified_json(input: TokenStream) -> Result<TokenStream, String> {
    let path = embedded_path(input.clone(), "minified_json_str!")?;
    let text = std::fs::read_to_string(&path)
        .map_err(|error| format!("minified_json_str!: cannot read {}: {error}", path.display()))?;
    let minified = json::minify_json(&text).map_err(|error| {
        format!("minified_json_str!: invalid JSON in {}: {error}", path.display())
    })?;

    let mut body = TokenStream::new();
    body.extend(tokens("const _: &str ="));
    body.extend(input);
    body.extend(tokens(";"));
    body.extend([TokenTree::Literal(Literal::string(&minified))]);
    Ok(TokenStream::from(TokenTree::Group(Group::new(Delimiter::Brace, body))))
}

/// The file the `include_str!` argument names, resolved as rustc resolves it.
fn embedded_path(input: TokenStream, macro_name: &str) -> Result<PathBuf, String> {
    // Not the macro call itself: check_cmux_tui_tree_inputs.py would read that as an embed.
    let usage = format!(
        "{macro_name} takes one include_str call: of a plain \"path\" literal, of \
         concat(\"a\", \"b\", ...), or of concat(env(\"CARGO_MANIFEST_DIR\"), \"/path\")"
    );
    let mut trees = input.into_iter();
    let (
        Some(TokenTree::Ident(name)),
        Some(TokenTree::Punct(bang)),
        Some(TokenTree::Group(args)),
        None,
    ) = (trees.next(), trees.next(), trees.next(), trees.next())
    else {
        return Err(usage);
    };
    if name.to_string() != "include_str"
        || bang.as_char() != '!'
        || args.delimiter() != Delimiter::Parenthesis
    {
        return Err(usage);
    }
    let args: Vec<TokenTree> = args.stream().into_iter().collect();
    match args.as_slice() {
        // Relative to the file the macro is called in, as include_str! reads it.
        [single] => {
            let literal = extract_literal(single, macro_name)?;
            let relative = string_literal(&literal, macro_name)?;
            resolve_relative_path(&literal, &relative, macro_name)
        }
        [TokenTree::Ident(concat), TokenTree::Punct(bang), TokenTree::Group(parts)]
            if concat.to_string() == "concat" && bang.as_char() == '!' =>
        {
            let parts: Vec<TokenTree> = parts.stream().into_iter().collect();
            if let [
                TokenTree::Ident(env),
                TokenTree::Punct(env_bang),
                TokenTree::Group(var),
                TokenTree::Punct(comma),
                rest_tree,
            ] = parts.as_slice()
                && env.to_string() == "env"
                && env_bang.as_char() == '!'
                && comma.as_char() == ','
            {
                let var: Vec<TokenTree> = var.stream().into_iter().collect();
                let [var_tree] = var.as_slice() else {
                    return Err(usage);
                };
                let var_lit = extract_literal(var_tree, macro_name)?;
                if string_literal(&var_lit, macro_name)? != "CARGO_MANIFEST_DIR" {
                    return Err(usage);
                }
                let rest_lit = extract_literal(rest_tree, macro_name)?;
                let manifest_dir = std::env::var("CARGO_MANIFEST_DIR")
                    .map_err(|_| format!("{macro_name}: CARGO_MANIFEST_DIR is not set"))?;
                return Ok(PathBuf::from(format!(
                    "{manifest_dir}{}",
                    string_literal(&rest_lit, macro_name)?
                )));
            }
            // Plain `concat!("a", "b", ...)` (including metavariable literals from `macro_rules!`).
            let mut joined = String::new();
            let mut anchor: Option<Literal> = None;
            let mut expect_lit = true;
            for tree in &parts {
                if expect_lit {
                    let lit = extract_literal(tree, macro_name)?;
                    joined.push_str(&string_literal(&lit, macro_name)?);
                    if anchor.is_none() {
                        anchor = Some(lit);
                    }
                    expect_lit = false;
                } else if let TokenTree::Punct(p) = tree
                    && p.as_char() == ','
                {
                    expect_lit = true;
                } else {
                    return Err(usage);
                }
            }
            let Some(anchor) = anchor else {
                return Err(usage);
            };
            resolve_relative_path(&anchor, &joined, macro_name)
        }
        _ => Err(usage),
    }
}

fn resolve_relative_path(
    anchor: &Literal,
    relative: &str,
    macro_name: &str,
) -> Result<PathBuf, String> {
    let file = anchor
        .span()
        .local_file()
        .or_else(|| Span::call_site().local_file())
        .ok_or_else(|| format!("{macro_name}: the calling source file is unknown"))?;
    let dir = file.parent().map(PathBuf::from).unwrap_or_default();
    Ok(dir.join(relative))
}

/// Unwraps `Delimiter::None` invisible groups emitted by `macro_rules!` for `:literal` captures.
fn extract_literal(tree: &TokenTree, macro_name: &str) -> Result<Literal, String> {
    match tree {
        TokenTree::Literal(lit) => Ok(lit.clone()),
        TokenTree::Group(group) if group.delimiter() == Delimiter::None => {
            let inner: Vec<TokenTree> = group.stream().into_iter().collect();
            match inner.as_slice() {
                [single] => extract_literal(single, macro_name),
                _ => Err(format!("{macro_name}: expected a plain string literal")),
            }
        }
        _ => Err(format!("{macro_name}: expected a plain string literal")),
    }
}

/// A plain `"..."` literal's text. Escapes and raw strings are refused rather
/// than half-parsed: an embed path needs neither.
fn string_literal(literal: &Literal, macro_name: &str) -> Result<String, String> {
    let source = literal.to_string();
    source
        .strip_prefix('"')
        .and_then(|rest| rest.strip_suffix('"'))
        .filter(|text| !text.contains('\\'))
        .map(str::to_owned)
        .ok_or_else(|| format!("{macro_name}: expected a plain string literal, found {source}"))
}

fn tokens(source: &str) -> TokenStream {
    source.parse().unwrap_or_default()
}

fn error(message: &str) -> TokenStream {
    let mut out = tokens("::core::compile_error!");
    let message = TokenStream::from(TokenTree::Literal(Literal::string(message)));
    out.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, message))]);
    out
}
