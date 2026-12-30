//! Solid-bundle file table macro for `cmux-embed`.
//!
//! Compresses a slice of `("key", include_str_call)` entries into a single solid
//! zstd-19 UTF-8 blob, sorting unique files by `(extension, path)` inside the
//! compressed stream for maximum cross-file LZ77 dictionary sharing while keeping
//! the caller's declaration order in the offset table.

use std::collections::BTreeMap;
use std::path::PathBuf;

use proc_macro::{Delimiter, Group, Literal, Punct, Spacing, TokenStream, TokenTree};

use crate::{LEVEL, embedded_path, extract_literal, string_literal, tokens};

pub(crate) fn expand_packed_files(input: TokenStream) -> Result<TokenStream, String> {
    let usage = "packed_files! takes a bracketed list of (\"key\", include_str_call) tuples";
    let trees: Vec<TokenTree> = input.into_iter().collect();
    let [TokenTree::Group(list)] = trees.as_slice() else {
        return Err(usage.to_owned());
    };
    if list.delimiter() != Delimiter::Bracket {
        return Err(usage.to_owned());
    }

    // Parse comma-separated `("key", include_str_call)` tuples.
    let mut entries: Vec<(String, PathBuf, TokenStream)> = Vec::new();
    let mut item_tokens: Vec<TokenTree> = Vec::new();
    let mut raw_items: Vec<Vec<TokenTree>> = Vec::new();
    for tree in list.stream() {
        if let TokenTree::Punct(p) = &tree
            && p.as_char() == ','
        {
            if !item_tokens.is_empty() {
                raw_items.push(std::mem::take(&mut item_tokens));
            }
        } else {
            item_tokens.push(tree);
        }
    }
    if !item_tokens.is_empty() {
        raw_items.push(item_tokens);
    }

    for item in raw_items {
        let [TokenTree::Group(tuple)] = item.as_slice() else {
            return Err(usage.to_owned());
        };
        if tuple.delimiter() != Delimiter::Parenthesis {
            return Err(usage.to_owned());
        }
        let inner: Vec<TokenTree> = tuple.stream().into_iter().collect();
        let Some(comma_pos) =
            inner.iter().position(|t| matches!(t, TokenTree::Punct(p) if p.as_char() == ','))
        else {
            return Err(usage.to_owned());
        };
        let Some((key_slice, after_key)) = inner.split_at_checked(comma_pos) else {
            return Err(usage.to_owned());
        };
        let [key_tree] = key_slice else {
            return Err(usage.to_owned());
        };
        let key_lit = extract_literal(key_tree, "packed_files!")?;
        let key = string_literal(&key_lit, "packed_files!")?;

        let Some((_, mut expr_slice)) = after_key.split_first() else {
            return Err(usage.to_owned());
        };
        if let Some((TokenTree::Punct(p), head)) = expr_slice.split_last()
            && p.as_char() == ','
        {
            expr_slice = head;
        }
        let expr_stream: TokenStream = expr_slice.iter().cloned().collect();
        let path = embedded_path(expr_stream.clone(), "packed_files!")?;
        entries.push((key, path, expr_stream));
    }

    // Read unique files and sort them by `(extension, canonical_or_raw_path)` for
    // optimal zstd cross-file dictionary sharing.
    let mut unique: BTreeMap<PathBuf, String> = BTreeMap::new();
    for (_, path, _) in &entries {
        if !unique.contains_key(path) {
            let text = std::fs::read_to_string(path).map_err(|error| {
                format!("packed_files!: cannot read {}: {error}", path.display())
            })?;
            unique.insert(path.clone(), text);
        }
    }

    let mut ordered: Vec<(String, String, PathBuf)> = unique
        .keys()
        .map(|p| {
            let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("").to_owned();
            let display = p.to_string_lossy().into_owned();
            (ext, display, p.clone())
        })
        .collect();
    ordered.sort();

    let mut solid = String::new();
    let mut spans: BTreeMap<PathBuf, (u32, u32)> = BTreeMap::new();
    for (_, _, path) in ordered {
        let text = unique.get(&path).map(String::as_str).unwrap_or_default();
        let off = u32::try_from(solid.len())
            .map_err(|_| "packed_files!: solid payload exceeds u32::MAX".to_owned())?;
        let len = u32::try_from(text.len())
            .map_err(|_| "packed_files!: file exceeds u32::MAX".to_owned())?;
        solid.push_str(text);
        spans.insert(path, (off, len));
    }

    let packed = zstd::bulk::compress(solid.as_bytes(), LEVEL)
        .map_err(|error| format!("packed_files!: cannot compress solid payload: {error}"))?;
    let unpacked = zstd::bulk::decompress(&packed, solid.len())
        .map_err(|error| format!("packed_files!: cannot inflate solid payload: {error}"))?;
    if unpacked != solid.as_bytes() {
        return Err("packed_files!: solid payload does not round-trip".to_owned());
    }

    // Emit rebuild-dependency anchors keeping every original source expression.
    let mut dep_items = TokenStream::new();
    for (_, _, expr_stream) in &entries {
        dep_items.extend(expr_stream.clone());
        dep_items.extend([TokenTree::Punct(Punct::new(',', Spacing::Alone))]);
    }

    // Emit entry table preserving exact declaration order: `&[("key", off_u32, len_u32), ...]`.
    let mut table_items = TokenStream::new();
    for (key, path, _) in &entries {
        let &(off, len) =
            spans.get(path).ok_or_else(|| "packed_files!: missing span".to_owned())?;
        let tup = TokenStream::from_iter([
            TokenTree::Literal(Literal::string(key)),
            TokenTree::Punct(Punct::new(',', Spacing::Alone)),
            TokenTree::Literal(Literal::u32_suffixed(off)),
            TokenTree::Punct(Punct::new(',', Spacing::Alone)),
            TokenTree::Literal(Literal::u32_suffixed(len)),
        ]);
        table_items.extend([
            TokenTree::Group(Group::new(Delimiter::Parenthesis, tup)),
            TokenTree::Punct(Punct::new(',', Spacing::Alone)),
        ]);
    }

    let mut new_args = TokenStream::new();
    new_args.extend(tokens("::cmux_embed::PackedStr::__new"));
    let blob_args = TokenStream::from_iter([
        TokenTree::Literal(Literal::byte_string(&packed)),
        TokenTree::Punct(Punct::new(',', Spacing::Alone)),
        TokenTree::Literal(Literal::usize_suffixed(solid.len())),
    ]);
    new_args.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, blob_args))]);
    new_args.extend([TokenTree::Punct(Punct::new(',', Spacing::Alone))]);
    new_args.extend(tokens("&"));
    new_args.extend([TokenTree::Group(Group::new(Delimiter::Bracket, table_items))]);

    let mut out = TokenStream::new();
    out.extend(tokens("const _: &[&str] = &"));
    out.extend([TokenTree::Group(Group::new(Delimiter::Bracket, dep_items))]);
    out.extend(tokens("; ::cmux_embed::PackedFiles::__new"));
    out.extend([TokenTree::Group(Group::new(Delimiter::Parenthesis, new_args))]);

    Ok(TokenStream::from(TokenTree::Group(Group::new(Delimiter::Brace, out))))
}
