//! Help examples for `acpmux` itself and its top-level commands (see `help_examples/mod.rs`).

use super::Example;

pub(super) const EXAMPLES: &[(&str, &[Example])] = &[
    (
        "",
        &[
            ("List sessions on every machine", "acpmux ls"),
            (
                "Send coord a message and return at once",
                "acpmux send --no-wait coord \"PR 27310 is green\"",
            ),
            (
                "Start a Codex session on a task without opening the TUI",
                "acpmux new -m codex -n fix-27310 -d \"Fix the failing test\"",
            ),
            ("Print a session's last reply", "acpmux last review-27310"),
        ],
    ),
    (
        "archive",
        &[
            ("Take two finished chats off the lists", "acpmux archive docs-cleanup api-review"),
            ("The same, with each outcome as JSON", "acpmux --json archive docs-cleanup"),
        ],
    ),
    (
        "unarchive",
        &[
            ("Bring a chat back to the lists", "acpmux unarchive api-review"),
            ("The same, with each outcome as JSON", "acpmux --json unarchive api-review"),
        ],
    ),
    (
        "restore",
        &[
            (
                "Bring an archived or deleted chat back, its log fetched if offloaded",
                "acpmux restore api-review",
            ),
            ("The same, with the outcome as JSON", "acpmux --json restore api-review"),
        ],
    ),
    (
        "machine-auth",
        &[
            (
                "Check how this Cloud machine's agents reach models (the edge, the placeholder key, no login)",
                "acpmux machine-auth",
            ),
            ("The same report as JSON", "acpmux --json machine-auth"),
        ],
    ),
    (
        "machine-logout",
        &[
            (
                "Break glass: sign this machine out of every provider and check none stays",
                "acpmux machine-logout",
            ),
            ("Only Codex, as JSON", "acpmux --json machine-logout --provider codex"),
        ],
    ),
    (
        "pr-wait",
        &[
            (
                "Wait for the checks at the head you pushed, at most an hour",
                "acpmux pr-wait 1234 --repo octo/app --sha 0123abcd --timeout 3600",
            ),
            ("Wait until a pull request merges or closes", "acpmux pr-wait 1234 --until merged"),
        ],
    ),
    (
        "gh-write",
        &[
            (
                "Merge a pull request through this machine's write meter",
                "acpmux gh-write -- pr merge 1234 --squash",
            ),
            (
                "Comment on a private repo's issue",
                "acpmux gh-write --private -- issue comment 12 --body-file note.md",
            ),
        ],
    ),
    (
        "gh-read",
        &[
            (
                "Read a pull request through this machine's one GitHub poller",
                "acpmux gh-read repos/octo/app/pulls/1234",
            ),
            (
                "Read a run's jobs, taking a kept answer up to 5 minutes old",
                "acpmux gh-read 'repos/octo/app/actions/runs/1/jobs?per_page=100' --fresh 300",
            ),
        ],
    ),
    (
        "care",
        &[
            ("Show the disk, its budget and what each family would free", "acpmux care status"),
            ("Run a cleanup pass now", "acpmux care clean"),
        ],
    ),
    (
        "care status",
        &[
            ("Show the disk, its budget and forecast", "acpmux care status"),
            ("The same as JSON", "acpmux --json care status"),
        ],
    ),
    (
        "care clean",
        &[
            ("Report what a pass would remove, acting on nothing", "acpmux care clean --dry-run"),
            (
                "Clean only old worktrees and the npm cache",
                "acpmux care clean --family worktrees --family npm-cache",
            ),
        ],
    ),
    ("care why", &[("Why a path was kept or removed", "acpmux care why ~/src/old-checkout")]),
    (
        "care tick",
        &[
            ("Sample the disk and run a pass if one is due", "acpmux care tick"),
            ("Run the pass even with auto cleanup off", "acpmux care tick --force"),
        ],
    ),
    (
        "care paused-clean",
        &[
            (
                "Print what a paused machine's clean would remove",
                "acpmux care paused-clean ~/src/app",
            ),
            (
                "Remove it, with week-old npm cache entries too",
                "acpmux care paused-clean ~/src/app --cache ~/.npm/_cacache --apply",
            ),
        ],
    ),
    (
        "care install-timer",
        &[(
            "Install the timer that runs care tick every five minutes",
            "acpmux care install-timer",
        )],
    ),
    (
        "who-else",
        &[
            (
                "List the sessions that read or edited these files, here and on peers",
                "acpmux who-else src/lib.rs src/main.rs",
            ),
            ("Ask for the files this chat edited lately, as JSON", "acpmux --json who-else"),
            (
                "Look for sessions on a topic in the last 6 hours",
                "acpmux who-else --topic \"crate split\" --since 6h",
            ),
        ],
    ),
    (
        "ledger",
        &[
            ("Show what the last week cost, per repository", "acpmux ledger"),
            ("Show the last 30 days per pull request", "acpmux ledger --since 30d --by pr"),
            ("Print today's spend per model as JSON", "acpmux --json ledger --since 1d --by model"),
        ],
    ),
    (
        "dispatch",
        &[
            (
                "Send a brief to the least-loaded allowed machine",
                "acpmux dispatch ~/notes/brief.md -m codex/gpt-6-astra",
            ),
            (
                "Send a brief to a named machine with a title and stop condition",
                "acpmux dispatch ~/notes/brief.md --machine mini-3 --title \"Fix 27310\" \
                 --stop-condition \"PR 27310 merged\"",
            ),
            (
                "Send a brief read from stdin to this machine",
                "printf 'Audit the retry path' | acpmux dispatch - --machine local",
            ),
        ],
    ),
    (
        "resolve",
        &[
            (
                "Find the session behind a PR footer's agent link",
                "acpmux resolve \"https://cmux.com/deeplink/agent?id=aid-3f9c2a\"",
            ),
            (
                "Show the machine, lane and pull requests of another machine's session",
                "acpmux resolve mini-3/review-27",
            ),
            ("Show this session's own ids and link", "acpmux resolve @"),
        ],
    ),
    (
        "new",
        &[
            (
                "Start a Codex review session without opening the TUI",
                "acpmux new -m codex/gpt-6-astra -e high -n review-27310 -d \"Review PR 27310\"",
            ),
            (
                "Start an agent in its own worktree on a brief that reports to coord",
                "acpmux new -n fix-27310 --worktree ~/Projects/cmux@origin/main \
                 --prompt-file ~/notes/brief.md --report-to coord -d",
            ),
            (
                "Start a session from inside an agent that is not its child (no turn cards here)",
                "acpmux new -n scratch --no-parent -d \"Look into the flaky test\"",
            ),
            (
                "Run one prompt and print only the final reply",
                "acpmux run -m claude \"Summarize the open TODOs in this repo\"",
            ),
        ],
    ),
    (
        "wait",
        &[
            (
                "Wait up to 30 minutes for a turn and print its reply",
                "acpmux wait review-27310 --timeout 1800 --print",
            ),
            (
                "Wait until both review sessions finish",
                "acpmux wait review-27310 review-27311 --all",
            ),
            (
                "Wait until a session's transcript says SHIP",
                "acpmux wait review-27310 --match SHIP",
            ),
        ],
    ),
    (
        "ensure",
        &[
            (
                "Get coord, creating a Claude session when missing",
                "acpmux ensure coord -m claude/opus",
            ),
            (
                "Get a review session on another machine, created in a folder there",
                "acpmux ensure review-27 --machine mini-3 -m codex --cwd ~/Projects/cmux",
            ),
        ],
    ),
    (
        "continue",
        &[
            (
                "Prepare to continue a session's work on Codex",
                "acpmux continue review-27310 --to codex",
            ),
            (
                "Attach a checked checkpoint to a prepared handoff",
                "acpmux continue --handoff 019a3c2e-7f41-7a2b-9c3d-5e6f7a8b9c0d \
                 --checkpoint lane/fix-27310 --attest",
            ),
            (
                "Start the handoff at a checked checkpoint: send its first message",
                "acpmux continue --handoff 019a3c2e-7f41-7a2b-9c3d-5e6f7a8b9c0d \
                 --checkpoint lane/fix-27310 --attest --start",
            ),
        ],
    ),
    (
        "retry",
        &[
            ("Retry a session's failed last turn now", "acpmux retry review-27310"),
            (
                "Retry a failed turn of a session on another machine",
                "acpmux retry mini-3/review-27",
            ),
        ],
    ),
    (
        "history",
        &[
            ("Show coord's last 20 turns", "acpmux history coord"),
            ("Show only the last 5 turns of a review session", "acpmux history review-27310 -n 5"),
        ],
    ),
    (
        "compare",
        &[(
            "Run one prompt on Claude and Codex and compare",
            "acpmux compare -m claude -m codex/gpt-6-astra \"Why does this test flake?\"",
        )],
    ),
    (
        "search",
        &[(
            "Find a prompt or reply on this machine or its peers",
            "acpmux search resize lag -n 10",
        )],
    ),
    (
        "bg",
        &[
            ("List this agent session's background tasks", "acpmux bg list"),
            ("Start a background test command", "acpmux bg start \"cargo test -p acpmux\""),
        ],
    ),
    (
        "bg start",
        &[("Start a background test command", "acpmux bg start \"cargo test -p acpmux\"")],
    ),
    ("bg list", &[("List this agent session's background tasks", "acpmux bg list")]),
    ("notices", &[("Read a session's inbox notices", "acpmux notices review-27310")]),
    ("open", &[("Open a session in a new cmux workspace", "acpmux open review-27310")]),
    ("open-tab", &[("Open a session as a cmux tab", "acpmux open-tab review-27310")]),
    (
        "skill",
        &[
            ("Print the guide for driving acpmux from a script or agent", "acpmux skill"),
            ("Print the same guide by its other name", "acpmux guide"),
        ],
    ),
    (
        "capabilities",
        &[
            ("List the protocol capability ids this build serves", "acpmux capabilities"),
            ("Print them as a JSON object", "acpmux capabilities --json"),
        ],
    ),
    (
        "preset",
        &[
            ("List every preset", "acpmux preset"),
            (
                "Set a preset for Codex on Astra at high effort",
                "acpmux preset astra harness=codex model=gpt-6-astra effort=high",
            ),
            ("Remove a preset", "acpmux preset astra --clear"),
        ],
    ),
    (
        "defaults",
        &[
            ("Show the defaults for Claude sessions", "acpmux defaults claude"),
            (
                "Make Claude sessions default to Opus at high effort",
                "acpmux defaults claude model=claude-opus-5 effort=high",
            ),
            ("Clear one default key", "acpmux defaults claude effort="),
        ],
    ),
    (
        "last",
        &[
            ("Print a review session's last reply", "acpmux last review-27310"),
            ("Print coord's last 3 replies, newest last", "acpmux last coord -n 3"),
            (
                "Print the last reply of a session on another machine",
                "acpmux last mini-3/review-27",
            ),
        ],
    ),
    (
        "pending",
        &[
            ("List permission requests waiting for an answer", "acpmux pending"),
            ("List them as JSON for a script", "acpmux pending --json"),
        ],
    ),
    (
        "send",
        &[
            (
                "Send to the one live `review`, here or on another machine",
                "acpmux send review \"ship it\"",
            ),
            ("Send to `review` on machine hb", "acpmux send hb/review \"ship it\""),
            ("Send to a session by its id prefix", "acpmux send 0199aaaa \"ship it\""),
            (
                "Send coord a message and return at once",
                "acpmux send --no-wait coord \"PR 27310 merged\"",
            ),
            (
                "Ask a session a question and print only its reply",
                "acpmux send review-27310 -q \"Is the diff safe to land?\"",
            ),
            (
                "Send a screenshot with the message",
                "acpmux send fix-27310 --attach ~/notes/before.png \"The caret jumps after paste\"",
            ),
            (
                "Message every live session tagged area=acpmux, on every machine",
                "acpmux send --tag area=acpmux \"base is green again; update your PRs\"",
            ),
            (
                "List who a tagged send would reach, and send nothing",
                "acpmux send --tag area=acpmux --dry-run \"hello\"",
            ),
        ],
    ),
    (
        "deliver",
        &[
            (
                "From an agent session, leave Sam a report without waking anyone",
                "acpmux deliver --target reports:sam \"PR 27310 landed\"",
            ),
            (
                "From an agent session, leave a report from stdin for coordinators",
                "printf 'Nightly is green' | acpmux deliver --target reports:sam \
                 --audience coordinator -",
            ),
        ],
    ),
    (
        "attach",
        &[
            ("Open the TUI on coord", "acpmux attach coord"),
            ("Open the TUI on the session list", "acpmux attach"),
            ("Follow a session as plain text", "acpmux attach review-27310 --plain"),
        ],
    ),
    (
        "resume-here",
        &[
            (
                "Run a Claude Code or Codex chat in this terminal once its turn ends",
                "acpmux resume-here review-27310",
            ),
            ("Print the resume command instead of running it", "acpmux resume-here coord --print"),
        ],
    ),
    (
        "stdio",
        &[
            ("Serve an editor ACP sessions on Claude", "acpmux stdio -m claude"),
            (
                "Serve Codex sessions that approve edits",
                "acpmux stdio -m codex/gpt-6-astra --policy approve-edits",
            ),
        ],
    ),
    (
        "cli-agent",
        &[
            (
                "Make a CLI a harness: prompt on stdin, reply from stdout",
                "acpmux cli-agent -- /usr/local/bin/my-agent --plain",
            ),
            (
                "Pass the prompt as an argument to a program that needs a terminal",
                "acpmux cli-agent --prompt-arg --tty -- unii chat",
            ),
        ],
    ),
    (
        "uniichat-agent",
        &[
            ("Serve ACP backed by uniichat.com", "acpmux uniichat-agent"),
            ("Sign in to uniichat.com (no `unii` program needed)", "acpmux uniichat-agent login"),
            (
                "Serve ACP backed by your own `unii serve`",
                "acpmux uniichat-agent --url http://127.0.0.1:8787",
            ),
        ],
    ),
    (
        "web",
        &[
            ("Open the dashboard in the browser", "acpmux web"),
            ("Open the NEXT agent pane in the browser", "acpmux web --app"),
            ("Only print the dashboard URL", "acpmux web --no-open"),
        ],
    ),
    (
        "board",
        &[
            ("Show this device's branch board (Labs > Show Preview Features)", "acpmux board"),
            ("The same board as JSON", "acpmux --json board"),
        ],
    ),
    (
        "scorecard",
        &[
            (
                "Compare each feature on against off over the last day",
                "acpmux scorecard --since 24h --by feature",
            ),
            (
                "The 10 sessions that spent most this week",
                "acpmux scorecard --since 7d --by session --limit 10",
            ),
        ],
    ),
    (
        "scorecard replay",
        &[
            (
                "Check every session's log against the cache-prefix invariants",
                "acpmux scorecard replay",
            ),
            (
                "Check two sessions from a copied state directory",
                "acpmux scorecard replay coord api-review --home ./fixtures/state",
            ),
        ],
    ),
    (
        "fetch",
        &[
            (
                "Download a file, checking its digest",
                "acpmux fetch https://example.com/model.bin -o model.bin --sha256 0123abcd",
            ),
            (
                "Download a release tarball",
                "acpmux fetch https://example.com/a.tar.gz --output a.tar.gz",
            ),
        ],
    ),
    (
        "role",
        &[
            ("Claim a goal for this session", "acpmux role claim goal:ci-linux-on-pool"),
            ("List every role held here", "acpmux role ls"),
        ],
    ),
    (
        "role release",
        &[
            ("Give a goal up", "acpmux role release goal:ci-linux-on-pool"),
            (
                "Give it up for another session",
                "acpmux role release goal:ci-linux-on-pool --session coord",
            ),
        ],
    ),
    ("role ls", &[("List every role and successor entry here", "acpmux role ls")]),
    (
        "gh-read",
        &[
            (
                "A pull request's checks through this machine's one poller",
                "acpmux gh-read repos/manaflow-ai/cmux/commits/main/check-runs",
            ),
            (
                "Take a kept answer up to 5 minutes old",
                "acpmux gh-read repos/manaflow-ai/cmux/pulls/1 --fresh 300",
            ),
        ],
    ),
    (
        "scorecard replay",
        &[
            (
                "Check every recorded session against the cache invariants",
                "acpmux scorecard replay",
            ),
            (
                "Check a fixture copy of a state directory, as CI does",
                "acpmux scorecard replay --home ./fixtures/state",
            ),
        ],
    ),
    ("restore", &[("Bring an archived chat back, its log too", "acpmux restore my-chat")]),
    (
        "care",
        &[
            ("The disk, its budget and what each family would free", "acpmux care status"),
            ("A pass now, under the budget", "acpmux care clean"),
        ],
    ),
    ("care status", &[("The disk, its budget and forecast", "acpmux care status")]),
    (
        "care clean",
        &[
            ("Report what a pass would free, acting on nothing", "acpmux care clean --dry-run"),
            ("Clean only worktrees", "acpmux care clean --family worktrees"),
        ],
    ),
    ("care why", &[("Why a path was kept or removed", "acpmux care why ~/wt/old-branch")]),
    (
        "care tick",
        &[
            ("Run a pass if one is due, as the timer does", "acpmux care tick"),
            ("Run it even with auto cleanup off", "acpmux care tick --force"),
        ],
    ),
    ("care install-timer", &[("Run the tick every five minutes", "acpmux care install-timer")]),
    (
        "gh-read",
        &[
            (
                "A run's jobs through this machine's one GitHub poller",
                "acpmux gh-read 'repos/octo/app/actions/runs/1/jobs?per_page=100'",
            ),
            (
                "Take a kept answer up to five minutes old",
                "acpmux gh-read repos/octo/app/pulls/1234 --fresh 300",
            ),
        ],
    ),
    (
        "restore",
        &[(
            "Bring an archived chat back, its log fetched from cloud history if offloaded",
            "acpmux restore api-review",
        )],
    ),
    (
        "scorecard replay",
        &[
            ("Check every recorded session's cache-prefix invariants", "acpmux scorecard replay"),
            (
                "Check a fixture state directory in CI",
                "acpmux scorecard replay --home ./fixtures/state",
            ),
        ],
    ),
    (
        "care",
        &[
            ("The disk, its budget and what each family would free", "acpmux care status"),
            ("What a pass would remove, acting on nothing", "acpmux care clean --dry-run"),
        ],
    ),
    ("care status", &[("The disk, its budget and forecast", "acpmux care status")]),
    (
        "care clean",
        &[
            ("Run a pass now, under the disk budget", "acpmux care clean"),
            ("Only report, for worktrees alone", "acpmux care clean --dry-run --family worktrees"),
        ],
    ),
    (
        "care why",
        &[("Why a path was kept or removed", "acpmux care why ~/.wt/checkouts/app/lane--fix")],
    ),
    (
        "care tick",
        &[
            ("Sample the disk and run a pass if one is due", "acpmux care tick"),
            ("Run the pass even with auto cleanup off", "acpmux care tick --force"),
        ],
    ),
    (
        "care install-timer",
        &[("Install the five-minute timer that runs tick", "acpmux care install-timer")],
    ),
    (
        "care paused-clean",
        &[
            (
                "Plan a paused machine's clean of a checkout; removes nothing",
                "acpmux care paused-clean ~/src/app --cache ~/.cache/sccache",
            ),
            (
                "Remove what the plan names, ended worktrees too",
                "acpmux care paused-clean ~/src/app --ended-worktrees --apply",
            ),
        ],
    ),
    (
        "gh-write",
        &[(
            "Run a gh write with this shell's own login",
            "acpmux gh-write -- pr merge 12 --squash",
        )],
    ),
];
