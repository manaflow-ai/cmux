//! The guest agent's wire protocol: one request and one response per vsock connection, each a
//! 4-byte big-endian length followed by that many bytes of JSON.
//!
//! The host reaches the agent through Firecracker's vsock bridge: it connects to the VM's
//! `v.sock` Unix socket, writes `CONNECT <GUEST_AGENT_PORT>\n`, reads `OK <n>\n`, then frames.

use std::io::{self, Read, Write};

use serde::{Deserialize, Serialize};

/// The vsock port `cmux-vmd-guest` listens on.
pub const GUEST_AGENT_PORT: u32 = 52;

/// Largest frame either side accepts (files and exec output ride in frames).
pub const MAX_FRAME: usize = 256 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum GuestRequest {
    Ping,
    Exec {
        program: String,
        #[serde(default)]
        args: Vec<String>,
        #[serde(default)]
        env: Vec<(String, String)>,
        #[serde(default)]
        cwd: Option<String>,
        /// base64
        #[serde(default)]
        stdin: String,
        /// Kill the process after this many milliseconds; 0 = no limit.
        #[serde(default)]
        timeout_ms: u64,
    },
    ReadFile {
        path: String,
    },
    WriteFile {
        path: String,
        /// base64
        data: String,
        #[serde(default)]
        mode: Option<u32>,
    },
    /// Step the guest's realtime clock to the host's. The host sends it right after a snapshot
    /// restore or a resume: kvmclock stops while the VM is paused or saved, so the guest wakes
    /// with its wall clock in the past, and cmux-host's clock-set wake (`TFD_TIMER_CANCEL_ON_SET`)
    /// is what makes it re-read its identity and bind.
    SetClock {
        /// Host `CLOCK_REALTIME` in nanoseconds since the Unix epoch, read just before sending.
        unix_ns: u64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "result", rename_all = "snake_case")]
pub enum GuestResponse {
    Pong {
        /// Guest uptime in milliseconds, from /proc/uptime.
        uptime_ms: u64,
        /// Memory and root disk now; absent from an agent older than the field.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        health: Option<GuestHealth>,
    },
    Exec {
        exit_code: i32,
        /// base64
        stdout: String,
        /// base64
        stderr: String,
        /// The signal that ended the process, when one did (then `exit_code` is -1).
        #[serde(default, skip_serializing_if = "Option::is_none")]
        signal: Option<i32>,
        /// The guest kernel's OOM killer fired while the command ran (`oom_kill` in
        /// /proc/vmstat moved).
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        oom_killed: bool,
        /// The root disk was full (under 16 MiB or 0.5% free) when the command ended.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        disk_full: bool,
    },
    File {
        /// base64
        data: String,
    },
    Ok,
    /// The answer to [`GuestRequest::SetClock`]: how far the guest's clock moved (host time
    /// minus the guest's old time, in nanoseconds; positive means the guest was behind).
    Clock {
        stepped_ns: i64,
    },
    Error {
        message: String,
    },
}

/// A guest's memory and root disk, as its agent read them for one ping.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestHealth {
    /// `MemTotal` and `MemAvailable` from /proc/meminfo.
    pub mem_total_kib: u64,
    pub mem_available_kib: u64,
    /// statvfs of `/`: size and space free to unprivileged writers.
    pub root_total_kib: u64,
    pub root_free_kib: u64,
    /// `oom_kill` from /proc/vmstat: OOM kills since boot.
    #[serde(default)]
    pub oom_kills: u64,
}

/// How far a [`GuestRequest::SetClock`] to `host_ns` moves a guest clock that reads `guest_ns`
/// (both nanoseconds since the Unix epoch), clamped to `i64`.
pub fn clock_step_ns(guest_ns: u64, host_ns: u64) -> i64 {
    let step = i128::from(host_ns) - i128::from(guest_ns);
    i64::try_from(step).unwrap_or(if step < 0 { i64::MIN } else { i64::MAX })
}

pub fn write_frame<W: Write, T: Serialize>(w: &mut W, value: &T) -> io::Result<()> {
    let body = serde_json::to_vec(value).map_err(io::Error::other)?;
    if body.len() > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "frame too large"));
    }
    let len = u32::try_from(body.len()).map_err(io::Error::other)?;
    w.write_all(&len.to_be_bytes())?;
    w.write_all(&body)?;
    w.flush()
}

pub fn read_frame<R: Read, T: for<'de> Deserialize<'de>>(r: &mut R) -> io::Result<T> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)?;
    let len = u32::from_be_bytes(len) as usize;
    if len > MAX_FRAME {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "frame too large"));
    }
    let mut body = vec![0u8; len];
    r.read_exact(&mut body)?;
    serde_json::from_slice(&body).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_round_trip() {
        let req = GuestRequest::Exec {
            program: "echo".into(),
            args: vec!["hi".into()],
            env: vec![("A".into(), "b".into())],
            cwd: None,
            stdin: String::new(),
            timeout_ms: 0,
        };
        let mut buf = Vec::new();
        write_frame(&mut buf, &req).unwrap();
        let back: GuestRequest = read_frame(&mut buf.as_slice()).unwrap();
        assert_eq!(back, req);
    }

    #[test]
    fn set_clock_round_trips_with_its_wire_names() {
        let req = GuestRequest::SetClock { unix_ns: 1_795_000_000_123_456_789 };
        let text = serde_json::to_string(&req).unwrap();
        assert_eq!(text, r#"{"op":"set_clock","unix_ns":1795000000123456789}"#);
        let mut buf = Vec::new();
        write_frame(&mut buf, &req).unwrap();
        assert_eq!(read_frame::<_, GuestRequest>(&mut buf.as_slice()).unwrap(), req);
        let reply = GuestResponse::Clock { stepped_ns: -5 };
        let text = serde_json::to_string(&reply).unwrap();
        assert_eq!(text, r#"{"result":"clock","stepped_ns":-5}"#);
        assert_eq!(serde_json::from_str::<GuestResponse>(&text).unwrap(), reply);
    }

    #[test]
    fn clock_step_is_host_minus_guest_and_clamps() {
        // A guest restored from a snapshot taken an hour ago is an hour behind.
        let hour = 3_600_000_000_000u64;
        assert_eq!(clock_step_ns(10 * hour, 11 * hour), 3_600_000_000_000);
        assert_eq!(clock_step_ns(11 * hour, 10 * hour), -3_600_000_000_000);
        assert_eq!(clock_step_ns(0, u64::MAX), i64::MAX);
        assert_eq!(clock_step_ns(u64::MAX, 0), i64::MIN);
    }

    /// An agent older than the health fields still parses, and a new reply with none of them
    /// set says no more than the old one did.
    #[test]
    fn health_fields_are_optional_on_the_wire() {
        let old: GuestResponse =
            serde_json::from_str(r#"{"result":"pong","uptime_ms":5}"#).unwrap();
        assert_eq!(old, GuestResponse::Pong { uptime_ms: 5, health: None });
        let old: GuestResponse =
            serde_json::from_str(r#"{"result":"exec","exit_code":0,"stdout":"","stderr":""}"#)
                .unwrap();
        let new = GuestResponse::Exec {
            exit_code: 0,
            stdout: String::new(),
            stderr: String::new(),
            signal: None,
            oom_killed: false,
            disk_full: false,
        };
        assert_eq!(old, new);
        assert_eq!(
            serde_json::to_string(&new).unwrap(),
            r#"{"result":"exec","exit_code":0,"stdout":"","stderr":""}"#
        );
    }

    #[test]
    fn oversize_length_is_refused() {
        let mut buf = (u32::MAX).to_be_bytes().to_vec();
        buf.extend_from_slice(b"{}");
        let err = read_frame::<_, GuestResponse>(&mut buf.as_slice()).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }
}
