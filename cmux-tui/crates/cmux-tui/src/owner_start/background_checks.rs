//! The owner's network checks at start (plans/cmux-next/tui-tester-rollout.md #8, #10):
//! the signed invite-wave flags (`feature_flags`) and the daily registry
//! check for npm and PyPI installs (`update_notice`). One thread, off the
//! start path; each logs one outcome line (`feature-flags: …`,
//! `update-check: …`) to the client log. A failed fetch keeps the cache.

use crate::{feature_flags, update_notice};
use cmux_scope::ThreadBuilderExt as _;

const LOG_AREA: &str = "background-checks";

/// Starts the checks on a thread of their own.
pub(super) fn spawn() {
    let _ = std::thread::Builder::new().name("background-checks".into()).spawn_erased(|| {
        let line = flags();
        crate::client_log::info(LOG_AREA, &format!("feature-flags: {line}"));
        let line = update_check();
        crate::client_log::info(LOG_AREA, &format!("update-check: {line}"));
    });
}

fn flags() -> String {
    let Some(root) = feature_flags::state_root() else { return "off (no state root)".into() };
    #[cfg(debug_assertions)]
    let url = std::env::var(feature_flags::TEST_URL_ENV)
        .ok()
        .filter(|url| !url.is_empty())
        .unwrap_or_else(|| feature_flags::FLAGS_URL.to_string());
    #[cfg(not(debug_assertions))]
    let url = feature_flags::FLAGS_URL.to_string();
    let key = feature_flags::public_key();
    let envelope_url = feature_flags::envelope_url(&url);
    match get_optional(&envelope_url) {
        Ok(Some(envelope)) => {
            return match feature_flags::store_envelope(&root, &envelope, &key) {
                Ok(()) => "updated (envelope)".into(),
                Err(why) => format!("rejected ({why})"),
            };
        }
        Err(error) => return format!("kept cache ({error})"),
        Ok(None) => {}
    }
    let fetched = get(&url).and_then(|data| get(&format!("{url}.sig")).map(|sig| (data, sig)));
    match fetched {
        Ok((data, signature)) => match feature_flags::store(&root, &data, &signature, &key) {
            Ok(()) => "updated".into(),
            Err(why) => format!("rejected ({why})"),
        },
        Err(error) => format!("kept cache ({error})"),
    }
}

fn update_check() -> String {
    let channel = update_notice::channel();
    if let update_notice::Check::Off(why) = update_notice::decision(channel) {
        return format!("off ({why})");
    }
    let Some(root) = feature_flags::state_root() else { return "off (no state root)".into() };
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or_default();
    if !update_notice::due(update_notice::read_cache(&root).as_ref(), channel, now_ms) {
        return "not due".into();
    }
    let Some(url) = update_notice::registry_url(channel) else {
        return "off (no registry for this install)".into();
    };
    let latest = match get_registry(&url) {
        Ok(body) => match update_notice::parse_latest(&body) {
            Some(latest) => latest,
            None => return "failed (no version in the registry answer)".into(),
        },
        Err(error) => return format!("failed ({error})"),
    };
    // npm's next tag (tester rollout #8): a missing tag is no next, not a failure.
    let next = update_notice::next_url(channel, &url)
        .and_then(|next_url| get_registry(&next_url).ok())
        .and_then(|body| update_notice::parse_latest(&body));
    let summary = match &next {
        Some(next) => format!("latest={latest} next={next}"),
        None => format!("latest={latest}"),
    };
    let cached = update_notice::Cached {
        checked_at_ms: now_ms,
        latest,
        next,
        channel: channel.as_str().to_string(),
    };
    match update_notice::write_cache(&root, &cached) {
        Ok(()) => summary,
        Err(error) => format!("failed ({error})"),
    }
}

/// Maximum bytes accepted for signed feature-flags fetches.
const MAX_FLAGS_BODY_BYTES: usize = 256 * 1024;
/// Maximum bytes accepted for PyPI/npm update-notice registry metadata JSON.
const MAX_REGISTRY_BODY_BYTES: usize = 4 * 1024 * 1024;

/// One bounded GET with a 10 second timeout; returns `Ok(None)` on 404/410
/// and `Err` on transport/5xx errors so callers never treat an outage as absence.
#[cfg(unix)]
fn get_bounded(
    url: &str,
    max_bytes: usize,
    follow_redirects: bool,
) -> Result<Option<Vec<u8>>, String> {
    // reqwest's rustls-no-provider build needs the workspace's ring provider.
    let _ = rustls::crypto::ring::default_provider().install_default();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| format!("runtime: {error}"))?;
    let mut builder = cmux_egress::client_builder("cmux_tui::owner_start::background_checks")
        .timeout(std::time::Duration::from_secs(10))
        .user_agent(concat!("cmux-tui/", env!("CARGO_PKG_VERSION")));
    if !follow_redirects {
        builder = builder.redirect(reqwest::redirect::Policy::none());
    }
    let client = builder.build().map_err(|error| format!("http client: {error}"))?;
    crate::block_on::run(&runtime, async {
        let mut response = client.get(url).send().await.map_err(|error| error.to_string())?;
        let status = response.status();
        if status == reqwest::StatusCode::NOT_FOUND || status == reqwest::StatusCode::GONE {
            return Ok(None);
        }
        if !status.is_success() {
            return Err(format!("HTTP {status}"));
        }
        if response.content_length().is_some_and(|len| len > max_bytes as u64) {
            return Err(format!("response larger than {max_bytes} bytes"));
        }
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|error| error.to_string())? {
            if body.len().saturating_add(chunk.len()) > max_bytes {
                return Err(format!("response larger than {max_bytes} bytes"));
            }
            body.extend_from_slice(&chunk);
        }
        Ok(Some(body))
    })
}

/// One small GET with a 10 second timeout, no redirects, and 256 KiB cap (for signed flags).
#[cfg(unix)]
fn get_optional(url: &str) -> Result<Option<Vec<u8>>, String> {
    get_bounded(url, MAX_FLAGS_BODY_BYTES, false)
}

/// One small GET with a 10 second timeout and 256 KiB cap (for signed flags).
#[cfg(unix)]
fn get(url: &str) -> Result<Vec<u8>, String> {
    get_optional(url)?.ok_or_else(|| "HTTP 404 Not Found".into())
}

/// Registry metadata GET for PyPI/npm update checks (up to 4 MiB, follows redirects).
#[cfg(unix)]
fn get_registry(url: &str) -> Result<Vec<u8>, String> {
    get_bounded(url, MAX_REGISTRY_BODY_BYTES, true)?.ok_or_else(|| "HTTP 404 Not Found".into())
}

#[cfg(not(unix))]
fn get_optional(_url: &str) -> Result<Option<Vec<u8>>, String> {
    Err("unsupported platform".into())
}

#[cfg(not(unix))]
fn get(_url: &str) -> Result<Vec<u8>, String> {
    Err("unsupported platform".into())
}

#[cfg(not(unix))]
fn get_registry(_url: &str) -> Result<Vec<u8>, String> {
    Err("unsupported platform".into())
}
