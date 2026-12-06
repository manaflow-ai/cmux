//! Process-wide build identity store installed once by the thin `cmux-tui` binary
//! (or by `cmux-tui-lib` in `test`/`hotpatch`/`windows-thin-exe` builds).

use std::sync::OnceLock;

/// Commit & distribution stamps captured by the thin `cmux-tui` binary crate
/// and installed once before `cmux_tui::main()`.
#[derive(Clone, Copy, Debug)]
pub struct BuildMeta {
    pub build_commit: Option<&'static str>,
    pub ghostty_commit: Option<&'static str>,
    pub distribution_stamp: Option<&'static str>,
    pub npm_bootstrap_version: Option<&'static str>,
}

static INSTALLED: OnceLock<(&'static str, u64)> = OnceLock::new();
static INSTALLED_META: OnceLock<BuildMeta> = OnceLock::new();
static FALLBACK: OnceLock<fn() -> (&'static str, u64)> = OnceLock::new();

/// Sets this build's identity and commit time. The binary calls it first; a
/// second call keeps the first value.
pub fn install(identity: &'static str, time: u64) {
    let _ = INSTALLED.set((identity, time));
}

/// Registers a fallback provider used when [`install`] has not been called yet
/// (for `cmux-tui-lib` test/hotpatch/windows-thin-exe builds).
pub fn register_fallback(provider: fn() -> (&'static str, u64)) {
    let _ = FALLBACK.set(provider);
}

/// Installs the binary's commit and distribution stamps for runtime lookup.
pub fn install_meta(meta: BuildMeta) {
    let _ = INSTALLED_META.set(meta);
}

/// Returns the installed identity, or initializes it using `fallback`.
pub fn get_or_init(fallback: fn() -> (&'static str, u64)) -> (&'static str, u64) {
    *INSTALLED.get_or_init(fallback)
}

/// Returns the installed metadata, or initializes it using `fallback`.
pub fn get_or_init_meta(fallback: fn() -> BuildMeta) -> BuildMeta {
    *INSTALLED_META.get_or_init(fallback)
}

fn current() -> (&'static str, u64) {
    if let Some(pair) = INSTALLED.get() {
        return *pair;
    }
    if let Some(provider) = FALLBACK.get() {
        return *INSTALLED.get_or_init(*provider);
    }
    ("uninstalled-build-identity", 0)
}

/// This build's identity.
pub fn identity() -> &'static str {
    current().0
}

/// The installed binary's distribution stamp, if any.
pub fn distribution_stamp() -> Option<&'static str> {
    INSTALLED_META.get().and_then(|meta| meta.distribution_stamp)
}

/// Unix seconds of the commit this binary was built from; 0 when unknown.
pub fn time() -> u64 {
    current().1
}
