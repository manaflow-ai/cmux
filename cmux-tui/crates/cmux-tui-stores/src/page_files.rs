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

use std::borrow::Cow;
use std::cmp::Ordering;
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};

/// Largest request head the listener reads before it decides. Browsers send
/// every 127.0.0.1 cookie (cookies ignore the port), so a handshake head can
/// be large; a bigger one gets 431.
pub const REQUEST_HEAD_MAX_BYTES: usize = 64 * 1024;
/// Largest page file served.
const PAGE_FILE_MAX_BYTES: u64 = 32 * 1024 * 1024;

/// One parsed HTTP request head.
pub struct RequestHead {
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

    /// First value of header `name` (case-insensitive), without allocating.
    fn first_value(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }

    /// Whether the request asks for a WebSocket upgrade.
    pub fn is_websocket_upgrade(&self) -> bool {
        self.headers.iter().any(|(key, value)| {
            key.eq_ignore_ascii_case("upgrade") && value.trim().eq_ignore_ascii_case("websocket")
        })
    }
}

/// Reads up to the end of the request head. Returns every byte read (the
/// head and anything after it, for the WebSocket handshake to replay) and the
/// parsed head; None for a closed, oversized or malformed request.
pub fn read_request_head(stream: &mut TcpStream) -> Option<(Vec<u8>, RequestHead)> {
    let mut bytes = Vec::with_capacity(1024);
    let mut chunk = [0u8; 4096];
    let mut scan_from = 0usize;
    let end = loop {
        if let Some(slice) = bytes.get(scan_from..)
            && let Some(pos) = slice.windows(4).position(|window| window == b"\r\n\r\n")
        {
            break scan_from + pos;
        }
        scan_from = bytes.len().saturating_sub(3);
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
pub fn serve(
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
    let is_html = content_type.starts_with("text/html");
    let include_body = head.method == "GET";
    let header_cap = if is_html { 700 } else { 320 };
    let mut bytes = Vec::with_capacity(header_cap + if include_body { body.len() } else { 0 });
    let _ = write!(
        bytes,
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n\
         X-Content-Type-Options: nosniff\r\nCache-Control: no-store\r\n\
         Referrer-Policy: no-referrer\r\nCross-Origin-Resource-Policy: same-origin\r\n\
         X-Frame-Options: DENY\r\nConnection: close\r\n",
        body.len()
    );
    if is_html {
        bytes.extend_from_slice(b"Content-Security-Policy: ");
        write_page_policy(&mut bytes, head.first_value("host"));
        bytes.extend_from_slice(b"\r\n");
    }
    bytes.extend_from_slice(b"\r\n");
    if include_body {
        bytes.extend_from_slice(&body);
    }
    bytes
}

/// The page policy: no network but this listener's WebSocket (by the Host the
/// browser used, which the listener rule already checked), no frames, no
/// plugins, nothing else than the bundle and its own files. Inline script
/// stays allowed: each page is one self-contained index.html
/// (build-pages-web.sh).
fn write_page_policy(out: &mut Vec<u8>, host: Option<&str>) {
    out.extend_from_slice(
        b"default-src 'none'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; \
style-src 'self' 'unsafe-inline'; \
img-src 'self' data: blob:; media-src 'self' blob:; font-src 'self' data:; \
connect-src 'self'",
    );
    if let Some(host) = host.filter(|host| {
        !host.is_empty()
            && host.bytes().all(|byte| byte.is_ascii_alphanumeric() || b".:-[]".contains(&byte))
    }) {
        out.extend_from_slice(b" ws://");
        out.extend_from_slice(host.as_bytes());
    }
    out.extend_from_slice(b"; base-uri 'none'; form-action 'none'; frame-ancestors 'none'");
}

/// Suffix of a page file the pages builder stores raw-deflated (CMUX-570,
/// app size): webviews/scripts/pages/pack-pages.mjs replaces a `__shared`
/// script no first-window page imports statically by `<name>.js.deflate`.
const PACKED_SUFFIX: &str = ".deflate";
/// Suffix of a page file compressed with XZ/LZMA2 in macOS app builds
/// (`scripts/cmux-next/pack-webviews-chunks.py`).
const PACKED_XZ_SUFFIX: &str = ".xz";
/// Consolidated raw-DEFLATE/XZ archive storing sibling packed chunks in app builds
/// (`scripts/cmux-next/pack-webviews-chunks.py`).
const PACKED_ARCHIVE: &str = "chunks.pack";
const PACKED_ARCHIVE_MAGIC: &[u8; 8] = b"CMUXPK01";
const PACKED_ARCHIVE_MAGIC_V2: &[u8; 8] = b"CMUXPK02";
const PACKED_ARCHIVE_HEADER_BYTES: u64 = 12;
const PACKED_ARCHIVE_ENTRY_BYTES: u64 = 16;
const PACKED_ARCHIVE_V2_HEADER_BYTES: u64 = 16;
const PACKED_ARCHIVE_V2_ENTRY_BYTES: u64 = 20;
const PACKED_ARCHIVE_V2_BLOCK_BYTES: u64 = 8;
const PACKED_ARCHIVE_V2_STANDALONE_BLOCK: u32 = u32::MAX;
const PACKED_ARCHIVE_V2_STANDALONE_XZ: u32 = u32::MAX - 1;
const PACKED_ARCHIVE_MAX_NAME_BYTES: u64 = 1024;

/// The file `target` names and its bytes: the file itself, else its packed
/// copy (`<file>.deflate`) or sibling `chunks.pack` entry inflated, under the
/// path of the file it stands for (so its content type is the script's).
fn page_file(root: &Path, target: &str) -> Option<(PathBuf, Vec<u8>)> {
    let path = target.split(['?', '#']).next()?;
    if path.ends_with(PACKED_SUFFIX)
        || path.ends_with(PACKED_XZ_SUFFIX)
        || path.rsplit('/').next().is_some_and(|name| name == PACKED_ARCHIVE)
    {
        return None;
    }
    if let Some(file) = resolve(root, target) {
        return read_file(&file).ok().map(|body| (file, body));
    }
    let file_path: Cow<'_, str> = if path.ends_with('/') {
        Cow::Owned(format!("{path}index.html"))
    } else {
        Cow::Borrowed(path)
    };
    let mut probe = String::with_capacity(file_path.len() + PACKED_SUFFIX.len());
    probe.push_str(&file_path);
    probe.push_str(PACKED_SUFFIX);
    if let Some(packed) = resolve(root, &probe) {
        let body = inflate(&read_file(&packed).ok()?)?;
        let name = packed.file_name()?.to_str()?.strip_suffix(PACKED_SUFFIX)?.to_owned();
        return Some((packed.with_file_name(name), body));
    }
    #[cfg(target_os = "macos")]
    {
        probe.truncate(file_path.len());
        probe.push_str(PACKED_XZ_SUFFIX);
        if let Some(packed) = resolve(root, &probe) {
            let max_bytes = usize::try_from(PAGE_FILE_MAX_BYTES).ok()?;
            let body = decompress_xz(&read_file(&packed).ok()?, max_bytes)?;
            let name = packed.file_name()?.to_str()?.strip_suffix(PACKED_XZ_SUFFIX)?.to_owned();
            return Some((packed.with_file_name(name), body));
        }
    }
    read_packed_archive_entry(root, &file_path)
}

/// Looks up `path`'s final segment in a sibling `chunks.pack` archive via
/// O(log N) binary search without reading the full archive into memory.
fn read_packed_archive_entry(root: &Path, path: &str) -> Option<(PathBuf, Vec<u8>)> {
    let rest = path.strip_prefix("/pages/")?;
    let (parent, entry_name) = rest.rsplit_once('/')?;
    let mut seg_count = 1usize;
    if !is_plain_segment(entry_name) {
        return None;
    }
    for segment in parent.split('/') {
        seg_count += 1;
        if seg_count > 4 || !is_plain_segment(segment) {
            return None;
        }
    }
    let mut archive_target =
        String::with_capacity("/pages/".len() + parent.len() + 1 + PACKED_ARCHIVE.len());
    archive_target.push_str("/pages/");
    archive_target.push_str(parent);
    archive_target.push('/');
    archive_target.push_str(PACKED_ARCHIVE);
    let archive_path = resolve(root, &archive_target)?;
    let body = read_archive_file(&archive_path, entry_name.as_bytes())?;
    Some((archive_path.with_file_name(entry_name), body))
}

fn read_archive_file(archive_path: &Path, target_name: &[u8]) -> Option<Vec<u8>> {
    let mut file = std::fs::File::open(archive_path).ok()?;
    let file_len = file.metadata().ok()?.len();
    if file_len < PACKED_ARCHIVE_HEADER_BYTES {
        return None;
    }
    let mut header = [0u8; 12];
    file.read_exact(&mut header).ok()?;
    let [m0, m1, m2, m3, m4, m5, m6, m7, c0, c1, c2, c3] = header;
    let magic = [m0, m1, m2, m3, m4, m5, m6, m7];
    let count = u64::from(u32::from_le_bytes([c0, c1, c2, c3]));
    if &magic == PACKED_ARCHIVE_MAGIC_V2 {
        return read_archive_file_v2(&mut file, file_len, count, target_name);
    }
    if &magic != PACKED_ARCHIVE_MAGIC {
        return None;
    }
    let table_end =
        PACKED_ARCHIVE_HEADER_BYTES.checked_add(count.checked_mul(PACKED_ARCHIVE_ENTRY_BYTES)?)?;
    if count == 0 || table_end > file_len {
        return None;
    }
    if let Some(compressed) =
        binary_search_archive_v1(&mut file, file_len, count, table_end, target_name)
    {
        return inflate(&compressed);
    }
    #[cfg(target_os = "macos")]
    {
        let mut xz_name = Vec::with_capacity(target_name.len() + PACKED_XZ_SUFFIX.len());
        xz_name.extend_from_slice(target_name);
        xz_name.extend_from_slice(PACKED_XZ_SUFFIX.as_bytes());
        if let Some(compressed) =
            binary_search_archive_v1(&mut file, file_len, count, table_end, &xz_name)
        {
            let max_bytes = usize::try_from(PAGE_FILE_MAX_BYTES).ok()?;
            return decompress_xz(&compressed, max_bytes);
        }
    }
    None
}

fn read_archive_file_v2(
    file: &mut std::fs::File,
    file_len: u64,
    count: u64,
    target_name: &[u8],
) -> Option<Vec<u8>> {
    if count == 0 || file_len < PACKED_ARCHIVE_V2_HEADER_BYTES {
        return None;
    }
    let mut blk_bytes = [0u8; 4];
    file.read_exact(&mut blk_bytes).ok()?;
    let block_count = u64::from(u32::from_le_bytes(blk_bytes));
    let block_table_off = PACKED_ARCHIVE_V2_HEADER_BYTES
        .checked_add(count.checked_mul(PACKED_ARCHIVE_V2_ENTRY_BYTES)?)?;
    let table_end =
        block_table_off.checked_add(block_count.checked_mul(PACKED_ARCHIVE_V2_BLOCK_BYTES)?)?;
    if table_end > file_len {
        return None;
    }

    let mut lo = 0u64;
    let mut hi = count;
    let mut rec = [0u8; 20];
    let mut name_buf = Vec::new();
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let rec_off = PACKED_ARCHIVE_V2_HEADER_BYTES + mid * PACKED_ARCHIVE_V2_ENTRY_BYTES;
        file.seek(SeekFrom::Start(rec_off)).ok()?;
        file.read_exact(&mut rec).ok()?;
        let [n0, n1, n2, n3, nl0, nl1, nl2, nl3, b0, b1, b2, b3, o0, o1, o2, o3, l0, l1, l2, l3] =
            rec;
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
                let block_idx = u32::from_le_bytes([b0, b1, b2, b3]);
                let val_off = u64::from(u32::from_le_bytes([o0, o1, o2, o3]));
                let val_len = u64::from(u32::from_le_bytes([l0, l1, l2, l3]));
                if block_idx == PACKED_ARCHIVE_V2_STANDALONE_BLOCK {
                    if val_off < table_end
                        || val_len > PAGE_FILE_MAX_BYTES
                        || val_off.checked_add(val_len)? > file_len
                    {
                        return None;
                    }
                    let mut compressed = vec![0u8; usize::try_from(val_len).ok()?];
                    file.seek(SeekFrom::Start(val_off)).ok()?;
                    file.read_exact(&mut compressed).ok()?;
                    return inflate(&compressed);
                }
                if block_idx == PACKED_ARCHIVE_V2_STANDALONE_XZ {
                    #[cfg(target_os = "macos")]
                    {
                        if val_off < table_end
                            || val_len > PAGE_FILE_MAX_BYTES
                            || val_off.checked_add(val_len)? > file_len
                        {
                            return None;
                        }
                        let mut compressed = vec![0u8; usize::try_from(val_len).ok()?];
                        file.seek(SeekFrom::Start(val_off)).ok()?;
                        file.read_exact(&mut compressed).ok()?;
                        let max_bytes = usize::try_from(PAGE_FILE_MAX_BYTES).ok()?;
                        return decompress_xz(&compressed, max_bytes);
                    }
                    #[cfg(not(target_os = "macos"))]
                    {
                        let _ = (val_off, val_len);
                        return None;
                    }
                }
                #[cfg(target_os = "macos")]
                {
                    let block_idx_u64 = u64::from(block_idx);
                    if block_idx_u64 >= block_count {
                        return None;
                    }
                    let blk_off = block_table_off + block_idx_u64 * PACKED_ARCHIVE_V2_BLOCK_BYTES;
                    let mut blk = [0u8; 8];
                    file.seek(SeekFrom::Start(blk_off)).ok()?;
                    file.read_exact(&mut blk).ok()?;
                    let [co0, co1, co2, co3, cl0, cl1, cl2, cl3] = blk;
                    let comp_off = u64::from(u32::from_le_bytes([co0, co1, co2, co3]));
                    let comp_len = u64::from(u32::from_le_bytes([cl0, cl1, cl2, cl3]));
                    if comp_off < table_end
                        || comp_len > PAGE_FILE_MAX_BYTES
                        || comp_off.checked_add(comp_len)? > file_len
                        || val_len > PAGE_FILE_MAX_BYTES
                    {
                        return None;
                    }
                    let mut comp = vec![0u8; usize::try_from(comp_len).ok()?];
                    file.seek(SeekFrom::Start(comp_off)).ok()?;
                    file.read_exact(&mut comp).ok()?;
                    let max_bytes = usize::try_from(PAGE_FILE_MAX_BYTES).ok()?;
                    let block = decompress_xz(&comp, max_bytes)?;
                    let start = usize::try_from(val_off).ok()?;
                    let end = start.checked_add(usize::try_from(val_len).ok()?)?;
                    return block.get(start..end).map(Vec::from);
                }
                #[cfg(not(target_os = "macos"))]
                {
                    let _ = (val_off, val_len);
                    return None;
                }
            }
            Ordering::Less => lo = mid + 1,
            Ordering::Greater => hi = mid,
        }
    }
    None
}

fn binary_search_archive_v1(
    file: &mut std::fs::File,
    file_len: u64,
    count: u64,
    table_end: u64,
    target_name: &[u8],
) -> Option<Vec<u8>> {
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

#[cfg(target_os = "macos")]
fn decompress_xz(payload: &[u8], max_bytes: usize) -> Option<Vec<u8>> {
    use std::ffi::c_void;
    use std::sync::OnceLock;

    const COMPRESSION_STREAM_DECODE: i32 = 1;
    const COMPRESSION_LZMA: i32 = 0x306;
    const COMPRESSION_STREAM_FINALIZE: i32 = 1;
    const COMPRESSION_STATUS_OK: i32 = 0;
    const COMPRESSION_STATUS_END: i32 = 1;

    #[repr(C)]
    struct CompressionStream {
        dst_ptr: *mut u8,
        dst_size: usize,
        src_ptr: *const u8,
        src_size: usize,
        state: *mut c_void,
    }

    type InitFn = unsafe extern "C" fn(*mut CompressionStream, i32, i32) -> i32;
    type ProcessFn = unsafe extern "C" fn(*mut CompressionStream, i32) -> i32;
    type DestroyFn = unsafe extern "C" fn(*mut CompressionStream) -> i32;

    #[derive(Clone, Copy)]
    struct LibCompression {
        init: InitFn,
        process: ProcessFn,
        destroy: DestroyFn,
    }

    struct StreamGuard {
        stream: CompressionStream,
        destroy: DestroyFn,
    }

    impl Drop for StreamGuard {
        fn drop(&mut self) {
            // SAFETY: `self.stream` was initialized by `compression_stream_init` and is destroyed once here.
            unsafe {
                (self.destroy)(&mut self.stream);
            }
        }
    }

    static LIB: OnceLock<Option<LibCompression>> = OnceLock::new();
    let lib = (*LIB.get_or_init(|| {
        // Loaded dynamically via dlopen so macOS cross-builds need no extra link stub;
        // /usr/lib/libcompression.dylib has shipped in macOS since OS X 10.11.
        // SAFETY: passing a NUL-terminated static path to dlopen.
        let handle =
            unsafe { libc::dlopen(c"/usr/lib/libcompression.dylib".as_ptr(), libc::RTLD_LAZY) };
        if handle.is_null() {
            return None;
        }
        // SAFETY: `handle` is valid; symbols are NUL-terminated static names matching compression.h.
        let init = unsafe { libc::dlsym(handle, c"compression_stream_init".as_ptr()) };
        let process = unsafe { libc::dlsym(handle, c"compression_stream_process".as_ptr()) };
        let destroy = unsafe { libc::dlsym(handle, c"compression_stream_destroy".as_ptr()) };
        if init.is_null() || process.is_null() || destroy.is_null() {
            // SAFETY: `handle` was returned by dlopen above and is not retained on error.
            unsafe { libc::dlclose(handle) };
            return None;
        }
        // SAFETY: symbols match Apple's <compression.h> C ABI signatures.
        Some(LibCompression {
            init: unsafe { std::mem::transmute::<*mut c_void, InitFn>(init) },
            process: unsafe { std::mem::transmute::<*mut c_void, ProcessFn>(process) },
            destroy: unsafe { std::mem::transmute::<*mut c_void, DestroyFn>(destroy) },
        })
    }))?;

    let mut stream = CompressionStream {
        dst_ptr: std::ptr::null_mut(),
        dst_size: 0,
        src_ptr: std::ptr::null(),
        src_size: 0,
        state: std::ptr::null_mut(),
    };
    // SAFETY: `stream` is valid for initialization; `lib.destroy` outlives `StreamGuard`.
    let rc = unsafe { (lib.init)(&mut stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) };
    if rc != COMPRESSION_STATUS_OK {
        return None;
    }
    let mut guard = StreamGuard { stream, destroy: lib.destroy };
    guard.stream.src_ptr = payload.as_ptr();
    guard.stream.src_size = payload.len();

    let mut out = Vec::new();
    let mut chunk = vec![0u8; 64 * 1024];
    loop {
        guard.stream.dst_ptr = chunk.as_mut_ptr();
        guard.stream.dst_size = chunk.len();
        let src_before = guard.stream.src_size;
        // SAFETY: `guard.stream` is initialized, `src_ptr`/`src_size` stay within `payload`,
        // and `dst_ptr`/`dst_size` point to `chunk`.
        let status = unsafe { (lib.process)(&mut guard.stream, COMPRESSION_STREAM_FINALIZE) };
        let written = chunk.len().checked_sub(guard.stream.dst_size)?;
        if out.len().checked_add(written)? > max_bytes {
            return None;
        }
        out.extend_from_slice(chunk.get(..written)?);
        match status {
            COMPRESSION_STATUS_END => return (guard.stream.src_size == 0).then_some(out),
            COMPRESSION_STATUS_OK => {
                if written == 0 && guard.stream.src_size == src_before {
                    return None;
                }
            }
            _ => return None,
        }
    }
}

/// The bundle file for `target` (`/pages/<page>/[<file>...]`), or None.
fn resolve(root: &Path, target: &str) -> Option<PathBuf> {
    let path = target.split(['?', '#']).next()?;
    let rest = path.strip_prefix("/pages/")?;
    let mut segments = [""; 4];
    let mut len = 0usize;
    for segment in rest.split('/') {
        let slot = segments.get_mut(len)?;
        *slot = segment;
        len += 1;
    }
    if len < 2 {
        return None;
    }
    if let Some(last) = segments.get_mut(len - 1)
        && last.is_empty()
    {
        *last = "index.html";
    }
    let used = segments.get(..len)?;
    if !used.iter().all(|segment| is_plain_segment(segment)) {
        return None;
    }
    let root = root.canonicalize().ok()?;
    let mut file = root.clone();
    for segment in used {
        file.push(segment);
    }
    let file = file.canonicalize().ok()?;
    (file.starts_with(&root) && file.is_file()).then_some(file)
}

fn read_file(path: &Path) -> std::io::Result<Vec<u8>> {
    let file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    if len > PAGE_FILE_MAX_BYTES {
        return Err(std::io::Error::other("page file too large"));
    }
    let mut body = Vec::with_capacity(usize::try_from(len).unwrap_or(0));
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
