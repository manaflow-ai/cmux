//! What this machine is, in the words a person uses for it: its name (the Mac's ComputerName,
//! else the host name), its operating system with version, its CPU architecture and model, and
//! whether it is a cmux Cloud machine. A move writes it on both ends of the chat's log
//! (`transfer_out`'s and `transferred_in`'s `device`), so the agent that arrives knows the device
//! it came from (`hub/arrival_note.rs`) and every client can say "Handed off to Cloud".
//!
//! Leo, 2026-12-01, on another product's Move to Cloud, where the agent answered "where are we"
//! with the Cloud machine and the Mac it left by name: "thsi is the handoff state we need".
//!
//! Each fact is read once per process (a file read, or one short `sw_vers` / `sysctl` /
//! `scutil` call on a Mac) and kept: none changes while the daemon runs.

use std::sync::OnceLock;

use serde::{Deserialize, Serialize};

/// This machine as a move names it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    /// The Mac's ComputerName ("Leo's MacBook Pro"), else the host name.
    pub name: String,
    /// `cloud` on a cmux Cloud machine (`cloud_host::is_cloud_vm`), else `device`.
    pub place: String,
    /// "macOS 26.1", "Ubuntu 24.04.4 LTS"; absent when unreadable.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<String>,
    /// `x86_64`, `aarch64`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub arch: String,
    /// The tools of `agent_card`'s list found on its `PATH`: what the arriving side compares
    /// with its own to say what did not come along.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tools: Vec<String>,
}

/// The `place` of a cmux Cloud machine.
pub const CLOUD: &str = "cloud";
/// The `place` of anything else (the person's Mac, a linked Linux box).
pub const DEVICE: &str = "device";

impl Device {
    /// This machine, read now (the cached facts plus `PATH`'s tools).
    pub fn here() -> Self {
        let cloud = crate::cloud_host::is_cloud_vm();
        Device {
            name: name().to_owned(),
            place: if cloud { CLOUD } else { DEVICE }.to_owned(),
            os: os().map(str::to_owned),
            arch: arch().to_owned(),
            tools: crate::agent_card::tools_on_path(std::env::var_os("PATH").as_deref()),
        }
    }

    pub fn is_cloud(&self) -> bool {
        self.place == CLOUD
    }

    /// How the transcript and the agent name it: "Cloud" for a cmux Cloud machine, else its name.
    pub fn label(&self) -> String {
        if self.is_cloud() {
            "Cloud".to_owned()
        } else if self.name.trim().is_empty() {
            "a device".to_owned()
        } else {
            self.name.clone()
        }
    }

    /// The `device` a log record carries, or `None` for a value that is not one.
    pub fn of(value: &serde_json::Value) -> Option<Self> {
        serde_json::from_value(value.clone()).ok().filter(|d: &Device| !d.place.is_empty())
    }
}

/// This machine's name: the Mac's ComputerName, else the host name.
pub fn name() -> &'static str {
    static NAME: OnceLock<String> = OnceLock::new();
    NAME.get_or_init(read_name)
}

/// The operating system and version, read once.
pub fn os() -> Option<&'static str> {
    static OS: OnceLock<Option<String>> = OnceLock::new();
    OS.get_or_init(read_os).as_deref()
}

/// The CPU architecture this build runs on.
pub fn arch() -> &'static str {
    std::env::consts::ARCH
}

/// The CPU's model ("AMD EPYC 7B13", "Apple M4 Pro"), read once.
pub fn cpu_model() -> Option<&'static str> {
    static CPU: OnceLock<Option<String>> = OnceLock::new();
    CPU.get_or_init(read_cpu_model).as_deref()
}

fn read_name() -> String {
    #[cfg(target_os = "macos")]
    if let Some(name) = command_line("/usr/sbin/scutil", &["--get", "ComputerName"]) {
        return name;
    }
    host_name().unwrap_or_else(|| "this machine".to_owned())
}

#[cfg(unix)]
fn host_name() -> Option<String> {
    let mut buffer = [0_u8; 256];
    // SAFETY: gethostname writes at most `buffer.len()` bytes into the live buffer.
    let ok = unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len()) } == 0;
    let end = buffer.iter().position(|b| *b == 0).unwrap_or(buffer.len());
    let name = buffer.get(..end).map(String::from_utf8_lossy).unwrap_or_default();
    (ok && !name.trim().is_empty()).then(|| name.trim().to_owned())
}

#[cfg(not(unix))]
fn host_name() -> Option<String> {
    std::env::var("COMPUTERNAME").ok().filter(|n| !n.trim().is_empty())
}

/// The first line a short command prints, trimmed; `None` when it fails or prints nothing.
#[cfg(target_os = "macos")]
fn command_line(program: &str, args: &[&str]) -> Option<String> {
    cmux_process::Command::new(program)
        .args(args)
        .stdin(cmux_process::Stdio::null())
        .output()
        .ok()
        .filter(|out| out.status.success())
        .map(|out| {
            String::from_utf8_lossy(&out.stdout).lines().next().unwrap_or("").trim().to_owned()
        })
        .filter(|line| !line.is_empty())
}

fn read_os() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        command_line("/usr/bin/sw_vers", &["-productVersion"]).map(|v| format!("macOS {v}"))
    }
    #[cfg(target_os = "linux")]
    {
        std::fs::read_to_string("/etc/os-release").ok().and_then(|text| os_release_name(&text))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        Some(std::env::consts::OS.to_owned())
    }
}

/// `PRETTY_NAME` of an os-release file, else `NAME VERSION_ID`.
pub fn os_release_name(text: &str) -> Option<String> {
    let field = |key: &str| {
        text.lines().find_map(|line| {
            let value = line.strip_prefix(key)?.strip_prefix('=')?;
            let value = value.trim().trim_matches('"').trim_matches('\'').trim();
            (!value.is_empty()).then(|| value.to_owned())
        })
    };
    field("PRETTY_NAME").or_else(|| match (field("NAME"), field("VERSION_ID")) {
        (Some(name), Some(version)) => Some(format!("{name} {version}")),
        (name, _) => name,
    })
}

fn read_cpu_model() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        command_line("/usr/sbin/sysctl", &["-n", "machdep.cpu.brand_string"])
    }
    #[cfg(target_os = "linux")]
    {
        std::fs::read_to_string("/proc/cpuinfo").ok().and_then(|text| cpuinfo_model(&text))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

/// The first `model name` of `/proc/cpuinfo` (x86), else its `Model` or `CPU part`-less arm
/// line; the vendor's trademark marks and the trailing core count are dropped.
pub fn cpuinfo_model(text: &str) -> Option<String> {
    let value = text.lines().find_map(|line| {
        let (key, value) = line.split_once(':')?;
        matches!(key.trim(), "model name" | "Model").then(|| value.trim().to_owned())
    })?;
    let cleaned = value.replace("(R)", "").replace("(TM)", "").replace("(tm)", "");
    let cleaned = match cleaned.split_once(" CPU @") {
        Some((model, _clock)) => model.to_owned(),
        None => cleaned,
    };
    let words: Vec<&str> = cleaned.split_whitespace().collect();
    let words = match words.as_slice() {
        [rest @ .., n, core] if n.contains('-') && core.eq_ignore_ascii_case("Processor") => rest,
        [rest @ .., core] if core.eq_ignore_ascii_case("Processor") => rest,
        all => all,
    };
    let model = words.join(" ");
    (!model.is_empty()).then_some(model)
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "device_facts_tests.rs"]
mod tests;
