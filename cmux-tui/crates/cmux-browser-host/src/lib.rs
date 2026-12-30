//! cmux browser host: the engine-neutral side of agent browser use.
//!
//! Design: `plans/cmux-next/browser-host.md`. The host runs REPL sessions,
//! enforces policy and secrets below the agent's JS VM, and talks to engines
//! through drivers that all speak the driver protocol of PR #15570
//! (`docs/browser-repl/driver-protocol.md`):
//!
//! - [`cdp::CdpDriver`]: Chromium over CDP, for headless Chromium on a pipe
//!   and (later) for in-app CEF tabs relayed over the provider connection.
//! - WebKit tabs are driven by the Swift driver in the app; the host reaches
//!   it through [`provider`] frames.

pub mod automation_input;
pub mod cdp;
#[cfg(unix)]
pub mod cli;
pub mod cookie_backups;
pub mod driver;
mod egress_devtools;
mod egress_holders;
// The listener sources are macOS-only; Linux reads /proc (egress_services).
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod egress_listeners;
pub mod egress_proxy;
pub mod egress_scope;
pub mod egress_services;
pub mod engines;
pub mod fs_sandbox;
pub mod gate;
#[cfg(unix)]
pub mod headless_activity;
#[cfg(unix)]
pub mod headless_configure;
#[cfg(unix)]
pub mod headless_linger;
#[cfg(unix)]
mod headless_policy;
#[cfg(unix)]
mod headless_relaunch;
#[cfg(unix)]
pub mod headless_routes;
#[cfg(unix)]
pub mod headless_source;
#[cfg(unix)]
pub mod history_link;
pub mod host;
pub mod idle_exit;
pub mod lease;
pub mod locality;
pub mod observe;
pub mod policy;
pub mod policy_proxy;
pub mod private_data_log;
pub mod protocol;
pub mod provider;
#[cfg(unix)]
pub mod provider_downloads;
// Drives the app's provider link, which is unix-only.
#[cfg(unix)]
pub mod provider_engine;
#[cfg(unix)]
pub mod provider_link;
#[cfg(unix)]
pub mod provider_source;
pub mod secrets;
#[cfg(unix)]
pub mod server;
pub mod tab_source;
pub mod vm;

#[inline]
fn hex_digit_lower(nibble: u8) -> u8 {
    if nibble < 10 { b'0' + nibble } else { b'a' + (nibble - 10) }
}

/// Appends `bytes` as lowercase ASCII hex to `out` without intermediate allocations.
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len().saturating_mul(2));
    let mut stack = [0u8; 128];
    for chunk in bytes.chunks(64) {
        for (pair, &byte) in stack.chunks_exact_mut(2).zip(chunk) {
            if let [hi, lo] = pair {
                *hi = hex_digit_lower(byte >> 4);
                *lo = hex_digit_lower(byte & 0x0f);
            }
        }
        if let Some(hex_bytes) = stack.get(..chunk.len() * 2)
            && let Ok(text) = std::str::from_utf8(hex_bytes)
        {
            out.push_str(text);
        }
    }
}

/// Encodes `bytes` as lowercase ASCII hex in a single allocation.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex_lower(&mut out, bytes);
    out
}

#[cfg(test)]
mod wave157_perf_parity_tests {
    use super::*;

    #[test]
    fn hex_lower_matches_format_across_chunk_boundaries() {
        let all: Vec<u8> = (0u8..=255).collect();
        for len in [0usize, 1, 16, 32, 63, 64, 65, 127, 128, 129, 256] {
            let slice = all.get(..len).unwrap();
            let expected: String = slice.iter().map(|b| format!("{b:02x}")).collect();
            assert_eq!(hex_lower(slice), expected);
            let mut buf = String::from("pre:");
            push_hex_lower(&mut buf, slice);
            assert_eq!(buf, format!("pre:{expected}"));
        }
    }

    #[test]
    fn browser_page_and_egress_case_insensitive_edges() {
        assert!(policy::is_browser_page_within("CHROME://settings", 0));
        assert!(policy::is_browser_page_within("  ch\trome://settings", 0));
        assert!(policy::is_browser_page_within("CMUX-PAGE://CMUX.internal/x", 0));
        assert!(!policy::is_browser_page_within("CMUX-PAGE://third.party/x", 0));
        assert!(!policy::is_browser_page_within("ABOUT:BLANK?x=1", 0));
        assert!(!policy::is_browser_page_within("about:SRCDOC#a", 0));
        assert!(policy::is_browser_page_within("about:preferences", 0));
        assert!(policy::is_browser_page_within("BLOB:FILESYSTEM:CHROME://x", 0));
        assert!(!policy::is_browser_page_within("https://example.com/app", 0));

        assert!(policy::egress::is_metadata_name("METADATA.GOOGLE.INTERNAL."));
        assert!(!policy::egress::is_metadata_name("example.com"));
        let meta_url = url::Url::parse("https://Metadata.Google.Internal./x").unwrap();
        assert_eq!(policy::egress::host_range(&meta_url), Some(policy::egress::Range::LinkLocal));
        let local_url = url::Url::parse("http://Sub.LOCALHOST.:8080/").unwrap();
        assert_eq!(policy::egress::host_range(&local_url), Some(policy::egress::Range::Private));
    }

    #[test]
    fn secrets_encoding_and_header_guards_handle_edges() {
        assert_eq!(secrets::uri_component("a+b/c café-_.!~*'()"), "a%2Bb%2Fc%20caf%C3%A9-_.!~*'()");
        assert_eq!(secrets::html_escaped("plain text 123"), "plain text 123");
        assert_eq!(secrets::html_escaped("<a & \"b\">"), "&lt;a &amp; &quot;b&quot;&gt;");

        assert!(gate::fetch::forbidden_header("HOST"));
        assert!(gate::fetch::forbidden_header("Content-Length"));
        assert!(gate::fetch::forbidden_header("Sec-Fetch-Mode"));
        assert!(gate::fetch::forbidden_header("PROXY-Authorization"));
        assert!(!gate::fetch::forbidden_header("Authorization"));
        assert!(!gate::fetch::forbidden_header("X-Custom"));
    }
}

#[cfg(test)]
mod wave177_parity_tests;
