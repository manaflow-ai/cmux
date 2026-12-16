    /// The daemon: run, status, start, restart, shutdown (also stop), config, harnesses, reload, models, schema.
    #[command(subcommand, aliases = aliases::DAEMON)]
    Daemon(DaemonCmd),
    /// cmux Computer Use for one agent session: an MCP stdio server
    /// (agent_tools.rs registers it; not for people; see `cmux computer-use`).
    #[command(hide = true)]
    ComputerUseMcp,
    /// The agent's request_secret and run_with_secret tools: an MCP stdio
    /// server for one agent session (agent_tools.rs registers it; not for people).
    #[command(hide = true)]
    SecretMcp,
    /// The agent's offer_session tool: an MCP stdio server for one agent
    /// session (agent_tools.rs registers it; not for people).
    #[command(hide = true)]
    OfferMcp,
    /// The agent's sub-session tools (start_session and the rest): an MCP
    /// stdio server for one agent session (agent_tools.rs registers it; not for people).
    #[command(hide = true)]
    SubsessionMcp,
    /// The agent's forum tools (announce, rules, ack): an MCP stdio server
    /// for one agent session (agent_tools.rs registers it; not for people).
    #[command(hide = true)]
    ForumMcp,
    /// The agent's Cloud repository tools (this_folder, list_repos and add_repo), only on Cloud machines.
    #[command(hide = true)]
    RepoMcp,
    /// cmux's hosted MCP server with the signed-in person's tools (GitHub connectors, their own
    /// remote MCP servers): an MCP stdio server agent_tools.rs registers (not for people).
    #[command(hide = true)]
    HostedMcp,
    /// GitHub's own MCP server through the team's cmux GitHub connection, on a cmux Cloud
    /// machine: an MCP stdio server agent_tools.rs registers (not for people).
    #[command(hide = true)]
    GithubMcp,
    /// The agent's tools to message other sessions and read them (send, ls, last, info): an
    /// MCP stdio server for one agent session (agent_tools.rs registers it; not for people).
    #[command(hide = true)]
    AcpmuxMcp,
    /// The inbox relay for the Claude Code session that starts it, as an MCP stdio server with no
    /// tools (`claude_inbox_relay.rs`): acpmux's messages into that session come from its own
    /// child, so the session does not hold them (not for people).
    #[command(hide = true)]
    InboxRelay,
    /// acpmux's own agent tool servers (secrets, offers, sub-sessions, forum, acpmux) in one
    /// MCP stdio process for one agent session: `cmux mcp serve` runs it once per chat
    /// (tools_mcp.rs; not for people).
    #[command(hide = true)]
    ToolsMcp,
    // Old spellings, kept working but hidden from help. `events`, `log` and `logs` are what an
    // agent guesses for a session's events (Leo, 2026-11-21: "your thing should also be
    // acceptable input"): they run this, and say it is `session tail`.
    #[command(hide = true, aliases = aliases::TAIL)]
    Tail {
        session: String,
        #[arg(long, short = 'n', visible_alias = "tail", default_value_t = 50)]
        last: u64,
        #[arg(long, short)]
        follow: bool,
        #[arg(long)]
        since: Option<String>,
    },
    #[command(hide = true)]
    TagCmd {
        session: String,
        assignments: Vec<String>,
        #[arg(long)]
        remove: Vec<String>,
        #[arg(long)]
        ttl: Option<u64>,
    },
    #[command(hide = true)]
    UnsettleCmd { session: String },
    #[command(hide = true)]
    SessionSearch(crate::cli::session_search::SearchArgs),
    #[command(hide = true)]
    RulesCmd {
        session: String,
        rules: Option<String>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    LimitsCmd {
        session: String,
        #[arg(long)]
        max: Option<u32>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    TurnCapCmd {
        session: String,
        #[arg(long)]
        minutes: Option<u64>,
        #[arg(long)]
        off: bool,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true, subcommand)]
    QueueCmd(crate::cli::session_queue::QueueCmd),
    #[command(hide = true)]
    SessionInboxCmd(SessionInboxTarget),
    #[command(hide = true)]
    Schema,
    #[command(hide = true)]
    Models {
        #[arg(long)]
        refresh: bool,
    },
    /// A Cloud machine: make the reserved folder of its first home chat and warm an agent in it
    /// (`hub/pool/reserved.rs`). The Cloud app runs it right after keying a spare machine.
    #[command(name = "warm-home", hide = true)]
    WarmHome(crate::cli::warm_home::WarmHomeArgs),
    /// The harnesses and models this machine's person used in the last week (newest first, at
    /// most 4), as `warm-home --shape` takes them: the Cloud app reads them on the Mac and warms
    /// a spare of each on the person's Cloud machine.
    #[command(name = "spare-shapes", hide = true)]
    SpareShapes,
    #[command(hide = true)]
    Info {
        session: String,
        #[arg(long, value_name = "FIELD[,FIELD…]")]
        fields: Option<String>,
    },
    #[command(hide = true)]
    Cancel { session: String },
    #[command(hide = true, aliases = aliases::KILL)]
    Kill {
        session: String,
        #[arg(long)]
        purge: bool,
        /// With `--purge`: delete now, with no grace to restore it.
        #[arg(long, requires = "purge")]
        now: bool,
        /// With `--purge`: also when other machines hold a copy of the same session id.
        #[arg(long, requires = "purge")]
        all_hosts: bool,
        /// Set from `session stop --if-idle`; the hidden spelling takes no condition.
        #[arg(skip)]
        condition: StopIf,
        #[command(flatten)]
        close: CloseArgs,
    },
    /// `session undelete`.
    #[command(hide = true)]
    Undelete { session: String },
    /// `session deleted`.
    #[command(hide = true)]
    Deleted,
    #[command(hide = true)]
    RestartAgent { session: String, cwd: Option<std::path::PathBuf> },
    #[command(hide = true)]
    RouteDeath {
        session: Option<String>,
        facts: Option<PathBuf>,
        #[arg(long)]
        show_facts: bool,
    },
    #[command(hide = true)]
    PauseAgent { session: String },
    #[command(hide = true)]
    WakeAgent { session: String },
    #[command(hide = true)]
    PlaceSession(PlaceSessionArgs),
    // Built only by flattening `session hold` / `session release`; its fields carry no #[arg], so it
    // is no subcommand of its own (clap's debug build refused the positional `held` switch).
    #[command(skip)]
    SessionHold {
        session: Option<String>,
        held: bool,
        fleet: bool,
        allow: Vec<String>,
        set_allow: Option<Vec<String>>,
        reason: Option<String>,
        status: bool,
        hold_for: Option<String>,
        thaw_order: Option<Vec<String>>,
    },
    #[command(hide = true)]
    ResumeQueue {
        session: String,
        #[arg(long)]
        open: bool,
    },
    #[command(hide = true)]
    InboxDigest {
        session: String,
        #[arg(long)]
        dry_run: bool,
    },
    #[command(hide = true, aliases = aliases::RENAME)]
    Rename {
        session: String,
        new_name: String,
        /// Rename the spoken handle.
        #[arg(long)]
        handle: bool,
        /// With --handle: set the icon too (as `acpmux icon`).
        #[arg(long, requires = "handle")]
        icon: Option<String>,
    },
    /// Set the icon every surface draws for a session (tab, sidebar row, lists, chat header, a
    /// message's sender): one emoji, an SF Symbol (`leaf.fill`, `sf:NAME`), an agent mark
    /// (`claude`), an .svg/.png/.ico file, or a URL (an image, or a site whose favicon it takes).
    /// `none` clears it; no ICON prints it. `@` is the session this shell runs in: an agent sets
    /// its own icon with no one's leave.
    #[command(
        after_help = "Examples:\n  acpmux icon @ 🥭\n  acpmux icon @ sf:leaf.fill\n  acpmux icon @ ./mark.svg\n  acpmux icon @ https://github.com\n  acpmux rename @ Mango --handle --icon 🥭\n  acpmux icon @ none"
    )]
    Icon { session: String, icon: Option<String> },
    /// A frame of the chat's page now, kept in its running turn's frames strip (cmuxterm-hq RFD
    /// 0152): `--built SOURCE` says a `cmux live` loop's build is in place (`rust`, `swift`,
    /// `chromium`, `web`), so the frame shows the swapped build, not the save before it. `@` is the
    /// chat this shell runs in. `--tree PATH`: the loop's checkout; every chat whose running turn
    /// worked in it gets the frame too, and outside a chat (`@` with no `ACPMUX_SESSION_ID`) only
    /// they do. No running turn: nothing is taken.
    #[command(
        hide = true,
        after_help = "Examples:\n  acpmux frame @ --built rust\n  acpmux frame @ --built swift --tree ~/src/cmux"
    )]
    Frame {
        #[arg(default_value = "@")]
        session: String,
        #[arg(long, value_name = "SOURCE")]
        built: String,
        #[arg(long, value_name = "PATH")]
        tree: Option<std::path::PathBuf>,
    },
    /// Make a session the successor of sessions that died or moved (a rotation, a restart under a
    /// new name, a move): a message to one of them reaches it, here and through the mesh hub.
    /// Each name it takes over keeps the names that one answered to.
    #[command(
        after_help = "Examples:\n  acpmux succeed old-host/old-lane\n  acpmux succeed --session lane-b lane-a"
    )]
    Succeed {
        /// The session that takes over (default: the one this shell runs in).
        #[arg(long, default_value = "@")]
        session: String,
        /// `HOST/NAME`, or a NAME on this machine.
        #[arg(required = true)]
        names: Vec<String>,
    },
    /// Role addresses a session answers to: `goal:SLUG`, `area:NAME`, `topic:NAME`. A message
    /// to one reaches the session that claimed it last, here and through the mesh hub.
    Role {
        #[command(subcommand)]
        cmd: RoleCmd,
    },
    /// Give a Claude Code session acpmux did not start (the Claude desktop app's Code tab, a
    /// terminal `claude`) a stable name others send to: `cli/register.rs` has the whole help.
    #[command(
        long_about = crate::cli::register::LONG_ABOUT,
        after_help = crate::cli::register::EXAMPLES
    )]
    Register(crate::cli::register::RegisterArgs),
    #[command(hide = true)]
    DetachParent { session: String },
    #[command(hide = true)]
    Fork {
        session: String,
        #[arg(long, short)]
        name: Option<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        /// Fork even when this host refuses new sessions (disk under its floor; max_lanes only warns).
        #[arg(long)]
        force_admit: bool,
        /// Continue on another harness (a family or profile): the fork's agent gets the chat's
        /// conversation with its first prompt.
        #[arg(long)]
        harness: Option<String>,
        /// The model the fork runs, on --harness or the chat's own harness (MODEL or
        /// HARNESS/MODEL). A model the harness does not list fails the fork.
        #[arg(long, short)]
        model: Option<String>,
    },
    #[command(hide = true)]
    Set { session: String, assignment: String },
    #[command(hide = true)]
    Allow {
        session: String,
        option: Option<String>,
        #[arg(long)]
        standing_grant: bool,
    },
    #[command(hide = true)]
    Deny { session: String },
    #[command(hide = true)]
    Answer {
        session: String,
        #[arg(long = "answer", value_name = "QUESTION=CHOICE")]
        answer: Vec<String>,
    },
    #[command(hide = true)]
    Place {
        session: String,
        #[arg(long)]
        on: String,
        #[arg(long)]
        reason: Option<String>,
        #[arg(long)]
        wait: bool,
    },
    #[command(hide = true)]
    Export {
        session: String,
        #[arg(long)]
        dest: Option<PathBuf>,
    },
    #[command(hide = true)]
    Import {
        path: PathBuf,
        #[arg(long, short)]
        name: Option<String>,
    },
    /// `session move`'s flat form, also typed as `acpmux move-sessions`: the same grammar, one
    /// struct, so the two spellings cannot drift apart again.
    #[command(hide = true)]
    MoveSessions(MoveSessionsArgs),
    /// `session rebalance`'s flat form.
    #[command(hide = true)]
    Rebalance(RebalanceArgs),
    #[command(hide = true)]
    Transfer {
        session: String,
        #[arg(long)]
        to: PathBuf,
        #[arg(long)]
        cwd: Option<String>,
        #[arg(long, short)]
        name: Option<String>,
        #[arg(long)]
        interrupt: bool,
        #[arg(long)]
        after_turn: bool,
    },
    #[command(hide = true)]
    Harnesses,
    #[command(hide = true)]
    Reload,
    #[command(hide = true)]
    Retention(RetentionArgs),
    #[command(hide = true)]
    HistoryDelete(HistoryDeleteArgs),
    #[command(hide = true)]
    HistoryOffload(HistoryOffloadArgs),
    #[command(hide = true)]
    Lifecycle(LifecycleArgs),
    #[command(hide = true)]
    TranscriptOffload(TranscriptOffloadArgs),
    #[command(hide = true)]
    Status {
        #[arg(long)]
        show_token: bool,
    },
    /// `daemon start`: status, starting a daemon first when none runs.
    #[command(hide = true)]
    DaemonStart {
        #[arg(long)]
        person_key_fd: Option<i32>,
        #[arg(long)]
        show_token: bool,
    },
    /// `daemon enroll`: give the running daemon the person key (the VM provisioning exec).
    #[command(hide = true)]
    DaemonEnroll { person_key_fd: i32 },
    #[command(hide = true)]
    DaemonRestart,
    #[command(hide = true)]
    DaemonExpectRelaunch { within: u64, reason: String },
    /// `daemon stats`: the busiest callers or methods over a recent window.
    #[command(hide = true)]
    DaemonStats {
        #[arg(long, value_enum, default_value_t)]
        by: crate::cli::daemon_stats::By,
        #[arg(long, value_enum, default_value_t)]
        sort: crate::cli::daemon_stats::Sort,
        #[arg(long, default_value = "60s")]
        since: String,
        #[arg(long, default_value_t = 20)]
        top: usize,
    },
    /// `daemon heap-dump`: the running daemon's sampled heap profile.
    #[command(hide = true)]
    DaemonHeapDump {
        #[arg(long)]
        start: Option<usize>,
        #[arg(long)]
        stop: bool,
        #[arg(long, default_value_t = 15)]
        top: usize,
    },
    /// `daemon felt`: the felt-latency histograms (the net graph).
    #[command(hide = true)]
    DaemonFelt,
    /// `daemon watchdog-hold`: hold the daemon's systemd watchdog for a pause.
    #[command(hide = true)]
    DaemonWatchdogHold,
    /// `daemon placement`: one tailnet placement update.
    #[command(hide = true)]
    DaemonPlacement { message: String },
    /// `daemon prune`: clear dead daemons' records (a dry run unless `apply`).
    #[command(hide = true)]
    DaemonPrune {
        #[arg(long)]
        apply: bool,
    },
    #[command(hide = true)]
    DaemonService {
        #[command(subcommand)]
        action: crate::daemon_service::ServiceAction,
    },
    /// App sign-out: clear peer tails without starting an agent or daemon.
    #[command(hide = true, name = "__clear-peer-snapshots")]
    ClearPeerSnapshots,
    #[command(hide = true, aliases = aliases::SHUTDOWN)]
    Shutdown {
        /// Accepted for callers of older builds; hosted agents keep running anyway.
        #[arg(long, hide = true, conflicts_with = "end_agents")]
        keep_agents: bool,
        /// Signal service restart to clients while stopping for an external updater.
        #[arg(long, conflicts_with = "end_agents")]
        restart: bool,
        /// End every agent process too, hosted agents and their hosts included.
        #[arg(long)]
        end_agents: bool,
    },
    #[command(hide = true)]
    Config {
        #[arg(long)]
        show_token: bool,
        /// Set a daemon host-wide setting as KEY=VALUE (for example,
        /// `permissions.default=yolo` (yolo, standard, ask or default) for the
        /// permission mode every new chat starts in, `permissions.codex=ask` for
        /// one harness, `session.memory_mb=6144`, `session.swap_mb=2048`,
        /// `session.tasks_max=8192`, `session.sessions_tasks_max=131072`,
        /// `session.cpu_class=background`, `remote_daemon=127.0.0.1:PORT` or
        /// `lane_gh_broker=~/.cache/lane-gh-broker/broker.sock`, or on a lane machine
        /// `lane_gh_carrier=OWNER[,OWNER...]` for lane-gh over the carrier, off by default). A value the
        /// daemon would refuse to start with is refused and config.json is left as it was:
        /// `transport.wireguard=true` needs `transport.wireguardStatic` in config.json first.
        /// The hub carrier (`cmux remote ... --via-machine`) needs no setting here: a joined
        /// machine runs it on its node key.
        #[arg(long, value_name = "KEY=VALUE")]
        set: Option<String>,
    },
    #[command(hide = true)]
    DaemonRun {
        #[command(flatten)]
        args: DaemonRunArgs,
    },
    /// `daemon handoff-check`: the build and the restart handoff this binary takes.
    #[command(hide = true)]
    DaemonHandoffCheck,
