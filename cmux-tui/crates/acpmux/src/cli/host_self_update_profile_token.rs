//! This host's cmux-ci profile token, sent to the build controller.
//!
//! The controller names a tailnet caller by its node: a tagged node outside
//! `CMUX_CI_TAILNET_CLIENT_TAGS` (huge-blue, `tag:huge-blue`, left out on
//! purpose) gets 401 "carries no client tag" unless it sends a person's
//! profile token (cmuxterm-hq `docs/handbook/controller-401-no-client-tag.md`).
//! The rules are cmux-ci's own (hq `build-fleet/fleet_client.py`
//! `profile_token`): `CMUX_CI_PROFILE_TOKEN_FILE` or
//! `~/.config/cmux-ci/profile-token`, a regular file (no symlink) this user
//! owns with mode exactly 0600, holding one `cmuxpt_` token; sent only to a
//! loopback or tailnet (100.64.0.0/10, `*.ts.net`) controller.
use std::net::IpAddr;
use std::path::{Path, PathBuf};

const PREFIX: &str = "cmuxpt_";

/// The token for a request to `url`, when `url` is a loopback or tailnet
/// host and the file passes every rule; else none (the request goes bare).
pub(super) fn for_url(url: &str) -> Option<String> {
    if !tailnet_or_loopback(url) {
        return None;
    }
    read(&path()?)
}

fn path() -> Option<PathBuf> {
    match std::env::var_os("CMUX_CI_PROFILE_TOKEN_FILE").filter(|v| !v.is_empty()) {
        Some(file) => Some(PathBuf::from(file)),
        None => Some(dirs::home_dir()?.join(".config/cmux-ci/profile-token")),
    }
}

/// The token in `file`, under the rules above.
pub(super) fn read(file: &Path) -> Option<String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::symlink_metadata(file).ok()?;
        // SAFETY: getuid has no preconditions and cannot fail.
        let me = unsafe { libc::getuid() };
        if !meta.file_type().is_file() || meta.uid() != me || meta.mode() & 0o7777 != 0o600 {
            return None;
        }
        if meta.len() > 4096 {
            return None;
        }
        let text = std::fs::read_to_string(file).ok()?;
        let token = text.trim();
        let ok = token.len() > PREFIX.len()
            && token.starts_with(PREFIX)
            && token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
        ok.then(|| token.to_owned())
    }
    #[cfg(not(unix))]
    {
        let _ = file;
        None
    }
}

/// Whether `url` is http(s) to a loopback or tailnet host.
pub(super) fn tailnet_or_loopback(url: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(url) else { return false };
    if !matches!(url.scheme(), "http" | "https") {
        return false;
    }
    let Some(host) = url.host_str() else { return false };
    let host = host.trim_start_matches('[').trim_end_matches(']');
    match host.parse::<IpAddr>() {
        Ok(ip) => ip.is_loopback() || cgnat(ip),
        Err(_) => {
            let name = host.trim_end_matches('.').to_ascii_lowercase();
            name == "localhost" || name.ends_with(".ts.net")
        }
    }
}

fn cgnat(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            a == 100 && (64..128).contains(&b)
        }
        IpAddr::V6(_) => false,
    }
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "host_self_update_profile_token_tests.rs"]
mod tests;
