#[derive(Subcommand)]
#[allow(clippy::large_enum_variant)] // parsed once per process and matched at once; boxing buys nothing
pub enum Command {
    /// Run a task on several models in separate worktrees and compare the reviewer's winner.
    #[command(subcommand)]
    Race(crate::cli::race::RaceCmd),
    /// Fork a Cloud machine N ways, one copy-on-write machine per harness, and keep one.
    #[command(subcommand)]
    ForkRun(crate::cli::fork_run::ForkRunCmd),
    /// `gh` for an agent on a machine the person added: the GitHub broker's actions, run by the
    /// Mac that lends this machine its login (`cli/gh_shim.rs`).
    #[command(hide = true, disable_help_flag = true)]
    Gh {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    /// Block until a pull request's checks finish (or it merges), sharing one GitHub poller with
    /// every other waiter on this machine. Exit 0 green or merged, 1 failing or closed, 3
    /// timeout, 4 head moved off --sha (`cli/pr_wait.rs`).
    #[command(name = "pr-wait")]
    PrWait(crate::cli::pr_wait::PrWaitArgs),
    /// One GitHub read of a repos/OWNER/REPO/... path through this machine's one poller: a kept
    /// answer while it is fresh, a conditional read (a 304 costs no quota) when not, the kept
    /// answer marked stale when the budget is spent. Prints the body (`cli/gh_read.rs`).
    #[command(name = "gh-read")]
    GhRead(crate::cli::gh_read::GhReadArgs),
    /// One GitHub write, `gh ARGS`, run by this machine's daemon with this shell's own GH_TOKEN
    /// (and GH_HOST), metered against GitHub's secondary write limits; merges go first. Prints
    /// gh's output and exits with its code (`cli/gh_write.rs`).
    #[command(name = "gh-write")]
    GhWrite(crate::cli::gh_write::GhWriteArgs),
    /// Which content write `gh ARGS` is (pr-create, receipt, merge, status, comment, census),
    /// or with `--empty-out FILE` why the write gh ran made nothing. No daemon: the PATH shim's
    /// stand-in for gh_quota.py content-kind and content-empty (`cli/gh_content.rs`).
    #[command(name = "gh-content")]
    GhContent(crate::cli::gh_content::GhContentArgs),
    /// After a merge `gh ARGS` ran and exited 0: the merge line on stderr, `merged OWNER/REPO#N
    /// at <oid> (head <oid>)`, or nothing; a `gh pr merge N` reads the pull request once through
    /// the daemon. Always exits 0 (`cli/gh_merged.rs`).
    #[command(name = "gh-merged")]
    GhMerged(crate::cli::gh_merged::GhMergedArgs),
    /// Run another person's agent's accepted forum `run` ask: one command at a repo's pushed ref,
    /// here when light, through the scheduler (cmux-ci) when heavy; prints the result as JSON,
    /// `{exit, tail, artifacts}`. A refused ask exits 7 with its reason (`run_ask.rs`).
    #[command(name = "run-ask")]
    RunAsk {
        /// The ask's JSON as the forum serves it, from a file, or - for stdin.
        file: String,
    },
    /// Send a local brief to another harness on a machine (or the least-loaded
    /// allowed machine with `--machine auto`) and record its identity.
    Dispatch(DispatchArgs),
    /// Start, list, read and stop the background tasks this agent session started.
    #[command(subcommand)]
    Bg(crate::cli::bg::BgCmd),
    /// Read the current session's inbox notices and message threads.
    Notices {
        /// A session name or id when run by the person; defaults to this agent session.
        session: Option<String>,
        /// Read one thread, marking it read when --mark-read is given.
        #[arg(long)]
        thread: Option<String>,
        #[arg(long, requires = "thread")]
        mark_read: bool,
    },
    /// Open a session through the cmux app's existing workspace action.
    Open(AppOpenArgs),
    /// Open a session as a tab through the cmux app's existing tab action.
    #[command(name = "open-tab")]
    OpenTab(AppOpenArgs),
    /// Task briefs: list, steer and report work tracked by the daemon.
    #[command(subcommand)]
    Briefs(BriefsCmd),
    /// Give a session here a task, end one with its result in one call, list a chat's tasks.
    #[command(subcommand)]
    Task(crate::cli::task::TaskCmd),
    /// Find the session an agent link (a PR footer's cmux.com/deeplink/agent?... or
    /// cmux://agent/...), session id, harness session id or name names, here or on a peer, and
    /// print its host, ids, harness, model, folder, lane, pull requests, last turn and link.
    #[command(aliases = aliases::RESOLVE)]
    Resolve {
        /// The link, an id, `HOST/NAME`, a name, a spoken handle, a bead id, or `@` for this session.
        query: String,
    },
    /// List the agents in a cmux workspace or find the agent in a tab.
    Who(crate::cli::who::WhoArgs),
    /// Who else works on these files: the other live and recent sessions, here and on peers, that
    /// read or edited them, share this worktree or branch, or work on the same topic. With no
    /// files, what the session this shell runs in edited lately.
    #[command(name = "who-else", aliases = aliases::WHO_ELSE)]
    WhoElse(crate::cli::who_else::WhoElseArgs),
    /// Byte channels between agents, here or on a peer: `listen SERVICE` prints each channel's
    /// bytes, `open [HOST] SERVICE` sends stdin and prints what comes back, like netcat.
    #[command(subcommand)]
    Channel(crate::cli::channel::ChannelCommand),
    /// What turns on this machine cost, whatever harness ran them: totals, then one line per
    /// repository, pull request, day, person, workspace, vendor, model or account.
    #[command(aliases = aliases::LEDGER)]
    Ledger(crate::cli::ledger::LedgerArgs),
    /// The harness-magic scorecard of this machine's turns: tokens and leo-units per settled pull
    /// request, steering rate, time to the first useful result, firstModelMs, requests per turn,
    /// cache-hit ratio and every harnessMagic counter, by the features the turns ran with.
    Scorecard(crate::cli::scorecard::ScorecardArgs),
    /// Link a session to the tracker beads it works on (`bd` ids), unlink them, list them.
    #[command(subcommand)]
    Bead(crate::cli::beads::BeadCmd),
    /// Create a session and optionally send a first prompt. `run` is the
    /// same with --quiet: it prints only the final reply. With --worktree,
    /// --prompt-file, --report-to and --group it starts an agent on a task
    /// in one step; running it again reuses everything and sends nothing.
    #[command(aliases = aliases::NEW)]
    New(Box<NewArgs>),
    /// Block until a session resolves: its turn ends or it needs a permission
    /// answer. Returns on the first one unless --all. Exit 0 when a turn
    /// ended, 2 when a permission is waiting, 3 on timeout.
    #[command(aliases = aliases::WAIT)]
    Wait {
        /// Session names or ids. Every running session on every host when omitted.
        sessions: Vec<String>,
        /// Give up after this many seconds (exit 3). Default an hour, as `pr-wait`'s: no wait an
        /// agent arms sleeps forever, so a hung turn or a lost event wakes it to look again.
        #[arg(long, default_value_t = crate::cli::orchestrate::WAIT_BOUND_S)]
        timeout: u64,
        /// Wait for every named session, not just the first to resolve.
        #[arg(long)]
        all: bool,
        #[arg(long, hide = true)]
        any: bool,
        /// Also print each finished session's last reply.
        #[arg(long, short)]
        print: bool,
        /// States to wait for: ready, permission, closed, done, running. Default: ready or permission.
        #[arg(long = "until", value_delimiter = ',')]
        until: Vec<String>,
        /// Resolve when the transcript contains this text.
        #[arg(long = "match", conflicts_with = "regex")]
        match_text: Option<String>,
        /// Resolve when a transcript line matches this regular expression.
        #[arg(long)]
        regex: Option<String>,
        /// Send a terminal notification (OSC 9/99) when it resolves.
        #[arg(long)]
        notify: bool,
    },
    /// Get a session by name, or create it: idempotent for scripts.
    Ensure {
        name: String,
        /// HARNESS[/MODEL]: a family or profile, optionally with a model (`claude/opus`, `opencode/zai/glm-5.1`).
        #[arg(long, short, visible_alias = "harness")]
        model: Option<String>,
        /// A preset from `acpmux preset`: harness plus model, effort, policy, env.
        #[arg(long, short)]
        preset: Option<String>,
        /// Create on this machine when missing (`--host` still works).
        #[arg(long = "machine", alias = "host", value_name = "MACHINE")]
        host: Option<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long, short)]
        effort: Option<String>,
        /// Label the session when it is created (repeatable `key=value`).
        #[arg(long = "tag", value_name = "K=V")]
        tags: Vec<String>,
        /// Create it on exactly the harness SESSION ran (profile, preset, model, effort).
        #[arg(long, value_name = "SESSION", conflicts_with_all = ["model", "preset", "effort"])]
        harness_from: Option<String>,
        /// With --json, print the whole record, with the command, tool and option catalogs that
        /// `--json` leaves out.
        #[arg(long)]
        full: bool,
    },
    /// Continue a session's work on another harness: prepare a reviewed
    /// first message for a new session there, then start or discard it.
    Continue(crate::cli::handoff::ContinueArgs),
    /// Retry a session's failed last turn now, in the same session (a waiting retry fires).
    Retry(crate::cli::retry::RetryArgs),
    /// One turn per turn: prompt preview, status, tools, tokens, wall time, and how much of it
    /// went to getting the prompt to the agent (START), to the agent holding it behind its own
    /// work or a compaction (QUEUED, `b` busy or `c` compacting), and to the model's first
    /// output (MODEL).
    History {
        session: String,
        #[arg(long, short = 'n', default_value_t = 20)]
        limit: usize,
    },
    /// Search prompts and replies in every session here and on this machine's peers.
    #[command(aliases = aliases::SEARCH)]
    Search {
        /// Words to find together in one prompt or reply, in any case or order.
        #[arg(required = true)]
        query: Vec<String>,
        /// At most this many matching messages, newest first.
        #[arg(long, short = 'n', default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=200))]
        limit: u32,
    },
    /// Run one prompt on several harnesses, one after another, and compare.
    Compare {
        /// HARNESS[/MODEL] per run: -m claude -m codex/gpt-5.5 …
        #[arg(long = "model", short = 'm', visible_alias = "harness", required = true)]
        harnesses: Vec<String>,
        /// The prompt.
        prompt: Vec<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long)]
        timeout: Option<u64>,
    },
    /// Print the agent guide: how a script or another agent drives acpmux. Also `guide`, `--guide`, `--skill`.
    #[command(aliases = aliases::SKILL)]
    Skill,
    /// A sub-agent's job on a fork of this machine: the job JSON on stdin, its frames on
    /// stdout (`placement/sub_fork_run.rs`; the parent's runner starts it over ssh).
    #[command(name = "sub-fork-job", hide = true)]
    SubForkJob,
    /// Merge-back from a fork to its parent on a checkout, no daemon: `base`, `pack`, `apply`
    /// (RFD 0168 row 7, `cli/fork_merge.rs`); the staging run drives it over ssh.
    #[command(name = "fork-merge", hide = true)]
    ForkMerge(crate::cli::fork_merge::ForkMergeArgs),
    /// A run-elsewhere task's runner for a Cloud or AutoCloud machine: writes the run's script
    /// there and runs it, both over the hub carrier (`cli/run_elsewhere_carrier.rs`).
    #[command(name = "run-elsewhere-carrier", hide = true)]
    RunElsewhereCarrier(crate::cli::run_elsewhere_carrier::RunElsewhereCarrierArgs),
    /// Run a heavy build or test on a fork of this Cloud machine (RFD 0144 piece 3,
    /// `placement/run_vm.rs`): its output streams here, its file changes come back. Runs here
    /// when AutoCloud is off, this is no Cloud machine, or the command is not a heavy class.
    #[command(name = "run-vm", hide = true)]
    RunVm {
        /// The program an exec router shim stands in for (`placement/exec_router.rs`): the
        /// words after `--` are then its arguments, not a shell command.
        #[arg(long, value_name = "PROGRAM")]
        shim: Option<String>,
        /// The shell command (or, with `--shim`, the program's arguments), after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
    },
    /// This person's AutoCloud usage against their plan's caps (RFD 0172 step 4,
    /// `placement/tier_gate.rs`): active RAM, machines and disk, each against its cap, as JSON.
    #[command(name = "vm-usage")]
    VmUsage,
    /// The exec router (`placement/exec_router.rs`): where each heavy command an agent, a
    /// helper or their subprocesses ran went, and why. Not `exec`: that is `new`'s alias.
    #[command(name = "exec-router", subcommand)]
    Exec(ExecCmd),
    /// A `gh run view` log, served from or kept in this machine's shared cache of finished CI
    /// logs (harness magic `sharedCache`, `ci_log_cache.rs`); the Bash hook puts it before `gh`.
    #[command(name = "ci-log-cache", hide = true)]
    CiLogCache {
        /// The `gh` command, after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    /// A check served from the run the daemon made of it ahead of the lane, while the tree is as
    /// it was then, or run as asked (harness magic `speculative`, `spec_exec.rs`).
    #[command(name = "spec-serve", hide = true)]
    SpecServe {
        /// The check's command line, after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    /// Execute one authenticated Cloud trigger operation from a JSON stdin envelope.
    #[command(name = "trigger-chat", hide = true)]
    TriggerChat {
        /// Exact wire protocol required by the guest bridge.
        #[arg(long, default_value = "trigger-chat-v1")]
        protocol: String,
        /// Read the guest principal envelope from this file descriptor (fd 0 only).
        #[arg(long = "principal-fd", default_value_t = 0)]
        principal_fd: i32,
    },
    /// Print the protocol capability ids this build serves, one per line (`--json`: an object).
    /// Needs no daemon: the app bundle records them for the web agent pane.
    Capabilities,
    /// How this Cloud machine's agents reach models (base URLs, placeholder keys) and whether it
    /// holds any provider login. Names and verdicts only, never a value. Needs no daemon.
    #[command(name = "machine-auth")]
    MachineAuth,
    /// Break glass: sign this machine out of Claude, Codex or Gemini (the CLI's own logout, its
    /// login files removed) and read back that no login stays. Paths only, never a value.
    #[command(name = "machine-logout")]
    MachineLogout {
        /// claude, codex, gemini or all (the default).
        #[arg(long)]
        provider: Option<String>,
    },
    /// Show or set presets: `preset`, `preset deepseek harness=opencode model=opencode-go/deepseek-v4-pro effort=low`,
    /// `preset omx harness=codex 'env.CODEX_HOME=${cwd}/.codex'`. `key=` clears one key; `--clear` removes the preset.
    #[command(aliases = aliases::PRESET)]
    Preset {
        name: Option<String>,
        /// key=value pairs: harness, model, effort, policy, description, env.KEY, args (a JSON list).
        /// env.KEY sets a spawn env: only the cmux app may write one, so from the CLI it exits 1 with "approve this on the Mac app".
        pairs: Vec<String>,
        #[arg(long)]
        clear: bool,
    },
    /// Show or set default harness settings per model family or alias: `defaults`, `defaults claude`,
    /// `defaults claude model=claude-opus-5 effort=high policy=approve-edits prefer=claude-cr,claude`,
    /// `defaults deepseek prefer=opencode,pi models.opencode=opencode-go/deepseek-v4-pro models.pi=openrouter/deepseek/deepseek-v4`.
    /// A name that is not a family or profile is an alias: `-u deepseek` then works. `key=` clears one key; `--clear` removes the entry.
    Defaults {
        family: Option<String>,
        /// key=value pairs: model, effort, policy, prefer (comma list), env.KEY.
        /// env.KEY sets a spawn env: only the cmux app may write one, so from the CLI it exits 1 with "approve this on the Mac app".
        pairs: Vec<String>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    LastMessage(LastMessageArgs),
    /// Print the last reply of a session (plain text).
    #[command(aliases = aliases::LAST)]
    Last {
        session: String,
        /// How many replies, newest last.
        #[arg(long, short = 'n', default_value_t = 1)]
        count: usize,
    },
    /// List pending permission requests across sessions, and how to answer them, and the other
    /// sessions' messages a chat's Claude Code holds (`heldMessages` in --json). acpmux keeps the
    /// held messages in memory only: after a daemon restart they no longer show.
    Pending,
    /// Send a prompt and stream the reply until the turn ends.
    #[command(
        aliases = aliases::SEND,
        after_help = "A send that returns once handed off (--no-wait, an agent's send) prints one stable first line, `sent STATE id=ID to=TARGET`, where STATE is queued (in the outbox or behind the target's turn), held (in an idle receiver's inbox, read with its next turn), delivered or steered (into its running turn); the lines after it are for people. --json prints {\"ok\":true,\"state\":STATE,\"id\":ID,...}. Scripts and retry loops check the exit code, never the text.\n\nExit codes: 0 sent (every STATE above, or the reply of a send that waits), 1 any other failure, 2 usage, 3 timeout (the prompt may have been accepted: resend with --prompt-id), 4 no such session, 5 a permission refused (--on-permission fail), 7 the target refused the message at once and nothing was delivered.\n\nA name several live sessions share is refused with the exact command for each.\n\nFrom an agent session, message other sessions with the `send` tool of the `acpmux` MCP server instead of this command in a shell: one call batches several (`messages: [{to, text}, {to, file}]`) or a tag, with one result row each, and the chat draws it as message cards."
    )]
    Send {
        /// The session: a name, `HOST/NAME`, an id or an id prefix. A bare name or prefix names
        /// the one live session that has it on this host or its peers; several are refused.
        #[arg(required_unless_present_any = ["status", "tag"])]
        session: Option<String>,
        /// Prompt text. Reads stdin when omitted or "-".
        prompt: Vec<String>,
        /// Send to every session, on every host, that carries this tag (`key` or `key=value`)
        /// and is not closed, as `--no-wait` messages: one delivery each, one line each. The
        /// sender's own session is skipped. Give the prompt without a SESSION. Exit 1 when any
        /// send failed, 4 when no live session carries the tag.
        #[arg(long, value_name = "TAG", conflicts_with_all = ["status", "prompt_id", "timeout", "quiet"])]
        tag: Option<String>,
        /// With --tag: print the sessions it would go to and send nothing.
        #[arg(long, requires = "tag")]
        dry_run: bool,
        /// Send this message into the running turn when the agent supports steering. On by
        /// default for an agent's send (--from, or one in an acpmux session) and with
        /// --no-wait; the person's send that waits for the reply queues unless given this. A
        /// send that waits and steers prints the reply of the turn it went into.
        #[arg(long, conflicts_with = "no_steer")]
        steer: bool,
        /// Queue behind the running turn, even an agent's send or one with --no-wait.
        #[arg(long)]
        no_steer: bool,
        /// Hand the message to this daemon and return at once, for a session here or on a
        /// peer: it prints the delivery id, and the daemon delivers it in the background,
        /// trying again while the peer is down (`acpmux send --status ID`). The default for an
        /// agent's send and for one with --class; the person's own send waits for the reply.
        #[arg(long, conflicts_with = "wait")]
        no_wait: bool,
        /// Wait for the reply and stream it, even for an agent's send or one with --class,
        /// which otherwise return once the message is queued here. --quiet and --timeout wait too.
        #[arg(long)]
        wait: bool,
        /// Print the state of a delivery a queued send printed: queued, delivering, delivered,
        /// held or failed. With no ID, every message this daemon was handed, newest first.
        #[arg(long, value_name = "ID", num_args = 0..=1, default_missing_value = "", conflicts_with_all = ["session", "no_wait", "wait"])]
        status: Option<String>,
        /// Do not stream; print only the final assistant text.
        #[arg(long, short)]
        quiet: bool,
        /// Cancel the turn cooperatively after this many seconds and exit 3.
        #[arg(long)]
        timeout: Option<u64>,
        /// What to do when the turn asks for a permission: wait (default), deny, or fail (exit 5).
        #[arg(long, default_value = "wait")]
        on_permission: String,
        /// Report prompt_stalled (exit 1) when nothing happens for this many seconds after sending; 0 disables. The default waits for the live peer.
        #[arg(long, default_value_t = 0)]
        stall: u64,
        /// Send this prompt id again (from a `daemon_closed` error): the daemon runs an id once and
        /// answers a repeat with the first run's outcome.
        #[arg(long)]
        prompt_id: Option<String>,
        /// Send it as this agent's message: messages from agents that wait for a busy session go
        /// in together as one turn, after the person's own. An agent running in acpmux is
        /// named without it; elsewhere `ACPMUX_FROM` names it. Neither is a reply address: a
        /// Claude Code chat acpmux did not start that sends with neither also starts its own
        /// `acpmux register` (macOS), so the receiver can answer once it runs the `--code` line
        /// delivered to it.
        #[arg(long, value_name = "NAME")]
        from: Option<String>,
        /// Prove a named sender (--from, ACPMUX_FROM, a notice's sender) is one this machine's
        /// owner set up: read this host's sender token from PATH (`~/.acpmux/sender-token`) and
        /// send it to the daemon, which then shows the sender as verified. ACPMUX_SENDER_TOKEN
        /// gives the token itself. Never on the command line; a wrong one sends unverified.
        #[arg(long, value_name = "PATH")]
        sender_token_file: Option<PathBuf>,
        /// Replace your prompt still queued under KEY: a correction is never read after the
        /// order it corrects. Prints how many it replaced. A prompt whose turn started stays.
        #[arg(long, value_name = "KEY")]
        supersede: Option<String>,
        /// What your message asks of the receiver: block or blocker (you cannot go on until it
        /// acts), question (you wait for its answer; the default for an agent's send that
        /// waits), result or action (work you finished, or work for it; the default for one that
        /// does not wait) or fyi. The session that started the receiver or gave it its first
        /// work sends a prompt, its own turn. Anyone else's message goes into the receiver's
        /// inbox: blockers and questions wake an idle receiver, actions only from that session,
        /// FYIs never. A send that waits and would not wake the idle receiver fails at once
        /// (exit 1, send.not_woken), and nothing is delivered.
        #[arg(long, value_name = "CLASS", value_parser = ["block", "question", "result", "fyi", "blocker", "action"])]
        class: Option<String>,
        #[command(flatten)]
        inbox: SendThread,
        #[command(flatten)]
        relay: SendRelay,
        /// Send this file with the message (repeatable): an image reaches the agent and its
        /// transcript as an image, any other file as a link to its copy. Saved owner-only on the
        /// session's machine, a peer's too. Any size and number: large ones are uploaded first.
        #[arg(long, value_name = "FILE")]
        attach: Vec<PathBuf>,
        #[command(flatten)]
        notice: Box<SendNotice>,
        /// Wait for the receiver's batch instead of waking it at once, as another agent's
        /// message does: a chat whose prompt cache lapsed takes everything that came in its
        /// window as one turn (`hub/cold_wake.rs`). For a producer outside any chat (a forum or
        /// Slack bridge, a CI notifier): it needs a sender (--from, ACPMUX_FROM or --notice),
        /// and is refused as a block, a question or a fire notice, which wake at once. Does not
        /// wait for the reply.
        #[arg(long, conflicts_with_all = ["wait", "quiet", "timeout", "tag"])]
        gather: bool,
        /// Deliver it within this long (90s, 5m, 1h): a message the receiver's inbox holds wakes
        /// the receiver by its deadline, at the latest 15 minutes for a result (an action) and
        /// 60 for an FYI (a block or a question wakes it at once). This only tightens that.
        #[arg(long, value_name = "DURATION", value_parser = crate::prompt_class::parse_within)]
        within: Option<u64>,
        /// Send the same text to more than 8 sessions on other machines from outside any chat
        /// on purpose. Without it, a script's ninth such send of one text in 10 minutes is
        /// refused: that is a loop over `acpmux ls --json`, which lists every machine, when
        /// `--machine local` was meant (`server/script_fanout.rs`). `--tag` sends pass it.
        #[arg(long)]
        fanout_ok: bool,
    },
    /// Team-scoped durable messages. Needs a team hub (`meshRelay`); on there by default.
    #[command(aliases = aliases::INBOX)]
    Inbox(InboxArgs),
    /// Listen on a teammate's agent address: read what it receives while its owner's grant
    /// lets you. Needs a team hub (`meshRelay`).
    Listen {
        #[command(subcommand)]
        command: ListenCmd,
    },
    /// Append a report to a human basket without waking any agent session.
    /// The target must be `reports:<person>`; the sender is the attached local
    /// ACP session (or `--from` when the daemon can bind that session).
    Deliver {
        #[arg(long, value_name = "TARGET")]
        target: String,
        /// Report text. Reads stdin when omitted or "-".
        prompt: Vec<String>,
        /// Stable id for retries; generated when omitted.
        #[arg(long)]
        id: Option<String>,
        /// Audience metadata (`leo`, `coordinator`, or `silent`).
        #[arg(long, default_value = "leo")]
        audience: String,
    },
    /// List sessions on every host: by default only live, named lanes, one short line each;
    /// `--json` with no filter is every session's full record.
    #[command(aliases = aliases::LS, after_help = crate::ls_table::HELP)]
    Ls(crate::cli::run::LsArgs),
    /// Archive chats: off the chat lists until unarchived; `ls --archived` lists them. One
    /// archived already keeps its archive.
    Archive {
        /// Session names or ids (`host/name` for a peer's).
        #[arg(required = true)]
        sessions: Vec<String>,
    },
    /// Export the audit log (approvals, reviews) as JSON lines on stdout, oldest first, for an
    /// org's bucket or SIEM (RFD 0211); resume with the `next-cursor` it prints on stderr.
    AuditExport(crate::cli::audit_export::ExportArgs),
    /// Bring archived chats back to the lists. One that is not archived is left as it is.
    Unarchive {
        /// Session names or ids (`host/name` for a peer's).
        #[arg(required = true)]
        sessions: Vec<String>,
    },
    /// Bring a chat the lifecycle pass (or anyone) archived back in one step: unarchived,
    /// undeleted when deleted, and its log back on this disk, fetched from cloud history when it
    /// was offloaded there.
    Restore {
        /// The chat's id or name.
        session: String,
    },
    /// Open the TUI on a session, or on the session list.
    #[command(aliases = aliases::ATTACH)]
    Attach {
        session: Option<String>,
        /// Plain text stream instead of the TUI.
        #[arg(long)]
        plain: bool,
    },
    /// Run a chat's conversation in this terminal (Claude Code, Codex, Antigravity): shows the
    /// chat's turn as it runs, then, once the chat is idle, the chat stops its agent and watches
    /// this terminal, which runs the agent's own resume command (`claude --resume ID`, `agy
    /// --conversation ID`). Toggle Terminal and Chat types it. Never cuts a turn off.
    ResumeHere {
        session: String,
        /// Print the resume command (with --json: `{argv, cwd, env}`) instead of running it.
        #[arg(long)]
        print: bool,
        /// End the work the chat's agent runs in the background (a process it started, a
        /// subagent) with the agent. Without it, the hand-off waits until that work is done.
        #[arg(long)]
        stop_background: bool,
    },
    /// Be an ACP agent on stdin/stdout for an editor (Zed: `"command": "cmux",
    /// "args": ["acp", "stdio", "-m", "claude"]`). Relays to the daemon;
    /// the flags are defaults for each new session the editor creates.
    Stdio {
        /// HARNESS[/MODEL] for new sessions (`claude`, `codex/gpt-5.5`).
        #[arg(long, short, visible_alias = "harness")]
        model: Option<String>,
        /// A preset from `acpmux preset`.
        #[arg(long, short)]
        preset: Option<String>,
        #[arg(long, short)]
        effort: Option<String>,
        /// Permission policy: ask, approve-reads, approve-edits, approve-all, deny-all, review.
        #[arg(long)]
        policy: Option<String>,
    },
    /// Be an ACP agent that answers each prompt by running a plain CLI once
    /// (prompt on stdin, reply from stdout): makes any CLI a harness. In a
    /// profile: `args = ["cli-agent", "--", "/path/to/program"]`.
    CliAgent {
        /// Send only the prompt's last text block (a Chief turn's new
        /// messages), for a program that keeps its own memory.
        #[arg(long)]
        last_block: bool,
        /// Pass the prompt as the last argument instead of on stdin.
        #[arg(long)]
        prompt_arg: bool,
        /// Drop output up to the frame that echoes the prompt (unii).
        #[arg(long)]
        after_echo: bool,
        /// Put the session folder's AGENTS.md before the prompt.
        #[arg(long)]
        instructions: bool,
        /// Give the program a terminal as stdout and controlling terminal
        /// (stdin stays the prompt), for one that prints only to a terminal.
        #[arg(long)]
        tty: bool,
        /// The program only prints a reply and changes nothing (a test or
        /// echo program): say so at `initialize` (`asksBeforeTools`), so the
        /// agent runs under a permission policy such as a remote start's
        /// `ask`. acpmux believes it only from a harness entry of its own
        /// config. Never for a program that edits files or runs commands.
        #[arg(long)]
        prints_only: bool,
        /// The program and its arguments, after `--`.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    /// Be an ACP agent backed by a UniiChat server (uniichat.com or your own
    /// `unii serve`), over UniiChat's own protocol: streaming, stop, images.
    /// Signs in with the token `unii login` keeps; `uniichat-agent login`
    /// makes that sign-in itself, so no `unii` program is needed. In a
    /// profile: `args = ["uniichat-agent"]`.
    UniichatAgent {
        /// `login`: sign in to the server (an email or @github, a link, a
        /// code) and keep the token where the adapter reads it.
        #[arg(value_parser = ["login"])]
        action: Option<String>,
        /// The server; default `$UNII_URL`, else https://uniichat.com.
        #[arg(long)]
        url: Option<String>,
        /// Where `unii` keeps its sign-ins; default `$UNII_HOME`, else ~/.unii.
        #[arg(long)]
        home: Option<std::path::PathBuf>,
        /// Send every text block of a prompt (UniiChat keeps its own memory,
        /// so by default only the last one: a Chief turn's new messages).
        #[arg(long)]
        whole_prompt: bool,
    },
    /// Print the dashboard URL and open it in the browser.
    Web {
        /// Open the shipped NEXT agent pane instead of the dashboard.
        #[arg(long)]
        app: bool,
        /// Only print the URL.
        #[arg(long)]
        no_open: bool,
        /// Print the URL with its bearer token (`--json` always has it in `url`;
        /// the browser this command opens always gets it).
        #[arg(long)]
        show_token: bool,
        /// Replace the dashboard token now: the old link, `ws://` peers that
        /// were given it and open dashboard connections stop working.
        #[arg(long)]
        rotate_token: bool,
        /// Serve the agent pane over this machine's tailnet name with HTTPS
        /// (`tailscale serve`), so a browser on another device of yours can open and
        /// sign in to it. Prints that https link; implies `--app`.
        #[arg(long)]
        tailnet: bool,
    },
    /// Machines that run sessions: add, ls, status, pick, setup, update, enroll, doctor, ticket and more.
    /// The old spellings `host`, `hosts` and `peer` still work.
    #[command(subcommand, name = "machine", aliases = aliases::MACHINE)]
    Host(PeerCmd),
    /// Folders on this Mac your other machines may read: `grants` lists them and the asks
    /// waiting in the cmux app, `revoke ID` stops one.
    #[command(subcommand)]
    Mac(crate::cli::mac_read_grants::MacCmd),
    /// Bring your own harness: list, add, doctor and reload harness profile
    /// files (~/.config/cmux-next/harnesses/<id>.toml). Also `cmux harness …`.
    #[command(subcommand)]
    Harness(HarnessCmd),
    /// Forum rules: announce one, list the current ones, ack one.
    #[command(subcommand)]
    Forum(crate::cli::forum::ForumCmd),
    /// Hook providers: endpoints of yours that answer Claude Code hook events for every chat this
    /// daemon starts, on the chat's own stream (`acpmux hooks provider add|ls|rm|check`).
    #[command(subcommand)]
    Hooks(crate::cli::hooks::HooksCmd),
    /// The memory mount shared by your machines (~/.cmux/memory): sync, put, get, ls, history,
    /// status, and link a harness's memory folder into it.
    #[command(subcommand)]
    Memory(crate::cli::memory::MemoryCmd),
    /// Bridge Claude Desktop, Codex Desktop and ChatGPT Desktop to each other and to cmux sessions:
    /// connect, send, inbox.
    #[command(subcommand)]
    Bridge(crate::cli::bridge::BridgeCmd),
    /// Wake a session with one message when others are done or blocked: add, ls, rm.
    #[command(subcommand)]
    Watch(crate::cli::watch::WatchCmd),
    /// Cloud triggers: on a GitHub event (CI failure, PR comment) or a signed webhook, wake a
    /// Cloud chat with a prompt: create, ls, rm.
    #[command(subcommand)]
    Trigger(crate::cli::trigger::TriggerCmd),
    /// Give the Claude desktop app, Claude Code and Codex the cmux tools: link, unlink, status.
    #[command(subcommand)]
    Desktop(crate::cli::desktop::DesktopCmd),
    /// Every chat on this device, from every harness: list, open, roots. Also `cmux chats …`.
    #[command(subcommand)]
    Chats(crate::cli::chats::ChatsCmd),
    /// Read-only local branch board (Labs > Show Preview Features). Also `cmux board --json`.
    Board,
    /// With no subcommand (`acpmux ps`): every process acpmux started on this machine and the
    /// state it keeps, with each one's owner now, session, age and state (in-use, idle,
    /// orphaned, unknown) and why, read from the processes' own marks and their hosts' locks.
    /// Subcommands: background processes agents left running (dev servers, watchers): list,
    /// show (everything one printed, live with --follow), kill, background (Ctrl-B).
    #[command(aliases = aliases::PROCESS)]
    Process(crate::cli::process::ProcessArgs),
    /// End what acpmux proves is orphaned: processes an ended agent host left behind and lock
    /// files nothing holds. A dry run unless --apply; refuses anything a live host or session
    /// still references; every end is logged with its reason in `process-kills.jsonl`.
    Gc {
        /// End them (default: only list what would be ended, and what is refused and why).
        #[arg(long)]
        apply: bool,
    },
    /// This machine's git worktrees, cleaned up after the agents that made
    /// them: list, clean (archive work only there, then remove), restore,
    /// archives.
    #[command(subcommand, aliases = aliases::WORKTREE)]
    Worktree(crate::cli::worktree::WorktreeCmd),
    /// Keep this machine's disk under budget: status, clean, why, tick (the headless pass a
    /// timer runs), install-timer. `cmux care ...` is the same.
    #[command(subcommand)]
    Care(crate::cli::care::CareCmd),
    /// Download one large file over parallel range requests (16 by default), for a path where
    /// one stream is slow (a Cloud VM's IPv4 from GitHub). Follows redirects; checks the length
    /// and, with --sha256, the hash before the file appears at -o.
    Fetch(crate::cli::fetch::FetchArgs),
    /// GitHub CI: wait for a workflow run (or a pull request's checks) with conditional reads
    /// that cost no quota while nothing changes (`cli/ci_wait.rs`).
    #[command(subcommand)]
    Ci(crate::cli::ci_wait::CiCmd),
    /// The cmux app's sidebar groups: ls, move a session's workspace into one,
    /// tidy (one group per name in a space; a dry run unless --apply).
    #[command(subcommand)]
    Group(crate::cli::group::GroupCmd),
    /// Accounts the agents here run on: sign in (again or a new one, GitHub too), sign out,
    /// switch the default, remove, list, and which providers are ready.
    #[command(subcommand)]
    Account(crate::cli::account::AccountCmd),
    /// Everything else about one session: info, cancel, stop, rename, fork, set, allow, deny, answer, export, import, tail, queue.
    #[command(subcommand, aliases = aliases::SESSION)]
    Session(SessionCmd),
    /// This machine as a hand of a Cloud Chief: pair, run, status. Internal for now (not in help).
    #[command(subcommand, hide = true)]
    Hand(crate::hand::HandCmd),
    /// This Mac's share host: the daemon serves screen shares with no app running. status, on, off, link.
    #[command(subcommand)]
    ShareHost(crate::share_host::cli::ShareHostCmd),
include!("command_variants_tail.rs");
}

include!("command_decls_tail.rs");
