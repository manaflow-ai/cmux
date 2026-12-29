//! Move one tailnet node from one machine to another (RFD 0169, "identity handoff").
//!
//! The user's tailnet sees one stable cmux node per user. The VM under it changes (a resize, a
//! resume elsewhere, a spare swapped in), and the node's identity moves with the work: the old
//! holder stops `tailscaled` and hands over its state file (machine key, node key, login), and
//! the new holder starts `tailscaled` on that state. The tailnet never sees a new device: same
//! name, same addresses, same node key, no new auth key.
//!
//! One holder at a time: two machines running one node key fight over its endpoint. So the old
//! holder stops before the state leaves it, the new holder starts only after, and the old one
//! deletes its copy once the new one is online ([`forget_command`]). If the new holder cannot
//! come up, [`restore_command`] starts the old one again on the copy it still has.
//!
//! Steps, run by the caller over the Cloud exec and file APIs (pure here, like the join):
//!
//! 1. Old holder: [`release_command`] (one exec, seconds). Its answer carries the state as one
//!    base64 word ([`parse_released`]); the caller keeps it as a [`Secret`] in memory only.
//! 2. New holder: `prepare_command`, then the state written 0600 to [`STAGED_STATE_FILE`]
//!    ([`Released::staged_contents`]), [`vm_adopt_script`] 0700 to `SCRIPT_FILE`, then
//!    `start_command` and `read_command` until `read_answer` ends: the same detached run as a
//!    join (installing Tailscale can outlast one exec). It ends with the join's result line.
//! 3. Old holder: [`forget_command`]; on a failed step 2, [`restore_command`] instead.
//!
//! The gap the user sees is stop to online. Both machines print their clock at that moment
//! ([`parse_released`]'s `stopped_at_ms`, [`online_at_ms`]), so the gap is measured on the
//! machines, not through the caller's polling.

use crate::{JOIN_TIMEOUT_SECS, ROOT, RUN_DIR, Secret};

/// Where `tailscaled` keeps its state on a VM (the Linux package's default).
pub const STATE_FILE: &str = "/var/lib/tailscale/tailscaled.state";

/// Where the new holder finds the state the caller wrote (tmpfs, 0600, deleted by the script on
/// every exit path). Base64 text, as [`release_command`] printed it.
pub const STAGED_STATE_FILE: &str = "/run/cmux-tailnet/node.state";

/// The largest state a release may hand over. A node's state file is a few KB; this bounds what
/// the caller holds in memory and writes, whatever a broken machine prints.
pub const MAX_STATE_BYTES: usize = 256 * 1024;

/// Stops `tailscaled` (a systemd unit, else the process), as used by both scripts. Looks every
/// 50 ms (10 s at most): on the old holder this wait is inside the user's gap, and a 200 ms look
/// added ~100 ms to every move on average.
const STOP: &str = "if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then root systemctl disable --now tailscaled >/dev/null 2>&1 || root systemctl stop tailscaled >/dev/null 2>&1 || true; fi; \
root pkill -x tailscaled >/dev/null 2>&1 || true; \
i=0; while pgrep -x tailscaled >/dev/null 2>&1; do i=$((i+1)); [ $i -gt 200 ] && { echo 'cmux-tailnet: tailscaled did not stop' >&2; exit 3; }; sleep 0.05; done";

/// Starts `tailscaled` on [`STATE_FILE`]: the systemd unit where there is one, else a detached
/// process with the package's default flags.
const START: &str = "if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then root systemctl enable --now tailscaled >&2; \
else root mkdir -p /var/run/tailscale; root setsid tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/var/run/tailscale/tailscaled.sock </dev/null >>/var/log/cmux-tailnet-tailscaled.log 2>&1 & fi";

/// Once the node is `Running` on the new holder: start a WireGuard handshake from here to every
/// online peer (at most 64, detached): disco pings (`tailscale ping`, 0.2 s each, at most 20 rounds)
/// until the peer answers two in a row by any path, then one TSMP ping (`tailscale ping --tsmp`, 3 s
/// at worst; sent anyway after the 20th round).
///
/// Why: control pushes peers the new disco key while the old holder's endpoint is still the path
/// they trust. A peer (the user's laptop) that has not applied the new key yet drops this side's
/// disco ping and answers this side's first handshake down the old holder's dead path; WireGuard
/// then starts no new handshake on either side for REKEY_TIMEOUT (5 s), and this side's own
/// disco pings back off for 5 s too. The laptop saw ~6.5 s instead of ~1.5 s on 13 of 33 moves with
/// Tailscale v1.104.7 (`testing/handoff-e2e.sh`, tcpdump on the laptop: the single disco ping went
/// unanswered, the handshake response went to the old VM). A disco reply means the peer holds the
/// new key; it does not mean the peer moved off the old path: that takes the peer's own disco ping
/// to this side answered, which it sends on hearing ours, about a round trip later (one reply only:
/// 1 of 40 moves still answered the handshake down the dead path, 1 ms early). A second reply in a
/// row comes after that round trip, so the handshake sent after it lands. The CLI's disco
/// pings are not rate limited like magicsock's own. TSMP runs through WireGuard but around the
/// packet filter, so it works where the policy refuses this node dialing the user's devices.
/// `--until-direct=false`: a peer reachable only through DERP answers too.
/// `pk IP CMD...` runs CMD on the disco pong's line, not when the disco ping exits: the CLI sleeps 1 s
/// after every pong, even with `-c 1`.
const PEER_KICK: &str = "pk() { p=$1; shift; tailscale ping --until-direct=false -c 1 --timeout 0.2s \"$p\" 2>/dev/null | { grep -q '^pong' && \"$@\"; }; }; ( i=0; until tailscale status --json --peers=false 2>/dev/null | tr -d '\\n' | grep -q '\"Addrs\": *\\[ *\"'; do i=$((i+1)); [ $i -gt 20 ] && break; sleep 0.1; done; tailscale status --self=false 2>/dev/null | awk '($1 ~ /^100\\./ || $1 ~ /^fd7a:/) && $0 !~ / offline/ {print $1}' | head -n 64 | while read -r ip; do ( j=0; until pk \"$ip\" pk \"$ip\" tailscale ping --tsmp -c 1 --timeout 3s \"$ip\"; do j=$((j+1)); [ $j -ge 20 ] && { tailscale ping --tsmp -c 1 --timeout 3s \"$ip\"; break; }; done ) & done; wait ) </dev/null >/dev/null 2>&1 &";

/// One exec on the old holder: stop `tailscaled`, print its state as one base64 word, print the
/// machine's clock at the stop. The state file stays on the machine until [`forget_command`], so
/// [`restore_command`] can bring the node back here if the move fails.
pub fn release_command() -> String {
    format!(
        "{ROOT}; f={STATE_FILE}; \
if root test -L \"$f\" || ! root test -s \"$f\"; then echo 'cmux-tailnet: no node state on this machine (not on a tailnet, or not through system Tailscale)' >&2; exit 3; fi; \
{STOP}; \
printf 'cmux-tailnet-stopped-at %s\\n' \"$(date +%s%3N)\"; \
printf 'cmux-tailnet-state '; root base64 -w0 \"$f\" || exit 1; echo; \
echo cmux-tailnet-released"
    )
}

/// What [`release_command`] handed over.
#[derive(Debug)]
pub struct Released {
    /// The state file, base64. A secret: the node's private keys.
    pub state: Secret,
    /// The old holder's clock when `tailscaled` had stopped (ms since the epoch), if it said.
    pub stopped_at_ms: Option<u64>,
}

impl Released {
    /// What the caller writes, 0600, to [`STAGED_STATE_FILE`] on the new holder.
    pub fn staged_contents(&self) -> String {
        staged_contents(&self.state)
    }
}

/// What the caller writes, 0600, to [`STAGED_STATE_FILE`] for `state` (base64), from a release or
/// from the vault.
pub fn staged_contents(state: &Secret) -> String {
    let raw = state.expose();
    let mut out = String::with_capacity(raw.len().saturating_add(1));
    out.push_str(raw);
    out.push('\n');
    out
}

/// One exec on the current holder, which keeps running: print its state as one base64 word, for
/// the user's vault to keep (`cmux vm tailnet keep`). Read while `tailscaled` runs: the keys in it do
/// not change once the node is signed in, so the copy brings the same node up later.
pub fn snapshot_command() -> String {
    format!(
        "{ROOT}; f={STATE_FILE}; \
if root test -L \"$f\" || ! root test -s \"$f\"; then echo 'cmux-tailnet: no node state on this machine (not on a tailnet, or not through system Tailscale)' >&2; exit 3; fi; \
printf 'cmux-tailnet-state '; root base64 -w0 \"$f\" || exit 1; echo; \
echo cmux-tailnet-snapshot"
    )
}

/// Reads [`release_command`]'s stdout. `Err` is why there is no state to move, in words.
pub fn parse_released(stdout: &str) -> Result<Released, String> {
    parse_state_with_marker(
        stdout,
        "cmux-tailnet-released",
        "the old machine did not hand over its node state",
    )
}

/// Reads [`snapshot_command`]'s stdout: the node state, base64.
pub fn parse_snapshot(stdout: &str) -> Result<Secret, String> {
    parse_state_with_marker(
        stdout,
        "cmux-tailnet-snapshot",
        "the machine did not print its node state",
    )
    .map(|released| released.state)
}

/// Checks `state` is one base64 word of a node's size. `Err` says why not, in words.
pub fn check_state(state: &str) -> Result<(), String> {
    if state.is_empty() {
        return Err("the node state is empty".to_owned());
    }
    if state.len() > MAX_STATE_BYTES {
        return Err(format!(
            "the node state is {} bytes, more than a node's state ever is",
            state.len()
        ));
    }
    if !state.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=')) {
        return Err("the node state is not base64".to_owned());
    }
    Ok(())
}

fn parse_state_with_marker(
    stdout: &str,
    marker: &str,
    missing_marker_err: &str,
) -> Result<Released, String> {
    let mut saw_marker = false;
    let mut state = None;
    let mut stopped_at_ms = None;
    for line in stdout.lines() {
        if let Some(word) = line.strip_prefix("cmux-tailnet-state ") {
            state = Some(word.trim());
        } else if let Some(ms) = line.strip_prefix("cmux-tailnet-stopped-at ") {
            stopped_at_ms = ms.trim().parse().ok();
        } else if line.trim() == marker {
            saw_marker = true;
        }
    }
    if !saw_marker {
        return Err(missing_marker_err.to_owned());
    }
    let state = state.unwrap_or_default();
    check_state(state).map_err(|why| why.replacen("the node", "the old machine's node", 1))?;
    Ok(Released { state: Secret::new(state), stopped_at_ms })
}

/// The new holder's script (run as root, detached, like the join script): install Tailscale if
/// missing, stop any `tailscaled`, put the handed-over state in place (0600), start `tailscaled`
/// on it and wait until the node is `Running`. No auth key: the state is already signed in. Ends
/// with the join's `cmux-tailnet-joined` line (`parse_joined`) after `cmux-tailnet-online-at`.
pub fn vm_adopt_script() -> String {
    use std::fmt::Write as _;

    let mut s = String::with_capacity(2560);
    s.push_str("#!/bin/sh\n# cmux: take over the user's tailnet node from the machine that held it (cmux-tailnet-join handoff).\nset -eu\n");
    s.push_str(ROOT);
    s.push_str("\nk=");
    s.push_str(STAGED_STATE_FILE);
    s.push_str("\nf=");
    s.push_str(STATE_FILE);
    s.push_str("\ntrap 'rm -f \"$k\" \"$f.cmux-new\" 2>/dev/null || true' EXIT INT TERM\n");
    s.push_str("if [ -L \"$k\" ] || [ ! -s \"$k\" ]; then echo 'cmux-tailnet: the node state file is missing or a symlink' >&2; exit 3; fi\n");
    s.push_str(
        "if ! command -v tailscale >/dev/null 2>&1 || ! command -v tailscaled >/dev/null 2>&1; then\n  curl -fsSL https://tailscale.com/install.sh | sh >&2\nfi\n",
    );
    // A fresh install starts tailscaled with a new, logged-out state: stop it before the swap.
    s.push_str(STOP);
    s.push_str("\nmkdir -p \"$(dirname \"$f\")\"\nchmod 700 \"$(dirname \"$f\")\"\n");
    s.push_str(
        "if [ -L \"$f\" ]; then echo 'cmux-tailnet: the state path is a symlink' >&2; exit 3; fi\n",
    );
    s.push_str("umask 077\nbase64 -d \"$k\" >\"$f.cmux-new\" || { echo 'cmux-tailnet: the node state is not base64' >&2; exit 3; }\n");
    s.push_str(
        "[ -s \"$f.cmux-new\" ] || { echo 'cmux-tailnet: the node state is empty' >&2; exit 3; }\n",
    );
    s.push_str("chmod 600 \"$f.cmux-new\"\nmv -f \"$f.cmux-new\" \"$f\"\n");
    s.push_str(START);
    s.push('\n');
    // Running is the node signed in and connected to its control server: from here the user's
    // devices reach it at its old name and addresses.
    let _ = writeln!(
        s,
        "i=0; until tailscale status --json --peers=false 2>/dev/null | tr -d '\\n' | grep -q '\"BackendState\": *\"Running\"'; do i=$((i+1)); [ $i -gt {} ] && {{ echo 'cmux-tailnet: the node did not come online on this machine' >&2; tailscale status >&2 || true; exit 3; }}; sleep 0.1; done",
        JOIN_TIMEOUT_SECS.saturating_mul(10)
    );
    s.push_str("printf 'cmux-tailnet-online-at %s\\n' \"$(date +%s%3N)\"\n");
    s.push_str(PEER_KICK);
    s.push('\n');
    s.push_str("printf 'cmux-tailnet-joined '; tailscale status --json --peers=false | tr -d '\\n'; echo\n");
    s
}

/// The new holder's clock when its node was `Running` (ms since the epoch), from the adopt run's
/// stdout (`read_command`'s answer).
pub fn online_at_ms(stdout: &str) -> Option<u64> {
    stdout
        .lines()
        .find_map(|l| l.strip_prefix("cmux-tailnet-online-at "))
        .and_then(|ms| ms.trim().parse().ok())
}

/// One exec on the old holder after the new one is online: delete its copy of the state, so a
/// resume or a copy of this machine can never come up as the node.
pub fn forget_command() -> String {
    format!("{ROOT}; root rm -f {STATE_FILE} {RUN_DIR}/node.state && echo cmux-tailnet-forgot")
}

/// One exec on a VM that resumed from a snapshot still running the node after the vault's lease
/// moved to another VM: stop `tailscaled` and delete its copy of the state, so two machines never
/// run one node. Not `leave`: that would sign out the node the new holder runs.
pub fn stand_down_command() -> String {
    format!(
        "{ROOT}; {STOP}; root rm -f {STATE_FILE} {RUN_DIR}/node.state && echo cmux-tailnet-stood-down"
    )
}

/// One exec on the old holder when the move failed: start `tailscaled` again on the state it
/// kept, so the node is back where it was.
pub fn restore_command() -> String {
    format!("{ROOT}; {START}; echo cmux-tailnet-restored")
}

#[cfg(test)]
#[path = "handoff_tests.rs"]
mod tests;
