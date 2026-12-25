//! Build-time raw-DEFLATE bundled assets inflated lazily on first access.
//!
//! `build.rs` compresses `inspector/index.html` into `inspector.html.deflate` and all built-in
//! skills, toolpacks, scripts, pricing, and routing tables into one `bundled_assets.deflate` pool
//! using `flate2` (already linked in `optchat-chief`).

use std::io::Read as _;
use std::sync::OnceLock;

use flate2::read::DeflateDecoder;

type Span = (usize, usize);

include!(concat!(env!("OUT_DIR"), "/bundled_assets.rs"));

static INSPECTOR_DEFLATE: &[u8] =
    include_bytes!(concat!(env!("OUT_DIR"), "/inspector.html.deflate"));
static POOL_DEFLATE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/bundled_assets.deflate"));

fn inflate_raw(bytes: &[u8], capacity: usize) -> String {
    let mut out = String::with_capacity(capacity);
    let _ = DeflateDecoder::new(bytes).read_to_string(&mut out);
    out
}

fn slice_span(pool: &'static str, (start, end): (usize, usize)) -> &'static str {
    pool.get(start..end).unwrap_or("")
}

fn pool() -> &'static str {
    static POOL: OnceLock<String> = OnceLock::new();
    POOL.get_or_init(|| inflate_raw(POOL_DEFLATE, POOL_RAW_LEN))
}

/// The Chief Memory Inspector HTML page, inflated lazily on first request.
pub(crate) fn inspector_page() -> &'static str {
    static PAGE: OnceLock<String> = OnceLock::new();
    PAGE.get_or_init(|| inflate_raw(INSPECTOR_DEFLATE, INSPECTOR_RAW_LEN))
}

pub(crate) fn skills() -> [(&'static str, &'static str); 16] {
    let text = pool();
    std::array::from_fn(|i| {
        let (name, span) = SKILL_SPANS[i];
        (name, slice_span(text, span))
    })
}

pub(crate) fn toolpacks() -> [(&'static str, &'static str, &'static str); 5] {
    let text = pool();
    std::array::from_fn(|i| {
        let (name, toml_span, skill_span) = TOOLPACK_SPANS[i];
        (
            name,
            slice_span(text, toml_span),
            slice_span(text, skill_span),
        )
    })
}

pub(crate) fn toolpack_scripts() -> [(&'static str, &'static str, &'static str); 1] {
    let text = pool();
    std::array::from_fn(|i| {
        let (pack, file, span) = SCRIPT_SPANS[i];
        (pack, file, slice_span(text, span))
    })
}

pub(crate) fn prices_json() -> &'static str {
    slice_span(pool(), PRICES_SPAN)
}

pub(crate) fn turn_models_json() -> &'static str {
    slice_span(pool(), TURN_MODELS_SPAN)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_pool_inflates_and_compresses_substantially() {
        assert_eq!(pool().len(), POOL_RAW_LEN);
        assert!(
            POOL_RAW_LEN > 150_000,
            "unexpectedly small raw pool: {POOL_RAW_LEN}"
        );
        assert!(
            POOL_DEFLATE.len() * 2 < POOL_RAW_LEN,
            "expected >2x deflate compression, got {POOL_RAW_LEN} -> {}",
            POOL_DEFLATE.len()
        );
        assert_eq!(inspector_page().len(), INSPECTOR_RAW_LEN);
        assert!(
            inspector_page().contains("Chief Memory Inspector")
                || inspector_page().contains("<html")
        );
    }
}
