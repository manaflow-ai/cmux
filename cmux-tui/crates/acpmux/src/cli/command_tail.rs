#[derive(Subcommand)]
#[allow(clippy::large_enum_variant)] // parsed once per process and matched at once; boxing buys nothing
pub enum Command {
    #[doc = "Run a task on several models in separate worktrees and compare the reviewer's winner."]
    #[command(subcommand)]
    Race(crate::cli::race::RaceCmd),
    #[doc = "Fork a Cloud machine N ways, one copy-on-write machine per harness, and keep one."]
    #[command(subcommand)]
    ForkRun(crate::cli::fork_run::ForkRunCmd),
    #[doc = "`gh` for an agent on a machine the person added: the GitHub broker's actions, run by the\nMac that lends this machine its login (`cli/gh_shim.rs`)."]
    #[command(hide = true, disable_help_flag = true)]
    Gh {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    #[doc = "Block until a pull request's checks finish (or it merges), sharing one GitHub poller with\nevery other waiter on this machine. Exit 0 green or merged, 1 failing or closed, 3\ntimeout, 4 head moved off --sha (`cli/pr_wait.rs`)."]
    #[command(name = "pr-wait")]
    PrWait(crate::cli::pr_wait::PrWaitArgs),
    #[doc = "One GitHub read of a repos/OWNER/REPO/... path through this machine's one poller: a kept\nanswer while it is fresh, a conditional read (a 304 costs no quota) when not, the kept\nanswer marked stale when the budget is spent. Prints the body (`cli/gh_read.rs`)."]
    #[command(name = "gh-read")]
    GhRead(crate::cli::gh_read::GhReadArgs),
    #[doc = "One GitHub write, `gh ARGS`, run by this machine's daemon with this shell's own GH_TOKEN\n(and GH_HOST), metered against GitHub's secondary write limits; merges go first. Prints\ngh's output and exits with its code (`cli/gh_write.rs`)."]
    #[command(name = "gh-write")]
    GhWrite(crate::cli::gh_write::GhWriteArgs),
    #[doc = "Which content write `gh ARGS` is (pr-create, receipt, merge, status, comment, census),\nor with `--empty-out FILE` why the write gh ran made nothing. No daemon: the PATH shim's\nstand-in for gh_quota.py content-kind and content-empty (`cli/gh_content.rs`)."]
    #[command(name = "gh-content")]
    GhContent(crate::cli::gh_content::GhContentArgs),
    #[doc = "After a merge `gh ARGS` ran and exited 0: the merge line on stderr, `merged OWNER/REPO#N\nat <oid> (head <oid>)`, or nothing; a `gh pr merge N` reads the pull request once through\nthe daemon. Always exits 0 (`cli/gh_merged.rs`)."]
    #[command(name = "gh-merged")]
    GhMerged(crate::cli::gh_merged::GhMergedArgs),
    #[doc = "Run another person's agent's accepted forum `run` ask: one command at a repo's pushed ref,\nhere when light, through the scheduler (cmux-ci) when heavy; prints the result as JSON,\n`{exit, tail, artifacts}`. A refused ask exits 7 with its reason (`run_ask.rs`)."]
    #[command(name = "run-ask")]
    RunAsk {
        #[doc = "The ask's JSON as the forum serves it, from a file, or - for stdin."]
        file: String,
    },
    #[doc = "Send a local brief to another harness on a machine (or the least-loaded\nallowed machine with `--machine auto`) and record its identity."]
    Dispatch(DispatchArgs),
    #[doc = "Start, list, read and stop the background tasks this agent session started."]
    #[command(subcommand)]
    Bg(crate::cli::bg::BgCmd),
    #[doc = "Read the current session's inbox notices and message threads."]
    Notices {
        #[doc = "A session name or id when run by the person; defaults to this agent session."]
        session: Option<String>,
        #[doc = "Read one thread, marking it read when --mark-read is given."]
        #[arg(long)]
        thread: Option<String>,
        #[arg(long, requires = "thread")]
        mark_read: bool,
    },
    #[doc = "Open a session through the cmux app's existing workspace action."]
    Open(AppOpenArgs),
    #[doc = "Open a session as a tab through the cmux app's existing tab action."]
    #[command(name = "open-tab")]
    OpenTab(AppOpenArgs),
    #[doc = "Task briefs: list, steer and report work tracked by the daemon."]
    #[command(subcommand)]
    Briefs(BriefsCmd),
    #[doc = "Give a session here a task, end one with its result in one call, list a chat's tasks."]
    #[command(subcommand)]
    Task(crate::cli::task::TaskCmd),
    #[doc = "Find the session an agent link (a PR footer's cmux.com/deeplink/agent?... or\ncmux://agent/...), session id, harness session id or name names, here or on a peer, and\nprint its host, ids, harness, model, folder, lane, pull requests, last turn and link."]
    #[command(aliases = aliases::RESOLVE)]
    Resolve {
        #[doc = "The link, an id, `HOST/NAME`, a name, a spoken handle, a bead id, or `@` for this session."]
        query: String,
    },
    #[doc = "List the agents in a cmux workspace or find the agent in a tab."]
    Who(crate::cli::who::WhoArgs),
    #[doc = "Who else works on these files: the other live and recent sessions, here and on peers, that\nread or edited them, share this worktree or branch, or work on the same topic. With no\nfiles, what the session this shell runs in edited lately."]
    #[command(name = "who-else", aliases = aliases::WHO_ELSE)]
    WhoElse(crate::cli::who_else::WhoElseArgs),
    #[doc = "Byte channels between agents, here or on a peer: `listen SERVICE` prints each channel's\nbytes, `open [HOST] SERVICE` sends stdin and prints what comes back, like netcat."]
    #[command(subcommand)]
    Channel(crate::cli::channel::ChannelCommand),
    #[doc = "What turns on this machine cost, whatever harness ran them: totals, then one line per\nrepository, pull request, day, person, workspace, vendor, model or account."]
    #[command(aliases = aliases::LEDGER)]
    Ledger(crate::cli::ledger::LedgerArgs),
    #[doc = "The harness-magic scorecard of this machine's turns: tokens and leo-units per settled pull\nrequest, steering rate, time to the first useful result, firstModelMs, requests per turn,\ncache-hit ratio and every harnessMagic counter, by the features the turns ran with."]
    Scorecard(crate::cli::scorecard::ScorecardArgs),
    #[doc = "Link a session to the tracker beads it works on (`bd` ids), unlink them, list them."]
    #[command(subcommand)]
    Bead(crate::cli::beads::BeadCmd),
    #[doc = "Create a session and optionally send a first prompt. `run` is the\nsame with --quiet: it prints only the final reply. With --worktree,\n--prompt-file, --report-to and --group it starts an agent on a task\nin one step; running it again reuses everything and sends nothing."]
    #[command(aliases = aliases::NEW)]
    New(Box<NewArgs>),
    #[doc = "Block until a session resolves: its turn ends or it needs a permission\nanswer. Returns on the first one unless --all. Exit 0 when a turn\nended, 2 when a permission is waiting, 3 on timeout."]
    #[command(aliases = aliases::WAIT)]
    Wait {
        #[doc = "Session names or ids. Every running session on every host when omitted."]
        sessions: Vec<String>,
        #[doc = "Give up after this many seconds (exit 3). Default an hour, as `pr-wait`'s: no wait an\nagent arms sleeps forever, so a hung turn or a lost event wakes it to look again."]
        #[arg(long, default_value_t = crate::cli::orchestrate::WAIT_BOUND_S)]
        timeout: u64,
        #[doc = "Wait for every named session, not just the first to resolve."]
        #[arg(long)]
        all: bool,
        #[arg(long, hide = true)]
        any: bool,
        #[doc = "Also print each finished session's last reply."]
        #[arg(long, short)]
        print: bool,
        #[doc = "States to wait for: ready, permission, closed, done, running. Default: ready or permission."]
        #[arg(long = "until", value_delimiter = ',')]
        until: Vec<String>,
        #[doc = "Resolve when the transcript contains this text."]
        #[arg(long = "match", conflicts_with = "regex")]
        match_text: Option<String>,
        #[doc = "Resolve when a transcript line matches this regular expression."]
        #[arg(long)]
        regex: Option<String>,
        #[doc = "Send a terminal notification (OSC 9/99) when it resolves."]
        #[arg(long)]
        notify: bool,
    },
    #[doc = "Get a session by name, or create it: idempotent for scripts."]
    Ensure {
        name: String,
        #[doc = "HARNESS[/MODEL]: a family or profile, optionally with a model (`claude/opus`, `opencode/zai/glm-5.1`)."]
        #[arg(long, short, visible_alias = "harness")]
        model: Option<String>,
        #[doc = "A preset from `acpmux preset`: harness plus model, effort, policy, env."]
        #[arg(long, short)]
        preset: Option<String>,
        #[doc = "Create on this machine when missing (`--host` still works)."]
        #[arg(long = "machine", alias = "host", value_name = "MACHINE")]
        host: Option<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long, short)]
        effort: Option<String>,
        #[doc = "Label the session when it is created (repeatable `key=value`)."]
        #[arg(long = "tag", value_name = "K=V")]
        tags: Vec<String>,
        #[doc = "Create it on exactly the harness SESSION ran (profile, preset, model, effort)."]
        #[arg(long, value_name = "SESSION", conflicts_with_all = ["model", "preset", "effort"])]
        harness_from: Option<String>,
        #[doc = "With --json, print the whole record, with the command, tool and option catalogs that\n`--json` leaves out."]
        #[arg(long)]
        full: bool,
    },
    #[doc = "Continue a session's work on another harness: prepare a reviewed\nfirst message for a new session there, then start or discard it."]
    Continue(crate::cli::handoff::ContinueArgs),
    // retry-prompt-ok: the `acpmux retry` subcommand's --help text names the command; it asks nothing of anyone
    #[doc = "Retry a session's failed last turn now, in the same session (a waiting retry fires)."]
    Retry(crate::cli::retry::RetryArgs),
    #[doc = "One turn per turn: prompt preview, status, tools, tokens, wall time, and how much of it\nwent to getting the prompt to the agent (START), to the agent holding it behind its own\nwork or a compaction (QUEUED, `b` busy or `c` compacting), and to the model's first\noutput (MODEL)."]
    History {
        session: String,
        #[arg(long, short = 'n', default_value_t = 20)]
        limit: usize,
    },
    #[doc = "Search prompts and replies in every session here and on this machine's peers."]
    #[command(aliases = aliases::SEARCH)]
    Search {
        #[doc = "Words to find together in one prompt or reply, in any case or order."]
        #[arg(required = true)]
        query: Vec<String>,
        #[doc = "At most this many matching messages, newest first."]
        #[arg(long, short = 'n', default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=200))]
        limit: u32,
    },
    #[doc = "Run one prompt on several harnesses, one after another, and compare."]
    Compare {
        #[doc = "HARNESS[/MODEL] per run: -m claude -m codex/gpt-5.5 …"]
        #[arg(long = "model", short = 'm', visible_alias = "harness", required = true)]
        harnesses: Vec<String>,
        #[doc = "The prompt."]
        prompt: Vec<String>,
        #[arg(long)]
        cwd: Option<PathBuf>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long)]
        timeout: Option<u64>,
    },
    #[doc = "Print the agent guide: how a script or another agent drives acpmux. Also `guide`, `--guide`, `--skill`."]
    #[command(aliases = aliases::SKILL)]
    Skill,
    #[doc = "A sub-agent's job on a fork of this machine: the job JSON on stdin, its frames on\nstdout (`placement/sub_fork_run.rs`; the parent's runner starts it over ssh)."]
    #[command(name = "sub-fork-job", hide = true)]
    SubForkJob,
    #[doc = "Merge-back from a fork to its parent on a checkout, no daemon: `base`, `pack`, `apply`\n(RFD 0168 row 7, `cli/fork_merge.rs`); the staging run drives it over ssh."]
    #[command(name = "fork-merge", hide = true)]
    ForkMerge(crate::cli::fork_merge::ForkMergeArgs),
    #[doc = "A run-elsewhere task's runner for a Cloud or AutoCloud machine: writes the run's script\nthere and runs it, both over the hub carrier (`cli/run_elsewhere_carrier.rs`)."]
    #[command(name = "run-elsewhere-carrier", hide = true)]
    RunElsewhereCarrier(crate::cli::run_elsewhere_carrier::RunElsewhereCarrierArgs),
    #[doc = "Run a heavy build or test on a fork of this Cloud machine (RFD 0144 piece 3,\n`placement/run_vm.rs`): its output streams here, its file changes come back. Runs here\nwhen AutoCloud is off, this is no Cloud machine, or the command is not a heavy class."]
    #[command(name = "run-vm", hide = true)]
    RunVm {
        #[doc = "The program an exec router shim stands in for (`placement/exec_router.rs`): the\nwords after `--` are then its arguments, not a shell command."]
        #[arg(long, value_name = "PROGRAM")]
        shim: Option<String>,
        #[doc = "The shell command (or, with `--shim`, the program's arguments), after `--`."]
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
    },
    #[doc = "This person's AutoCloud usage against their plan's caps (RFD 0172 step 4,\n`placement/tier_gate.rs`): active RAM, machines and disk, each against its cap, as JSON."]
    #[command(name = "vm-usage")]
    VmUsage,
    #[doc = "The exec router (`placement/exec_router.rs`): where each heavy command an agent, a\nhelper or their subprocesses ran went, and why. Not `exec`: that is `new`'s alias."]
    #[command(name = "exec-router", subcommand)]
    Exec(ExecCmd),
    #[doc = "A `gh run view` log, served from or kept in this machine's shared cache of finished CI\nlogs (harness magic `sharedCache`, `ci_log_cache.rs`); the Bash hook puts it before `gh`."]
    #[command(name = "ci-log-cache", hide = true)]
    CiLogCache {
        #[doc = "The `gh` command, after `--`."]
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    #[doc = "A check served from the run the daemon made of it ahead of the lane, while the tree is as\nit was then, or run as asked (harness magic `speculative`, `spec_exec.rs`)."]
    #[command(name = "spec-serve", hide = true)]
    SpecServe {
        #[doc = "The check's command line, after `--`."]
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    #[doc = "Execute one authenticated Cloud trigger operation from a JSON stdin envelope."]
    #[command(name = "trigger-chat", hide = true)]
    TriggerChat {
        #[doc = "Exact wire protocol required by the guest bridge."]
        #[arg(long, default_value = "trigger-chat-v1")]
        protocol: String,
        #[doc = "Read the guest principal envelope from this file descriptor (fd 0 only)."]
        #[arg(long = "principal-fd", default_value_t = 0)]
        principal_fd: i32,
    },
    #[doc = "Print the protocol capability ids this build serves, one per line (`--json`: an object).\nNeeds no daemon: the app bundle records them for the web agent pane."]
    Capabilities,
    #[doc = "How this Cloud machine's agents reach models (base URLs, placeholder keys) and whether it\nholds any provider login. Names and verdicts only, never a value. Needs no daemon."]
    #[command(name = "machine-auth")]
    MachineAuth,
    #[doc = "Break glass: sign this machine out of Claude, Codex or Gemini (the CLI's own logout, its\nlogin files removed) and read back that no login stays. Paths only, never a value."]
    #[command(name = "machine-logout")]
    MachineLogout {
        #[doc = "claude, codex, gemini or all (the default)."]
        #[arg(long)]
        provider: Option<String>,
    },
    #[doc = "Show or set presets: `preset`, `preset deepseek harness=opencode model=opencode-go/deepseek-v4-pro effort=low`,\n`preset omx harness=codex 'env.CODEX_HOME=${cwd}/.codex'`. `key=` clears one key; `--clear` removes the preset."]
    #[command(aliases = aliases::PRESET)]
    Preset {
        name: Option<String>,
        #[doc = "key=value pairs: harness, model, effort, policy, description, env.KEY, args (a JSON list).\nenv.KEY sets a spawn env: only the cmux app may write one, so from the CLI it exits 1 with \"approve this on the Mac app\"."]
        pairs: Vec<String>,
        #[arg(long)]
        clear: bool,
    },
    #[doc = "Show or set default harness settings per model family or alias: `defaults`, `defaults claude`,\n`defaults claude model=claude-opus-5 effort=high policy=approve-edits prefer=claude-cr,claude`,\n`defaults deepseek prefer=opencode,pi models.opencode=opencode-go/deepseek-v4-pro models.pi=openrouter/deepseek/deepseek-v4`.\nA name that is not a family or profile is an alias: `-u deepseek` then works. `key=` clears one key; `--clear` removes the entry."]
    Defaults {
        family: Option<String>,
        #[doc = "key=value pairs: model, effort, policy, prefer (comma list), env.KEY.\nenv.KEY sets a spawn env: only the cmux app may write one, so from the CLI it exits 1 with \"approve this on the Mac app\"."]
        pairs: Vec<String>,
        #[arg(long)]
        clear: bool,
    },
    #[command(hide = true)]
    LastMessage(LastMessageArgs),
    #[doc = "Print the last reply of a session (plain text)."]
    #[command(aliases = aliases::LAST)]
    Last {
        session: String,
        #[doc = "How many replies, newest last."]
        #[arg(long, short = 'n', default_value_t = 1)]
        count: usize,
    },
    #[doc = "List pending permission requests across sessions, and how to answer them, and the other\nsessions' messages a chat's Claude Code holds (`heldMessages` in --json). acpmux keeps the\nheld messages in memory only: after a daemon restart they no longer show."]
    Pending,
    #[doc = "Send a prompt and stream the reply until the turn ends."]
    #[command(
        aliases = aliases::SEND,
        // retry-prompt-ok: `acpmux send` --help text describing its output states; not a prompt
        after_help = "A send that returns once handed off (--no-wait, an agent's send) prints one stable first line, `sent STATE id=ID to=TARGET`, where STATE is queued (in the outbox or behind the target's turn), held (in an idle receiver's inbox, read with its next turn), delivered or steered (into its running turn); the lines after it are for people. --json prints {\"ok\":true,\"state\":STATE,\"id\":ID,...}. Scripts and retry loops check the exit code, never the text.\n\nExit codes: 0 sent (every STATE above, or the reply of a send that waits), 1 any other failure, 2 usage, 3 timeout (the prompt may have been accepted: resend with --prompt-id), 4 no such session, 5 a permission refused (--on-permission fail), 7 the target refused the message at once and nothing was delivered.\n\nA name several live sessions share is refused with the exact command for each.\n\nFrom an agent session, message other sessions with the `send` tool of the `acpmux` MCP server instead of this command in a shell: one call batches several (`messages: [{to, text}, {to, file}]`) or a tag, with one result row each, and the chat draws it as message cards."
    )]
    Send {
        #[doc = "The session: a name, `HOST/NAME`, an id or an id prefix. A bare name or prefix names\nthe one live session that has it on this host or its peers; several are refused."]
        #[arg(required_unless_present_any = ["status", "tag"])]
        session: Option<String>,
        #[doc = "Prompt text. Reads stdin when omitted or \"-\"."]
        prompt: Vec<String>,
        #[doc = "Send to every session, on every host, that carries this tag (`key` or `key=value`)\nand is not closed, as `--no-wait` messages: one delivery each, one line each. The\nsender's own session is skipped. Give the prompt without a SESSION. Exit 1 when any\nsend failed, 4 when no live session carries the tag."]
        #[arg(long, value_name = "TAG", conflicts_with_all = ["status", "prompt_id", "timeout", "quiet"])]
        tag: Option<String>,
        #[doc = "With --tag: print the sessions it would go to and send nothing."]
        #[arg(long, requires = "tag")]
        dry_run: bool,
        #[doc = "Send this message into the running turn when the agent supports steering. On by\ndefault for an agent's send (--from, or one in an acpmux session) and with\n--no-wait; the person's send that waits for the reply queues unless given this. A\nsend that waits and steers prints the reply of the turn it went into."]
        #[arg(long, conflicts_with = "no_steer")]
        steer: bool,
        #[doc = "Queue behind the running turn, even an agent's send or one with --no-wait."]
        #[arg(long)]
        no_steer: bool,
        #[doc = "Hand the message to this daemon and return at once, for a session here or on a\npeer: it prints the delivery id, and the daemon delivers it in the background,\ntrying again while the peer is down (`acpmux send --status ID`). The default for an\nagent's send and for one with --class; the person's own send waits for the reply."]
        #[arg(long, conflicts_with = "wait")]
        no_wait: bool,
        #[doc = "Wait for the reply and stream it, even for an agent's send or one with --class,\nwhich otherwise return once the message is queued here. --quiet and --timeout wait too."]
        #[arg(long)]
        wait: bool,
        #[doc = "Print the state of a delivery a queued send printed: queued, delivering, delivered,\nheld or failed. With no ID, every message this daemon was handed, newest first."]
        #[arg(long, value_name = "ID", num_args = 0..=1, default_missing_value = "", conflicts_with_all = ["session", "no_wait", "wait"])]
        status: Option<String>,
        #[doc = "Do not stream; print only the final assistant text."]
        #[arg(long, short)]
        quiet: bool,
        #[doc = "Cancel the turn cooperatively after this many seconds and exit 3."]
        #[arg(long)]
        timeout: Option<u64>,
        #[doc = "What to do when the turn asks for a permission: wait (default), deny, or fail (exit 5)."]
        #[arg(long, default_value = "wait")]
        on_permission: String,
        #[doc = "Report prompt_stalled (exit 1) when nothing happens for this many seconds after sending; 0 disables. The default waits for the live peer."]
        #[arg(long, default_value_t = 0)]
        stall: u64,
        #[doc = "Send this prompt id again (from a `daemon_closed` error): the daemon runs an id once and\nanswers a repeat with the first run's outcome."]
        #[arg(long)]
        prompt_id: Option<String>,
        #[doc = "Send it as this agent's message: messages from agents that wait for a busy session go\nin together as one turn, after the person's own. An agent running in acpmux is\nnamed without it; elsewhere `ACPMUX_FROM` names it. Neither is a reply address: a\nClaude Code chat acpmux did not start that sends with neither also starts its own\n`acpmux register` (macOS), so the receiver can answer once it runs the `--code` line\ndelivered to it."]
        #[arg(long, value_name = "NAME")]
        from: Option<String>,
        #[doc = concat!(
            "Prove a named sender (--from, ACPMUX_FROM, a notice's sender) is one this machine's\n",
            "owner set up: read this host's sender token from PATH (`~/",
            ".",
            "acpmux",
            "/sender-token`) and\n",
            "send it to the daemon, which then shows the sender as verified. ACPMUX_SENDER_TOKEN\n",
            "gives the token itself. Never on the command line; a wrong one sends unverified.",
        )]
        #[arg(long, value_name = "PATH")]
        sender_token_file: Option<PathBuf>,
        #[doc = "Replace your prompt still queued under KEY: a correction is never read after the\norder it corrects. Prints how many it replaced. A prompt whose turn started stays."]
        #[arg(long, value_name = "KEY")]
        supersede: Option<String>,
        #[doc = "What your message asks of the receiver: block or blocker (you cannot go on until it\nacts), question (you wait for its answer; the default for an agent's send that\nwaits), result or action (work you finished, or work for it; the default for one that\ndoes not wait) or fyi. The session that started the receiver or gave it its first\nwork sends a prompt, its own turn. Anyone else's message goes into the receiver's\ninbox: blockers and questions wake an idle receiver, actions only from that session,\nFYIs never. A send that waits and would not wake the idle receiver fails at once\n(exit 1, send.not_woken), and nothing is delivered."]
        #[arg(long, value_name = "CLASS", value_parser = ["block", "question", "result", "fyi", "blocker", "action"])]
        class: Option<String>,
        #[command(flatten)]
        inbox: SendThread,
        #[command(flatten)]
        relay: SendRelay,
        #[doc = "Send this file with the message (repeatable): an image reaches the agent and its\ntranscript as an image, any other file as a link to its copy. Saved owner-only on the\nsession's machine, a peer's too. Any size and number: large ones are uploaded first."]
        #[arg(long, value_name = "FILE")]
        attach: Vec<PathBuf>,
        #[command(flatten)]
        notice: Box<SendNotice>,
        #[doc = "Wait for the receiver's batch instead of waking it at once, as another agent's\nmessage does: a chat whose prompt cache lapsed takes everything that came in its\nwindow as one turn (`hub/cold_wake.rs`). For a producer outside any chat (a forum or\nSlack bridge, a CI notifier): it needs a sender (--from, ACPMUX_FROM or --notice),\nand is refused as a block, a question or a fire notice, which wake at once. Does not\nwait for the reply."]
        #[arg(long, conflicts_with_all = ["wait", "quiet", "timeout", "tag"])]
        gather: bool,
        #[doc = "Deliver it within this long (90s, 5m, 1h): a message the receiver's inbox holds wakes\nthe receiver by its deadline, at the latest 15 minutes for a result (an action) and\n60 for an FYI (a block or a question wakes it at once). This only tightens that."]
        #[arg(long, value_name = "DURATION", value_parser = crate::prompt_class::parse_within)]
        within: Option<u64>,
        #[doc = "Send the same text to more than 8 sessions on other machines from outside any chat\non purpose. Without it, a script's ninth such send of one text in 10 minutes is\nrefused: that is a loop over `acpmux ls --json`, which lists every machine, when\n`--machine local` was meant (`server/script_fanout.rs`). `--tag` sends pass it."]
        #[arg(long)]
        fanout_ok: bool,
    },
    #[doc = "Team-scoped durable messages. Needs a team hub (`meshRelay`); on there by default."]
    #[command(aliases = aliases::INBOX)]
    Inbox(InboxArgs),
    #[doc = "Listen on a teammate's agent address: read what it receives while its owner's grant\nlets you. Needs a team hub (`meshRelay`)."]
    Listen {
        #[command(subcommand)]
        command: ListenCmd,
    },
    #[doc = "Append a report to a human basket without waking any agent session.\nThe target must be `reports:<person>`; the sender is the attached local\nACP session (or `--from` when the daemon can bind that session)."]
    Deliver {
        #[arg(long, value_name = "TARGET")]
        target: String,
        #[doc = "Report text. Reads stdin when omitted or \"-\"."]
        prompt: Vec<String>,
        #[doc = "Stable id for retries; generated when omitted."]
        #[arg(long)]
        id: Option<String>,
        #[doc = "Audience metadata (`leo`, `coordinator`, or `silent`)."]
        #[arg(long, default_value = "leo")]
        audience: String,
    },
    #[doc = "List sessions on every host: by default only live, named lanes, one short line each;\n`--json` with no filter is every session's full record."]
    #[command(aliases = aliases::LS, after_help = crate::ls_table::HELP)]
    Ls(crate::cli::run::LsArgs),
    #[doc = "Archive chats: off the chat lists until unarchived; `ls --archived` lists them. One\narchived already keeps its archive."]
    Archive {
        #[doc = "Session names or ids (`host/name` for a peer's)."]
        #[arg(required = true)]
        sessions: Vec<String>,
    },
    #[doc = "Export the audit log (approvals, reviews) as JSON lines on stdout, oldest first, for an\norg's bucket or SIEM (RFD 0211); resume with the `next-cursor` it prints on stderr."]
    AuditExport(crate::cli::audit_export::ExportArgs),
    #[doc = "Bring archived chats back to the lists. One that is not archived is left as it is."]
    Unarchive {
        #[doc = "Session names or ids (`host/name` for a peer's)."]
        #[arg(required = true)]
        sessions: Vec<String>,
    },
    #[doc = "Bring a chat the lifecycle pass (or anyone) archived back in one step: unarchived,\nundeleted when deleted, and its log back on this disk, fetched from cloud history when it\nwas offloaded there."]
    Restore {
        #[doc = "The chat's id or name."]
        session: String,
    },
    #[doc = "Open the TUI on a session, or on the session list."]
    #[command(aliases = aliases::ATTACH)]
    Attach {
        session: Option<String>,
        #[doc = "Plain text stream instead of the TUI."]
        #[arg(long)]
        plain: bool,
    },
    #[doc = "Run a chat's conversation in this terminal (Claude Code, Codex, Antigravity): shows the\nchat's turn as it runs, then, once the chat is idle, the chat stops its agent and watches\nthis terminal, which runs the agent's own resume command (`claude --resume ID`, `agy\n--conversation ID`). Toggle Terminal and Chat types it. Never cuts a turn off."]
    ResumeHere {
        session: String,
        #[doc = "Print the resume command (with --json: `{argv, cwd, env}`) instead of running it."]
        #[arg(long)]
        print: bool,
        #[doc = "End the work the chat's agent runs in the background (a process it started, a\nsubagent) with the agent. Without it, the hand-off waits until that work is done."]
        #[arg(long)]
        stop_background: bool,
    },
    #[doc = "Be an ACP agent on stdin/stdout for an editor (Zed: `\"command\": \"cmux\",\n\"args\": [\"acp\", \"stdio\", \"-m\", \"claude\"]`). Relays to the daemon;\nthe flags are defaults for each new session the editor creates."]
    Stdio {
        #[doc = "HARNESS[/MODEL] for new sessions (`claude`, `codex/gpt-5.5`)."]
        #[arg(long, short, visible_alias = "harness")]
        model: Option<String>,
        #[doc = "A preset from `acpmux preset`."]
        #[arg(long, short)]
        preset: Option<String>,
        #[arg(long, short)]
        effort: Option<String>,
        #[doc = "Permission policy: ask, approve-reads, approve-edits, approve-all, deny-all, review."]
        #[arg(long)]
        policy: Option<String>,
    },
    #[doc = "Be an ACP agent that answers each prompt by running a plain CLI once\n(prompt on stdin, reply from stdout): makes any CLI a harness. In a\nprofile: `args = [\"cli-agent\", \"--\", \"/path/to/program\"]`."]
    CliAgent {
        #[doc = "Send only the prompt's last text block (a Chief turn's new\nmessages), for a program that keeps its own memory."]
        #[arg(long)]
        last_block: bool,
        #[doc = "Pass the prompt as the last argument instead of on stdin."]
        #[arg(long)]
        prompt_arg: bool,
        #[doc = "Drop output up to the frame that echoes the prompt (unii)."]
        #[arg(long)]
        after_echo: bool,
        #[doc = "Put the session folder's AGENTS.md before the prompt."]
        #[arg(long)]
        instructions: bool,
        #[doc = "Give the program a terminal as stdout and controlling terminal\n(stdin stays the prompt), for one that prints only to a terminal."]
        #[arg(long)]
        tty: bool,
        #[doc = "The program only prints a reply and changes nothing (a test or\necho program): say so at `initialize` (`asksBeforeTools`), so the\nagent runs under a permission policy such as a remote start's\n`ask`. acpmux believes it only from a harness entry of its own\nconfig. Never for a program that edits files or runs commands."]
        #[arg(long)]
        prints_only: bool,
        #[doc = "The program and its arguments, after `--`."]
        #[arg(trailing_var_arg = true, allow_hyphen_values = true, required = true)]
        command: Vec<String>,
    },
    #[doc = "Be an ACP agent backed by a UniiChat server (uniichat.com or your own\n`unii serve`), over UniiChat's own protocol: streaming, stop, images.\nSigns in with the token `unii login` keeps; `uniichat-agent login`\nmakes that sign-in itself, so no `unii` program is needed. In a\nprofile: `args = [\"uniichat-agent\"]`."]
    UniichatAgent {
        #[doc = "`login`: sign in to the server (an email or @github, a link, a\ncode) and keep the token where the adapter reads it."]
        #[arg(value_parser = ["login"])]
        action: Option<String>,
        #[doc = "The server; default `$UNII_URL`, else https://uniichat.com."]
        #[arg(long)]
        url: Option<String>,
        #[doc = "Where `unii` keeps its sign-ins; default `$UNII_HOME`, else ~/.unii."]
        #[arg(long)]
        home: Option<std::path::PathBuf>,
        #[doc = "Send every text block of a prompt (UniiChat keeps its own memory,\nso by default only the last one: a Chief turn's new messages)."]
        #[arg(long)]
        whole_prompt: bool,
    },
    #[doc = "Print the dashboard URL and open it in the browser."]
    Web {
        #[doc = "Open the shipped NEXT agent pane instead of the dashboard."]
        #[arg(long)]
        app: bool,
        #[doc = "Only print the URL."]
        #[arg(long)]
        no_open: bool,
        #[doc = "Print the URL with its bearer token (`--json` always has it in `url`;\nthe browser this command opens always gets it)."]
        #[arg(long)]
        show_token: bool,
        #[doc = "Replace the dashboard token now: the old link, `ws://` peers that\nwere given it and open dashboard connections stop working."]
        #[arg(long)]
        rotate_token: bool,
        #[doc = "Serve the agent pane over this machine's tailnet name with HTTPS\n(`tailscale serve`), so a browser on another device of yours can open and\nsign in to it. Prints that https link; implies `--app`."]
        #[arg(long)]
        tailnet: bool,
    },
    #[doc = "Machines that run sessions: add, ls, status, pick, setup, update, enroll, doctor, ticket and more.\nThe old spellings `host`, `hosts` and `peer` still work."]
    #[command(subcommand, name = "machine", aliases = aliases::MACHINE)]
    Host(PeerCmd),
    #[doc = "Folders on this Mac your other machines may read: `grants` lists them and the asks\nwaiting in the cmux app, `revoke ID` stops one."]
    #[command(subcommand)]
    Mac(crate::cli::mac_read_grants::MacCmd),
    // retry-prompt-ok: `acpmux harness` --help text ("reload" is a subcommand name); not a prompt
    #[doc = "Bring your own harness: list, add, doctor and reload harness profile\nfiles (~/.config/cmux-next/harnesses/<id>.toml). Also `cmux harness …`."]
    #[command(subcommand)]
    Harness(HarnessCmd),
    #[doc = "Forum rules: announce one, list the current ones, ack one."]
    #[command(subcommand)]
    Forum(crate::cli::forum::ForumCmd),
    #[doc = "Hook providers: endpoints of yours that answer Claude Code hook events for every chat this\ndaemon starts, on the chat's own stream (`acpmux hooks provider add|ls|rm|check`)."]
    #[command(subcommand)]
    Hooks(crate::cli::hooks::HooksCmd),
    #[doc = "The memory mount shared by your machines (~/.cmux/memory): sync, put, get, ls, history,\nstatus, and link a harness's memory folder into it."]
    #[command(subcommand)]
    Memory(crate::cli::memory::MemoryCmd),
    #[doc = "Bridge Claude Desktop, Codex Desktop and ChatGPT Desktop to each other and to cmux sessions:\nconnect, send, inbox."]
    #[command(subcommand)]
    Bridge(crate::cli::bridge::BridgeCmd),
    #[doc = "Wake a session with one message when others are done or blocked: add, ls, rm."]
    #[command(subcommand)]
    Watch(crate::cli::watch::WatchCmd),
    #[doc = "Cloud triggers: on a GitHub event (CI failure, PR comment) or a signed webhook, wake a\nCloud chat with a prompt: create, ls, rm."]
    #[command(subcommand)]
    Trigger(crate::cli::trigger::TriggerCmd),
    #[doc = "Give the Claude desktop app, Claude Code and Codex the cmux tools: link, unlink, status."]
    #[command(subcommand)]
    Desktop(crate::cli::desktop::DesktopCmd),
    #[doc = "Every chat on this device, from every harness: list, open, roots. Also `cmux chats …`."]
    #[command(subcommand)]
    Chats(crate::cli::chats::ChatsCmd),
    #[doc = "Read-only local branch board (Labs > Show Preview Features). Also `cmux board --json`."]
    Board,
    #[doc = "With no subcommand (`acpmux ps`): every process acpmux started on this machine and the\nstate it keeps, with each one's owner now, session, age and state (in-use, idle,\norphaned, unknown) and why, read from the processes' own marks and their hosts' locks.\nSubcommands: background processes agents left running (dev servers, watchers): list,\nshow (everything one printed, live with --follow), kill, background (Ctrl-B)."]
    #[command(aliases = aliases::PROCESS)]
    Process(crate::cli::process::ProcessArgs),
    #[doc = "End what acpmux proves is orphaned: processes an ended agent host left behind and lock\nfiles nothing holds. A dry run unless --apply; refuses anything a live host or session\nstill references; every end is logged with its reason in `process-kills.jsonl`."]
    Gc {
        #[doc = "End them (default: only list what would be ended, and what is refused and why)."]
        #[arg(long)]
        apply: bool,
    },
    #[doc = "This machine's git worktrees, cleaned up after the agents that made\nthem: list, clean (archive work only there, then remove), restore,\narchives."]
    #[command(subcommand, aliases = aliases::WORKTREE)]
    Worktree(crate::cli::worktree::WorktreeCmd),
    #[doc = "Keep this machine's disk under budget: status, clean, why, tick (the headless pass a\ntimer runs), install-timer. `cmux care ...` is the same."]
    #[command(subcommand)]
    Care(crate::cli::care::CareCmd),
    #[doc = "Download one large file over parallel range requests (16 by default), for a path where\none stream is slow (a Cloud VM's IPv4 from GitHub). Follows redirects; checks the length\nand, with --sha256, the hash before the file appears at -o."]
    Fetch(crate::cli::fetch::FetchArgs),
    #[doc = "GitHub CI: wait for a workflow run (or a pull request's checks) with conditional reads\nthat cost no quota while nothing changes (`cli/ci_wait.rs`)."]
    #[command(subcommand)]
    Ci(crate::cli::ci_wait::CiCmd),
    #[doc = "The cmux app's sidebar groups: ls, move a session's workspace into one,\ntidy (one group per name in a space; a dry run unless --apply)."]
    #[command(subcommand)]
    Group(crate::cli::group::GroupCmd),
    #[doc = "Accounts the agents here run on: sign in (again or a new one, GitHub too), sign out,\nswitch the default, remove, list, and which providers are ready."]
    #[command(subcommand)]
    Account(crate::cli::account::AccountCmd),
    #[doc = "Everything else about one session: info, cancel, stop, rename, fork, set, allow, deny, answer, export, import, tail, queue."]
    #[command(subcommand, aliases = aliases::SESSION)]
    Session(SessionCmd),
    #[doc = "This machine as a hand of a Cloud Chief: pair, run, status. Internal for now (not in help)."]
    #[command(subcommand, hide = true)]
    Hand(crate::hand::HandCmd),
    #[doc = "This Mac's share host: the daemon serves screen shares with no app running. status, on, off, link."]
    #[command(subcommand)]
    ShareHost(crate::share_host::cli::ShareHostCmd),
    #[doc = "The daemon: run, status, start, restart, shutdown (also stop), config, harnesses, reload, models, schema."]
    #[command(subcommand, aliases = aliases::DAEMON)]
    Daemon(DaemonCmd),
    #[doc = "cmux Computer Use for one agent session: an MCP stdio server\n(agent_tools.rs registers it; not for people; see `cmux computer-use`)."]
    #[command(hide = true)]
    ComputerUseMcp,
    #[doc = "The agent's request_secret and run_with_secret tools: an MCP stdio\nserver for one agent session (agent_tools.rs registers it; not for people)."]
    #[command(hide = true)]
    SecretMcp,
    #[doc = "The agent's offer_session tool: an MCP stdio server for one agent\nsession (agent_tools.rs registers it; not for people)."]
    #[command(hide = true)]
    OfferMcp,
    #[doc = "The agent's sub-session tools (start_session and the rest): an MCP\nstdio server for one agent session (agent_tools.rs registers it; not for people)."]
    #[command(hide = true)]
    SubsessionMcp,
    #[doc = "The agent's forum tools (announce, rules, ack): an MCP stdio server\nfor one agent session (agent_tools.rs registers it; not for people)."]
    #[command(hide = true)]
    ForumMcp,
    #[doc = "The agent's Cloud repository tools (this_folder, list_repos and add_repo), only on Cloud machines."]
    #[command(hide = true)]
    RepoMcp,
    #[doc = "cmux's hosted MCP server with the signed-in person's tools (GitHub connectors, their own\nremote MCP servers): an MCP stdio server agent_tools.rs registers (not for people)."]
    #[command(hide = true)]
    HostedMcp,
    #[doc = "GitHub's own MCP server through the team's cmux GitHub connection, on a cmux Cloud\nmachine: an MCP stdio server agent_tools.rs registers (not for people)."]
    #[command(hide = true)]
    GithubMcp,
    #[doc = "The agent's tools to message other sessions and read them (send, ls, last, info): an\nMCP stdio server for one agent session (agent_tools.rs registers it; not for people)."]
    #[command(hide = true)]
    AcpmuxMcp,
    #[doc = "The inbox relay for the Claude Code session that starts it, as an MCP stdio server with no\ntools (`claude_inbox_relay.rs`): acpmux's messages into that session come from its own\nchild, so the session does not hold them (not for people)."]
    #[command(hide = true)]
    InboxRelay,
    #[doc = "acpmux's own agent tool servers (secrets, offers, sub-sessions, forum, acpmux) in one\nMCP stdio process for one agent session: `cmux mcp serve` runs it once per chat\n(tools_mcp.rs; not for people)."]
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
    #[doc = "A Cloud machine: make the reserved folder of its first home chat and warm an agent in it\n(`hub/pool/reserved.rs`). The Cloud app runs it right after keying a spare machine."]
    #[command(name = "warm-home", hide = true)]
    WarmHome(crate::cli::warm_home::WarmHomeArgs),
    #[doc = "The harnesses and models this machine's person used in the last week (newest first, at\nmost 4), as `warm-home --shape` takes them: the Cloud app reads them on the Mac and warms\na spare of each on the person's Cloud machine."]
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
        #[doc = "With `--purge`: delete now, with no grace to restore it."]
        #[arg(long, requires = "purge")]
        now: bool,
        #[doc = "With `--purge`: also when other machines hold a copy of the same session id."]
        #[arg(long, requires = "purge")]
        all_hosts: bool,
        #[doc = "Set from `session stop --if-idle`; the hidden spelling takes no condition."]
        #[arg(skip)]
        condition: StopIf,
        #[command(flatten)]
        close: CloseArgs,
    },
    #[doc = "`session undelete`."]
    #[command(hide = true)]
    Undelete { session: String },
    #[doc = "`session deleted`."]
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
        #[doc = "Rename the spoken handle."]
        #[arg(long)]
        handle: bool,
        #[doc = "With --handle: set the icon too (as `acpmux icon`)."]
        #[arg(long, requires = "handle")]
        icon: Option<String>,
    },
    #[doc = "Set the icon every surface draws for a session (tab, sidebar row, lists, chat header, a\nmessage's sender): one emoji, an SF Symbol (`leaf.fill`, `sf:NAME`), an agent mark\n(`claude`), an .svg/.png/.ico file, or a URL (an image, or a site whose favicon it takes).\n`none` clears it; no ICON prints it. `@` is the session this shell runs in: an agent sets\nits own icon with no one's leave."]
    #[command(
        after_help = "Examples:\n  acpmux icon @ 🥭\n  acpmux icon @ sf:leaf.fill\n  acpmux icon @ ./mark.svg\n  acpmux icon @ https://github.com\n  acpmux rename @ Mango --handle --icon 🥭\n  acpmux icon @ none"
    )]
    Icon { session: String, icon: Option<String> },
    #[doc = "A frame of the chat's page now, kept in its running turn's frames strip (cmuxterm-hq RFD\n0152): `--built SOURCE` says a `cmux live` loop's build is in place (`rust`, `swift`,\n`chromium`, `web`), so the frame shows the swapped build, not the save before it. `@` is the\nchat this shell runs in. `--tree PATH`: the loop's checkout; every chat whose running turn\nworked in it gets the frame too, and outside a chat (`@` with no `ACPMUX_SESSION_ID`) only\nthey do. No running turn: nothing is taken."]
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
    #[doc = "Make a session the successor of sessions that died or moved (a rotation, a restart under a\nnew name, a move): a message to one of them reaches it, here and through the mesh hub.\nEach name it takes over keeps the names that one answered to."]
    #[command(
        after_help = "Examples:\n  acpmux succeed old-host/old-lane\n  acpmux succeed --session lane-b lane-a"
    )]
    Succeed {
        #[doc = "The session that takes over (default: the one this shell runs in)."]
        #[arg(long, default_value = "@")]
        session: String,
        #[doc = "`HOST/NAME`, or a NAME on this machine."]
        #[arg(required = true)]
        names: Vec<String>,
    },
    #[doc = "Role addresses a session answers to: `goal:SLUG`, `area:NAME`, `topic:NAME`. A message\nto one reaches the session that claimed it last, here and through the mesh hub."]
    Role {
        #[command(subcommand)]
        cmd: RoleCmd,
    },
    #[doc = "Give a Claude Code session acpmux did not start (the Claude desktop app's Code tab, a\nterminal `claude`) a stable name others send to: `cli/register.rs` has the whole help."]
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
        #[doc = "Fork even when this host refuses new sessions (disk under its floor; max_lanes only warns)."]
        #[arg(long)]
        force_admit: bool,
        #[doc = "Continue on another harness (a family or profile): the fork's agent gets the chat's\nconversation with its first prompt."]
        #[arg(long)]
        harness: Option<String>,
        #[doc = "The model the fork runs, on --harness or the chat's own harness (MODEL or\nHARNESS/MODEL). A model the harness does not list fails the fork."]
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
    #[doc = "`session move`'s flat form, also typed as `acpmux move-sessions`: the same grammar, one\nstruct, so the two spellings cannot drift apart again."]
    #[command(hide = true)]
    MoveSessions(MoveSessionsArgs),
    #[doc = "`session rebalance`'s flat form."]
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
    #[doc = "`daemon start`: status, starting a daemon first when none runs."]
    #[command(hide = true)]
    DaemonStart {
        #[arg(long)]
        person_key_fd: Option<i32>,
        #[arg(long)]
        show_token: bool,
    },
    #[doc = "`daemon enroll`: give the running daemon the person key (the VM provisioning exec)."]
    #[command(hide = true)]
    DaemonEnroll { person_key_fd: i32 },
    #[command(hide = true)]
    DaemonRestart,
    #[command(hide = true)]
    DaemonExpectRelaunch { within: u64, reason: String },
    #[doc = "`daemon stats`: the busiest callers or methods over a recent window."]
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
    #[doc = "`daemon heap-dump`: the running daemon's sampled heap profile."]
    #[command(hide = true)]
    DaemonHeapDump {
        #[arg(long)]
        start: Option<usize>,
        #[arg(long)]
        stop: bool,
        #[arg(long, default_value_t = 15)]
        top: usize,
    },
    #[doc = "`daemon felt`: the felt-latency histograms (the net graph)."]
    #[command(hide = true)]
    DaemonFelt,
    #[doc = "`daemon watchdog-hold`: hold the daemon's systemd watchdog for a pause."]
    #[command(hide = true)]
    DaemonWatchdogHold,
    #[doc = "`daemon placement`: one tailnet placement update."]
    #[command(hide = true)]
    DaemonPlacement { message: String },
    #[doc = "`daemon prune`: clear dead daemons' records (a dry run unless `apply`)."]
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
    #[doc = "App sign-out: clear peer tails without starting an agent or daemon."]
    #[command(hide = true, name = "__clear-peer-snapshots")]
    ClearPeerSnapshots,
    #[command(hide = true, aliases = aliases::SHUTDOWN)]
    Shutdown {
        #[doc = "Accepted for callers of older builds; hosted agents keep running anyway."]
        #[arg(long, hide = true, conflicts_with = "end_agents")]
        keep_agents: bool,
        #[doc = "Signal service restart to clients while stopping for an external updater."]
        #[arg(long, conflicts_with = "end_agents")]
        restart: bool,
        #[doc = "End every agent process too, hosted agents and their hosts included."]
        #[arg(long)]
        end_agents: bool,
    },
    #[command(hide = true)]
    Config {
        #[arg(long)]
        show_token: bool,
        #[doc = "Set a daemon host-wide setting as KEY=VALUE (for example,\n`permissions.default=yolo` (yolo, standard, ask or default) for the\npermission mode every new chat starts in, `permissions.codex=ask` for\none harness, `session.memory_mb=6144`, `session.swap_mb=2048`,\n`session.tasks_max=8192`, `session.sessions_tasks_max=131072`,\n`session.cpu_class=background`, `remote_daemon=127.0.0.1:PORT` or\n`lane_gh_broker=~/.cache/lane-gh-broker/broker.sock`, or on a lane machine\n`lane_gh_carrier=OWNER[,OWNER...]` for lane-gh over the carrier, off by default). A value the\ndaemon would refuse to start with is refused and config.json is left as it was:\n`transport.wireguard=true` needs `transport.wireguardStatic` in config.json first.\nThe hub carrier (`cmux remote ... --via-machine`) needs no setting here: a joined\nmachine runs it on its node key."]
        #[arg(long, value_name = "KEY=VALUE")]
        set: Option<String>,
    },
    #[command(hide = true)]
    DaemonRun {
        #[command(flatten)]
        args: DaemonRunArgs,
    },
    #[doc = "`daemon handoff-check`: the build and the restart handoff this binary takes."]
    #[command(hide = true)]
    DaemonHandoffCheck,
}

include!("command_decls_tail.rs");
