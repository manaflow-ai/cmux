//! An agent's dot signature: re-exported from [`cmux_wallpaper_signature`] so
//! callers that only need dot glyphs (such as `acpmux`) can depend on it
//! without compiling `naga` or translating first-party WGSL shaders.

pub use cmux_wallpaper_signature::*;

#[cfg(test)]
#[path = "signature_tests.rs"]
mod tests;
