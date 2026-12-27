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

/// No NUL and mostly printable in the first bytes.
fn looks_text(head: &[u8]) -> bool {
    let head = head.get(..head.len().min(4096)).unwrap_or(head);
    if head.contains(&0) {
        return false;
    }
    let printable = head
        .iter()
        .filter(|&&b| (b >= 0x20 && b != 0x7f) || matches!(b, b'\t' | b'\n' | 0x0c | b'\r'))
        .count();
    head.is_empty() || printable * 10 >= head.len() * 9
}

#[cfg(test)]
#[path = "classify_tests.rs"]
mod tests;
