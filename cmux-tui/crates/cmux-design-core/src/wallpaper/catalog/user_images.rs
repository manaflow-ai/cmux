//! Your own backgrounds (Swift `BackdropUserImages`, `BackdropUserImages+Import`): which files in
//! the backgrounds folder are your pictures and movies (not downloaded art), their order, the
//! name a copy takes, and the checks a file or link passes before it comes in: https only, the
//! size caps, a picture's signature and a link's safe file name. The app lists the folder, reads
//! the bytes and copies; these rules decide.

use std::borrow::Cow;

use super::apple::{ext_in, last_component, path_extension};
pub use super::apple::{is_image, is_video, stem};
use super::art;
use crate::ops::{OpError, OpResult, parse, reply};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The picture types the picker and the window backdrop read (BackdropUserImages.swift:8).
pub use super::apple::IMAGE_EXTENSIONS;
/// The movie types (`AppleWallpapers.videoExtensions`, BackdropUserImages.swift:9).
pub use super::apple::VIDEO_EXTENSIONS;

/// The picker collection your pictures are listed under (BackdropUserImages.swift:12).
pub const COLLECTION: &str = "yours";
/// Its English title (BackdropUserImages.swift:16).
pub const COLLECTION_TITLE: &str = "Your images";

/// The largest picture a link may bring (BackdropUserImages+Import.swift:27).
pub const MAXIMUM_IMAGE_BYTES: i64 = 50 * 1024 * 1024;
/// The largest movie a link may bring (BackdropUserImages+Import.swift:29).
pub const MAXIMUM_VIDEO_BYTES: i64 = 500 * 1024 * 1024;

/// Not an https link (`ImportError.notHTTPS`).
pub const NOT_HTTPS: &str = "cmux.settings.backdrop.not_https";
/// Over a cap (`ImportError.tooLarge`).
pub const TOO_LARGE: &str = "cmux.settings.backdrop.too_large";
/// Neither a picture nor a movie (`ImportError.notMedia`).
pub const NOT_MEDIA: &str = "cmux.settings.backdrop.not_media";
/// The download failed (`ImportError.downloadFailed`).
pub const DOWNLOAD_FAILED: &str = "cmux.settings.backdrop.download_failed";

/// The file's extension, lowercased.
fn extension(path: &str) -> String {
    path_extension(path).to_lowercase()
}

/// Whether a path names media the backdrop shows: [`is_image`] under the import's name.
pub fn is_media(path: &str) -> bool {
    is_image(path)
}

/// Downloaded art, including a work since taken out of the set: `<art id>.avif`, a retired id
/// too (`isDownloadedArt`, BackdropUserImages.swift:96-99).
pub fn is_downloaded_art(path: &str) -> bool {
    let ext = path_extension(path);
    let is_avif = if ext.is_ascii() {
        ext.eq_ignore_ascii_case("avif")
    } else {
        ext.to_lowercase() == "avif"
    };
    if !is_avif {
        return false;
    }
    let id = stem(path);
    art::named(&id).is_some() || art::is_removed(&id)
}

/// `appendingPathComponent(name).path` on a folder path.
fn join(folder: &str, name: &str) -> String {
    format!("{}/{name}", folder.trim_end_matches('/'))
}

/// `deletingLastPathComponent().path`.
fn parent(path: &str) -> &str {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(0) => "/",
        Some(at) => trimmed.get(..at).unwrap_or(""),
        None => "",
    }
}

/// One file of the folder's listing.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    /// Its name in the folder.
    pub name: String,
    /// Its modification time (Unix seconds); none reads as `Date.distantPast`.
    #[serde(default)]
    pub modified: Option<f64>,
    /// A regular file (`isRegularFile`).
    #[serde(default = "yes")]
    pub regular: bool,
    /// A symbolic link (`isSymbolicLink`).
    #[serde(default)]
    pub symlink: bool,
    /// Its size in bytes, for [`usage`].
    #[serde(default)]
    pub size: i64,
}

fn yes() -> bool {
    true
}

/// `Date.distantPast` (0001-01-01) in Unix seconds.
const DISTANT_PAST: f64 = -62_135_769_600.0;

/// Whether an entry is one of your pictures: an image or movie, not downloaded art, a plain file
/// (not a link or a folder named like one), not hidden (`skipsHiddenFiles`).
fn is_own(entry: &Entry) -> bool {
    !entry.name.starts_with('.')
        && is_image(&entry.name)
        && !is_downloaded_art(&entry.name)
        && entry.regular
        && !entry.symlink
}

/// `list()` (BackdropUserImages.swift:34-49): the folder's own pictures, newest first and of the
/// same time by name, as paths in `folder`.
pub fn list(folder: &str, entries: &[Entry]) -> Vec<String> {
    let mut own: Vec<&Entry> = entries.iter().filter(|e| is_own(e)).collect();
    own.sort_by(|a, b| {
        let (ma, mb) = (a.modified.unwrap_or(DISTANT_PAST), b.modified.unwrap_or(DISTANT_PAST));
        mb.total_cmp(&ma).then_with(|| a.name.cmp(&b.name))
    });
    own.iter().map(|e| join(folder, &e.name)).collect()
}

/// `usage()` (BackdropUserImages+Import.swift:122-127): the bytes your own pictures take.
pub fn usage(entries: &[Entry]) -> i64 {
    entries.iter().filter(|e| is_own(e)).map(|e| e.size).sum()
}

/// `contains(_:)` (BackdropUserImages.swift:53-58): whether a `file:` path is one of the folder's
/// own: spelled as its resolved path (no `..`, no link on the way), directly in the folder, a
/// picture that is not downloaded art, and a plain file.
pub fn contains(folder: &str, path: &str, resolved: &str, regular: bool, symlink: bool) -> bool {
    resolved == path
        && parent(path) == folder
        && is_image(path)
        && !is_downloaded_art(path)
        && regular
        && !symlink
}

/// The free name a copy of `name` takes among `existing` (BackdropUserImages.swift:82-89):
/// `stem.ext` with the extension lowercased, then `stem 2.ext`, `stem 3.ext`… while that is
/// taken or would read as downloaded art.
pub fn adopt_name(name: &str, existing: &[String]) -> String {
    let (stem, ext) = (stem(name), extension(name));
    let taken =
        |candidate: &str| existing.iter().any(|e| e == candidate) || is_downloaded_art(candidate);
    let mut target = format!("{stem}.{ext}");
    let mut copy = 2;
    while taken(&target) {
        target = format!("{stem} {copy}.{ext}");
        copy += 1;
    }
    target
}

/// What adopting a file does (`adopt(_:)`, BackdropUserImages.swift:69-92).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "action")]
pub enum Adopt {
    /// Not a picture or not a plain file: refused.
    Refuse,
    /// Already one of the folder's own (or a copy of it is): use this path.
    Keep { path: String },
    /// Copy it to this path.
    Copy { path: String },
}

/// `adopt(_:)`'s decision for `source` (resolved, links followed): a picture already in the
/// folder stays as is, one whose copy is listed (`same`, the first listed copy with equal bytes)
/// is that copy, else it is copied under [`adopt_name`].
pub fn adopt(
    folder: &str,
    source: &str,
    regular: bool,
    symlink: bool,
    same: Option<&str>,
    existing: &[String],
) -> Adopt {
    if !is_image(source) || !regular || symlink {
        return Adopt::Refuse;
    }
    if parent(source) == folder && !is_downloaded_art(source) {
        return Adopt::Keep { path: source.to_string() };
    }
    if let Some(copy) = same {
        return Adopt::Keep { path: copy.to_string() };
    }
    Adopt::Copy { path: join(folder, &adopt_name(source, existing)) }
}

/// A link's scheme and host, as `URL(string:)` reads them.
fn scheme_and_host(link: &str) -> Option<(&str, &str)> {
    let (scheme, rest) = link.split_once(':')?;
    let mut bytes = scheme.bytes();
    let valid = bytes.next().is_some_and(|b| b.is_ascii_alphabetic())
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'));
    if !valid {
        return None;
    }
    let host = rest.strip_prefix("//").map_or("", |after| {
        let authority = after.split(['/', '?', '#']).next().unwrap_or("");
        let host_port = authority.rsplit('@').next().unwrap_or("");
        if host_port.starts_with('[') {
            host_port.split_once(']').map_or(host_port, |(h, _)| h).trim_start_matches('[')
        } else {
            host_port.split(':').next().unwrap_or("")
        }
    });
    Some((scheme, host))
}

/// `isHTTPS` (BackdropUserImages+Import.swift:73-75): the scheme is `https` and there is a host.
pub fn is_https(link: &str) -> bool {
    scheme_and_host(link)
        .is_some_and(|(scheme, host)| scheme.eq_ignore_ascii_case("https") && !host.is_empty())
}

/// `cap(for:)` (BackdropUserImages+Import.swift:78-80): a picture's cap for an `image/` type,
/// else a movie's.
pub fn cap(mime_type: Option<&str>) -> i64 {
    let is_img = mime_type.is_some_and(|m| {
        if m.is_ascii() {
            m.as_bytes().get(..6).is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"image/"))
        } else {
            m.to_lowercase().starts_with("image/")
        }
    });
    if is_img { MAXIMUM_IMAGE_BYTES } else { MAXIMUM_VIDEO_BYTES }
}

#[inline]
fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

/// `%XX` decoded, as `lastPathComponent` reads a link's path; bytes that are not UTF-8 stay as
/// written.
fn percent_decode(text: &str) -> Cow<'_, str> {
    let bytes = text.as_bytes();
    if !bytes.contains(&b'%') {
        return Cow::Borrowed(text);
    }
    let mut out = Vec::with_capacity(bytes.len());
    let mut at = 0;
    while let Some(&byte) = bytes.get(at) {
        if byte == b'%'
            && let (Some(&hi), Some(&lo)) = (bytes.get(at + 1), bytes.get(at + 2))
            && let (Some(h), Some(l)) = (hex_nibble(hi), hex_nibble(lo))
        {
            out.push((h << 4) | l);
            at += 3;
            continue;
        }
        out.push(byte);
        at += 1;
    }
    Cow::Owned(String::from_utf8(out).unwrap_or_else(|_| text.to_string()))
}

/// A link's last path component, decoded (`URL.lastPathComponent`).
fn link_last_component(link: &str) -> Cow<'_, str> {
    let without_scheme = link.split_once("://").map_or(link, |(_, rest)| rest);
    let before_query = without_scheme.split(['?', '#']).next().unwrap_or("");
    let path = before_query.find('/').and_then(|at| before_query.get(at..)).unwrap_or("");
    percent_decode(last_component(path))
}

/// `Character.isNewline`.
fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `safeStem` (BackdropUserImages+Import.swift:84-92): the link's last path component cut at
/// its last dot, `/`, `:`, `\` and newlines as `-`, leading dots, dashes and spaces dropped, at
/// most 80 characters, trimmed; "Background" when nothing is left.
pub fn safe_stem(link: &str) -> String {
    let name = link_last_component(link);
    let decoded = name.rsplit_once('.').map_or(name.as_ref(), |(stem, _)| stem);
    let mut out = String::with_capacity(decoded.len().min(80));
    let mut leading = true;
    let mut count = 0usize;
    for raw in decoded.chars() {
        let c = if matches!(raw, '/' | ':' | '\\') || is_newline(raw) { '-' } else { raw };
        if leading {
            if c == '.' || c == '-' || c.is_whitespace() {
                continue;
            }
            leading = false;
        }
        out.push(c);
        count += 1;
        if count == 80 {
            break;
        }
    }
    let trimmed = out.trim_matches(|c: char| c.is_whitespace() && !is_newline(c));
    if trimmed.is_empty() {
        "Background".to_string()
    } else if trimmed.len() == out.len() {
        out
    } else {
        trimmed.to_string()
    }
}

/// `looksLikePicture` (BackdropUserImages+Import.swift:191-198): the first bytes are a PNG, JPEG,
/// GIF or WebP signature.
pub fn looks_like_picture(bytes: &[u8]) -> bool {
    let starts = |prefix: &[u8], offset: usize| {
        bytes.get(offset..offset + prefix.len()).is_some_and(|got| got == prefix)
    };
    starts(&[0x89, 0x50, 0x4E, 0x47], 0)
        || starts(&[0xFF, 0xD8, 0xFF], 0)
        || starts(b"GIF8", 0)
        || (starts(b"RIFF", 0) && starts(b"WEBP", 8))
}

/// `named(_:link:mimeType:)`'s name (BackdropUserImages+Import.swift:96-113): the extension of a
/// picture's type (`image`, ImageIO's), else of the server's movie type (`movie`, the
/// extension of a type that conforms to `.movie`), else the link's own when it names a movie;
/// `safeStem.ext` when that extension is one the backdrop shows, else not media.
pub fn download_name(
    link: &str,
    image: Option<&str>,
    movie: Option<&str>,
) -> Result<String, &'static str> {
    let last = link_last_component(link);
    let raw_ext = match (image, movie) {
        (Some(ext), _) | (None, Some(ext)) => ext,
        (None, None) => {
            let ext = path_extension(last.as_ref());
            if ext_in(ext, &VIDEO_EXTENSIONS) { ext } else { return Err(NOT_MEDIA) }
        }
    };
    let valid_ext = if !raw_ext.contains(['/', '.']) {
        ext_in(raw_ext, &IMAGE_EXTENSIONS) || ext_in(raw_ext, &VIDEO_EXTENSIONS)
    } else {
        is_image(&format!("x.{raw_ext}"))
    };
    if !valid_ext {
        return Err(NOT_MEDIA);
    }
    let stem = safe_stem(link);
    let mut out = String::with_capacity(stem.len() + 1 + raw_ext.len());
    out.push_str(&stem);
    out.push('.');
    if raw_ext.is_ascii() {
        for b in raw_ext.bytes() {
            out.push(char::from(b.to_ascii_lowercase()));
        }
    } else {
        out.push_str(&raw_ext.to_lowercase());
    }
    Ok(out)
}

/// The size check once a link's file is named (BackdropUserImages+Import.swift:64-65): a movie
/// up to the movie cap, anything else up to the picture cap.
pub fn download_size_ok(name: &str, size: i64) -> bool {
    size <= if is_video(name) { MAXIMUM_VIDEO_BYTES } else { MAXIMUM_IMAGE_BYTES }
}

/// The download's answer to a response (BackdropUserImages+Import.swift:210-229): a status
/// outside 200..<300 fails, a declared length over the type's cap is too large, else the cap the
/// body is held to. `status` is none for a response that is not HTTP; `expected` is -1 when the
/// length is not declared.
pub fn response_cap(
    status: Option<i64>,
    mime_type: Option<&str>,
    expected: i64,
) -> Result<i64, &'static str> {
    let cap = cap(mime_type);
    if status.is_some_and(|s| !(200..300).contains(&s)) {
        return Err(DOWNLOAD_FAILED);
    }
    if expected > cap {
        return Err(TOO_LARGE);
    }
    Ok(cap)
}

/// The running count after one more chunk (BackdropUserImages+Import.swift:232-251): the first
/// chunk that looks like a picture lowers the cap to a picture's; past the cap is too large.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Count {
    pub cap: i64,
    pub written: i64,
    pub sniffed: bool,
}

impl Count {
    /// A count from the response's cap.
    pub fn new(cap: i64) -> Self {
        Self { cap, written: 0, sniffed: false }
    }

    /// Adds a chunk of `len` bytes starting with `head`; false when it passes the cap.
    pub fn add(&mut self, head: &[u8], len: i64) -> bool {
        if !self.sniffed {
            self.sniffed = true;
            if looks_like_picture(head) {
                self.cap = self.cap.min(MAXIMUM_IMAGE_BYTES);
            }
        }
        self.written += len;
        self.written <= self.cap
    }
}

/// Runs your-images and import ops.
///
/// - `userImages` `{folder, entries: [{name, modified?, regular?, symlink?, size?}]}`:
///   `{paths, usage}`, the folder's own pictures newest first and the bytes they take.
/// - `userImageContains` `{folder, path, resolved, regular, symlink}`: whether a `file:` path is
///   one of the folder's own.
/// - `userImageAdoptName` `{name, existing: [name]}`: the free name a copy takes.
/// - `userImageAdopt` `{folder, source, regular, symlink, same?, existing}`:
///   `{action: "refuse" | "keep" | "copy", path?}`.
/// - `userImageCheck` `{path}`: `{image, video, downloadedArt}`.
/// - `importCheck` `{link}`: null for an https link, else the `not_https` code.
/// - `importCap` `{mimeType?}`: the byte cap for a body of that type.
/// - `importResponse` `{status?, mimeType?, expected}`: `{cap}` or `{error}`.
/// - `importChunk` `{count: {cap, written, sniffed}, head: [byte], len}`: `{count, over}`.
/// - `importName` `{link, image?, movie?}`: `{name}` or `{error}`.
/// - `importSize` `{name, size}`: null when within its cap, else the `too_large` code.
/// - `safeStem` `{link}`, `looksLikePicture` `{bytes: [byte]}`.
pub fn call(name: &str, request: &Value) -> OpResult {
    match name {
        "userImages" => {
            #[derive(Deserialize)]
            struct R {
                folder: String,
                entries: Vec<Entry>,
            }
            let r: R = parse(request)?;
            reply(
                &serde_json::json!({"paths": list(&r.folder, &r.entries), "usage": usage(&r.entries)}),
            )
        }
        "userImageContains" => {
            #[derive(Deserialize)]
            struct R {
                folder: String,
                path: String,
                resolved: String,
                regular: bool,
                symlink: bool,
            }
            let r: R = parse(request)?;
            reply(&contains(&r.folder, &r.path, &r.resolved, r.regular, r.symlink))
        }
        "userImageAdoptName" => {
            #[derive(Deserialize)]
            struct R {
                name: String,
                #[serde(default)]
                existing: Vec<String>,
            }
            let r: R = parse(request)?;
            reply(&adopt_name(&r.name, &r.existing))
        }
        "userImageAdopt" => {
            #[derive(Deserialize)]
            struct R {
                folder: String,
                source: String,
                regular: bool,
                symlink: bool,
                same: Option<String>,
                #[serde(default)]
                existing: Vec<String>,
            }
            let r: R = parse(request)?;
            reply(&adopt(
                &r.folder,
                &r.source,
                r.regular,
                r.symlink,
                r.same.as_deref(),
                &r.existing,
            ))
        }
        "userImageCheck" => {
            #[derive(Deserialize)]
            struct R {
                path: String,
            }
            let r: R = parse(request)?;
            reply(&serde_json::json!({
                "image": is_image(&r.path),
                "video": is_video(&r.path),
                "downloadedArt": is_downloaded_art(&r.path),
            }))
        }
        "importCheck" => {
            #[derive(Deserialize)]
            struct R {
                link: String,
            }
            let r: R = parse(request)?;
            reply(&(!is_https(&r.link)).then_some(NOT_HTTPS))
        }
        "importCap" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                mime_type: Option<String>,
            }
            let r: R = parse(request)?;
            reply(&cap(r.mime_type.as_deref()))
        }
        "importResponse" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct R {
                status: Option<i64>,
                mime_type: Option<String>,
                #[serde(default = "unknown_length")]
                expected: i64,
            }
            let r: R = parse(request)?;
            reply(&match response_cap(r.status, r.mime_type.as_deref(), r.expected) {
                Ok(cap) => serde_json::json!({"cap": cap}),
                Err(code) => serde_json::json!({"error": code}),
            })
        }
        "importChunk" => {
            #[derive(Deserialize)]
            struct R {
                count: Count,
                #[serde(default)]
                head: Vec<u8>,
                len: i64,
            }
            let r: R = parse(request)?;
            let mut count = r.count;
            let within = count.add(&r.head, r.len);
            reply(&serde_json::json!({"count": count, "over": !within}))
        }
        "importName" => {
            #[derive(Deserialize)]
            struct R {
                link: String,
                image: Option<String>,
                movie: Option<String>,
            }
            let r: R = parse(request)?;
            reply(&match download_name(&r.link, r.image.as_deref(), r.movie.as_deref()) {
                Ok(name) => serde_json::json!({"name": name}),
                Err(code) => serde_json::json!({"error": code}),
            })
        }
        "importSize" => {
            #[derive(Deserialize)]
            struct R {
                name: String,
                size: i64,
            }
            let r: R = parse(request)?;
            reply(&(!download_size_ok(&r.name, r.size)).then_some(TOO_LARGE))
        }
        "safeStem" => {
            #[derive(Deserialize)]
            struct R {
                link: String,
            }
            let r: R = parse(request)?;
            reply(&safe_stem(&r.link))
        }
        "looksLikePicture" => {
            #[derive(Deserialize)]
            struct R {
                bytes: Vec<u8>,
            }
            let r: R = parse(request)?;
            reply(&looks_like_picture(&r.bytes))
        }
        _ => Err(OpError::Unknown),
    }
}

fn unknown_length() -> i64 {
    -1
}
