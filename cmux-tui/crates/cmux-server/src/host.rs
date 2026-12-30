//! The machine this process runs on: platform, install mode, the layout
//! from the environment, the clock and the random source. Everything the
//! pure core takes as input is read here, once.

use std::time::{SystemTime, UNIX_EPOCH};

use cmux_server_core::layout::{self, Layout, LayoutEnv, LayoutError};
use cmux_server_core::{InstallMode, Platform};

use crate::error::{Error, Result};
use crate::sys;

/// This build's release target, as in server.md 4.2 step 2 (`<arch>-<os>`).
/// The channel serves one manifest per target, so a host never stages a
/// package built for another OS or architecture.
pub const TARGET: &str = target();

const fn target() -> &'static str {
    if cfg!(all(target_arch = "x86_64", target_os = "linux")) {
        "x86_64-linux"
    } else if cfg!(all(target_arch = "aarch64", target_os = "linux")) {
        "aarch64-linux"
    } else if cfg!(all(target_arch = "aarch64", target_os = "macos")) {
        "aarch64-darwin"
    } else if cfg!(all(target_arch = "x86_64", target_os = "macos")) {
        "x86_64-darwin"
    } else if cfg!(all(target_arch = "x86_64", windows)) {
        "x86_64-windows"
    } else if cfg!(all(target_arch = "aarch64", windows)) {
        "aarch64-windows"
    } else {
        "unsupported"
    }
}

/// The platform this binary was built for.
pub fn platform() -> Platform {
    if cfg!(target_os = "macos") {
        Platform::MacOs
    } else if cfg!(windows) {
        Platform::Windows
    } else {
        Platform::Linux
    }
}

fn var(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|v| !v.is_empty())
}

/// [`LayoutEnv`] from this process's environment.
pub fn layout_env() -> LayoutEnv {
    let home = if cfg!(windows) { var("USERPROFILE") } else { var("HOME") };
    LayoutEnv {
        home,
        xdg_data_home: var("XDG_DATA_HOME"),
        xdg_state_home: var("XDG_STATE_HOME"),
        xdg_config_home: var("XDG_CONFIG_HOME"),
        local_app_data: var("LOCALAPPDATA"),
        app_data: var("APPDATA"),
        program_data: var("ProgramData"),
        program_files: var("ProgramFiles"),
        mac_app_bundle: var("CMUX_SERVER_APP_BUNDLE"),
        uid: cfg!(unix).then(sys::uid),
        // The layout keeps an old install's roots itself (layout::macos_user_dir).
        mac_legacy_install: false,
    }
}

/// The install mode: `--system` on install, else `CMUX_SERVER_MODE` (the
/// units set it), else system when running as root, else user.
pub fn resolve_mode(system_flag: bool) -> InstallMode {
    if system_flag {
        return InstallMode::System;
    }
    match var("CMUX_SERVER_MODE").as_deref() {
        Some("system") => InstallMode::System,
        Some("user") => InstallMode::User,
        _ if sys::is_root() => InstallMode::System,
        _ => InstallMode::User,
    }
}

/// The layout for `mode` on this machine.
pub fn layout_for(mode: InstallMode, env: &LayoutEnv) -> Result<Layout> {
    layout::layout(mode, platform(), env).map_err(|e| match e {
        LayoutError::Missing(name) => Error::usage(format!("{name} is not set")),
        LayoutError::NotAbsolute(name) => Error::usage(format!("{name} is not an absolute path")),
        LayoutError::AppBundleNotApplicable => {
            Error::usage("CMUX_SERVER_APP_BUNDLE applies to macOS user mode only")
        }
    })
}

pub fn mode_str(mode: InstallMode) -> &'static str {
    match mode {
        InstallMode::User => "user",
        InstallMode::System => "system",
    }
}

/// Wall clock in Unix milliseconds.
pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
}

/// `N` bytes from the OS random source.
pub fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0u8; N];
    getrandom::fill(&mut bytes).map_err(|e| Error::internal(format!("random source: {e}")))?;
    Ok(bytes)
}

const HEX_PAIRS: [&str; 256] = [
    "00", "01", "02", "03", "04", "05", "06", "07", "08", "09", "0a", "0b", "0c", "0d", "0e", "0f",
    "10", "11", "12", "13", "14", "15", "16", "17", "18", "19", "1a", "1b", "1c", "1d", "1e", "1f",
    "20", "21", "22", "23", "24", "25", "26", "27", "28", "29", "2a", "2b", "2c", "2d", "2e", "2f",
    "30", "31", "32", "33", "34", "35", "36", "37", "38", "39", "3a", "3b", "3c", "3d", "3e", "3f",
    "40", "41", "42", "43", "44", "45", "46", "47", "48", "49", "4a", "4b", "4c", "4d", "4e", "4f",
    "50", "51", "52", "53", "54", "55", "56", "57", "58", "59", "5a", "5b", "5c", "5d", "5e", "5f",
    "60", "61", "62", "63", "64", "65", "66", "67", "68", "69", "6a", "6b", "6c", "6d", "6e", "6f",
    "70", "71", "72", "73", "74", "75", "76", "77", "78", "79", "7a", "7b", "7c", "7d", "7e", "7f",
    "80", "81", "82", "83", "84", "85", "86", "87", "88", "89", "8a", "8b", "8c", "8d", "8e", "8f",
    "90", "91", "92", "93", "94", "95", "96", "97", "98", "99", "9a", "9b", "9c", "9d", "9e", "9f",
    "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "aa", "ab", "ac", "ad", "ae", "af",
    "b0", "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9", "ba", "bb", "bc", "bd", "be", "bf",
    "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9", "ca", "cb", "cc", "cd", "ce", "cf",
    "d0", "d1", "d2", "d3", "d4", "d5", "d6", "d7", "d8", "d9", "da", "db", "dc", "dd", "de", "df",
    "e0", "e1", "e2", "e3", "e4", "e5", "e6", "e7", "e8", "e9", "ea", "eb", "ec", "ed", "ee", "ef",
    "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "fa", "fb", "fc", "fd", "fe", "ff",
];

pub(crate) const UNHEX_LUT: [u8; 256] = [
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
];

/// Lowercase hex.
pub fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &b in bytes {
        out.push_str(HEX_PAIRS.get(usize::from(b)).copied().unwrap_or("00"));
    }
    out
}

/// Parses 64 hex characters into 32 bytes.
pub fn unhex32(s: &str) -> Option<[u8; 32]> {
    let bytes = s.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    let (pairs, _) = bytes.as_chunks::<2>();
    for (slot, &[hi_b, lo_b]) in out.iter_mut().zip(pairs) {
        let hi = *UNHEX_LUT.get(usize::from(hi_b))?;
        let lo = *UNHEX_LUT.get(usize::from(lo_b))?;
        if (hi | lo) & 0xF0 != 0 {
            return None;
        }
        *slot = (hi << 4) | lo;
    }
    Some(out)
}

/// The installing user's name (`$USER` is not trusted for this).
pub fn current_user() -> Result<String> {
    sys::user_name(sys::uid()).map_err(|e| Error::internal(format!("user name: {e}")))
}

#[cfg(test)]
mod hex_tests {
    use super::*;

    #[test]
    fn hex_and_unhex32_roundtrip_and_reject_invalid() {
        let mut bytes = [0u8; 32];
        for (i, slot) in bytes.iter_mut().enumerate() {
            *slot = (i as u8).wrapping_mul(8).wrapping_add(i as u8);
        }
        let encoded = hex(&bytes);
        let expected: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(encoded, expected);
        assert_eq!(unhex32(&encoded), Some(bytes));
        assert_eq!(unhex32(&encoded.to_ascii_uppercase()), Some(bytes));
        assert_eq!(unhex32(&encoded[..62]), None);
        assert_eq!(unhex32(&format!("+a{}", &encoded[2..])), None);
        assert_eq!(unhex32(&format!("zz{}", &encoded[2..])), None);
    }
}
