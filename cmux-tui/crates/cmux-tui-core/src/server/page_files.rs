//! Page files on the daemon's WebSocket listener (cx-hnmbt.2): the first
//! step of page-router-v1 (spec/transports.md "App listener and page files").
//!
//! A plain `GET /pages/<page>/[<file>]` (no WebSocket upgrade) gets a file of
//! the page bundle directory, so a browser opens a cmux page at the
//! listener's own origin and its WebSocket passes the localhost rule with no
//! extra flag. The request passes the same Host/Origin rule as a WebSocket
//! handshake before anything is read from disk. Nothing outside the bundle
//! is served: path segments are plain names (no `..`, no dot files, no
//! percent escapes), and the resolved file must stay under the bundle root.

use std::cmp::Ordering;
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};

/// Largest request head the listener reads before it decides. Browsers send
/// every 127.0.0.1 cookie (cookies ignore the port), so a handshake head can
/// be large; a bigger one gets 431.
pub(super) const REQUEST_HEAD_MAX_BYTES: usize = 64 * 1024;
/// Largest page file served.
const PAGE_FILE_MAX_BYTES: u64 = 32 * 1024 * 1024;

/// One parsed HTTP request head.
pub(super) struct RequestHead {
    pub method: String,
    pub target: String,
    headers: Vec<(String, String)>,
}

impl RequestHead {
    /// Every value of header `name` (case-insensitive), in order.
    pub fn values(&self, name: &str) -> Vec<&str> {
        self.headers
            .iter()
            .filter(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
            .collect()
    }

    /// Whether the request asks for a WebSocket upgrade.
    pub fn is_websocket_upgrade(&self) -> bool {
        self.values("upgrade").iter().any(|value| value.trim().eq_ignore_ascii_case("websocket"))
    }
}

/// Reads up to the end of the request head. Returns every byte read (the
/// head and anything after it, for the WebSocket handshake to replay) and the
/// parsed head; None for a closed, oversized or malformed request.
pub(super) fn read_request_head(stream: &mut TcpStream) -> Option<(Vec<u8>, RequestHead)> {
    let mut bytes = Vec::with_capacity(1024);
    let mut chunk = [0u8; 4096];
    let end = loop {
        if let Some(end) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
            break end;
        }
        if bytes.len() >= REQUEST_HEAD_MAX_BYTES {
            let _ = stream.write_all(&plain(431, "Request Header Fields Too Large"));
            return None;
        }
        let read = stream.read(&mut chunk).ok()?;
        if read == 0 {
            return None;
        }
        bytes.extend_from_slice(chunk.get(..read)?);
    };
    let head = std::str::from_utf8(bytes.get(..end)?).ok()?;
    let mut lines = head.split("\r\n");
    let mut request_line = lines.next()?.split(' ');
    let method = request_line.next()?.to_owned();
    let target = request_line.next()?.to_owned();
    let mut headers = Vec::new();
    for line in lines {
        let (name, value) = line.split_once(':')?;
        headers.push((name.trim().to_owned(), value.trim().to_owned()));
    }
    Some((bytes, RequestHead { method, target, headers }))
}

/// Answers one page file request and closes the connection.
pub(super) fn serve(
    mut stream: TcpStream,
    head: &RequestHead,
    policy: &cmux_local_auth::ListenerPolicy,
    pages: Option<&Path>,
) {
    let reply = respond(head, policy, pages);
    let _ = stream.write_all(&reply);
    let _ = stream.flush();
    let _ = stream.shutdown(std::net::Shutdown::Both);
}

fn respond(
    head: &RequestHead,
    policy: &cmux_local_auth::ListenerPolicy,
    pages: Option<&Path>,
) -> Vec<u8> {
    if policy.check(&head.values("host"), &head.values("origin")).is_err() {
        return plain(403, "Forbidden");
    }
    if head.method != "GET" && head.method != "HEAD" {
        return plain(405, "Method Not Allowed");
    }
    let Some((file, body)) = pages.and_then(|root| page_file(root, &head.target)) else {
        return plain(404, "Not Found");
    };
    let content_type = content_type(&file);
    let mut response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n\
         X-Content-Type-Options: nosniff\r\nCache-Control: no-store\r\n\
         Referrer-Policy: no-referrer\r\nCross-Origin-Resource-Policy: same-origin\r\n\
         X-Frame-Options: DENY\r\nConnection: close\r\n",
        body.len()
    );
    if content_type.starts_with("text/html") {
        response.push_str(&format!(
            "Content-Security-Policy: {}\r\n",
            page_policy(head.values("host").first().copied())
        ));
    }
    response.push_str("\r\n");
    let mut bytes = response.into_bytes();
    if head.method == "GET" {
        bytes.extend_from_slice(&body);
    }
    bytes
}

/// The page policy: no network but this listener's WebSocket (by the Host the
/// browser used, which the listener rule already checked), no frames, no
/// plugins, nothing else than the bundle and its own files. Inline script
/// stays allowed: each page is one self-contained index.html
/// (build-pages-web.sh).
fn page_policy(host: Option<&str>) -> String {
    let websocket = host
        .filter(|host| {
            !host.is_empty()
                && host.bytes().all(|byte| byte.is_ascii_alphanumeric() || b".:-[]".contains(&byte))
        })
        .map_or_else(String::new, |host| format!(" ws://{host}"));
    format!(
        "default-src 'none'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; \
         style-src 'self' 'unsafe-inline'; \
         img-src 'self' data: blob:; media-src 'self' blob:; font-src 'self' data:; \
         connect-src 'self'{websocket}; \
         base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    )
}

/// Suffix of a page file the pages builder stores raw-deflated (CMUX-570,
/// app size): webviews/scripts/pages/pack-pages.mjs replaces a `__shared`
/// script no first-window page imports statically by `<name>.js.deflate`.
const PACKED_SUFFIX: &str = ".deflate";
/// Consolidated raw-DEFLATE archive storing sibling packed chunks in app builds
/// (`scripts/cmux-next/pack-webviews-chunks.py`).
const PACKED_ARCHIVE: &str = "chunks.pack";
const PACKED_ARCHIVE_MAGIC: &[u8; 8] = b"CMUXPK01";
const PACKED_ARCHIVE_HEADER_BYTES: u64 = 12;
const PACKED_ARCHIVE_ENTRY_BYTES: u64 = 16;
const PACKED_ARCHIVE_MAX_NAME_BYTES: u64 = 1024;

/// The file `target` names and its bytes: the file itself, else its packed
/// copy (`<file>.deflate`) or sibling `chunks.pack` entry inflated, under the
/// path of the file it stands for (so its content type is the script's).
fn page_file(root: &Path, target: &str) -> Option<(PathBuf, Vec<u8>)> {
    let path = target.split(['?', '#']).next()?;
    if path.ends_with(PACKED_SUFFIX)
        || path.rsplit('/').next().is_some_and(|name| name == PACKED_ARCHIVE)
    {
        return None;
    }
    if let Some(file) = resolve(root, target) {
        return read_file(&file).ok().map(|body| (file, body));
    }
    if path.ends_with('/') {
        return None;
    }
    if let Some(packed) = resolve(root, &format!("{path}{PACKED_SUFFIX}")) {
        let body = inflate(&read_file(&packed).ok()?)?;
        let name = packed.file_name()?.to_str()?.strip_suffix(PACKED_SUFFIX)?.to_owned();
        return Some((packed.with_file_name(name), body));
    }
    read_packed_archive_entry(root, path)
}

/// Looks up `path`'s final segment in a sibling `chunks.pack` archive via
/// O(log N) binary search without reading the full archive into memory.
fn read_packed_archive_entry(root: &Path, path: &str) -> Option<(PathBuf, Vec<u8>)> {
    let rest = path.strip_prefix("/pages/")?;
    let segments: Vec<&str> = rest.split('/').collect();
    if segments.len() < 2 || segments.len() > 4 || !segments.iter().all(|s| is_plain_segment(s)) {
        return None;
    }
    let (&entry_name, parent_segments) = segments.split_last()?;
    let archive_target = format!("/pages/{}/{PACKED_ARCHIVE}", parent_segments.join("/"));
    let archive_path = resolve(root, &archive_target)?;
    let compressed = lookup_archive_file(&archive_path, entry_name.as_bytes())?;
    let body = inflate(&compressed)?;
    Some((archive_path.with_file_name(entry_name), body))
}

fn lookup_archive_file(archive_path: &Path, target_name: &[u8]) -> Option<Vec<u8>> {
    let mut file = std::fs::File::open(archive_path).ok()?;
    let file_len = file.metadata().ok()?.len();
    if file_len < PACKED_ARCHIVE_HEADER_BYTES {
        return None;
    }
    let mut header = [0u8; 12];
    file.read_exact(&mut header).ok()?;
    let [m0, m1, m2, m3, m4, m5, m6, m7, c0, c1, c2, c3] = header;
    if &[m0, m1, m2, m3, m4, m5, m6, m7] != PACKED_ARCHIVE_MAGIC {
        return None;
    }
    let count = u64::from(u32::from_le_bytes([c0, c1, c2, c3]));
    let table_end =
        PACKED_ARCHIVE_HEADER_BYTES.checked_add(count.checked_mul(PACKED_ARCHIVE_ENTRY_BYTES)?)?;
    if count == 0 || table_end > file_len {
        return None;
    }

    let mut lo = 0u64;
    let mut hi = count;
    let mut rec = [0u8; 16];
    let mut name_buf = Vec::new();
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let rec_off = PACKED_ARCHIVE_HEADER_BYTES + mid * PACKED_ARCHIVE_ENTRY_BYTES;
        file.seek(SeekFrom::Start(rec_off)).ok()?;
        file.read_exact(&mut rec).ok()?;
        let [n0, n1, n2, n3, nl0, nl1, nl2, nl3, d0, d1, d2, d3, dl0, dl1, dl2, dl3] = rec;
        let name_off = u64::from(u32::from_le_bytes([n0, n1, n2, n3]));
        let name_len = u64::from(u32::from_le_bytes([nl0, nl1, nl2, nl3]));
        if name_off < table_end
            || name_len > PACKED_ARCHIVE_MAX_NAME_BYTES
            || name_off.checked_add(name_len)? > file_len
        {
            return None;
        }
        name_buf.resize(usize::try_from(name_len).ok()?, 0);
        file.seek(SeekFrom::Start(name_off)).ok()?;
        file.read_exact(&mut name_buf).ok()?;
        match name_buf.as_slice().cmp(target_name) {
            Ordering::Equal => {
                let data_off = u64::from(u32::from_le_bytes([d0, d1, d2, d3]));
                let data_len = u64::from(u32::from_le_bytes([dl0, dl1, dl2, dl3]));
                if data_off < table_end
                    || data_len > PAGE_FILE_MAX_BYTES
                    || data_off.checked_add(data_len)? > file_len
                {
                    return None;
                }
                let mut compressed = vec![0u8; usize::try_from(data_len).ok()?];
                file.seek(SeekFrom::Start(data_off)).ok()?;
                file.read_exact(&mut compressed).ok()?;
                return Some(compressed);
            }
            Ordering::Less => lo = mid + 1,
            Ordering::Greater => hi = mid,
        }
    }
    None
}

fn is_plain_segment(segment: &str) -> bool {
    !segment.is_empty()
        && !segment.starts_with('.')
        && segment.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"._-".contains(&byte))
}

/// Raw DEFLATE (RFC 1951), at most [`PAGE_FILE_MAX_BYTES`] inflated.
fn inflate(stored: &[u8]) -> Option<Vec<u8>> {
    let mut body = Vec::new();
    flate2::read::DeflateDecoder::new(stored)
        .take(PAGE_FILE_MAX_BYTES + 1)
        .read_to_end(&mut body)
        .ok()?;
    (body.len() as u64 <= PAGE_FILE_MAX_BYTES).then_some(body)
}

/// The bundle file for `target` (`/pages/<page>/[<file>...]`), or None.
fn resolve(root: &Path, target: &str) -> Option<PathBuf> {
    let path = target.split(['?', '#']).next()?;
    let rest = path.strip_prefix("/pages/")?;
    let mut segments: Vec<&str> = rest.split('/').collect();
    if segments.last() == Some(&"") {
        segments.pop();
        segments.push("index.html");
    }
    if segments.len() < 2 || segments.len() > 4 {
        return None;
    }
    if !segments.iter().all(|segment| is_plain_segment(segment)) {
        return None;
    }
    let root = root.canonicalize().ok()?;
    let file = segments.iter().fold(root.clone(), |path, segment| path.join(segment));
    let file = file.canonicalize().ok()?;
    (file.starts_with(&root) && file.is_file()).then_some(file)
}

fn read_file(path: &Path) -> std::io::Result<Vec<u8>> {
    let file = std::fs::File::open(path)?;
    if file.metadata()?.len() > PAGE_FILE_MAX_BYTES {
        return Err(std::io::Error::other("page file too large"));
    }
    let mut body = Vec::new();
    file.take(PAGE_FILE_MAX_BYTES).read_to_end(&mut body)?;
    Ok(body)
}

fn content_type(path: &Path) -> &'static str {
    match path.extension().and_then(|extension| extension.to_str()) {
        Some("html") => "text/html; charset=utf-8",
        Some("js" | "mjs") => "text/javascript; charset=utf-8",
        Some("css") => "text/css; charset=utf-8",
        Some("json") => "application/json",
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("wasm") => "application/wasm",
        Some("woff2") => "font/woff2",
        _ => "application/octet-stream",
    }
}

fn plain(status: u16, reason: &str) -> Vec<u8> {
    format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\n\
         Content-Length: {}\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n{reason}",
        reason.len()
    )
    .into_bytes()
}

/// Page bundle folders relative to the parent of the binary's directory:
/// the portable install layout (Linux, Windows), then the macOS app, whose
/// binary is `Contents/Resources/bin/cmux-tui` and whose pages are in the
/// CmuxNextPages resource bundle. The app-bundle entry lets an owner that the
/// CLI or an agent starts from the bundled binary (no `CMUX_TUI_PAGES_DIR`)
/// serve the same pages (cx-hnmbt.7).
const PAGE_BUNDLE_LAYOUTS: [&str; 2] =
    ["share/cmux-tui/pages", "CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages"];

/// The page bundle directory: `CMUX_TUI_PAGES_DIR` (a host that bundles the
/// pages, such as the cmux app, sets it), else the first of
/// [`PAGE_BUNDLE_LAYOUTS`] next to the binary's directory (as invoked, then
/// with symlinks resolved), else none (every page request is a 404).
pub fn page_bundle_dir() -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os("CMUX_TUI_PAGES_DIR").filter(|value| !value.is_empty()) {
        return Some(PathBuf::from(dir));
    }
    let exe = std::env::current_exe().ok()?;
    let resolved = std::fs::canonicalize(&exe).ok();
    [Some(exe), resolved]
        .into_iter()
        .flatten()
        .filter_map(|exe| exe.parent()?.parent().map(PathBuf::from))
        .flat_map(|root| PAGE_BUNDLE_LAYOUTS.map(|layout| root.join(layout)))
        .find(|dir| dir.is_dir())
}

#[cfg(test)]
#[path = "page_files_tests.rs"]
mod tests;
