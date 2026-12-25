//! The `acpmux daemon` argument grammar (`DaemonCmd`), split from `command.rs`.

use clap::{Args, Subcommand};

use crate::cli::command::{
    HistoryDeleteArgs, HistoryOffloadArgs, LifecycleArgs, RetentionArgs, TranscriptOffloadArgs,
};

#[derive(Args)]
pub struct DaemonRunArgs {
    /// Also serve WebSocket clients, e.g. 127.0.0.1:47811
    #[arg(long)]
    pub listen: Option<String>,
    /// Bearer token WebSocket clients must present.
    #[arg(long)]
    pub token: Option<String>,
    /// Allow a network (non-loopback) --listen or websocket.listen address.
    /// The listener speaks plain ws://, so its token crosses that network
    /// in clear; prefer loopback reached through ssh or a TLS proxy.
    #[arg(long)]
    pub insecure_network_listen: bool,
    /// Keep everything in memory. Nothing survives restart.
    #[arg(long)]
    pub memory: bool,
    /// Log level filter, e.g. debug or acpmux=trace
    #[arg(long, default_value = "info")]
    pub log: String,
    /// Write one JSON line ({"ready":true,"pid","socket","listen","webUrl"}) to this
    /// inherited file descriptor once the socket and listen address are bound.
    #[arg(long)]
    pub ready_fd: Option<i32>,
    /// Read this launch's person key (64 hex characters) from this
    /// inherited file descriptor, then close it. Only the cmux app passes
    /// it, and only an unsigned daemon takes it (`hub/person.rs`).
    #[arg(long)]
    pub person_key_fd: Option<i32>,
    /// A loopback page dev server origin the web listener also accepts
    /// (`http://127.0.0.1:<port>` or `http://localhost:<port>`). Only a
    /// Debug app passes it, for its agent pane dev server; it is not saved.
    #[arg(long = "allow-dev-origin")]
    pub allow_dev_origin: Vec<String>,
    /// A development launch: `--allow-dev-origin` is honored only with it
    /// (or in a debug build). Release launchers never pass it.
    #[arg(long)]
    pub dev: bool,
    /// This daemon is the home's supervised owner (the systemd unit passes it): when another
    /// daemon of this home holds the lock and serves this same socket, ask it to hand over
    /// (its agents keep running for this daemon to adopt) instead of exiting. A lock refusal
    /// then exits 1, never 75, so the unit keeps retrying.
    #[arg(long)]
    pub take_over: bool,
    /// Cloud v3 guest VM mode: bind a Linux `AF_VSOCK` listener alongside the Unix socket.
    #[arg(long)]
    pub cloud_v3_guest: bool,
    /// Bind a Linux `AF_VSOCK` guest listener on this port (or set `ACPMUX_VSOCK_PORT`).
    #[arg(long, value_name = "PORT")]
    pub vsock_port: Option<u32>,
    /// A restart's exec in place (`daemon/handoff.rs`): the inherited daemon lock.
    #[arg(long, hide = true)]
    pub handoff_lock_fd: Option<i32>,
    /// A restart's exec in place: the inherited unix socket listener.
    #[arg(long, hide = true)]
    pub handoff_unix_fd: Option<i32>,
    /// A restart's exec in place: the inherited WebSocket listener.
    #[arg(long, hide = true)]
    pub handoff_ws_fd: Option<i32>,
    /// A restart's exec in place: how many restarts this process came through.
    #[arg(long, hide = true)]
    pub handoff_count: Option<u32>,
}

impl DaemonRunArgs {
    pub(crate) fn handoff(&self) -> Option<crate::daemon::HandoffOptions> {
        let (l, u, w, c) =
            (self.handoff_lock_fd, self.handoff_unix_fd, self.handoff_ws_fd, self.handoff_count);
        (l.is_some() || u.is_some() || w.is_some() || c.is_some()).then(|| {
            crate::daemon::HandoffOptions {
                lock_fd: l,
                unix_fd: u,
                ws_fd: w,
                count: c.unwrap_or(0),
            }
        })
    }

    /// Validates and installs the `AF_VSOCK` guest transport config before starting the daemon.
    pub(crate) fn configure_vsock(&self) -> anyhow::Result<()> {
        let env = std::env::var(crate::vsock_listener::VSOCK_PORT_ENV).ok();
        let port = crate::vsock_listener::resolve_port(
            self.cloud_v3_guest,
            self.vsock_port,
            env.as_deref(),
        )?;
        crate::vsock_listener::configure(
            port.map(crate::vsock_listener::VsockConfig::host_only).transpose()?,
        );
        Ok(())
    }
}

#[derive(Subcommand)]
pub enum DaemonCmd {
    /// Run the daemon in the foreground.
    Run(DaemonRunArgs),
    /// Print this build and the restart handoff it takes, as one JSON line: a daemon asks its
    /// installed path this before a restart execs it in place. Takes no lock, opens no home.
    #[command(hide = true)]
    HandoffCheck,
    /// Daemon status, hosts, and the web URL (without its token).
    Status {
        /// Print the web URL with its bearer token (`--json` always has it in `webUrl`).
        #[arg(long)]
        show_token: bool,
    },
    /// Start the daemon unless one runs, wait until it accepts clients, and print its status.
    Start {
        /// Read this launch's person key (64 hex characters, one line) from
        /// this descriptor (0: stdin) and hand it to the daemon it starts,
        /// once that daemon is not dumpable. Only the cmux app's own ssh exec
        /// or VM provisioning passes it; refused while a daemon runs.
        #[arg(long)]
        person_key_fd: Option<i32>,
        /// Print the web URL with its bearer token (`--json` always has it in `webUrl`).
        #[arg(long)]
        show_token: bool,
    },
    /// Give the daemon that runs the person key (64 hex characters, one line) from this
    /// descriptor, and print its status. Only the VM provisioning exec runs it, as root: the
    /// daemon takes the key only from a root peer, and only when it is not root itself
    /// (`daemon/provision.rs`). It never starts a daemon.
    #[command(hide = true)]
    Enroll {
        /// The descriptor to read the key from (0: stdin).
        #[arg(long)]
        person_key_fd: i32,
    },
    /// The busiest callers of the running daemon over a recent window (at most the last 10
    /// minutes): requests, bytes in and out, and each caller's client name, origin, pid and
    /// session, so a client that asks too often can be found. A daemon without per-caller stats
    /// shows its list replies by client instead.
    Stats {
        /// One row per caller (with its busiest methods) or per method.
        #[arg(long, value_enum, default_value_t)]
        by: crate::cli::daemon_stats::By,
        /// Sort: requests or busy.
        #[arg(long, value_enum, default_value_t)]
        sort: crate::cli::daemon_stats::Sort,
        /// The window, e.g. 60s, 5m or 10m (at most 10m).
        #[arg(long, default_value = "60s")]
        since: String,
        /// How many rows.
        #[arg(long, default_value_t = 20)]
        top: usize,
    },
    /// The running daemon's heap by allocation site, from the shipped build (no ptrace): `--start`
    /// samples one allocation per about BYTES (default 512 KiB) from now on, and each run after
    /// shows the stacks holding the most bytes now, estimated from the samples, with the biggest
    /// resident mappings. Off until started; `--stop` ends it. Also at daemon start with
    /// ACPMUX_HEAP_SAMPLE_BYTES set.
    HeapDump {
        /// Start (or restart, clearing) sampling, one sample per about BYTES allocated.
        #[arg(long, value_name = "BYTES", num_args = 0..=1, default_missing_value = "524288")]
        start: Option<usize>,
        /// Stop sampling; the recorded profile stays readable until the next start.
        #[arg(long)]
        stop: bool,
        /// How many stacks.
        #[arg(long, default_value_t = 15)]
        top: usize,
    },
    /// The felt-latency histograms of the running daemon (the net graph): p50, p90 and p99 of what a
    /// person feels (a prompt's send to ack, a typed key's echo) over the last minute and since
    /// start. Numbers and names only.
    Felt,
    /// Tell the stable tailnet node's front where a workspace runs now: one placement message as
    /// JSON (`{"kind":"moved","workspace":"default","placement":{"ssh":"10.0.0.5:22"}}`; kinds
    /// set, moved, removed). Open connections keep their target; new ones go to the new place.
    Placement {
        /// The placement message (JSON).
        message: String,
    },
    /// Restart the daemon, preserving hosted sessions so they resume on startup.
    Restart,
    /// Before an update quits the app: its relaunch is expected, so the daemon waits for it
    /// (up to `--within` seconds) instead of stopping 2 s after the app is gone, and follows the
    /// relaunched app once it connects. Writes `owner-relaunch.json` in the acpmux home.
    ExpectRelaunch {
        /// Seconds to wait for the relaunched app (at most 300).
        #[arg(long, default_value_t = 60)]
        within: u64,
        /// Why, for the daemon log.
        #[arg(long, default_value = "an update")]
        reason: String,
    },
    /// Hold the running daemon's systemd watchdog until this machine resumes (or 15 minutes pass
    /// with no resume seen), so a pause of any length cannot trip it. The platform runs it on the
    /// guest just before it pauses the VM. Prints `{"held":true,"until_resume":true}`, or
    /// `held:false` when no systemd watchdog is armed; fails on a daemon from before it.
    #[command(hide = true)]
    WatchdogHold,
    /// Clear what dead daemons left: for the shared home and each per-build home, the socket and
    /// pid file of a daemon whose lock nobody holds and whose pid is gone. A running daemon is
    /// never stopped from outside: one whose executable is gone stops itself once unused for 5
    /// minutes. A dry run that lists every home, what it would clear and why each other is left,
    /// unless --apply. A daemon on the person's own homes runs this by itself every 10 minutes
    /// (`ACPMUX_DAEMON_PRUNE=0` turns that and the retired stop off).
    Prune {
        /// Stop the retired daemons (SIGTERM: their hosted agents keep running for the next
        /// daemon of that home), each logged with pid, build, age and reason.
        #[arg(long)]
        apply: bool,
    },
    /// The service that keeps this machine's daemon running: the LaunchAgent on macOS, the
    /// user systemd unit on Linux (the files `host setup` writes on an ssh host).
    Service {
        #[command(subcommand)]
        action: crate::daemon_service::ServiceAction,
    },
    /// Stop the daemon. Hosted agents keep running for the next daemon to
    /// adopt (a restart or an update); pooled hosts end. `--end-agents` ends
    /// every agent process too, agent hosts included, returns once they all
    /// exited, and fails naming any host left.
    #[command(visible_alias = "stop", alias = "kill-server")]
    Shutdown(ShutdownArgs),
    /// Print the config path and contents (without its tokens).
    Config {
        /// Print the bearer tokens too (`--json` always has them).
        #[arg(long)]
        show_token: bool,
        /// Set a host-wide session resource setting as KEY=VALUE.
        #[arg(long, value_name = "KEY=VALUE")]
        set: Option<String>,
    },
    /// Show configured harnesses with their family and defaults.
    Harnesses,
    /// Reload catalog configuration without stopping sessions.
    Reload,
    /// Compact the event logs of chats closed for longer than `store.closedLogDays` (default
    /// 14): their raw harness lines and long tool output go, their messages stay.
    Retention(RetentionArgs),
    /// Delete the history of chats unchanged for longer than `agents.chats.deleteHistoryAfterDays`
    /// (or --older-than-days): closed or archived, not pinned, nothing using them. --dry-run
    /// previews them; --export copies each one first.
    HistoryDelete(HistoryDeleteArgs),
    /// Move old cold-archived chats to cloud history (`agents.chats.cloudOffload`), keeping a stub
    /// that fetches them back on open. --dry-run lists them.
    HistoryOffload(HistoryOffloadArgs),
    /// Run one lifecycle pass now (`agents.chats.lifecycle`): done chats (closed, or idle past
    /// `agents.chats.lifecycleIdleHours`) archived, cold, and offloaded when cloud history is set
    /// up. --dry-run lists them; prints totals and skips by reason.
    Lifecycle(LifecycleArgs),
    /// Copy Claude's and Codex's transcripts to cloud history, read-only (setting
    /// `agents.chats.transcriptOffload`, off by default).
    TranscriptOffload(TranscriptOffloadArgs),
    /// Print the RPC schema (methods, notifications, types, exit codes) as JSON.
    Schema,
    /// Every model id each harness declares or reports (`provider/model` for OpenCode and pi).
    Models {
        /// Forget the reported catalogs and probe every harness again now.
        #[arg(long)]
        refresh: bool,
    },
}

// The flags of `daemon shutdown` and its hidden top-level spelling.
#[derive(Args, Clone, Copy)]
pub struct ShutdownArgs {
    /// Accepted for callers of older builds, where a plain shutdown ended
    /// the agents; hosted agents keep running anyway.
    #[arg(long, hide = true, conflicts_with = "end_agents")]
    pub(crate) keep_agents: bool,
    /// Signal service restart to clients while stopping for an external updater.
    #[arg(long, conflicts_with = "end_agents")]
    pub(crate) restart: bool,
    /// With `--restart`: exit even where `acpmux.v2` `start` would restart in place, for a
    /// caller that starts the next daemon itself (with its own person key).
    #[arg(long, hide = true, requires = "restart")]
    pub(crate) no_handoff: bool,
    /// End every agent process too, hosted agents and their hosts included.
    #[arg(long)]
    pub(crate) end_agents: bool,
}

#[cfg(all(test, acpmux_tests_cli))]
mod vsock_cli_tests {
    use crate::cli::command::{Cli, Command};
    use crate::cli::command_daemon::DaemonCmd;
    use clap::Parser as _;

    #[test]
    fn daemon_run_parses_cloud_v3_guest_and_vsock_port_flags() {
        let parse = |argv: &[&str]| match Cli::try_parse_from(argv).unwrap().command {
            Some(Command::Daemon(DaemonCmd::Run(a))) => (a.cloud_v3_guest, a.vsock_port),
            _ => panic!("expected daemon run"),
        };
        assert_eq!(parse(&["acpmux", "daemon", "run", "--cloud-v3-guest"]), (true, None));
        assert_eq!(
            parse(&["acpmux", "daemon", "run", "--vsock-port", "5201"]),
            (false, Some(5201))
        );
    }
}
