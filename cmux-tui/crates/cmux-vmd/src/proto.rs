//! The guest agent's wire protocol: one request and one response per vsock connection, each a
//! 4-byte big-endian length followed by that many bytes of JSON.
//!
//! The host reaches the agent through Firecracker's vsock bridge: it connects to the VM's
//! `v.sock` Unix socket, writes `CONNECT <GUEST_AGENT_PORT>\n`, reads `OK <n>\n`, then frames.
//!
//! Raw bodies: a frame may be followed by that many bytes of raw data, named by the frame itself
//! ([`GuestRequest::body_len`], [`GuestResponse::body_len`]), so file contents and exec output
//! cross the socket once, not as base64 inside JSON. A host asks for raw replies with `raw` and
//! `raw_output`, which a guest from before them ignores (serde skips unknown fields) and answers
//! in base64 as it always did; a raw write is its own op, [`GuestRequest::WriteFileRaw`], which
//! such a guest refuses as an unknown variant, so the host falls back to [`GuestRequest::WriteFile`].

use std::io::{self, Read, Write};

use serde::{Deserialize, Serialize};

/// The vsock port `cmux-vmd-guest` listens on.
pub const GUEST_AGENT_PORT: u32 = 52;

/// Largest frame either side accepts (files and exec output ride in frames).
pub const MAX_FRAME: usize = 256 * 1024 * 1024;

/// Largest reply the host reads to a request that carries no data back (ping, clock, write).
pub const MAX_CONTROL_REPLY: usize = 64 * 1024;

/// Largest reply the host reads to an exec or a file read: the guest is not trusted, so a
/// reply is bounded well below [`MAX_FRAME`] and its buffer grows only as bytes arrive.
pub const MAX_DATA_REPLY: usize = 64 * 1024 * 1024;

/// A reply frame up to this size is joined with its length prefix into one write.
const SMALL_FRAME: usize = 64 * 1024;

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
        /// Answer with [`GuestResponse::ExecRaw`] and the output as a raw body.
        #[serde(default, skip_serializing_if = "is_false")]
        raw_output: bool,
    },
    ReadFile {
        path: String,
        /// Answer with [`GuestResponse::FileRaw`] and the contents as a raw body.
        #[serde(default, skip_serializing_if = "is_false")]
        raw: bool,
    },
    WriteFile {
        path: String,
        /// base64
        data: String,
        #[serde(default)]
        mode: Option<u32>,
    },
    /// [`GuestRequest::WriteFile`] with the contents as a raw body of `len` bytes after the frame.
    WriteFileRaw {
        path: String,
        len: u64,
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

impl GuestRequest {
    /// The largest reply the host reads to this request: its frame and any raw body together.
    pub fn reply_limit(&self) -> usize {
        match self {
            GuestRequest::Exec { .. } | GuestRequest::ReadFile { .. } => MAX_DATA_REPLY,
            GuestRequest::Ping
            | GuestRequest::WriteFile { .. }
            | GuestRequest::WriteFileRaw { .. }
            | GuestRequest::SetClock { .. } => MAX_CONTROL_REPLY,
        }
    }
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
    /// A file's contents follow as a raw body of `len` bytes.
    FileRaw {
        len: u64,
    },
    /// An exec's stdout then its stderr follow as a raw body.
    ExecRaw {
        exit_code: i32,
        stdout_len: u64,
        stderr_len: u64,
        /// As [`GuestResponse::Exec`]'s.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        signal: Option<i32>,
        /// As [`GuestResponse::Exec`]'s.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        oom_killed: bool,
        /// As [`GuestResponse::Exec`]'s.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        disk_full: bool,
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
    /// A newer peer's value this build does not know: skipped, never a decode error (compat rules: readers ignore what they do not know).
    #[serde(other)]
    Unknown,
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

#[allow(clippy::trivially_copy_pass_by_ref)] // serde's skip_serializing_if passes a reference
fn is_false(b: &bool) -> bool {
    !*b
}

impl GuestRequest {
    /// Bytes of raw body that follow this request's frame.
    pub fn body_len(&self) -> u64 {
        match self {
            Self::WriteFileRaw { len, .. } => *len,
            _ => 0,
        }
    }
}

impl GuestResponse {
    /// Bytes of raw body that follow this reply's frame.
    pub fn body_len(&self) -> u64 {
        match self {
            Self::FileRaw { len } => *len,
            Self::ExecRaw { stdout_len, stderr_len, .. } => stdout_len.saturating_add(*stderr_len),
            _ => 0,
        }
    }
}

/// The length of a raw body as a buffer size, refused past [`MAX_FRAME`].
pub fn body_size(len: u64) -> io::Result<usize> {
    usize::try_from(len)
        .ok()
        .filter(|n| *n <= MAX_FRAME)
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "raw body too large"))
}

/// Read the raw body of `len` bytes that follows a frame.
pub fn read_body<R: Read>(r: &mut R, len: u64) -> io::Result<Vec<u8>> {
    let mut body = vec![0u8; body_size(len)?];
    r.read_exact(&mut body)?;
    Ok(body)
}

/// The guest's side of one connection: read a request and the raw body it names, answer with
/// `handle`'s reply and the raw body that reply names. A request that does not parse (an op this
/// guest lacks) is answered with a "bad request" error, and its body is left unread.
pub fn serve_one<C: Read + Write>(
    conn: &mut C,
    handle: impl FnOnce(GuestRequest, Vec<u8>) -> (GuestResponse, Vec<u8>),
) -> io::Result<()> {
    let (reply, body) = match read_frame::<_, GuestRequest>(conn) {
        Ok(req) => match read_body(conn, req.body_len()) {
            Ok(body) => handle(req, body),
            Err(e) => {
                (GuestResponse::Error { message: format!("bad request body: {e}") }, Vec::new())
            }
        },
        Err(e) => (GuestResponse::Error { message: format!("bad request: {e}") }, Vec::new()),
    };
    if reply.body_len() != body.len() as u64 {
        let message = format!("reply names {} body bytes, has {}", reply.body_len(), body.len());
        return write_frame(conn, &GuestResponse::Error { message });
    }
    let frame = serde_json::to_vec(&reply).map_err(io::Error::other)?;
    let len = u32::try_from(frame.len()).map_err(io::Error::other)?;
    // A small frame goes out with its length in one write. A large one (a base64 reply, several
    // MB) is written where it lies, as the guest did before raw bodies: a joined copy of it is
    // the one difference on the flag-off path. A raw body is never copied.
    if frame.len() <= SMALL_FRAME {
        let mut head = Vec::with_capacity(4 + frame.len());
        head.extend_from_slice(&len.to_be_bytes());
        head.extend_from_slice(&frame);
        conn.write_all(&head)?;
    } else {
        conn.write_all(&len.to_be_bytes())?;
        conn.write_all(&frame)?;
    }
    if !body.is_empty() {
        conn.write_all(&body)?;
    }
    conn.flush()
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
    read_frame_max(r, MAX_FRAME)
}

/// [`read_frame`] refusing a frame over `max` bytes. The buffer grows as bytes arrive, so a
/// length prefix alone allocates nothing.
pub fn read_frame_max<R: Read, T: for<'de> Deserialize<'de>>(
    r: &mut R,
    max: usize,
) -> io::Result<T> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)?;
    let len = frame_len(len, max)?;
    let mut body = Vec::with_capacity(len.min(FRAME_PREALLOC));
    r.take(len as u64).read_to_end(&mut body)?;
    if body.len() != len {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "frame cut short"));
    }
    serde_json::from_slice(&body).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

/// The most a frame read reserves before its bytes arrive.
pub const FRAME_PREALLOC: usize = 64 * 1024;

/// A frame's length prefix, refused when over `max`.
pub fn frame_len(prefix: [u8; 4], max: usize) -> io::Result<usize> {
    let len = u32::from_be_bytes(prefix) as usize;
    if len > max {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("frame of {len} bytes is over the {max}-byte limit"),
        ));
    }
    Ok(len)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A newer guest's result decodes to `Unknown`, never failing the call's frame; known
    /// results still decode (compat rules: readers ignore what they do not know).
    #[test]
    fn a_newer_guests_result_decodes_to_unknown() {
        let unknown: GuestResponse =
            serde_json::from_str(r#"{"result":"snapshot","id":"s1"}"#).unwrap();
        assert_eq!(unknown, GuestResponse::Unknown);
        let pong: GuestResponse =
            serde_json::from_str(r#"{"result":"pong","uptime_ms":5}"#).unwrap();
        assert_eq!(pong, GuestResponse::Pong { uptime_ms: 5 });
    }

    #[test]
    fn frame_round_trip() {
        let req = GuestRequest::Exec {
            program: "echo".into(),
            args: vec!["hi".into()],
            env: vec![("A".into(), "b".into())],
            cwd: None,
            stdin: String::new(),
            timeout_ms: 0,
            raw_output: false,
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

    /// With the raw fields off the wire is what it was, so a host without the flag sends
    /// exactly the bytes an older guest expects.
    #[test]
    fn raw_fields_off_leave_the_old_wire() {
        let read = GuestRequest::ReadFile { path: "/x".into(), raw: false };
        assert_eq!(serde_json::to_string(&read).unwrap(), r#"{"op":"read_file","path":"/x"}"#);
        let raw = GuestRequest::ReadFile { path: "/x".into(), raw: true };
        assert_eq!(
            serde_json::to_string(&raw).unwrap(),
            r#"{"op":"read_file","path":"/x","raw":true}"#
        );
    }

    /// An older guest's request type has no `raw`: it must still read the new request (and
    /// answer in base64), which is what lets the host ask without knowing the guest's version.
    #[test]
    fn an_older_guest_reads_a_raw_request_as_a_plain_one() {
        #[derive(Deserialize, Debug, PartialEq)]
        #[serde(tag = "op", rename_all = "snake_case")]
        enum OldRequest {
            ReadFile { path: String },
            Exec { program: String },
        }
        let new =
            serde_json::to_vec(&GuestRequest::ReadFile { path: "/x".into(), raw: true }).unwrap();
        assert_eq!(
            serde_json::from_slice::<OldRequest>(&new).unwrap(),
            OldRequest::ReadFile { path: "/x".into() }
        );
        let exec = GuestRequest::Exec {
            program: "true".into(),
            args: vec![],
            env: vec![],
            cwd: None,
            stdin: String::new(),
            timeout_ms: 0,
            raw_output: true,
        };
        let new = serde_json::to_vec(&exec).unwrap();
        assert_eq!(
            serde_json::from_slice::<OldRequest>(&new).unwrap(),
            OldRequest::Exec { program: "true".into() }
        );
        // A raw write is a new op: the older guest refuses it by name, which the host keys on.
        let write = GuestRequest::WriteFileRaw { path: "/x".into(), len: 3, mode: None };
        let e =
            serde_json::from_slice::<OldRequest>(&serde_json::to_vec(&write).unwrap()).unwrap_err();
        assert!(e.to_string().contains("unknown variant"), "{e}");
    }

    #[test]
    fn body_lengths_come_from_the_frame() {
        assert_eq!(
            GuestRequest::WriteFileRaw { path: "/x".into(), len: 9, mode: None }.body_len(),
            9
        );
        assert_eq!(GuestRequest::Ping.body_len(), 0);
        assert_eq!(GuestResponse::FileRaw { len: 5 }.body_len(), 5);
        let exec = GuestResponse::ExecRaw {
            exit_code: 0,
            stdout_len: 3,
            stderr_len: 4,
            signal: None,
            oom_killed: false,
            disk_full: false,
        };
        assert_eq!(exec.body_len(), 7);
        assert_eq!(GuestResponse::Ok.body_len(), 0);
        assert!(body_size(MAX_FRAME as u64 + 1).is_err());
        assert_eq!(read_body(&mut b"abcdef".as_slice(), 4).unwrap(), b"abcd");
    }

    #[test]
    fn replies_are_capped_per_operation() {
        let exec = GuestRequest::Exec {
            program: "x".into(),
            args: vec![],
            env: vec![],
            cwd: None,
            stdin: String::new(),
            timeout_ms: 0,
            raw_output: true,
        };
        assert_eq!(exec.reply_limit(), MAX_DATA_REPLY);
        let read = GuestRequest::ReadFile { path: "/x".into(), raw: true };
        assert_eq!(read.reply_limit(), MAX_DATA_REPLY);
        // A raw write's body goes to the guest; its reply carries no data back.
        let write = GuestRequest::WriteFileRaw { path: "/x".into(), len: 1 << 30, mode: None };
        assert_eq!(write.reply_limit(), MAX_CONTROL_REPLY);
        assert_eq!(GuestRequest::Ping.reply_limit(), MAX_CONTROL_REPLY);
        assert_eq!(GuestRequest::SetClock { unix_ns: 1 }.reply_limit(), MAX_CONTROL_REPLY);
        const { assert!(MAX_DATA_REPLY < MAX_FRAME) };
        // A pong fits; a control reply padded past its cap is refused before it is read.
        let mut buf = Vec::new();
        write_frame(&mut buf, &GuestResponse::Pong { uptime_ms: 1, health: None }).unwrap();
        read_frame_max::<_, GuestResponse>(&mut buf.as_slice(), MAX_CONTROL_REPLY).unwrap();
        let mut big = u32::try_from(MAX_CONTROL_REPLY + 1).unwrap().to_be_bytes().to_vec();
        big.extend_from_slice(b"{}");
        let err =
            read_frame_max::<_, GuestResponse>(&mut big.as_slice(), MAX_CONTROL_REPLY).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn a_length_with_no_bytes_behind_it_fails_without_allocating_it() {
        // 200 MB promised, 2 bytes sent: the read ends at EOF instead of reserving 200 MB.
        let mut buf = 200_000_000u32.to_be_bytes().to_vec();
        buf.extend_from_slice(b"{}");
        let err = read_frame::<_, GuestResponse>(&mut buf.as_slice()).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn oversize_length_is_refused() {
        let mut buf = (u32::MAX).to_be_bytes().to_vec();
        buf.extend_from_slice(b"{}");
        let err = read_frame::<_, GuestResponse>(&mut buf.as_slice()).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }
}
