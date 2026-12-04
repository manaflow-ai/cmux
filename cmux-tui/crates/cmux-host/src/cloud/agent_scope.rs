//! What an agent inside a cmux Cloud machine may call: one table.
//!
//! Leo, 2026-12-01: "cloud machines need to be able to have a scoped set of cli commands/mcp? that
//! was the thing we also want to do other thna the cloud thing", and earlier the same day: "allow
//! the agent that's inside our VMs to know where they are, what they can do, what capabilities
//! there are, and they can manually resize themselves if they want … rename their own workspace".
//!
//! [`VERBS`] is the list an agent on the machine is told about and may use. [`PLUMBING`] is what
//! the machine's own software runs in the agent's processes (git's credential helper, the
//! harness hooks, the tool servers): not verbs an agent is offered, still reachable, so listed.
//! The table drives three things, so they cannot drift:
//!
//! - the `cmux` CLI on a Cloud machine, in an agent's processes (cmux-tui `cli/cloud_scope.rs`):
//!   a command not here is refused with one plain line and the list;
//! - the `cmux` MCP server's own tools on a Cloud machine (cmux-tui `cli/mcp.rs`);
//! - the "where you are" card a Cloud chat starts with (acpmux `agent_card.rs`).
//!
//! The CLI and MCP filters are convenience. The guard is server-side: the agent socket is the
//! machine's (root:cmux 0660) and every platform call it makes carries the machine's own `vm`
//! install credential, which the platform answers for its bound machine only. The drift test
//! (`agent_scope_tests.rs`) fails when an agent socket key or a platform route this crate sends
//! with that credential is not in the table.

/// Whether a verb works today.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum State {
    Works,
    /// Not available yet: the one plain sentence the agent and the CLI say instead.
    Missing(&'static str),
}

/// One thing an agent inside a Cloud machine may do.
#[derive(Debug)]
pub struct Verb {
    pub id: &'static str,
    /// The card line, in the order the card shows them.
    pub line: &'static str,
    /// `cmux` CLI spellings (leading words) that do it.
    pub cli: &'static [&'static str],
    /// MCP tool names that do it.
    pub mcp: &'static [&'static str],
    /// Agent socket keys (cmux-host) it uses.
    pub socket: &'static [&'static str],
    /// Platform routes it reaches with the machine's own credential: ops, or `METHOD path`.
    pub platform: &'static [&'static str],
    pub state: State,
}

/// Something the machine's own software runs in an agent's processes.
#[derive(Debug)]
pub struct Plumbing {
    pub what: &'static str,
    pub cli: &'static [&'static str],
    pub socket: &'static [&'static str],
    pub platform: &'static [&'static str],
}

/// The pause op a machine's own install would need; the platform lets a `vm` install reach
/// `cloud.vm.*` ops only and has none that pauses.
const PAUSE_MISSING: &str = "pausing itself is not available yet: cmux Cloud has no pause a \
machine may ask for itself (a person pauses it from the app, and it pauses on its own when idle)";

const RENAME_WORKSPACE_MISSING: &str = "renaming the workspace is not available yet: the \
workspace lives in the person's cmux app, which takes no rename from a Cloud machine; rename \
this chat instead";

/// Every verb, in the order the card shows them.
pub const VERBS: &[Verb] = &[
    Verb {
        id: "where",
        line: "Where you are: `cmux machine info` (or machine_info) names this Cloud machine (name, \
hostname, size, idle pause, $/h) and `cmux capabilities` lists what you can do here. Outside this \
list, `cmux` commands say they are not available from a Cloud machine.",
        cli: &["machine info", "capabilities"],
        mcp: &["machine_info"],
        socket: &["machine_self"],
        platform: &["cloud.vm.self.get"],
        state: State::Works,
    },
    Verb {
        id: "resize",
        line: "Resize: `cmux machine resize L --for \"why\"` (or machine_resize) sets THIS \
machine's size: S 2 vCPU/4 GiB/16 GiB disk, M 4/8/32, L 8/16/64, L+ 12/24/96, XL 16/32/128, 2XL \
32/64/128, or --vcpu/--mem/--disk. A grow is live within the person's plan and spending cap; \
nothing restarts. A shrink restarts this machine's processes, this chat's too: it first answers \
confirm_restart; tell the person, then add --apply now, or --apply pause to shrink at the next \
pause. A size below what runs or is stored now is refused. The chat shows each change. \
`cmux machine request --vcpu N --for \"why\" --until 2h` (or machine_request) asks for at least \
N vCPU and may fan out past one machine.",
        cli: &["machine resize", "machine request"],
        mcp: &["machine_resize", "machine_request"],
        socket: &["machine_resize", "machine_request"],
        platform: &["cloud.vm.machine.resize", "cloud.vm.machine.request"],
        state: State::Works,
    },
    Verb {
        id: "keep-awake",
        line: "Keep awake: `cmux machine keep-warm --hours N --for \"why\"` (or machine_keep_warm) \
holds off the idle pause for up to 24 h, billed while it runs; `--hours 0` ends it.",
        cli: &["machine keep-warm"],
        mcp: &["machine_keep_warm"],
        socket: &["machine_keep_warm"],
        platform: &["cloud.vm.machine.keep_warm"],
        state: State::Works,
    },
    Verb {
        id: "pause",
        line: "",
        cli: &["machine pause"],
        mcp: &[],
        socket: &[],
        platform: &[],
        state: State::Missing(PAUSE_MISSING),
    },
    Verb {
        id: "move-chat",
        // `--on auto` (AutoCloud) is behind the `labs.autoCloud` flag, not ready for launch.
        line: "Move this chat: `cmux chat move --on local|cloud` (or move_chat); the \
conversation and the folder follow.",
        cli: &["chat move"],
        mcp: &["move_chat"],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "rename-chat",
        line: "Rename this chat: `acpmux session rename \"$ACPMUX_SESSION_ID\" \"TITLE\"` (or the \
harness's /rename); the person sees the new title.",
        cli: &[],
        mcp: &[],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "rename-workspace",
        line: "",
        cli: &["workspace rename"],
        mcp: &["workspace_rename"],
        socket: &[],
        platform: &[],
        state: State::Missing(RENAME_WORKSPACE_MISSING),
    },
    Verb {
        id: "preview",
        line: "Share a port: `cmux machine preview PORT` (or machine_preview) gives a link to a \
server listening on PORT here, for one day; anyone with the link opens it.",
        cli: &["machine preview"],
        mcp: &["machine_preview"],
        // `preview`: the list, URL and share asks of `cloud/preview.rs` (#33226), the same
        // previews reached with the same credential.
        socket: &["machine_preview", "preview"],
        platform: &[
            "POST /v1/cloud/machines/{machine}/previews/refresh",
            "/v1/cloud/machines/{machine}/previews/{port}",
            "POST /v1/cloud/machines/{machine}/previews/{port}/links",
            "PUT /v1/cloud/machines/{machine}/previews/{port}/grants",
        ],
        state: State::Works,
    },
    Verb {
        id: "wait-ci",
        line: "Wait on CI: `cmux wait pr N` or `cmux wait run ID` (or run_wait, pr_wait) blocks until a pull \
request's checks or a workflow run finish, and a red one names the failing check and step. Run it \
in the background instead of a `sleep` loop around `gh`: reads that find nothing new cost no \
GitHub quota. It reads GitHub with this chat's own GitHub connection.",
        cli: &["wait pr", "wait run", "pr-wait"],
        mcp: &["pr_state", "pr_wait", "run_wait"],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "worktree",
        line: "A second checkout: `cmux worktree add NAME [--base REF]` (or worktree_add) makes a git \
worktree of this chat's repository on branch cmux/NAME in seconds and prints its folder; \
node_modules, .venv and target come along copy-on-write where the disk can. Use it to work on \
several branches on this machine instead of cloning again; `cmux worktree list` shows them.",
        cli: &["worktree add", "worktree new", "worktree list", "worktree ls"],
        mcp: &["worktree_add"],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "message-agent",
        line: "Message another agent: `cmux agent message` and `cmux agent inbox` (or send and \
inbox) reach chats on this machine.",
        cli: &["agent message", "agent inbox", "agent team-inbox"],
        mcp: &[],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "folders",
        line: "Ask for another Mac folder: `cmux link access request PATH`; the person allows it \
in the app.",
        cli: &["link access request"],
        mcp: &[],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "browser",
        line: "Browse: browser_repl_open, browser_repl_eval (Playwright code with `page`, `screenshot()`), \
browser_repl_list, browser_repl_close drive a headless browser on this machine (the browser host \
the image bakes); localhost here is this machine.",
        cli: &[],
        // The browser host's operations (`spec/browser-host-operations.json`), one tool each
        // (cmux-tui `mcp/browser_tools.rs`); a drift test keeps this list equal to that catalog.
        mcp: &[
            "browser_repl_close",
            "browser_repl_eval",
            "browser_repl_guide",
            "browser_repl_list",
            "browser_repl_open",
            "browser_repl_reset",
        ],
        socket: &[],
        platform: &[],
        state: State::Works,
    },
    Verb {
        id: "apps",
        line: "Publish an app from this machine: `cmux app publish`, `versions`, `rollback`, `ls`.",
        cli: &["app publish", "app versions", "app rollback", "app ls"],
        mcp: &[],
        socket: &["apps.call", "apps.listener", "apps.spawn", "apps.status", "apps.stop"],
        platform: &["/v1/cloud/apps"],
        state: State::Works,
    },
];

/// What the machine's own software runs in the agent's processes.
pub const PLUMBING: &[Plumbing] = &[
    Plumbing {
        what: "help, version and shell completion",
        cli: &["help", "--help", "-h", "version", "--version", "completion", "__complete"],
        socket: &[],
        platform: &[],
    },
    Plumbing {
        what: "the harness hooks cmux installs (Claude Code, Codex)",
        cli: &["agent hook", "hook"],
        socket: &[],
        platform: &[],
    },
    Plumbing {
        what: "the tool servers a chat starts (`cmux mcp serve`)",
        cli: &["mcp"],
        socket: &["mcp.call"],
        platform: &["/v1/ops"],
    },
    Plumbing {
        what: "git's credential helper and the gh shim, through the team's GitHub connection",
        cli: &["github", "gitlab"],
        socket: &["github_token", "github_repos", "github_status"],
        platform: &[
            "/v1/integrations/github/token",
            "/v1/integrations/github/repos",
            "/v1/me/github",
            "/v1/machines/github/token",
        ],
    },
    Plumbing {
        what: "the harness's own sign-in and the read-only guidance a chat reads",
        cli: &["harness", "guidance", "chat guidance", "skills", "skill"],
        socket: &[],
        platform: &[],
    },
    Plumbing {
        what: "a chat's start: its agent home pull and the hand-off report of a moved chat",
        cli: &[],
        socket: &["agent_home_pull", "handoff_report"],
        platform: &["/v1/handoffs/{id}/report"],
    },
    Plumbing {
        what: "the session host's relay tickets and keys",
        cli: &[],
        socket: &["carrier_ticket", "carrier_keyset"],
        platform: &["/v1/cloud/machines/{machine}/carrier", "/v1/cloud/keyset"],
    },
    Plumbing {
        what: "AutoCloud's chat moves",
        cli: &[],
        socket: &["auto_session", "pausing"],
        platform: &["/v1/auto-sessions"],
    },
    Plumbing {
        what: "the machine agent's own reports, sign-in and transcripts (never an agent's ask)",
        cli: &[],
        socket: &[],
        platform: &[
            "cloud.vm.status.report",
            "cloud.vm.event.emit",
            "cloud.vm.attention.emit",
            "cloud.vm.network_policy",
            "/v1/auth/challenge",
            "/v1/auth/token",
            "/v1/read",
            "/v1/install-counts/additions",
            "/v1/cloud/vault/machine",
            "/v1/cloud/machines/{machine}/trajectories/{action}",
        ],
    },
];

/// What a `cmux` command is on a Cloud machine.
#[derive(Debug, PartialEq, Eq)]
pub enum CliRoute {
    /// A verb that works.
    Verb(&'static str),
    /// A verb that is not available yet, with the sentence that says why.
    Missing(&'static str),
    /// The machine's own software.
    Plumbing,
    /// Not on the list.
    Refused,
}

/// Whether `words` (the command's words, global flags removed) start with `spelling`.
fn starts_with(words: &[&str], spelling: &str) -> bool {
    let want: Vec<&str> = spelling.split(' ').collect();
    words.len() >= want.len() && words.iter().zip(&want).all(|(a, b)| a == b)
}

/// The route of a `cmux` command with `words` on a Cloud machine. An empty command (bare `cmux`)
/// is help.
pub fn cli_route(words: &[&str]) -> CliRoute {
    if words.is_empty() {
        return CliRoute::Plumbing;
    }
    for verb in VERBS {
        if verb.cli.iter().any(|s| starts_with(words, s)) {
            return match verb.state {
                State::Works => CliRoute::Verb(verb.id),
                State::Missing(why) => CliRoute::Missing(why),
            };
        }
    }
    if PLUMBING.iter().any(|p| p.cli.iter().any(|s| starts_with(words, s))) {
        return CliRoute::Plumbing;
    }
    CliRoute::Refused
}

/// Whether the `cmux` MCP server may offer and run tool `name` on a Cloud machine.
pub fn mcp_allows(name: &str) -> bool {
    VERBS.iter().any(|v| v.state == State::Works && v.mcp.contains(&name))
}

/// The refusal for MCP tool `name` on a Cloud machine: why, when it is a verb not available yet.
pub fn mcp_missing(name: &str) -> Option<&'static str> {
    VERBS.iter().find(|v| v.mcp.contains(&name)).and_then(|v| match v.state {
        State::Missing(why) => Some(why),
        State::Works => None,
    })
}

/// The verbs that work, as the card shows them.
pub fn working() -> impl Iterator<Item = &'static Verb> {
    VERBS.iter().filter(|v| v.state == State::Works)
}

/// The plain list of what works, one `cmux` spelling per verb.
pub fn list_text() -> String {
    working()
        .filter_map(|v| v.cli.first().map(|s| format!("`cmux {s}`")))
        .collect::<Vec<_>>()
        .join(", ")
}

/// The one line the CLI says for a command not on the list.
pub fn refusal_text(command: &str) -> String {
    format!(
        "`cmux {command}` is not available from a Cloud machine. What works here: {}. `cmux \
capabilities` says more.",
        list_text()
    )
}

/// Whether socket key `key` is in the table.
pub fn socket_listed(key: &str) -> bool {
    VERBS.iter().any(|v| v.socket.contains(&key))
        || PLUMBING.iter().any(|p| p.socket.contains(&key))
}

/// Whether platform route `route` (an op, or a path) is in the table: an op by name, a path by
/// its pattern (`{x}` matches one segment) with or without a method.
pub fn platform_listed(route: &str) -> bool {
    let all = VERBS.iter().flat_map(|v| v.platform).chain(PLUMBING.iter().flat_map(|p| p.platform));
    all.into_iter().any(|listed| {
        let listed = listed.split_once(' ').map_or(*listed, |(_, path)| path);
        listed == route || path_matches(listed, route)
    })
}

fn path_matches(pattern: &str, path: &str) -> bool {
    let (a, b): (Vec<&str>, Vec<&str>) = (pattern.split('/').collect(), path.split('/').collect());
    a.len() == b.len()
        && a.iter().zip(&b).all(|(p, s)| p == s || (p.starts_with('{') && p.ends_with('}')))
}

#[cfg(test)]
#[path = "agent_scope_tests.rs"]
mod tests;
