//! The webview's calls (webviews/src/githubRefsStore.ts), as plain wasm exports: the page writes a
//! string into memory from `gr_alloc`, calls, and reads the answer from `gr_out_ptr`/`gr_out_len`.
//! Texts are UTF-16 (`len` in units); chat ids, repositories and saved stores are UTF-8.
//!
//! One store per page (wasm is single threaded), every chat's in it; the page saves `gr_export`.

use std::sync::Mutex;

use crate::Store;

static STORE: Mutex<Option<Store>> = Mutex::new(None);
static OUT: Mutex<Vec<u8>> = Mutex::new(Vec::new());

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

/// A chat's folder remote (`owner/repo`, or empty for none).
///
/// # Safety
/// UTF-8 strings the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_chat(
    chat: *const u8,
    chat_len: usize,
    folder: *const u8,
    folder_len: usize,
) {
    // SAFETY: the page wrote them.
    let (chat, folder) = unsafe { (utf8(chat, chat_len), utf8(folder, folder_len)) };
    with(|store| store.set_folder(chat, (!folder.is_empty()).then_some(folder)));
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

/// Reads a row's text (a reply, a command, its output) into `chat`'s evidence (empty: app-wide
/// only); `at` is its row.
///
/// # Safety
/// A UTF-8 chat id and UTF-16 text the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_observe(
    chat: *const u8,
    chat_len: usize,
    ptr: *const u16,
    len: usize,
    at: u32,
) {
    // SAFETY: the page wrote them.
    let (chat, text) = unsafe { (utf8(chat, chat_len), utf16(ptr, len)) };
    with(|store| store.observe_at((!chat.is_empty()).then_some(chat), text, at));
}

/// Forgets what `chat` named, before its rows are read again.
///
/// # Safety
/// A UTF-8 chat id the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_forget(chat: *const u8, chat_len: usize) {
    // SAFETY: the page wrote it.
    let chat = unsafe { utf8(chat, chat_len) };
    with(|store| store.forget_chat(chat));
}

/// The references in `text` (Store::scan_text): one line each, `start end number bare repo`, the
/// repository `-` for a bare `#N` the text did not name.
///
/// # Safety
/// UTF-16 text the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_scan(ptr: *const u16, len: usize) -> usize {
    // SAFETY: the page wrote it.
    let text = unsafe { utf16(ptr, len) };
    let lines = with(|store| {
        let mut out = String::new();
        for link in store.scan_text(text) {
            let repo = link.repo.map_or("-", |repo| store.repo(repo));
            out.push_str(&format!(
                "{} {} {} {} {repo}\n",
                link.start,
                link.end,
                link.number,
                u8::from(link.bare)
            ));
        }
        out
    });
    answer(lines.into_bytes())
}

/// The repository a bare `#N` in the turn ending at row `upto` means in `chat`
/// (Store::resolve_upto), or 0 bytes.
///
/// # Safety
/// A UTF-8 chat id the page wrote.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gr_resolve(
    chat: *const u8,
    chat_len: usize,
    number: f64,
    upto: u32,
) -> usize {
    // SAFETY: the page wrote it.
    let chat = unsafe { utf8(chat, chat_len) };
    let repo = with(|store| {
        // A JavaScript number; GitHub's are whole and under ten digits.
        let number = if (1.0..1e10).contains(&number) { number as u64 } else { 0 };
        store
            .resolve_upto(chat, number, upto)
            .map(|repo| store.repo(repo).to_owned())
            .unwrap_or_default()
    });
    answer(repo.into_bytes())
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
