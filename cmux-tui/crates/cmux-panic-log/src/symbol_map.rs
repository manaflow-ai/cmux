//! Function names of a stripped executable, read from its side symbol map.
//!
//! The release bundle strips `bin/cmux` fully (`scripts/strip-release-bundle.sh`),
//! so neither std's backtrace nor `dladdr` finds a name in it. Before the
//! strip, `scripts/write-app-symbol-map.py` writes its `__TEXT,__text`
//! functions into `Contents/Resources/cmux-tui-symbols.bin`, the format the
//! app's own `cmux-symbols.bin` has (and `AppSymbolMap.swift` reads):
//! little-endian, `b"CMXSYM2\0"`, u32 slice count, then per slice the 16-byte
//! `LC_UUID`, u32 payload size and the payload as raw DEFLATE: u32 symbol
//! count, one unsigned LEB128 offset delta per symbol (offsets from the
//! image's Mach-O header), one byte per symbol (how many leading bytes its
//! name shares with the name before it), then each name's remaining bytes and
//! a NUL. A Rust legacy name's `17h<hash>E` tail (a `_ZN` name's last path
//! component) is stored as the one byte 0x01 and read back as
//! `17h0000000000000000E`: the demangler prints no hash, and the hashes were
//! 4 MB of the map. A name holding a 0x01 byte, or a client without
//! the second magic in its binary (an older one), gets the first format. The last entry has an empty
//! name: the end of `__TEXT,__text`. The first format, `b"CMXSYM1\0"`, held
//! the whole names joined by NUL; it still reads.

use std::io::Read;

/// The second format's magic (raw DEFLATE + shared prefixes). Kept in the binary so
/// `write-app-symbol-map.py --reader` can fall back cleanly across client generations.
static SHARED_PREFIX_MAGIC: [u8; 8] = *b"CMXSYM2\0";

/// The third format's magic (XZ/LZMA + shared prefixes, decoded via macOS libcompression).
/// Kept in the binary so `write-app-symbol-map.py --reader` detects CMXSYM3 support.
#[cfg(target_os = "macos")]
static LZMA_MAGIC: [u8; 8] = *b"CMXSYM3\0";

/// One slice's functions: ascending start offsets from the image header and
/// their (mangled) names.
pub struct SymbolMap {
    offsets: Vec<u64>,
    names: Vec<u8>,
    /// Where each name starts in `names`, one per offset.
    starts: Vec<u32>,
}

impl SymbolMap {
    /// The slice for `uuid` in a map file's bytes; `None` when there is none
    /// or the file does not decode.
    pub fn parse(blob: &[u8], uuid: &[u8; 16]) -> Option<Self> {
        let mut file = Reader { bytes: blob, at: 0 };
        let magic = file.take(8)?;
        // Through black_box, so the magic stays in the binary as bytes the writer finds, not an
        // immediate the compare folds it into.
        #[cfg(target_os = "macos")]
        let is_lzma = magic == std::hint::black_box(&LZMA_MAGIC);
        #[cfg(not(target_os = "macos"))]
        let is_lzma = false;
        let shared_prefixes = is_lzma || magic == std::hint::black_box(&SHARED_PREFIX_MAGIC);
        if !shared_prefixes && magic != b"CMXSYM1\0" {
            return None;
        }
        let count = file.u32()?;
        for _ in 0..count {
            let slice = file.take(16)?;
            let size = usize::try_from(file.u32()?).ok()?;
            let payload = file.take(size)?;
            if slice != uuid {
                continue;
            }
            let inflated = if is_lzma {
                #[cfg(target_os = "macos")]
                {
                    decompress_lzma(payload)?
                }
                #[cfg(not(target_os = "macos"))]
                {
                    return None;
                }
            } else {
                let mut out = Vec::with_capacity(payload.len().saturating_mul(4));
                flate2::read::DeflateDecoder::new(payload).read_to_end(&mut out).ok()?;
                out
            };
            return Self::table(&inflated, shared_prefixes);
        }
        None
    }

    fn table(payload: &[u8], shared_prefixes: bool) -> Option<Self> {
        let mut payload = Reader { bytes: payload, at: 0 };
        let count = usize::try_from(payload.u32()?).ok()?;
        if count == 0 {
            return None;
        }
        // Each entry takes at least one byte, so a corrupt count never reserves more than the file.
        let capacity = count.min(payload.bytes.len());
        let mut offsets = Vec::with_capacity(capacity);
        let mut offset = 0u64;
        for _ in 0..count {
            offset = offset.wrapping_add(payload.leb128()?);
            offsets.push(offset);
        }
        let tail = payload.bytes.get(payload.at..)?;
        let (names, starts) = if shared_prefixes {
            Self::expand_with_starts(tail, count, capacity)?
        } else {
            let names = tail.to_vec();
            let starts = collect_nul_starts(&names, capacity)?;
            (names, starts)
        };
        (starts.len() == offsets.len()).then_some(Self { offsets, names, starts })
    }

    /// Expands a shared-prefix block (`count` prefix lengths, then `count` NUL-ended rests)
    /// into whole NUL-separated names and their start offsets in a single pass.
    fn expand_with_starts(
        block: &[u8],
        count: usize,
        capacity: usize,
    ) -> Option<(Vec<u8>, Vec<u32>)> {
        const HASH_MARK: u8 = 0x01;
        const NO_HASH: &[u8] = b"17h0000000000000000E";
        let (shared, rests) = block.split_at_checked(count)?;
        let mut rests = rests.split(|byte| *byte == 0);
        let mut names = Vec::with_capacity(block.len().saturating_mul(3));
        let mut starts = Vec::with_capacity(capacity);
        // The previous name as stored (with its hash mark), which the next one shares a prefix of.
        let mut previous: Vec<u8> = Vec::with_capacity(256);
        for (index, &shared_len) in shared.iter().enumerate() {
            let rest = rests.next()?;
            let shared_usize = usize::from(shared_len);
            if previous.len() < shared_usize {
                return None;
            }
            previous.truncate(shared_usize);
            previous.extend_from_slice(rest);
            if index != 0 {
                names.push(0);
            }
            starts.push(u32::try_from(names.len()).ok()?);
            match previous.split_last() {
                Some((&HASH_MARK, name)) => {
                    names.extend_from_slice(name);
                    names.extend_from_slice(NO_HASH);
                }
                _ => names.extend_from_slice(&previous),
            }
        }
        Some((names, starts))
    }

    /// The function holding `offset` (from the image header): its mangled
    /// name and the offset into it; `None` before the first function or past
    /// the end of `__TEXT,__text`.
    pub fn function(&self, offset: u64) -> Option<(&str, u64)> {
        // The first function starting after `offset`; the one before holds it.
        let index = self.offsets.partition_point(|start| *start <= offset).checked_sub(1)?;
        let function_start = *self.offsets.get(index)?;
        let start = *self.starts.get(index)? as usize;
        let end = match self.starts.get(index.checked_add(1)?) {
            Some(next) => (*next as usize).checked_sub(1)?,
            None => self.names.len(),
        };
        let name = std::str::from_utf8(self.names.get(start..end)?).ok()?;
        (!name.is_empty()).then(|| (name, offset.saturating_sub(function_start)))
    }
}

/// Collects start offsets of NUL-separated names using 8-byte SWAR fast-skip scanning.
fn collect_nul_starts(names: &[u8], capacity: usize) -> Option<Vec<u32>> {
    const LO: u64 = 0x0101_0101_0101_0101;
    const HI: u64 = 0x8080_8080_8080_8080;
    let mut starts = Vec::with_capacity(capacity);
    starts.push(0u32);
    let mut offset = 0usize;
    let mut chunks = names.chunks_exact(8);
    for chunk in &mut chunks {
        let word = u64::from_le_bytes(chunk.try_into().ok()?);
        if (word.wrapping_sub(LO) & !word & HI) != 0 {
            for (i, &byte) in chunk.iter().enumerate() {
                if byte == 0 {
                    let next_start = offset.checked_add(i)?.checked_add(1)?;
                    starts.push(u32::try_from(next_start).ok()?);
                }
            }
        }
        offset = offset.checked_add(8)?;
    }
    for (i, &byte) in chunks.remainder().iter().enumerate() {
        if byte == 0 {
            let next_start = offset.checked_add(i)?.checked_add(1)?;
            starts.push(u32::try_from(next_start).ok()?);
        }
    }
    Some(starts)
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, count: usize) -> Option<&'a [u8]> {
        let end = self.at.checked_add(count)?;
        let slice = self.bytes.get(self.at..end)?;
        self.at = end;
        Some(slice)
    }

    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }

    #[inline]
    fn leb128(&mut self) -> Option<u64> {
        let b0 = *self.bytes.get(self.at)?;
        self.at = self.at.checked_add(1)?;
        if b0 < 0x80 {
            return Some(u64::from(b0));
        }
        let mut value = u64::from(b0 & 0x7F);
        let mut shift = 7u32;
        while shift < 70 {
            let byte = *self.bytes.get(self.at)?;
            self.at = self.at.checked_add(1)?;
            value |= u64::from(byte & 0x7F).checked_shl(shift)?;
            if byte < 0x80 {
                return Some(value);
            }
            shift = shift.saturating_add(7);
        }
        None
    }
}

#[cfg(target_os = "macos")]
fn decompress_lzma(payload: &[u8]) -> Option<Vec<u8>> {
    use std::ffi::c_void;
    use std::sync::OnceLock;

    const COMPRESSION_STREAM_DECODE: i32 = 1;
    const COMPRESSION_LZMA: i32 = 0x306;
    const COMPRESSION_STREAM_FINALIZE: i32 = 1;
    const COMPRESSION_STATUS_OK: i32 = 0;
    const COMPRESSION_STATUS_END: i32 = 1;
    const MAX_DECOMPRESSED_BYTES: usize = 256 * 1024 * 1024;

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

    #[derive(Copy, Clone)]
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
        // Loaded dynamically via dlopen so macOS cross-builds on Linux need no extra link stub;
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

    let mut out = Vec::with_capacity(payload.len().saturating_mul(4).min(MAX_DECOMPRESSED_BYTES));
    let mut chunk = vec![0u8; 64 * 1024];
    loop {
        guard.stream.dst_ptr = chunk.as_mut_ptr();
        guard.stream.dst_size = chunk.len();
        let src_before = guard.stream.src_size;
        // SAFETY: `guard.stream` is initialized, `src_ptr`/`src_size` stay within `payload`,
        // and `dst_ptr`/`dst_size` point to `chunk`.
        let status = unsafe { (lib.process)(&mut guard.stream, COMPRESSION_STREAM_FINALIZE) };
        let written = chunk.len().checked_sub(guard.stream.dst_size)?;
        if out.len().checked_add(written)? > MAX_DECOMPRESSED_BYTES {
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

#[cfg(test)]
#[path = "symbol_map_tests.rs"]
mod tests;
