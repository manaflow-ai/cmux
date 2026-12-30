//! `cmux machine resize` and the `machine_resize` tool on a Cloud machine: the agent sets THIS
//! machine's size, up or down, as the machine's own `vm` install.
//!
//! Leo, 2026-12-03: "can the agent resize their own vm", then "they shuold be able to". And
//! 2026-12-01: "we can allow the agent that's inside our VMs to know where they are, what they
//! can do, what capabilities there are, and they can manually resize themselves if they want".
//!
//! The agent socket line is `{"machine_resize": {"size"?, "vcpu"?, "mem_gib"?, "disk_gib"?,
//! "apply"?, "for"}}`; it becomes `cloud.vm.machine.resize` (cmux-platform `CloudDO
//! .vmMachineResize`) with the machine filled in here, never by the caller, so the platform takes
//! it for this install's own bound machine only. A grow goes over `cloud.machine.resize` as the
//! machine's creator: the same plan and spending-cap limits as `machine.chief_resize`.
//!
//! A shrink is a move (the backend gives a running VM no fewer vCPUs, less memory or a smaller
//! disk; the smaller machine is a new VM with the folders projected and replicated). The request
//! carries the current bind epoch and a stable intent key so a retry resumes the same move. So:
//! - with no `apply`, a shrink answers `confirm_restart` and changes nothing: the agent tells the
//!   person this chat's processes move, then asks again with `apply: "now"`, or with
//!   `apply: "pause"` to move at the machine's next pause, when nothing runs;
//! - before any shrink is sent, the machine's own use is read here ([`Usage::read`]): memory in
//!   use plus [`MEMORY_HEADROOM`] and disk in use plus [`DISK_HEADROOM`] must fit the target, else
//!   a plain refusal names both numbers and nothing is sent.

use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

use super::github::refusal;
use super::sender::{Answer, OpRequest};

/// The socket line's key.
pub const REQUEST_KEY: &str = "machine_resize";
/// The platform op.
pub const OP: &str = "cloud.vm.machine.resize";

/// One size of the Cloud ladder (cmux-platform `domain/Sizes.ts` `MACHINE_SIZES`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Size {
    pub name: &'static str,
    pub vcpu: u32,
    pub mem_gib: u32,
    pub disk_gib: u32,
}

/// The ladder, smallest first.
pub const LADDER: &[Size] = &[
    Size { name: "sm", vcpu: 2, mem_gib: 4, disk_gib: 16 },
    Size { name: "md", vcpu: 4, mem_gib: 8, disk_gib: 32 },
    Size { name: "lg", vcpu: 8, mem_gib: 16, disk_gib: 64 },
    Size { name: "lgx", vcpu: 12, mem_gib: 24, disk_gib: 96 },
    Size { name: "xl", vcpu: 16, mem_gib: 32, disk_gib: 128 },
    Size { name: "2xl", vcpu: 32, mem_gib: 64, disk_gib: 128 },
];

/// The largest disk a plan gives one machine (cmux-platform `MAX_DISK_GIB`).
pub const MAX_DISK_GIB: u64 = 256;

/// A ladder size by its name or the letters a person says (`S`, `M`, `L`, `XL`, `small`...).
pub fn size_named(name: &str) -> Option<Size> {
    let trimmed = name.trim();
    let canonical = if trimmed.eq_ignore_ascii_case("s")
        || trimmed.eq_ignore_ascii_case("small")
        || trimmed.eq_ignore_ascii_case("sm")
    {
        "sm"
    } else if trimmed.eq_ignore_ascii_case("m")
        || trimmed.eq_ignore_ascii_case("medium")
        || trimmed.eq_ignore_ascii_case("md")
    {
        "md"
    } else if trimmed.eq_ignore_ascii_case("l")
        || trimmed.eq_ignore_ascii_case("large")
        || trimmed.eq_ignore_ascii_case("lg")
    {
        "lg"
    } else if trimmed.eq_ignore_ascii_case("lgx") || trimmed.eq_ignore_ascii_case("l+") {
        "lgx"
    } else if trimmed.eq_ignore_ascii_case("xl") || trimmed.eq_ignore_ascii_case("x-large") {
        "xl"
    } else if trimmed.eq_ignore_ascii_case("2xl") || trimmed.eq_ignore_ascii_case("xxl") {
        "2xl"
    } else {
        return None;
    };
    LADDER.iter().copied().find(|s| s.name == canonical)
}

/// The letter a person reads for a ladder size ("L" for `lg`).
pub fn letter(name: &str) -> &str {
    match name {
        "sm" => "S",
        "md" => "M",
        "lg" => "L",
        "lgx" => "L+",
        "xl" => "XL",
        "2xl" => "2XL",
        other => other,
    }
}

/// When a shrink lands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Apply {
    /// Now: the machine restarts on the smaller VM, and every process on it with it.
    Now,
    /// At the machine's next pause, when nothing runs.
    Pause,
}

impl Apply {
    pub fn as_str(self) -> &'static str {
        match self {
            Apply::Now => "now",
            Apply::Pause => "pause",
        }
    }
}

/// One checked ask: a ladder size and the axes named over it, and why. A named size never takes
/// the disk below what it is now (the platform keeps the larger): only `disk_gib` shrinks it.
#[derive(Clone, Debug, PartialEq)]
pub struct ResizeAsk {
    /// The ladder name, when the ask named one.
    pub size: Option<&'static str>,
    pub vcpu: Option<u64>,
    pub mem_gib: Option<u64>,
    pub disk_gib: Option<u64>,
    pub apply: Option<Apply>,
    pub why: String,
}

/// The durable identity attached to a resize. The platform uses the epoch as a fence and the key
/// for idempotent retries. The target shape is deliberately left in the request's existing fields
/// so grow requests keep their wire shape and the platform can classify a shrink from the current
/// machine record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResizeIntent {
    pub key: String,
    pub from_epoch: u64,
}

/// Build the same intent for the same machine, epoch and ask. Usage is excluded because a retry
/// may observe a different reading while it is still the same requested move.
struct StackSha256 {
    hasher: Sha256,
    buf: [u8; 256],
    len: usize,
}

impl StackSha256 {
    fn new() -> Self {
        Self { hasher: Sha256::new(), buf: [0u8; 256], len: 0 }
    }

    fn push(&mut self, bytes: &[u8]) {
        if self.len + bytes.len() > self.buf.len() {
            if let Some(filled) = self.buf.get(..self.len) {
                self.hasher.update(filled);
            }
            self.len = 0;
            if bytes.len() >= self.buf.len() {
                self.hasher.update(bytes);
                return;
            }
        }
        if let Some(dst) = self.buf.get_mut(self.len..self.len + bytes.len()) {
            dst.copy_from_slice(bytes);
            self.len += bytes.len();
        }
    }

    fn finish(mut self) -> [u8; 32] {
        if let Some(filled) = self.buf.get(..self.len) {
            self.hasher.update(filled);
        }
        self.hasher.finalize().into()
    }
}

impl std::fmt::Write for StackSha256 {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        self.push(s.as_bytes());
        Ok(())
    }
}

pub fn intent_for(ask: &ResizeAsk, machine: &str, from_epoch: u64) -> ResizeIntent {
    use std::fmt::Write as _;
    let mut hasher = StackSha256::new();
    let _ = write!(
        hasher,
        "machine={machine}\0epoch={from_epoch}\0size={:?}\0vcpu={:?}\0mem={:?}\0disk={:?}\0apply={:?}\0for={}",
        ask.size, ask.vcpu, ask.mem_gib, ask.disk_gib, ask.apply, ask.why
    );
    let digest = hasher.finish();
    let hex = crate::hex_lower_32(&digest);
    let mut epoch_buf = [0u8; 20];
    let mut pos = epoch_buf.len();
    let mut v = from_epoch;
    loop {
        pos -= 1;
        if let Some(slot) = epoch_buf.get_mut(pos) {
            *slot = b'0' + (v % 10) as u8;
        }
        v /= 10;
        if v == 0 {
            break;
        }
    }
    let epoch_str = epoch_buf.get(pos..).and_then(|b| std::str::from_utf8(b).ok()).unwrap_or("0");
    let hex_str = std::str::from_utf8(&hex).unwrap_or_default();
    let mut key = String::with_capacity("machine-resize-".len() + epoch_str.len() + 1 + 64);
    key.push_str("machine-resize-");
    key.push_str(epoch_str);
    key.push('-');
    key.push_str(hex_str);
    ResizeIntent { key, from_epoch }
}

fn int_in(value: &Value, name: &str, lo: u64, hi: u64) -> Result<Option<u64>, String> {
    match value.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => match v.as_u64().filter(|n| (lo..=hi).contains(n)) {
            Some(n) => Ok(Some(n)),
            None => Err(format!("machine_resize {name} must be a whole number from {lo} to {hi}")),
        },
    }
}

/// The `machine_resize` object of a socket line, checked as the op's schema does.
pub fn check_ask(value: &Value) -> Result<ResizeAsk, String> {
    if !value.is_object() {
        return Err("machine_resize must be a JSON object".to_owned());
    }
    let size = match value.get("size") {
        None | Some(Value::Null) => None,
        Some(Value::String(name)) => Some(size_named(name).ok_or_else(|| {
            format!(
                "machine_resize size {name:?} is not a Cloud size: one of S (sm), M (md), L (lg), \
L+ (lgx), XL (xl), 2XL (2xl)"
            )
        })?),
        Some(_) => return Err("machine_resize size must be a size name such as L".to_owned()),
    };
    let vcpu = int_in(value, "vcpu", 1, 32)?;
    let mem_gib = int_in(value, "mem_gib", 1, 64)?;
    let disk_gib = int_in(value, "disk_gib", 4, MAX_DISK_GIB)?;
    if size.is_none() && vcpu.is_none() && mem_gib.is_none() && disk_gib.is_none() {
        return Err(
            "machine_resize needs size (S, M, L, XL...) or vcpu, mem_gib or disk_gib".to_owned()
        );
    }
    let apply = match value.get("apply") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s == "now" => Some(Apply::Now),
        Some(Value::String(s)) if s == "pause" || s == "next_pause" => Some(Apply::Pause),
        Some(_) => return Err("machine_resize apply must be now or pause".to_owned()),
    };
    let why = match value.get("for") {
        Some(Value::String(s)) if !s.trim().is_empty() && s.chars().count() <= 500 => {
            s.trim().to_owned()
        }
        _ => {
            return Err("machine_resize needs for: why this size, 1 to 500 characters".to_owned());
        }
    };
    Ok(ResizeAsk { size: size.map(|s| s.name), vcpu, mem_gib, disk_gib, apply, why })
}

impl ResizeAsk {
    /// The memory the target has: the named axis, else the named size's.
    pub fn target_mem_gib(&self) -> Option<u64> {
        self.mem_gib.or_else(|| size_named(self.size?).map(|s| u64::from(s.mem_gib)))
    }
}

/// What this machine uses now: memory (MemTotal less MemAvailable) and its root disk.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Usage {
    pub mem_used_mb: u64,
    pub disk_used_mb: u64,
}

/// Memory a shrink leaves over what runs now: a quarter more, and at least 512 MiB.
pub const MEMORY_HEADROOM: (f64, u64) = (0.25, 512);
/// Disk a shrink leaves over what is stored: a tenth more, and at least 2 GiB.
pub const DISK_HEADROOM: (f64, u64) = (0.10, 2048);

fn with_headroom(used_mb: u64, (share, floor_mb): (f64, u64)) -> u64 {
    used_mb + ((used_mb as f64 * share).ceil() as u64).max(floor_mb)
}

fn gib_text(mb: u64) -> String {
    let gib = mb as f64 / 1024.0;
    if gib.fract() == 0.0 { format!("{gib:.0} GiB") } else { format!("{gib:.1} GiB") }
}

impl Usage {
    /// `/proc/meminfo` under `root` and the root disk's `statvfs`; None when either does not read.
    #[cfg(unix)]
    pub fn read(root: &std::path::Path) -> Option<Usage> {
        let meminfo = std::fs::read_to_string(root.join("proc/meminfo")).ok()?;
        let kib = |key: &str| {
            meminfo
                .lines()
                .find_map(|l| l.strip_prefix(key)?.strip_prefix(':'))
                .and_then(|rest| rest.split_whitespace().next()?.parse::<u64>().ok())
        };
        let mem_used_mb = kib("MemTotal")?.saturating_sub(kib("MemAvailable")?) / 1024;
        let path = std::ffi::CString::new(root.as_os_str().as_encoded_bytes()).ok()?;
        let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
        // SAFETY: `path` is a valid C string and `st` a writable statvfs.
        if unsafe { libc::statvfs(path.as_ptr(), &mut st) } != 0 {
            return None;
        }
        let used = (st.f_blocks as u64).saturating_sub(st.f_bfree as u64) * st.f_frsize as u64;
        Some(Usage { mem_used_mb, disk_used_mb: used / (1024 * 1024) })
    }

    /// Whether `ask`'s target holds what this machine uses now, or the plain reason it does not.
    pub fn fits(&self, ask: &ResizeAsk) -> Result<(), String> {
        let name = ask.size.map(|n| format!("{} ", letter(n))).unwrap_or_default();
        if let Some(mem) = ask.target_mem_gib() {
            let need = with_headroom(self.mem_used_mb, MEMORY_HEADROOM);
            if need > mem * 1024 {
                return Err(format!(
                    "This machine uses {} of memory now; the {name}size has {} GiB, and it needs \
{} to keep running. Stop some of what runs, or pick a size with more memory.",
                    gib_text(self.mem_used_mb),
                    mem,
                    gib_text(need),
                ));
            }
        }
        if let Some(disk) = ask.disk_gib {
            let need = with_headroom(self.disk_used_mb, DISK_HEADROOM);
            if need > disk * 1024 {
                return Err(format!(
                    "This machine stores {} on its disk; the {name}size's disk is {} GiB, and the \
copy needs {}. Delete what is not needed, or pick a larger disk.",
                    gib_text(self.disk_used_mb),
                    disk,
                    gib_text(need),
                ));
            }
        }
        Ok(())
    }
}

/// The op for `machine`, the machine this install speaks for, with what it uses now.
pub fn request(ask: &ResizeAsk, machine: &str, usage: Option<Usage>) -> OpRequest {
    request_with_epoch(ask, machine, usage, 0)
}

/// The op with the bound machine's epoch. A zero epoch is retained for callers that build a
/// request without a bound client, such as the pure request tests.
pub fn request_with_epoch(
    ask: &ResizeAsk,
    machine: &str,
    usage: Option<Usage>,
    from_epoch: u64,
) -> OpRequest {
    let mut params = Map::new();
    params.insert("machine".into(), json!(machine));
    if let Some(name) = ask.size {
        params.insert("size".into(), json!(name));
    }
    for (key, value) in [("vcpu", ask.vcpu), ("mem_gib", ask.mem_gib), ("disk_gib", ask.disk_gib)] {
        if let Some(v) = value {
            params.insert(key.into(), json!(v));
        }
    }
    if let Some(apply) = ask.apply {
        params.insert("apply".into(), json!(apply.as_str()));
    }
    params.insert("for".into(), json!(ask.why));
    if let Some(u) = usage {
        params.insert(
            "in_use".into(),
            json!({"memory_mb": u.mem_used_mb, "disk_mb": u.disk_used_mb}),
        );
    }
    let intent = intent_for(ask, machine, from_epoch);
    params.insert("intent".into(), json!({"key": intent.key, "from_epoch": intent.from_epoch}));
    OpRequest { op: OP, params: Value::Object(params), reason: "machine.resize".to_owned() }
}

/// The reply line before anything is sent: the plain refusal when the target does not hold what
/// runs now, else None.
pub fn preflight(ask: &ResizeAsk, usage: Option<Usage>) -> Option<Value> {
    let why = usage?.fits(ask).err()?;
    Some(refusal("machine.too_small_for_use", &why))
}

/// The reply line for the platform's answer: `{ok: true, outcome, message, machine, from?, to?,
/// code?}`, or a refusal with the platform's code.
pub fn reply_for(answer: &Answer) -> Value {
    super::machine_request::reply_named(answer, "resize")
}

/// The one line the chats on this machine show for a reply, or None when nothing changed:
/// "Resized to L (8 vCPU, 16 GiB memory, 64 GiB disk) by the agent: why".
pub fn chat_line(reply: &Value, why: &str) -> Option<String> {
    if reply.get("ok") != Some(&json!(true)) {
        return None;
    }
    let outcome = reply.get("outcome").and_then(Value::as_str)?;
    let to = reply.get("to")?;
    let name = to.get("name").and_then(Value::as_str).map(letter);
    let shape = format!(
        "{} vCPU, {} GiB memory, {} GiB disk",
        to.get("vcpu").and_then(Value::as_u64)?,
        to.get("mem_gib").and_then(Value::as_u64)?,
        to.get("disk_gib").and_then(Value::as_u64)?,
    );
    let target = match name {
        Some(n) => format!("{n} ({shape})"),
        None => shape,
    };
    let why = match why.trim() {
        "" => String::new(),
        w => format!(": {w}"),
    };
    let mut line = match outcome {
        "resized" => format!("Resized to {target} by the agent{why}"),
        "shrinking" => {
            format!("Shrinking to {target} by the agent; this machine restarts{why}")
        }
        "scheduled" => {
            format!("The agent set this machine to shrink to {target} at its next pause{why}")
        }
        _ => return None,
    };
    line = line.replace(['\n', '\r'], " ");
    if line.chars().count() > 300 {
        line = line.chars().take(299).collect::<String>() + "…";
    }
    Some(line)
}

#[cfg(test)]
#[path = "machine_resize_tests.rs"]
mod tests;
