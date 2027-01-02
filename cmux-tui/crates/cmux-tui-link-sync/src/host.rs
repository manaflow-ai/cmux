//! Host callbacks installed by `cmux-tui` for the small handful of binary-level
//! hooks needed by `machine_gate` and `sync_cli`, plus tiny shared helpers.

use std::future::Future;
use std::sync::OnceLock;

/// The note written at the top of a partial copy on a remote machine
/// (mirrors `acpmux::left_on_mac::NOTE`; kept in lockstep by a unit test in `cmux-tui`).
pub const LEFT_ON_MAC_NOTE: &str = ".cmux-sync-left-on-mac.md";

/// Resolver callback for `cmux` platform origin (`cli::platform_origin`).
pub type PlatformOriginFn =
    fn(Option<&str>, &dyn Fn(&str) -> Option<String>) -> Result<String, String>;

/// Callback for `cmux link seed fetch` (lives in `cmux-tui/src/link/seed_cli/fetch.rs`).
pub type SeedFetchFn =
    fn(&std::path::Path, &std::path::Path, &str, bool, bool) -> (serde_json::Value, i32);

/// Runs its argument once an administrator forbids file transfer, with the message for the person
/// (`cmux-tui/src/link/managed.rs`).
pub type WhenTransferForbiddenFn = fn(Box<dyn FnOnce(&'static str) + Send>);

/// Callbacks provided by the enclosing `cmux-tui` library at startup.
#[derive(Clone, Copy)]
pub struct HostHooks {
    pub build_identity: fn() -> &'static str,
    pub build_time: fn() -> u64,
    pub platform_origin: PlatformOriginFn,
    pub app_access_token: fn() -> Result<String, String>,
    pub seed_fetch: SeedFetchFn,
    pub when_transfer_forbidden: WhenTransferForbiddenFn,
}

static HOOKS: OnceLock<HostHooks> = OnceLock::new();

/// Installs the host callbacks. A second call is a no-op (keeps the first value).
pub fn install_host(hooks: HostHooks) {
    let _ = HOOKS.set(hooks);
}

fn hooks() -> Option<&'static HostHooks> {
    HOOKS.get()
}

pub(crate) fn build_identity() -> &'static str {
    hooks().map_or("", |h| (h.build_identity)())
}

pub(crate) fn build_time() -> u64 {
    hooks().map_or(0, |h| (h.build_time)())
}

pub(crate) fn platform_origin(
    flag: Option<&str>,
    env: &dyn Fn(&str) -> Option<String>,
) -> Result<String, String> {
    match hooks() {
        Some(h) => (h.platform_origin)(flag, env),
        None => Err("platform_origin host hook is not installed".into()),
    }
}

pub(crate) fn app_access_token() -> Result<String, String> {
    match hooks() {
        Some(h) => (h.app_access_token)(),
        None => Err("app_access_token host hook is not installed".into()),
    }
}

pub(crate) fn seed_fetch(
    socket: &std::path::Path,
    local: &std::path::Path,
    remote: &str,
    adopt: bool,
    find_root: bool,
) -> (serde_json::Value, i32) {
    match hooks() {
        Some(h) => (h.seed_fetch)(socket, local, remote, adopt, find_root),
        None => (
            serde_json::json!({
                "ok": false,
                "error": "seed_fetch host hook is not installed",
                "error_code": "sync_failed",
            }),
            1,
        ),
    }
}

/// Calls `stop` once an administrator forbids file transfer, for a server that goes on copying after
/// its command was let through (`live serve`, `project serve`).
pub(crate) fn when_transfer_forbidden(stop: impl FnOnce(&'static str) + Send + 'static) {
    match hooks() {
        Some(h) => (h.when_transfer_forbidden)(Box::new(stop)),
        None => eprintln!("cmux link: when_transfer_forbidden host hook is not installed"),
    }
}

/// Whether `error` is a socket timeout: SO_RCVTIMEO and SO_SNDTIMEO end a blocking read or write
/// with EAGAIN (`WouldBlock`; os error 35 on macOS, 11 on Linux), and some platforms answer
/// `TimedOut`.
pub fn socket_timed_out(error: &std::io::Error) -> bool {
    matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut)
}

/// Whether a remote machine with commit time `remote` is older than a client with commit time
/// `local`. A missing or zero remote time counts as older when `local` is known.
pub fn machine_is_older(remote: Option<u64>, local: u64) -> bool {
    local != 0 && remote.is_none_or(|remote| remote == 0 || remote < local)
}

/// Type-erased `tokio::runtime::Runtime::block_on` bridge so cold call sites
/// share a single monomorphized `block_on` entry point.
pub(crate) trait BlockOnErased {
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output;
}

impl BlockOnErased for tokio::runtime::Runtime {
    #[inline]
    fn block_on_erased<F: Future>(&self, future: F) -> F::Output {
        self.block_on(future)
    }
}
