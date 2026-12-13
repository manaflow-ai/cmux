//! The webview's calls (webviews/src/githubRefsStore.ts), as plain wasm exports: the page writes a
//! string into memory from `gr_alloc`, calls, and reads the answer from `gr_out_ptr`/`gr_out_len`.
//! Texts are UTF-16 (`len` in units); chat names, repositories and saved stores are UTF-8. A chat
//! is named once (`gr_chat_id`) and by its handle after, so a draw encodes no string per call.
//!
//! One store per page (wasm is single threaded), every chat's in it; the page saves `gr_export`.

use std::sync::Mutex;

use crate::Store;

static STORE: Mutex<Option<Store>> = Mutex::new(None);
static OUT: Mutex<Vec<u8>> = Mutex::new(Vec::new());
static OUT32: Mutex<Vec<u32>> = Mutex::new(Vec::new());

fn with<T>(run: impl FnOnce(&mut Store) -> T) -> T {
    let mut store = STORE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    run(store.get_or_insert_with(Store::new))
}

fn answer(bytes: Vec<u8>) -> usize {
    let mut out = OUT.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    *out = bytes;
    out.len()
}

/// # Safety
/// `ptr..ptr + len` is memory from `gr_alloc` the page wrote.
unsafe fn utf8<'a>(ptr: *const u8, len: usize) -> &'a str {
    if len == 0 {
        return "";
    }
    // SAFETY: the page wrote `len` bytes at `ptr` (gr_alloc).
    std::str::from_utf8(unsafe { std::slice::from_raw_parts(ptr, len) }).unwrap_or("")
}

/// # Safety
/// `ptr..ptr + 2 * len` is memory from `gr_alloc` the page wrote, 2-aligned.
unsafe fn utf16<'a>(ptr: *const u16, len: usize) -> &'a [u16] {
    if len == 0 {
        return &[];
    }
    // SAFETY: as above.
    unsafe { std::slice::from_raw_parts(ptr, len) }
}

/// Memory for `bytes` the page writes into.
#[unsafe(no_mangle)]
pub extern "C" fn gr_alloc(bytes: usize) -> *mut u8 {
    let mut buffer = Vec::<u16>::with_capacity(bytes.div_ceil(2));
    let ptr = buffer.as_mut_ptr().cast::<u8>();
    std::mem::forget(buffer);
    ptr
}

/// Frees `gr_alloc(bytes)`.
///
/// # Safety
/// `ptr` came from `gr_alloc(bytes)` and is freed once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_free(ptr: *mut u8, bytes: usize) {
    // SAFETY: gr_alloc made it with this capacity.
    drop(unsafe { Vec::<u16>::from_raw_parts(ptr.cast::<u16>(), 0, bytes.div_ceil(2)) });
}

#[unsafe(no_mangle)]
pub extern "C" fn gr_out_ptr() -> *const u8 {
    OUT.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ptr()
}

/// The handle of the chat called `chat` (Store::chat_id); every later call names the chat by it.
///
/// # Safety
/// A UTF-8 string the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_chat_id(ptr: *const u8, len: usize) -> u32 {
    // SAFETY: the page wrote it.
    let chat = unsafe { utf8(ptr, len) };
    with(|store| store.chat_id(chat))
}

/// A chat's folder remote (`owner/repo`, or empty for none).
///
/// # Safety
/// A UTF-8 string the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_chat(chat: u32, folder: *const u8, folder_len: usize) {
    // SAFETY: the page wrote it.
    let folder = unsafe { utf8(folder, folder_len) };
    with(|store| store.set_folder_id(chat, (!folder.is_empty()).then_some(folder)));
}

/// A repository this machine has (a folder's remote).
///
/// # Safety
/// A UTF-8 string the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_repo(ptr: *const u8, len: usize) {
    // SAFETY: the page wrote it.
    let repo = unsafe { utf8(ptr, len) };
    with(|store| store.add_home_repo(repo));
}

/// Reads rows' texts into `chat`'s evidence in one call (chat `u32::MAX`: app-wide only). The
/// batch is UTF-16 units: for each text its row `at` (2 units, low first), its length (2 units)
/// and its units. Returns the chat's version after ([`gr_chat_version`]).
///
/// # Safety
/// UTF-16 the page wrote, in that form.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_observe(chat: u32, ptr: *const u16, len: usize) -> u32 {
    // SAFETY: the page wrote it.
    let batch = unsafe { utf16(ptr, len) };
    let chat = (chat != u32::MAX).then_some(chat);
    with(|store| {
        let mut at = 0;
        while let Some(&[row_low, row_high, size_low, size_high]) = batch.get(at..at + 4) {
            let row = u32::from(row_low) | (u32::from(row_high) << 16);
            let size = (u32::from(size_low) | (u32::from(size_high) << 16)) as usize;
            let text = batch.get(at + 4..).unwrap_or(&[]);
            let text = text.get(..size).unwrap_or(text);
            store.observe_in(chat, text, row);
            at += 4 + size;
        }
        chat.map_or(0, |chat| store.chat_version(chat))
    })
}

/// How many times what `chat` named changed.
#[unsafe(no_mangle)]
pub extern "C" fn gr_chat_version(chat: u32) -> u32 {
    with(|store| store.chat_version(chat))
}

/// How many repositories the store knows (short names change only when it grows).
#[unsafe(no_mangle)]
pub extern "C" fn gr_repo_count() -> u32 {
    with(|store| u32::try_from(store.repo_count()).unwrap_or(u32::MAX))
}

/// Forgets what `chat` named, before its rows are read again.
#[unsafe(no_mangle)]
pub extern "C" fn gr_forget(chat: u32) {
    with(|store| store.forget_in(chat));
}

/// The references in `text` (Store::scan_text), as six u32s each at `gr_out32_ptr`: start, end,
/// the number's low and high halves, 1 when bare, and the repository's id + 1 (0: the text named
/// none). Returns how many.
///
/// # Safety
/// UTF-16 text the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_scan(ptr: *const u16, len: usize) -> usize {
    // SAFETY: the page wrote it.
    let text = unsafe { utf16(ptr, len) };
    let links = with(|store| store.scan_text(text));
    let mut out = OUT32.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    out.clear();
    for link in &links {
        let start = u32::try_from(link.start).unwrap_or(u32::MAX);
        let end = u32::try_from(link.end).unwrap_or(u32::MAX);
        // GitHub's numbers are under ten digits, so the high half is small.
        let (low, high) = (link.number as u32, (link.number >> 32) as u32);
        let repo = link.repo.map_or(0, |repo| repo + 1);
        out.extend_from_slice(&[start, end, low, high, u32::from(link.bare), repo]);
    }
    links.len()
}

#[unsafe(no_mangle)]
pub extern "C" fn gr_out32_ptr() -> *const u32 {
    OUT32.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ptr()
}

/// The name (`owner/repo`) of repository `id` (gr_scan, gr_resolve), UTF-8 at `gr_out_ptr`.
#[unsafe(no_mangle)]
pub extern "C" fn gr_repo_name(id: u32) -> usize {
    let name = with(|store| store.repo(id).to_owned());
    answer(name.into_bytes())
}

/// The repository a bare `#N` in the turn ending at row `upto` means in `chat`
/// (Store::resolve_in): its id + 1, or 0 (text).
#[unsafe(no_mangle)]
pub extern "C" fn gr_resolve(chat: u32, number: f64, upto: u32) -> u32 {
    // A JavaScript number; GitHub's are whole and under ten digits.
    let number = if (1.0..1e10).contains(&number) { number as u64 } else { 0 };
    with(|store| store.resolve_in(chat, number, upto).map_or(0, |repo| repo + 1))
}

/// The app-wide store to save, when it changed since the last call; else 0 bytes.
#[unsafe(no_mangle)]
pub extern "C" fn gr_export() -> usize {
    let saved = with(|store| if store.take_dirty() { store.export() } else { String::new() });
    answer(saved.into_bytes())
}

/// Adds a saved store.
///
/// # Safety
/// A UTF-8 string the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_import(ptr: *const u8, len: usize) {
    // SAFETY: the page wrote it.
    let saved = unsafe { utf8(ptr, len) };
    with(|store| {
        store.import(saved);
        store.take_dirty();
    });
}

/// The agent references in `text` (agent_refs::scan_agent_refs), as four u32s each at
/// `gr_out32_ptr`: start, end, the slug's start and the kind (1 helper, 2 session, 3 bg). Returns
/// how many.
///
/// # Safety
/// UTF-16 text the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_agent_refs(ptr: *const u16, len: usize) -> usize {
    // SAFETY: the page wrote it.
    let text = unsafe { utf16(ptr, len) };
    let spans = crate::agent_refs::scan_agent_refs(text);
    let mut out = OUT32.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    out.clear();
    for span in &spans {
        let at = |n: usize| u32::try_from(n).unwrap_or(u32::MAX);
        out.extend_from_slice(&[
            at(span.start),
            at(span.end),
            at(span.slug_start),
            span.kind as u32,
        ]);
    }
    spans.len()
}

/// 1 when the hex run at `start..end` of `text` is written as a commit (agent_refs::commit_context), else 0.
///
/// # Safety
/// UTF-16 text the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_commit_context(
    ptr: *const u16,
    len: usize,
    start: u32,
    end: u32,
) -> u32 {
    // SAFETY: the page wrote it.
    let text = unsafe { utf16(ptr, len) };
    u32::from(crate::agent_refs::commit_context(text, start as usize, end as usize))
}

/// The slug of a name (agent_refs::slug), UTF-8 at `gr_out_ptr`.
///
/// # Safety
/// A UTF-8 string the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_slug(ptr: *const u8, len: usize) -> usize {
    // SAFETY: the page wrote it.
    let name = unsafe { utf8(ptr, len) };
    answer(crate::agent_refs::slug(name).into_bytes())
}
