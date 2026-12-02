//! Part of `Peer` (`peer.rs`). A second read of whether a peer's machine is up, over a route the
//! peer's link does not use: one fresh ssh login, with no shared master and no link.
//!
//! Coord: "false lane deaths ... the machine is fine and it's the peer route that drops." A row marked
//! `unreachable` says this daemon's link is down, not that the machine is. The answer is one of
//! two, never three: it answered (the machine is up and the link is this daemon's to repair), or
//! it did not (unknown: a failed probe is not a death, `a-liveness-probe-failure-read-as-death`).

use super::Peer;
use std::time::Duration;

/// How long the probe waits for the machine (ssh's own connect bound is shorter).
// timeout: a second-route probe of a machine the link reads down; past it the answer is unknown,
// never a death.
pub(crate) const PROBE_BUDGET: Duration = Duration::from_secs(15);

impl Peer {
    /// True when a fresh ssh login to this peer's machine ran `true`; None when it did not (it
    /// could not start, timed out, or was refused: unknown, not down), or the peer has no ssh
    /// route to try.
    pub(crate) async fn second_route_answers(&self) -> Option<bool> {
        let (destination, _remote_port) = self.ssh_parts()?;
        let mut ssh = tokio::process::Command::new("ssh");
        ssh.args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=8",
            "-o",
            "ControlPath=none",
            "-o",
            "ControlMaster=no",
        ]);
        ssh.args(["--", &destination, "true"]);
        ssh.stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true);
        let run = tokio::time::timeout(PROBE_BUDGET, ssh.status()).await.ok()?.ok()?;
        run.success().then_some(true)
    }
}
