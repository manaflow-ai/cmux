//! `owner_for`: where a team's Tasks owner lives, and who the local caller is.
//!
//! Today every team resolves to the local dev owner (`cmux-tasks serve` or
//! the CLI's in-process mode under the store lock). When `TeamVmDO` reports
//! a team VM, `resolve` returns `Owner::TeamVm` and clients go through the
//! API Worker instead; that path belongs to the team VM lead and is not
//! wired yet (UNVERIFIED in plans/cmux-next/tasks.md).

use std::env;
use std::path::PathBuf;

use cmux_tasks_core::ids::{AgentClass, AgentRef, Principal, is_valid_id, prefix};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LocalOwner {
    pub team: String,
    pub dir: PathBuf,
    pub socket: PathBuf,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Owner {
    Local(LocalOwner),
    /// Routed through the API Worker and `TeamVmDO` (not implemented here).
    TeamVm {
        team: String,
    },
}

pub const DEFAULT_TEAM: &str = "local";

fn state_root() -> PathBuf {
    if let Some(dir) = env::var_os("CMUX_TASKS_HOME") {
        return PathBuf::from(dir);
    }
    let home = env::var_os("HOME").map(PathBuf::from).unwrap_or_else(env::temp_dir);
    if cfg!(target_os = "macos") {
        home.join("Library/Application Support/cmux-next/tasks")
    } else if let Some(xdg) = env::var_os("XDG_STATE_HOME") {
        PathBuf::from(xdg).join("cmux/tasks")
    } else {
        home.join(".local/state/cmux/tasks")
    }
}

fn valid_team(team: &str) -> bool {
    !team.is_empty()
        && team.len() <= 64
        && team.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Resolve the owner of `team` (default `local`). `data_dir` overrides the
/// store directory (tests, explicit `--data`).
pub fn resolve(team: Option<&str>, data_dir: Option<PathBuf>) -> Result<Owner, String> {
    let team = team.unwrap_or(DEFAULT_TEAM);
    if !valid_team(team) {
        return Err(format!("invalid team name: {team}"));
    }
    let dir = data_dir.unwrap_or_else(|| state_root().join(team));
    let socket = dir.join("tasks.sock");
    Ok(Owner::Local(LocalOwner { team: team.to_owned(), dir, socket }))
}

fn env_var(name: &str) -> Option<String> {
    env::var(name).ok()
}

/// The local person from an environment (`CMUX_TASKS_USER`, else `USER`).
/// Agent variables are ignored: this is who owns the machine.
pub fn person_from(env: impl Fn(&str) -> Option<String>) -> Principal {
    let person =
        env("CMUX_TASKS_USER").filter(|u| is_valid_id(u, prefix::USER)).unwrap_or_else(|| {
            let raw = env("USER");
            let src = raw.as_deref().unwrap_or("me");
            let mut out =
                String::with_capacity(prefix::USER.len().saturating_add(src.len().max(2)));
            out.push_str(prefix::USER);
            let start_len = out.len();
            for b in src.bytes() {
                if b.is_ascii_alphanumeric() || b == b'-' || b == b'_' {
                    out.push(char::from(b.to_ascii_lowercase()));
                }
            }
            if out.len() == start_len {
                out.push_str("me");
            }
            out
        });
    Principal::user(person)
}

/// The local person of this process (the server's default actor for a
/// connection that sends no hello).
pub fn local_person() -> Principal {
    person_from(env_var)
}

/// The local caller, as a client states it in its hello. Locally the trust
/// boundary is the user (same uid, a 0700 store directory and socket), like
/// the control socket: an agent process may state its principal
/// through `CMUX_AGENT_PRINCIPAL` (no launcher sets it yet; acpmux marks
/// its agents with `ACPMUX_SESSION_ID` only), everyone else acts as the
/// local person. Remote owners take the actor from the authenticated connection.
pub fn local_actor() -> Principal {
    let person = local_person();
    match env_var("CMUX_AGENT_PRINCIPAL") {
        Some(agent) if is_valid_id(&agent, prefix::AGENT) => Principal::Agent(AgentRef {
            principal: agent,
            class: match env_var("CMUX_AGENT_CLASS").as_deref() {
                Some("mux") => AgentClass::Mux,
                _ => AgentClass::Ordinary,
            },
            harness: env_var("CMUX_AGENT_HARNESS").unwrap_or_else(|| "unknown".to_owned()),
            on_behalf_of: person.id().to_owned(),
        }),
        _ => person,
    }
}

/// Mint a time-ordered public id: `<prefix><ms base36><8 random base36>`.
pub fn mint(prefix: &str) -> String {
    const ALPHABET: &[u8; 36] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    let mut ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX));
    // u64::MAX in base36 is 13 digits; write in reverse into a stack buffer.
    let mut time_buf = [b'0'; 13];
    let mut time_start = time_buf.len();
    while ms > 0 {
        let digit = (ms % 36) as usize;
        ms /= 36;
        time_start = time_start.saturating_sub(1);
        if let Some(slot) = time_buf.get_mut(time_start) {
            *slot = ALPHABET.get(digit).copied().unwrap_or(b'0');
        }
    }
    let mut random = [0u8; 8];
    if getrandom::fill(&mut random).is_err() {
        // Never all zeros: two mints in one millisecond would derive the
        // same task id. A per-process counter, the pid and the clock's
        // nanoseconds keep each mint distinct.
        random = fallback_random();
    }
    let mut tail_buf = [b'0'; 8];
    for (slot, &b) in tail_buf.iter_mut().zip(&random) {
        *slot = ALPHABET.get(usize::from(b) % 36).copied().unwrap_or(b'0');
    }
    let time_slice = time_buf.get(time_start..).unwrap_or_default();
    let mut out = String::with_capacity(
        prefix.len().saturating_add(time_slice.len()).saturating_add(tail_buf.len()),
    );
    out.push_str(prefix);
    if let Ok(s) = std::str::from_utf8(time_slice) {
        out.push_str(s);
    }
    if let Ok(s) = std::str::from_utf8(&tail_buf) {
        out.push_str(s);
    }
    out
}

/// Eight bytes unique per call in this process (and, through the pid and
/// the clock, across processes), for when the OS random source fails.
fn fallback_random() -> [u8; 8] {
    static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| u64::from(d.subsec_nanos()));
    // splitmix64 of the three, so neighbors differ in every digit.
    let mut x =
        n.wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ (u64::from(std::process::id()) << 32) ^ nanos;
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (x ^ (x >> 31)).to_le_bytes()
}
