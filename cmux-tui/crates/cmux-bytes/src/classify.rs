//! A file's content kind, from its name and first bytes.

/// What a file holds, as far as compression cares.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Kind {
    /// Already compressed (an archive, an image, a video, a git pack): stored as is.
    Compressed,
    /// Source and text, grouped so a dictionary trained on one group helps the rest of it.
    Text(TextGroup),
    /// Anything else (executables, object files, databases): zstd if it shrinks.
    Binary,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum TextGroup {
    Script,
    Json,
    Native,
    Markup,
    Prose,
    Other,
}

#[inline]
fn has_compressed_magic(head: &[u8]) -> bool {
    let at_zero = match head.first().copied() {
        Some(0x1f) => head.starts_with(&[0x1f, 0x8b]), // gzip
        Some(b'P') => head.starts_with(b"PK\x03\x04") || head.starts_with(b"PACK"), // zip / git pack
        Some(0x89) => head.starts_with(&[0x89, b'P', b'N', b'G']),                  // png
        Some(0xff) => head.starts_with(&[0xff, 0xd8, 0xff]),                        // jpeg
        Some(b'G') => head.starts_with(b"GIF8"),                                    // gif
        Some(0x28) => head.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]),                  // zstd
        Some(0xfd) => head.starts_with(&[0xfd, b'7', b'z', b'X', b'Z']),            // xz
        Some(b'B') => head.starts_with(b"BZh"),                                     // bzip2
        Some(b'7') => head.starts_with(&[b'7', b'z', 0xbc, 0xaf]),                  // 7z
        Some(b'R') => head.starts_with(b"Rar!"),                                    // rar
        Some(0x1a) => head.starts_with(&[0x1a, 0x45, 0xdf, 0xa3]), // matroska, webm
        Some(b'O') => head.starts_with(b"OggS"),                   // ogg
        Some(b'f') => head.starts_with(b"fLaC"),                   // flac
        Some(b'w') => head.starts_with(b"wOF2") || head.starts_with(b"wOFF"), // woff2 / woff
        Some(0x04) => head.starts_with(&[0x04, 0x22, 0x4d, 0x18]), // lz4 frame
        _ => false,
    };
    at_zero || head.get(4..8) == Some(b"ftyp") || head.get(8..12) == Some(b"WEBP")
}

#[inline]
fn classify_ext(ext: &[u8]) -> Option<Kind> {
    // Longest known extension ("svelte") is 6 bytes; anything longer cannot match.
    if ext.is_empty() || ext.len() > 6 {
        return None;
    }
    let mut lower = [0u8; 6];
    for (dst, &b) in lower.iter_mut().zip(ext.iter()) {
        *dst = b.to_ascii_lowercase();
    }
    let lower = lower.get(..ext.len()).unwrap_or_default();
    match lower {
        b"gz" | b"tgz" | b"zip" | b"jar" | b"whl" | b"png" | b"jpg" | b"jpeg" | b"gif"
        | b"webp" | b"avif" | b"heic" | b"mp4" | b"mov" | b"m4v" | b"m4a" | b"mkv" | b"webm"
        | b"mp3" | b"aac" | b"ogg" | b"opus" | b"flac" | b"zst" | b"xz" | b"bz2" | b"7z"
        | b"rar" | b"br" | b"woff" | b"woff2" | b"pack" | b"lz4" | b"apk" | b"ipa" | b"nupkg"
        | b"crx" | b"xpi" | b"docx" | b"xlsx" | b"pptx" | b"odt" | b"epub" | b"dmg" | b"car"
        | b"jxl" => Some(Kind::Compressed),
        b"js" | b"mjs" | b"cjs" | b"ts" | b"tsx" | b"jsx" | b"py" | b"rb" | b"sh" | b"lua"
        | b"php" => Some(Kind::Text(TextGroup::Script)),
        b"json" | b"jsonl" | b"lock" | b"yaml" | b"yml" | b"toml" | b"map" => {
            Some(Kind::Text(TextGroup::Json))
        }
        b"rs" | b"c" | b"h" | b"cc" | b"cpp" | b"hpp" | b"m" | b"mm" | b"swift" | b"go"
        | b"java" | b"kt" | b"zig" => Some(Kind::Text(TextGroup::Native)),
        b"html" | b"htm" | b"css" | b"scss" | b"svg" | b"xml" | b"vue" | b"svelte" => {
            Some(Kind::Text(TextGroup::Markup))
        }
        b"md" | b"txt" | b"rst" | b"adoc" => Some(Kind::Text(TextGroup::Prose)),
        _ => None,
    }
}

/// The kind of a file named `name` whose content starts with `head`.
pub fn classify(name: &str, head: &[u8]) -> Kind {
    if has_compressed_magic(head) {
        return Kind::Compressed;
    }
    if let Some((_, ext)) = name.rsplit_once('.')
        && let Some(kind) = classify_ext(ext.as_bytes())
    {
        return kind;
    }
    if looks_text(head) { Kind::Text(TextGroup::Other) } else { Kind::Binary }
}

/// Lookup table marking non-printable non-NUL bytes (`1` for control chars outside
/// `\t`/`\n`/`\x0c`/`\r` and `0x7f`; `0` otherwise).
const NON_PRINTABLE_LUT: [u8; 256] = [
    0, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 1, 0, 0, 1,
    1, // 0x00..=0x0f (TAB=9, LF=10, FF=12, CR=13)
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, // 0x10..=0x1f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x20..=0x2f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x30..=0x3f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x40..=0x4f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x50..=0x5f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x60..=0x6f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, // 0x70..=0x7f (DEL=0x7f)
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x80..=0x8f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0x90..=0x9f
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xa0..=0xaf
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xb0..=0xbf
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xc0..=0xcf
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xd0..=0xdf
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xe0..=0xef
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xf0..=0xff
];

#[inline(always)]
fn is_non_printable(b: u8) -> usize {
    usize::from(NON_PRINTABLE_LUT.get(usize::from(b)).copied().unwrap_or(0))
}

#[inline(always)]
fn count_word_non_printable(chunk: &[u8; 8]) -> usize {
    let &[b0, b1, b2, b3, b4, b5, b6, b7] = chunk;
    is_non_printable(b0)
        .wrapping_add(is_non_printable(b1))
        .wrapping_add(is_non_printable(b2))
        .wrapping_add(is_non_printable(b3))
        .wrapping_add(is_non_printable(b4))
        .wrapping_add(is_non_printable(b5))
        .wrapping_add(is_non_printable(b6))
        .wrapping_add(is_non_printable(b7))
}

/// No NUL and mostly printable in the first bytes.
fn looks_text(head: &[u8]) -> bool {
    const LO_01: u64 = 0x0101_0101_0101_0101;
    const LO_20: u64 = 0x2020_2020_2020_2020;
    const DEL_7F: u64 = 0x7f7f_7f7f_7f7f_7f7f;
    const HI_80: u64 = 0x8080_8080_8080_8080;

    let head = head.get(..head.len().min(4096)).unwrap_or(head);
    if head.is_empty() {
        return true;
    }
    let mut non_printable = 0usize;
    let (chunks, rem) = head.as_chunks::<8>();
    for chunk in chunks {
        let w = u64::from_ne_bytes(*chunk);
        // Fast path: every byte is >= 0x20 (excluding NUL and controls) and != 0x7f.
        let lt20 = w.wrapping_sub(LO_20) & !w;
        let x7f = w ^ DEL_7F;
        let is7f = x7f.wrapping_sub(LO_01) & !x7f;
        if ((lt20 | is7f) & HI_80) == 0 {
            continue;
        }
        if (w.wrapping_sub(LO_01) & !w & HI_80) != 0 {
            return false;
        }
        let bad = count_word_non_printable(chunk);
        if bad != 0 {
            non_printable = non_printable.wrapping_add(bad);
            if non_printable.wrapping_mul(10) > head.len() {
                return false;
            }
        }
    }
    for &b in rem {
        if b == 0 {
            return false;
        }
        non_printable = non_printable.wrapping_add(is_non_printable(b));
    }
    non_printable.wrapping_mul(10) <= head.len()
}

#[cfg(test)]
#[path = "classify_tests.rs"]
mod tests;
