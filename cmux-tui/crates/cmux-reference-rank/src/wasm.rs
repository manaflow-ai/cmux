//! The page's ABI (wasm32 only): plain exports over linear memory, no bindings generator, like
//! cmux-transcript-view's. The page (webviews `chips/referenceRank.ts`) writes UTF-8 into a buffer
//! from [`rr_alloc`] and calls [`rr_put`] for each pull request it reads, and [`rr_rank`] for each
//! chip whose number two or more candidates have; the answer is at [`rr_out_ptr`] for
//! [`rr_out_len`] bytes. One index per page: wasm here is single-threaded.

use std::cell::RefCell;
use std::fmt::Write as _;

use crate::Index;

thread_local! {
    static INDEX: RefCell<Index> = RefCell::new(Index::new());
    static OUT: RefCell<String> = const { RefCell::new(String::new()) };
}

/// A buffer of `len` bytes for the page to write into; [`rr_put`] and [`rr_rank`] free it.
#[unsafe(no_mangle)]
pub extern "C" fn rr_alloc(len: usize) -> *mut u8 {
    let mut buffer = Vec::<u8>::with_capacity(len.max(1));
    let ptr = buffer.as_mut_ptr();
    std::mem::forget(buffer);
    ptr
}

/// # Safety
/// `ptr` came from `rr_alloc(cap)` with `cap >= len`, and the page wrote `len` bytes there.
unsafe fn take(ptr: *mut u8, len: usize, cap: usize) -> Option<String> {
    // SAFETY: the caller's contract above.
    let bytes = unsafe { Vec::from_raw_parts(ptr, len, cap.max(1)) };
    String::from_utf8(bytes).ok()
}

/// Keeps one pull request: `repository \t number \t words` (its title and branch).
///
/// # Safety
/// As [`take`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_put(ptr: *mut u8, len: usize, cap: usize) {
    // SAFETY: forwarded contract.
    let Some(text) = (unsafe { take(ptr, len, cap) }) else { return };
    let mut parts = text.splitn(3, '\t');
    let (Some(repository), Some(number), words) = (parts.next(), parts.next(), parts.next()) else {
        return;
    };
    let Ok(number) = number.parse() else { return };
    INDEX.with_borrow_mut(|index| index.put(repository, number, words.unwrap_or("")));
}

/// Ranks `number \t candidate \x1f candidate ... \t sentence`; the answer, at [`rr_out_ptr`], is a
/// line `repository \t score` per candidate that has the number, best first. Returns how many.
///
/// # Safety
/// As [`take`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_rank(ptr: *mut u8, len: usize, cap: usize) -> usize {
    // SAFETY: forwarded contract.
    let text = unsafe { take(ptr, len, cap) }.unwrap_or_default();
    let mut parts = text.splitn(3, '\t');
    let number = parts.next().and_then(|n| n.parse().ok()).unwrap_or(0);
    let candidates: Vec<&str> =
        parts.next().unwrap_or("").split('\x1f').filter(|c| !c.is_empty()).collect();
    let sentence = parts.next().unwrap_or("");
    let ranked = INDEX.with_borrow(|index| index.rank(sentence, number, &candidates));
    OUT.with_borrow_mut(|out| {
        out.clear();
        for r in &ranked {
            let _ = writeln!(out, "{}\t{}", r.repository, r.score);
        }
    });
    ranked.len()
}

/// Which of the repositories `sentence \t repository \x1f repository ...` the sentence names
/// ([`crate::named_in`]); the answer, at [`rr_out_ptr`], is one per line. Returns how many.
///
/// # Safety
/// As [`take`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rr_named(ptr: *mut u8, len: usize, cap: usize) -> usize {
    // SAFETY: forwarded contract.
    let text = unsafe { take(ptr, len, cap) }.unwrap_or_default();
    let (sentence, list) = text.split_once('\t').unwrap_or((&text, ""));
    let repositories: Vec<&str> = list.split('\x1f').filter(|r| !r.is_empty()).collect();
    let named = crate::named_in(sentence, &repositories);
    OUT.with_borrow_mut(|out| {
        out.clear();
        for repository in &named {
            let _ = writeln!(out, "{repository}");
        }
    });
    named.len()
}

#[unsafe(no_mangle)]
pub extern "C" fn rr_out_ptr() -> *const u8 {
    OUT.with_borrow(|out| out.as_ptr())
}

#[unsafe(no_mangle)]
pub extern "C" fn rr_out_len() -> usize {
    OUT.with_borrow(|out| out.len())
}
