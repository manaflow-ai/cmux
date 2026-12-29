//! The shipped NEXT pane, on the existing listener. These static files contain no
//! credentials: the URL fragment supplies a scoped browser capability
//! to the browser transport. Host/Origin checks run before this module is called.
use std::path::{Path, PathBuf};

type Response = (&'static str, Vec<u8>, &'static str);

fn missing() -> Response {
    ("404 Not Found", b"not found".to_vec(), "text/plain")
}

#[path = "app_asset_paths.rs"]
mod paths;
use paths::asset;

include!(concat!(env!("OUT_DIR"), "/browser_app_assets.rs"));

/// A standalone distribution can put agent-pane beside its binary, or point at
/// the output of build-agent-pane-web.sh. The app uses its existing SPM resource
/// bundle; no checkout, Vite host, current directory or other app is searched.
fn roots(exe: &Path, configured: Option<PathBuf>) -> Vec<PathBuf> {
    if let Some(root) = configured {
        return vec![root];
    }
    let Some(bin) = exe.parent() else { return Vec::new() };
    let mut roots = vec![bin.join("agent-pane")];
    if let Some(parent) = bin.parent() {
        let bundle = parent.join("CmuxNext_CmuxNextAgentPane.bundle");
        roots.push(bundle.join("Contents/Resources/agent-pane"));
        roots.push(bundle.join("agent-pane"));
        roots.push(parent.join("share/acpmux/agent-pane"));
    }
    roots
}

pub(super) async fn serve(path: &str) -> Response {
    let Some((relative, kind)) = asset(path) else { return missing() };
    // Native pages may paint a saved chat before connecting. A fresh browser
    // page has none; answer the same script path without disclosing any state.
    if relative == "__snapshot/chat.js" {
        return ("200 OK", Vec::new(), kind);
    }
    let exe = std::env::current_exe().unwrap_or_default();
    let configured = std::env::var_os("ACPMUX_APP_ASSETS_DIR").map(PathBuf::from);
    // A signed patch bundle's file wins over the shipped copy (RFD 0224 phase 5); a missing
    // or partial patch root falls back file by file, so it never fails a page.
    if configured.is_none()
        && let Some(patched) = patch_web_root(&crate::config::default_home())
        && let Some(response) = patched_file(&patched, relative, kind).await
    {
        return response;
    }
    if configured.is_none() && !SHIPPED_INDEX.is_empty() {
        return shipped(relative, kind);
    }
    for root in roots(&exe, configured) {
        if tokio::fs::metadata(root.join("index.html")).await.is_ok_and(|m| m.is_file()) {
            return read(&root, relative, kind).await;
        }
    }
    (
        "503 Service Unavailable",
        b"NEXT pane assets are not installed with this daemon".to_vec(),
        "text/plain",
    )
}

/// Where `host self-update` writes a patch bundle's `web/` files for this host's release
/// target (`host_self_update_bundle.rs`: `<home>/patches/<target>/files`). Bundles ship to
/// the Linux hosts self-update keeps; anywhere else there is none.
fn patch_web_root(home: &Path) -> Option<PathBuf> {
    let target = match (std::env::consts::OS, std::env::consts::ARCH) {
        ("linux", "x86_64") => "x86_64-unknown-linux-musl",
        ("linux", "aarch64") => "aarch64-unknown-linux-musl",
        _ => return None,
    };
    Some(home.join("patches").join(target).join("files").join("web"))
}

/// The patched copy of `relative`, when the patch root has that file; None falls back.
async fn patched_file(root: &Path, relative: &str, kind: &'static str) -> Option<Response> {
    if !tokio::fs::metadata(root.join(relative)).await.is_ok_and(|m| m.is_file()) {
        return None;
    }
    let response = read(root, relative, kind).await;
    (response.0 == "200 OK").then_some(response)
}

fn shipped(relative: &str, kind: &'static str) -> Response {
    let Some(bundle) = SHIPPED_BUNDLE else {
        return missing();
    };
    let inflated = bundle.inflate();
    shipped_from(SHIPPED_INDEX, &inflated, relative, kind)
}

fn shipped_from(
    index: &[(&str, usize, usize)],
    bundle: &str,
    relative: &str,
    kind: &'static str,
) -> Response {
    let Some(&(_, start, len)) = index
        .binary_search_by_key(&relative, |(name, _, _)| *name)
        .ok()
        .and_then(|pos| index.get(pos))
    else {
        return missing();
    };
    let Some(end) = start.checked_add(len) else {
        return missing();
    };
    let Some(slice) = bundle.get(start..end) else {
        return missing();
    };
    let body = if relative == "index.html" {
        slice.replace("connect-src 'none'", "connect-src 'self'")
    } else {
        slice.to_owned()
    };
    ("200 OK", body.into_bytes(), kind)
}

/// Suffix of a chunk the app build stores raw-deflated (CMUX-570, app size):
/// scripts/cmux-next/pack-webviews-chunks.py replaces the app copy's
/// `chunks/<name>` by `chunks/<name>.deflate`.
const PACKED_SUFFIX: &str = ".deflate";
/// Suffix of a macOS-only chunk or stylesheet stored XZ/LZMA2-compressed by
/// `scripts/cmux-next/pack-webviews-chunks.py`.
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
/// The largest a packed chunk may inflate to (the read limit of a plain file).
const MAX_ASSET_BYTES: u64 = 32 * 1024 * 1024;

async fn read(root: &Path, relative: &str, kind: &'static str) -> Response {
    let Ok(root) = tokio::fs::canonicalize(root).await else { return missing() };
    let Ok(file) = tokio::fs::canonicalize(root.join(relative)).await else {
        return read_packed(&root, relative, kind).await;
    };
    if !file.starts_with(&root) {
        return missing();
    }
    let Ok(meta) = tokio::fs::metadata(&file).await else { return missing() };
    if !meta.is_file() || meta.len() > MAX_ASSET_BYTES {
        return missing();
    }
    let Ok(mut body) = tokio::fs::read(file).await else { return missing() };
    if relative == "index.html" {
        let Ok(html) = String::from_utf8(body) else { return missing() };
        // The native resource remains unchanged. Only the browser's copy may
        // connect to its own listener; it gets no arbitrary network access.
        body = html.replace("connect-src 'none'", "connect-src 'self'").into_bytes();
    }
    ("200 OK", body, kind)
}

/// A file the folder holds only packed (`<relative>.deflate` beside where it
/// would be), inflated in memory. The packed copy must be a regular file below
/// `root` whose real name is the file's name plus the suffix, as for a plain
/// file; one that does not inflate within the limit is a 404.
async fn read_packed_sibling(root: &Path, relative: &str, suffix: &str) -> Option<Vec<u8>> {
    let wanted = root.join(format!("{relative}{suffix}"));
    let packed = tokio::fs::canonicalize(&wanted).await.ok()?;
    if !packed.starts_with(root) || packed.file_name() != wanted.file_name() {
        return None;
    }
    let meta = tokio::fs::metadata(&packed).await.ok()?;
    if !meta.is_file() || meta.len() > MAX_ASSET_BYTES {
        return None;
    }
    tokio::fs::read(packed).await.ok()
}

async fn read_packed(root: &Path, relative: &str, kind: &'static str) -> Response {
    if let Some(stored) = read_packed_sibling(root, relative, PACKED_SUFFIX).await {
        return inflate_response(&stored, kind);
    }
    #[cfg(target_os = "macos")]
    if let Some(stored) = read_packed_sibling(root, relative, PACKED_XZ_SUFFIX).await {
        return decompress_xz_response(&stored, kind);
    }
    read_packed_archive(root, relative, kind).await
}

fn inflate_response(stored: &[u8], kind: &'static str) -> Response {
    let mut body = Vec::new();
    let inflated = std::io::Read::read_to_end(
        &mut std::io::Read::take(flate2::read::DeflateDecoder::new(stored), MAX_ASSET_BYTES + 1),
        &mut body,
    );
    if inflated.is_err() || body.len() as u64 > MAX_ASSET_BYTES {
        return missing();
    }
    ("200 OK", body, kind)
}

#[cfg(target_os = "macos")]
fn decompress_xz_response(stored: &[u8], kind: &'static str) -> Response {
    let Ok(max_bytes) = usize::try_from(MAX_ASSET_BYTES) else { return missing() };
    let Some(body) = decompress_xz(stored, max_bytes) else {
        return missing();
    };
    ("200 OK", body, kind)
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
        // SAFETY: function pointers match Apple's `<compression.h>` C ABI.
        Some(unsafe {
            LibCompression {
                init: std::mem::transmute::<*mut c_void, InitFn>(init),
                process: std::mem::transmute::<*mut c_void, ProcessFn>(process),
                destroy: std::mem::transmute::<*mut c_void, DestroyFn>(destroy),
            }
        })
    }))?;

    if payload.is_empty() {
        return None;
    }

    let mut stream = CompressionStream {
        dst_ptr: std::ptr::null_mut(),
        dst_size: 0,
        src_ptr: std::ptr::null(),
        src_size: 0,
        state: std::ptr::null_mut(),
    };
    // SAFETY: `stream` is zero-initialized and outlives `StreamGuard`.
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
        out.extend_from_slice(&chunk[..written]);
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

/// Fallback when a folder's lazy chunks are consolidated in sibling `chunks.pack`.
async fn read_packed_archive(root: &Path, relative: &str, kind: &'static str) -> Response {
    let rel_path = Path::new(relative);
    let Some(entry_name) = rel_path.file_name().and_then(|name| name.to_str()) else {
        return missing();
    };
    if entry_name == PACKED_ARCHIVE
        || entry_name.ends_with(PACKED_SUFFIX)
        || entry_name.ends_with(PACKED_XZ_SUFFIX)
    {
        return missing();
    }
    let parent_rel = rel_path.parent().unwrap_or_else(|| Path::new(""));
    let Ok(parent_canon) = tokio::fs::canonicalize(root.join(parent_rel)).await else {
        return missing();
    };
    if !parent_canon.starts_with(root) {
        return missing();
    }
    let wanted = parent_canon.join(PACKED_ARCHIVE);
    let Ok(archive) = tokio::fs::canonicalize(&wanted).await else { return missing() };
    if !archive.starts_with(root)
        || archive.file_name() != Some(std::ffi::OsStr::new(PACKED_ARCHIVE))
        || archive.parent() != Some(parent_canon.as_path())
    {
        return missing();
    }
    let target_name = entry_name.as_bytes().to_vec();
    let Ok(Some(body)) =
        tokio::task::spawn_blocking(move || read_archive_entry(&archive, &target_name)).await
    else {
        return missing();
    };
    ("200 OK", body, kind)
}

fn inflate_bytes(stored: &[u8]) -> Option<Vec<u8>> {
    let mut body = Vec::new();
    std::io::Read::read_to_end(
        &mut std::io::Read::take(flate2::read::DeflateDecoder::new(stored), MAX_ASSET_BYTES + 1),
        &mut body,
    )
    .ok()?;
    (body.len() as u64 <= MAX_ASSET_BYTES).then_some(body)
}

fn read_archive_entry(archive_path: &Path, target_name: &[u8]) -> Option<Vec<u8>> {
    use std::io::Read;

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
        return read_archive_entry_v2(&mut file, file_len, count, target_name);
    }
    if &magic != PACKED_ARCHIVE_MAGIC {
        return None;
    }
    let table_end =
        PACKED_ARCHIVE_HEADER_BYTES.checked_add(count.checked_mul(PACKED_ARCHIVE_ENTRY_BYTES)?)?;
    if count == 0 || table_end > file_len {
        return None;
    }

    #[cfg(target_os = "macos")]
    {
        let mut xz_name = Vec::with_capacity(target_name.len() + PACKED_XZ_SUFFIX.len());
        xz_name.extend_from_slice(target_name);
        xz_name.extend_from_slice(PACKED_XZ_SUFFIX.as_bytes());
        if let Some(stored) = binary_search_archive(&mut file, file_len, count, table_end, &xz_name)
        {
            let max_bytes = usize::try_from(MAX_ASSET_BYTES).ok()?;
            return decompress_xz(&stored, max_bytes);
        }
    }
    let stored = binary_search_archive(&mut file, file_len, count, table_end, target_name)?;
    inflate_bytes(&stored)
}

fn read_archive_entry_v2(
    file: &mut std::fs::File,
    file_len: u64,
    count: u64,
    target_name: &[u8],
) -> Option<Vec<u8>> {
    use std::cmp::Ordering;
    use std::io::{Read, Seek, SeekFrom};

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
                        || val_len > MAX_ASSET_BYTES
                        || val_off.checked_add(val_len)? > file_len
                    {
                        return None;
                    }
                    let mut stored = vec![0u8; usize::try_from(val_len).ok()?];
                    file.seek(SeekFrom::Start(val_off)).ok()?;
                    file.read_exact(&mut stored).ok()?;
                    return inflate_bytes(&stored);
                }
                if block_idx == PACKED_ARCHIVE_V2_STANDALONE_XZ {
                    #[cfg(target_os = "macos")]
                    {
                        if val_off < table_end
                            || val_len > MAX_ASSET_BYTES
                            || val_off.checked_add(val_len)? > file_len
                        {
                            return None;
                        }
                        let mut stored = vec![0u8; usize::try_from(val_len).ok()?];
                        file.seek(SeekFrom::Start(val_off)).ok()?;
                        file.read_exact(&mut stored).ok()?;
                        let max_bytes = usize::try_from(MAX_ASSET_BYTES).ok()?;
                        return decompress_xz(&stored, max_bytes);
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
                        || comp_len > MAX_ASSET_BYTES
                        || comp_off.checked_add(comp_len)? > file_len
                        || val_len > MAX_ASSET_BYTES
                    {
                        return None;
                    }
                    let mut comp = vec![0u8; usize::try_from(comp_len).ok()?];
                    file.seek(SeekFrom::Start(comp_off)).ok()?;
                    file.read_exact(&mut comp).ok()?;
                    let max_bytes = usize::try_from(MAX_ASSET_BYTES).ok()?;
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

fn binary_search_archive(
    file: &mut std::fs::File,
    file_len: u64,
    count: u64,
    table_end: u64,
    target_name: &[u8],
) -> Option<Vec<u8>> {
    use std::cmp::Ordering;
    use std::io::{Read, Seek, SeekFrom};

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
                    || data_len > MAX_ASSET_BYTES
                    || data_off.checked_add(data_len)? > file_len
                {
                    return None;
                }
                let mut stored = vec![0u8; usize::try_from(data_len).ok()?];
                file.seek(SeekFrom::Start(data_off)).ok()?;
                file.read_exact(&mut stored).ok()?;
                return Some(stored);
            }
            Ordering::Less => lo = mid + 1,
            Ordering::Greater => hi = mid,
        }
    }
    None
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "app_assets_tests.rs"]
mod tests;
