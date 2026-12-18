//! The `LANG` a terminal child gets when it would start without one.
//!
//! An app started from Finder or launchd has no `LANG`, so its shells ran in
//! the C locale: zsh showed typed Arabic as byte codes (`<0084>`) and less
//! called UTF-8 text binary. Classic cmux's Ghostty set `LANG` the same way at
//! launch (`ensureLocale` in its src/os/locale.zig).

use std::ffi::{CString, OsStr, c_char, c_void};
use std::sync::OnceLock;

const FALLBACK: &str = "en_US.UTF-8";

/// The `LANG` to give a terminal child whose own `LANG` is `lang`: a UTF-8
/// default when it has none or an empty one, else `None` (it keeps its own).
pub fn lang_when_unset(lang: Option<&OsStr>) -> Option<&'static str> {
    lang.is_none_or(OsStr::is_empty).then(default_lang)
}

/// `<language>_<region>.UTF-8` from the system locale when this Mac has that
/// locale, else `en_US.UTF-8` (an `en_LY` system locale has no `en_LY.UTF-8`).
fn default_lang() -> &'static str {
    static LANG: OnceLock<String> = OnceLock::new();
    LANG.get_or_init(|| {
        system_language_and_region()
            .map(|(language, region)| format!("{language}_{region}.UTF-8"))
            .filter(|lang| locale_is_available(lang))
            .unwrap_or_else(|| FALLBACK.to_owned())
    })
}

fn locale_is_available(name: &str) -> bool {
    let Ok(name) = CString::new(name) else { return false };
    // SAFETY: `name` is a valid C string for the call; a non-null result is
    // a locale this function owns and frees once.
    let locale = unsafe { libc::newlocale(libc::LC_ALL_MASK, name.as_ptr(), std::ptr::null_mut()) };
    if locale.is_null() {
        return false;
    }
    // SAFETY: `locale` came from newlocale above and is not used again.
    unsafe { libc::freelocale(locale) };
    true
}

type CFTypeRef = *const c_void;
const CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    static kCFLocaleLanguageCode: CFTypeRef;
    static kCFLocaleCountryCode: CFTypeRef;
    fn CFLocaleCopyCurrent() -> CFTypeRef;
    fn CFLocaleGetValue(locale: CFTypeRef, key: CFTypeRef) -> CFTypeRef;
    fn CFStringGetCString(string: CFTypeRef, buffer: *mut c_char, size: isize, encoding: u32)
    -> u8;
    fn CFRelease(value: CFTypeRef);
}

fn system_language_and_region() -> Option<(String, String)> {
    // SAFETY: CFLocaleCopyCurrent returns an owned locale (released below);
    // the values CFLocaleGetValue returns are borrowed from it and read
    // before the release.
    unsafe {
        let locale = CFLocaleCopyCurrent();
        if locale.is_null() {
            return None;
        }
        let language = cf_string(CFLocaleGetValue(locale, kCFLocaleLanguageCode));
        let region = cf_string(CFLocaleGetValue(locale, kCFLocaleCountryCode));
        CFRelease(locale);
        Some((language?, region?))
    }
}

/// # Safety
/// `string` is null or a live CFString.
unsafe fn cf_string(string: CFTypeRef) -> Option<String> {
    if string.is_null() {
        return None;
    }
    let mut buffer = [0 as c_char; 64];
    // SAFETY: the buffer and its length match; CoreFoundation writes a
    // NUL-terminated string into it on success.
    let copied = unsafe {
        CFStringGetCString(
            string,
            buffer.as_mut_ptr(),
            buffer.len() as isize,
            CF_STRING_ENCODING_UTF8,
        )
    };
    if copied == 0 {
        return None;
    }
    // SAFETY: a successful copy left a NUL-terminated string in `buffer`.
    let text = unsafe { std::ffi::CStr::from_ptr(buffer.as_ptr()) }.to_str().ok()?;
    (!text.is_empty()).then(|| text.to_owned())
}
