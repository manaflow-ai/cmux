//! Clap derive adapters for plain `acpmux` structs/enums so `acpmux` stays free of `clap`.

use acpmux::host_load_watch;
use std::path::PathBuf;

/// What `share-host` does (clap grammar for `acpmux::share_host::cli::ShareHostCmd`).
#[derive(clap::Subcommand, Debug, Clone, PartialEq, Eq)]
pub enum ShareHostCmd {
    /// Whether this Mac's share host runs (or why not), its hub link, device, sharing switch,
    /// live shares, helper and whether the app is attached; read from the running daemon.
    Status,
    /// Turn sharing this Mac's screen on (`PUT /v1/devices/:id/mac-screen`): the person's switch.
    On,
    /// Turn sharing this Mac's screen off.
    Off,
    /// The live screen shares this machine hosts or views, as the device hub keeps them.
    Screens,
    /// Share this machine's screen to another of your devices; its app opens it with no click.
    Start {
        /// The viewer: a device id, an id prefix or a name.
        #[arg(long)]
        to: String,
        /// View only: the viewer cannot type or click.
        #[arg(long)]
        view_only: bool,
    },
    /// End a share this machine hosts.
    Stop {
        /// The share's session id, or a prefix of one (`share-host screens`).
        session: String,
    },
    /// Hand a live share to another device: `--to` the viewer side, `--host` the host side.
    Move {
        /// The share's session id, or a prefix of one (`share-host screens`).
        session: String,
        /// The new viewer: a device id, an id prefix or a name.
        #[arg(long, conflicts_with = "host", required_unless_present = "host")]
        to: Option<String>,
        /// The new host, whose screen the viewer now sees.
        #[arg(long)]
        host: Option<String>,
    },
    /// The link that opens this Mac's screen, view-only, in cmux on a Mac or iPhone; with
    /// `--display`, that display (a run's virtual display, by its CGDirectDisplayID).
    Link {
        /// The display's CGDirectDisplayID (what vdisplay prints as `ready <id>`).
        #[arg(long)]
        display: Option<u32>,
        /// A label for the viewer to show (the run's name); never used to route.
        #[arg(long)]
        name: Option<String>,
        /// Ask for full control instead of view-only.
        #[arg(long)]
        control: bool,
    },
    /// One share, started by the daemon with its ticket on stdin.
    #[command(hide = true)]
    Session,
}

impl From<ShareHostCmd> for acpmux::share_host::cli::ShareHostCmd {
    fn from(cmd: ShareHostCmd) -> Self {
        use acpmux::share_host::cli::ShareHostCmd as Inner;
        match cmd {
            ShareHostCmd::Status => Inner::Status,
            ShareHostCmd::On => Inner::On,
            ShareHostCmd::Off => Inner::Off,
            ShareHostCmd::Screens => Inner::Screens,
            ShareHostCmd::Start { to, view_only } => Inner::Start { to, view_only },
            ShareHostCmd::Stop { session } => Inner::Stop { session },
            ShareHostCmd::Move { session, to, host } => Inner::Move { session, to, host },
            ShareHostCmd::Link { display, name, control } => Inner::Link { display, name, control },
            ShareHostCmd::Session => Inner::Session,
        }
    }
}

/// Clap grammar for `acpmux hand` (`acpmux::hand::HandCmd`).
#[derive(clap::Subcommand)]
pub enum HandCmd {
    /// Register this machine with a single-use pairing code (10 minutes).
    Pair {
        code: String,
        /// API origin, for example https://cloud-api.cmux.dev.
        #[arg(long)]
        api: String,
        /// sandbox (the whole machine is the hand's) or mac (the home folder, a Cloud classifier per
        /// request, hard denies here, owner approval for anything not routine).
        #[arg(long, default_value = "sandbox")]
        profile: String,
        /// A folder the hand may touch. Repeat for more. Default: / (sandbox), the home folder (mac).
        #[arg(long = "root")]
        roots: Vec<PathBuf>,
        /// acpmux permission policy for agents: ask, approve-reads, approve-edits, deny-all.
        /// Default: approve-edits (sandbox), ask (mac).
        #[arg(long)]
        agent_policy: Option<String>,
        /// Name shown in the Cloud (default: the host name).
        #[arg(long)]
        name: Option<String>,
    },
    /// Connect and serve requests until stopped (the user service runs this).
    Run,
    /// Print this hand's id, API, profile and roots (never the key).
    Status,
}

impl From<HandCmd> for acpmux::hand::HandCmd {
    fn from(cmd: HandCmd) -> Self {
        use acpmux::hand::HandCmd as Inner;
        match cmd {
            HandCmd::Pair { code, api, profile, roots, agent_policy, name } => {
                Inner::Pair { code, api, profile, roots, agent_policy, name }
            }
            HandCmd::Run => Inner::Run,
            HandCmd::Status => Inner::Status,
        }
    }
}

/// Clap grammar for `acpmux machine load --watch` (`acpmux::host_load_watch::Lines`).
#[derive(Debug, Clone, Copy, PartialEq, clap::Args)]
pub struct HostLoadLinesArgs {
    /// Memory available under this share of the total: a `warn` event.
    #[arg(long, default_value_t = host_load_watch::MEM_WARN)]
    pub mem_warn: f64,
    /// Memory available under this share of the total: a `grow` event.
    #[arg(long, default_value_t = host_load_watch::MEM_GROW)]
    pub mem_grow: f64,
    /// CPU busy share at or over which, with a run queue over the vCPU count, CPU is saturated.
    #[arg(long, default_value_t = host_load_watch::CPU_BUSY)]
    pub cpu_busy: f64,
    /// Seconds CPU must stay saturated before the `saturated` event.
    #[arg(long, default_value_t = host_load_watch::CPU_HOLD_SECS)]
    pub cpu_hold_secs: u64,
    /// Free disk under this share of the disk: a `low` event.
    #[arg(long, default_value_t = host_load_watch::DISK_FRACTION)]
    pub disk_fraction: f64,
    /// Free disk under this many bytes: a `low` event.
    #[arg(long, default_value_t = host_load_watch::DISK_BYTES)]
    pub disk_bytes: u64,
    /// Stalled samples, of the last `STALL_WINDOW`, that make a memory `stall`.
    #[arg(long, default_value_t = host_load_watch::STALL_SAMPLES)]
    pub stall_samples: u32,
    /// Refaulted pages per sample that count as a stalled sample.
    #[arg(long, default_value_t = host_load_watch::REFAULT_PAGES)]
    pub refault_pages: u64,
    /// Milliseconds between samples.
    #[arg(long, default_value_t = host_load_watch::INTERVAL_MS)]
    pub interval_ms: u64,
}

impl From<HostLoadLinesArgs> for host_load_watch::Lines {
    fn from(a: HostLoadLinesArgs) -> Self {
        Self {
            mem_warn: a.mem_warn,
            mem_grow: a.mem_grow,
            cpu_busy: a.cpu_busy,
            cpu_hold_secs: a.cpu_hold_secs,
            disk_fraction: a.disk_fraction,
            disk_bytes: a.disk_bytes,
            stall_samples: a.stall_samples,
            refault_pages: a.refault_pages,
            interval_ms: a.interval_ms,
        }
    }
}

/// Clap grammar for `acpmux worktree add` (`acpmux::cli::worktree_add::AddArgs`).
#[derive(clap::Args, Debug, PartialEq, Eq)]
pub struct WorktreeAddArgs {
    /// The worktree's name: its folder, and `cmux/<name>` is its branch.
    pub name: String,
    /// The ref or commit a new branch starts at (default: the current branch).
    #[arg(long)]
    pub base: Option<String>,
    /// Share these folder names instead of node_modules, .venv and target (repeatable).
    #[arg(long = "share")]
    pub share: Vec<String>,
    /// Share nothing: only the checkout.
    #[arg(long)]
    pub no_share: bool,
}

impl From<WorktreeAddArgs> for acpmux::cli::worktree_add::AddArgs {
    fn from(a: WorktreeAddArgs) -> Self {
        Self { name: a.name, base: a.base, share: a.share, no_share: a.no_share }
    }
}

/// Clap `ValueEnum` wrapper for `acpmux::memory_mount::Scope`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, clap::ValueEnum)]
pub enum MemoryScopeArg {
    Private,
    Team,
}

impl From<MemoryScopeArg> for acpmux::memory_mount::Scope {
    fn from(s: MemoryScopeArg) -> Self {
        match s {
            MemoryScopeArg::Private => Self::Private,
            MemoryScopeArg::Team => Self::Team,
        }
    }
}

/// Clap `ValueEnum` wrapper for `acpmux::memory_mount::link::Harness`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum MemoryHarnessArg {
    Claude,
    Codex,
    AgentMemory,
}

impl From<MemoryHarnessArg> for acpmux::memory_mount::link::Harness {
    fn from(h: MemoryHarnessArg) -> Self {
        match h {
            MemoryHarnessArg::Claude => Self::Claude,
            MemoryHarnessArg::Codex => Self::Codex,
            MemoryHarnessArg::AgentMemory => Self::AgentMemory,
        }
    }
}
