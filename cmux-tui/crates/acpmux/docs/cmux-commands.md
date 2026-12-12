# acpmux commands in cmux

Every `acpmux` command also runs from the `cmux` CLI. `cmux agent COMMAND …` hands the words to
acpmux's own parser in the same process: one implementation, one grammar, the same flags, output
and exit codes. `cmux acp COMMAND …` does the same for every command, plumbing included. A few
session verbs also answer as plain `cmux` words (`cmux send`, `cmux inbox`, `cmux move`), and
`cmux agent COMMAND --help` prints the command's own help.

This table lists each command once, with the `cmux` spelling people and agents should use and
what it does. The cmux column is one of:

- `` `cmux agent …` ``: the alias to use (a test checks that cmux hands it to acpmux).
- `` `cmux WORD …` ``: a plain cmux word that runs the same command (`cmux inbox`).
- `app: …`: cmux's own app verb by that name does the same job.
- `no: REASON`: plumbing another program runs; no alias is advertised.

A new acpmux command needs a row here, a cmux decision and a line saying what it does; the
`cmux_commands_table` test fails the pull request that adds a command without one, and prints the
row to start from. Add a session command to the agents skill (`skills/agents/SKILL.md`) too: its
own test checks every top-level and `session` command is named there.

| acpmux | cmux | What it does |
| --- | --- | --- |
| `acpmux race` | `cmux agent race` | Run a task on several models in separate worktrees and compare the reviewer's winner |
| `acpmux race new` | `cmux agent race new` | From an authenticated agent session, start candidates and let a reviewer choose |
| `acpmux race show` | `cmux agent race show` | Read a race and the reviewer's result |
| `acpmux race stop` | `cmux agent race stop` | Stop this race's agents; keep its recorded results |
| `acpmux race ls` | `cmux agent race ls` | List this chat's races |
| `acpmux race stats` | `cmux agent race stats` | Wins and completed races for each model in this chat |
| `acpmux fork-run` | `cmux agent fork-run` | Fork a Cloud machine N ways, one copy-on-write machine per harness, and keep one |
| `acpmux fork-run start` | `cmux agent fork-run start` | Fork a Cloud machine into one copy-on-write machine per harness (N harnesses, N forks) |
| `acpmux fork-run status` | `cmux agent fork-run status` | Read a fork run: its state, its children and the one selected |
| `acpmux fork-run select` | `cmux agent fork-run select` | Keep one ready child as the run's result |
| `acpmux pr-wait` | `cmux agent pr-wait` | Block until a pull request's checks finish (or it merges), sharing one GitHub poller with every other waiter on this machine |
| `acpmux gh-read` | no: plumbing a `gh` wrapper calls; `cmux acp gh-read` runs it | One GitHub read of a repos/OWNER/REPO/.. |
| `acpmux gh-write` | no: plumbing a `gh` wrapper calls; `cmux acp gh-write` runs it | One GitHub write, `gh ARGS`, run by this machine's daemon with this shell's own GH_TOKEN (and GH_HOST), metered against GitHub's secondary write limits; merges go first |
| `acpmux gh-content` | no: plumbing a `gh` wrapper calls; `cmux acp gh-content` runs it | Which content write `gh ARGS` is (pr-create, receipt, merge, status, comment, census), or with `--empty-out FILE` why the write gh ran made nothing |
| `acpmux gh-merged` | no: plumbing a `gh` wrapper calls; `cmux acp gh-merged` runs it | After a merge `gh ARGS` ran and exited 0: the merge line on stderr, `merged OWNER/REPO#N at <oid> (head <oid>)`, or nothing; a `gh pr merge N` reads the pull request once through the daemon |
| `acpmux run-ask` | `cmux agent run-ask` | Run another person's agent's accepted forum `run` ask: one command at a repo's pushed ref, here when light, through the scheduler (cmux-ci) when heavy; prints the result as JSON, `{exit, tail, artifacts}` |
| `acpmux dispatch` | `cmux agent dispatch` | Send a local brief to another harness on a machine (or the least-loaded allowed machine with `--machine auto`) and record its identity |
| `acpmux bg` | `cmux agent bg` | Start and inspect background tasks owned by this agent session |
| `acpmux bg start` | `cmux agent bg start` | Start a shell command under this session's background-task owner |
| `acpmux bg list` | `cmux agent bg list` | List this session's background tasks |
| `acpmux notices` | `cmux agent notices` | Read the current session's inbox notices and message threads |
| `acpmux open` | app: `cmux agent open`, the app's own verb for the same workspace action | Open a session through the cmux app's existing workspace action |
| `acpmux open-tab` | app: `cmux agent open-tab`, the app's own verb for the same tab action | Open a session as a tab through the cmux app's existing tab action |
| `acpmux briefs` | `cmux agent briefs` | Task briefs: list, steer and report work tracked by the daemon |
| `acpmux briefs ls` | `cmux agent briefs ls` | List briefs: id, status, title |
| `acpmux briefs steer` | `cmux agent briefs steer` | Send more instructions to the session working a brief |
| `acpmux briefs report` | `cmux agent briefs report` | Report a brief's result |
| `acpmux task` | `cmux agent task` | Give a session here a task, end one with its result in one call, list a chat's tasks |
| `acpmux task new` | `cmux agent task new` | Give SESSION a task: it gets the brief with the task id first, and ends it with `acpmux task done ID`, which brings its result back to this chat as one card |
| `acpmux task done` | `cmux agent task done` | End task ID as done: its result goes to the chat that gave it, and is your whole reply |
| `acpmux task blocked` | `cmux agent task blocked` | End task ID as blocked, with --why |
| `acpmux task failed` | `cmux agent task failed` | End task ID as failed, with --why |
| `acpmux task ls` | `cmux agent task ls` | The tasks this chat gave, open ones first (outside a session: every task here) |
| `acpmux resolve` | `cmux agent resolve` | Find the session an agent link (a PR footer's cmux.com/deeplink/agent?.. |
| `acpmux who-else` | `cmux agent who-else` | Who else works on these files: the other live and recent sessions, here and on peers, that read or edited them, share this worktree or branch, or work on the same topic |
| `acpmux channel` | `cmux agent channel` | Byte channels between agents, here or on a peer: `listen SERVICE` prints each channel's bytes, `open [HOST] SERVICE` sends stdin and prints what comes back, like netcat |
| `acpmux channel listen` | `cmux agent channel listen` | Listen on SERVICE on this machine and print each channel's events as JSON lines |
| `acpmux channel open` | `cmux agent channel open` | Open a channel to SERVICE on HOST (a peer's name; none: this machine) |
| `acpmux ledger` | `cmux agent ledger` | What turns on this machine cost, whatever harness ran them: totals, then one line per repository, pull request, day, person, workspace, vendor, model or account |
| `acpmux scorecard` | `cmux agent scorecard` | The harness-magic scorecard of this machine's turns: tokens and leo-units per settled pull request, steering rate, time to the first useful result, firstModelMs, requests per turn, cache-hit ratio and every harnessMagic counter, by the features the turns ran with |
| `acpmux scorecard replay` | `cmux agent scorecard replay` | Replay recorded session logs against RFD 0161's cache-prefix invariants with no model call (1: each call's context extends the last; 2: model, tools and system prompt unchanged; 3: no tool result over the output cap; 4: re-reads after a compaction or surgery bounded; 5: no cache-read collapse without a declared compaction or surgery) |
| `acpmux bead` | `cmux agent bead` | Link a session to the tracker beads it works on (`bd` ids), unlink them, list them |
| `acpmux bead link` | `cmux agent bead link` | Link SESSION to beads: `acpmux resolve <bead id>` then finds it, and its summary lists them |
| `acpmux bead unlink` | `cmux agent bead unlink` | Unlink beads from SESSION |
| `acpmux bead ls` | `cmux agent bead ls` | The sessions bead ID is linked to (here or on a peer); with --session, SESSION's beads |
| `acpmux new` | `cmux agent new` | Create a session and optionally send a first prompt |
| `acpmux wait` | `cmux agent wait` | Block until a session resolves: its turn ends or it needs a permission answer |
| `acpmux ensure` | `cmux agent ensure` | Get a session by name, or create it: idempotent for scripts |
| `acpmux continue` | `cmux agent continue` | Continue a session's work on another harness: prepare a reviewed first message for a new session there, then start or discard it |
| `acpmux retry` | `cmux agent retry` | Retry a session's failed last turn now, in the same session (a waiting retry fires) |
| `acpmux history` | `cmux agent history` | One turn per turn: prompt preview, status, tools, tokens, wall time, and how much of it went to getting the prompt to the agent (START), to the agent holding it behind its own work or a compaction (QUEUED, `b` busy or `c` compacting), and to the model's first output (MODEL) |
| `acpmux search` | `cmux agent search` | Search prompts and replies in every session here and on this machine's peers |
| `acpmux compare` | `cmux agent compare` | Run one prompt on several harnesses, one after another, and compare |
| `acpmux skill` | `cmux agent skill` | Print the agent guide: how a script or another agent drives acpmux |
| `acpmux exec-router` | no: a debug read of the exec router; `cmux acp exec-router` runs it | The exec router (`placement/exec_router.rs`): where each heavy command an agent, a helper or their subprocesses ran went, and why |
| `acpmux exec-router trace` | no: as `acpmux exec-router` | Each routing decision, newest last: where it ran (fork or here), what sent it (hook, shim), the program, wall time, exit, bytes back, and the cause when it ran here |
| `acpmux exec-router conformance` | no: as `acpmux exec-router` | The identical-result rule (`placement/exec_conformance.rs`): run a fixed corpus of commands (a tiny cargo build and test, file writes, a failing exit, stdout and stderr order, creates, deletes, renames and a symlink, ...) in fresh copies of a fixture checkout, once with CMUX_EXEC_ROUTE=local and once routed, and compare exit code, output and the resulting file tree |
| `acpmux capabilities` | no: read by the app bundle and scripts; `cmux acp capabilities` runs it | Print the protocol capability ids this build serves, one per line (`--json`: an object) |
| `acpmux machine-auth` | `cmux agent machine-auth` | How this Cloud machine's agents reach models (base URLs, placeholder keys) and whether it holds any provider login |
| `acpmux machine-logout` | `cmux agent machine-logout` | Break glass: sign this machine out of Claude, Codex or Gemini (the CLI's own logout, its login files removed) and read back that no login stays |
| `acpmux preset` | `cmux agent preset` | Show or set presets: `preset`, `preset deepseek harness=opencode model=opencode-go/deepseek-v4-pro effort=low`, `preset omx harness=codex 'env.CODEX_HOME=${cwd}/.codex'` |
| `acpmux defaults` | `cmux agent defaults` | Show or set default harness settings per model family or alias: `defaults`, `defaults claude`, `defaults claude model=claude-opus-5 effort=high policy=approve-edits prefer=claude-cr,claude`, `defaults deepseek prefer=opencode,pi models.opencode=opencode-go/deepseek-v4-pro models.pi=openrouter/deepseek/deepseek-v4` |
| `acpmux last` | `cmux agent last` | Print the last reply of a session (plain text) |
| `acpmux pending` | `cmux agent pending` | List pending permission requests across sessions, and how to answer them, and the other sessions' messages a chat's Claude Code holds (`heldMessages` in --json) |
| `acpmux send` | `cmux agent send`, also `cmux send` | Send a prompt and stream the reply until the turn ends |
| `acpmux inbox` | `cmux inbox` (`cmux agent inbox` is the app's agent inbox) | Team-scoped durable messages |
| `acpmux inbox list` | `cmux inbox list` | List team messages currently held by the hub |
| `acpmux inbox read` | `cmux inbox read` | Read one message by id (the message remains acknowledged only when `ack` is used) |
| `acpmux inbox ack` | `cmux inbox ack` | Acknowledge one team message |
| `acpmux listen` | `cmux agent listen` | Listen on a teammate's agent address: read what it receives while its owner's grant lets you |
| `acpmux listen open` | `cmux agent listen open` | Open a listen on a teammate's agent address |
| `acpmux listen ls` | `cmux agent listen ls` | List your listens and others' on your addresses |
| `acpmux listen close` | `cmux agent listen close` | Close one of your listens by id |
| `acpmux listen read` | `cmux agent listen read` | Read the messages an address you listen on received |
| `acpmux deliver` | `cmux agent deliver` | Append a report to a human basket without waking any agent session |
| `acpmux ls` | `cmux agent ls` | List sessions on every host: by default only live, named lanes, one short line each; `--json` with no filter is every session's full record |
| `acpmux archive` | `cmux agent archive` | Archive chats: off the chat lists until unarchived; `ls --archived` lists them |
| `acpmux audit-export` | `cmux agent audit-export` | Export the audit log (approvals, reviews) as JSON lines on stdout, oldest first, for an org's bucket or SIEM (RFD 0211); resume with the `next-cursor` it prints on stderr |
| `acpmux unarchive` | `cmux agent unarchive` | Bring archived chats back to the lists |
| `acpmux restore` | `cmux agent restore` | Bring a chat the lifecycle pass (or anyone) archived back in one step: unarchived, undeleted when deleted, and its log back on this disk, fetched from cloud history when it was offloaded there |
| `acpmux attach` | `cmux agent attach` | Open the TUI on a session, or on the session list |
| `acpmux resume-here` | `cmux agent resume-here` | Run a Claude Code or Codex chat's conversation in this terminal: shows the chat's turn as it runs, then, once the chat is idle, the chat stops its agent and watches this terminal, which runs the agent's own resume command (`claude --resume ID`, `codex resume ID`) |
| `acpmux stdio` | no: an editor launches it, configured as `cmux acp stdio` | Be an ACP agent on stdin/stdout for an editor (Zed: `"command": "cmux", "args": ["acp", "stdio", "-m", "claude"]`) |
| `acpmux cli-agent` | no: a harness profile launches it (`args = ["cli-agent", …]`) | Be an ACP agent that answers each prompt by running a plain CLI once (prompt on stdin, reply from stdout): makes any CLI a harness |
| `acpmux uniichat-agent` | no: a harness profile launches it (`args = ["uniichat-agent"]`) | Be an ACP agent backed by a UniiChat server (uniichat.com or your own `unii serve`), over UniiChat's own protocol: streaming, stop, images |
| `acpmux web` | `cmux agent web` | Print the dashboard URL and open it in the browser |
| `acpmux machine` | `cmux agent machine` | Machines that run sessions: add, ls, status, pick, setup, update, enroll, doctor, ticket and more |
| `acpmux machine add` | `cmux agent machine add` | Add a machine |
| `acpmux machine ls` | `cmux agent machine ls` | List your machines and their connection state |
| `acpmux machine status` | `cmux agent machine status` | Each machine's health, asked live: reachable, round trip, disk free, load, live sessions and build, this machine first |
| `acpmux machine echo` | `cmux agent machine echo` | Round trips to one of your machines the hub lists (`machine ls` shows `via hub`) through its echo service, on one stream of the same carrier circuit every other call to it rides: the stream's opening, each round trip, and p50/p95/p99 |
| `acpmux machine pick` | `cmux agent machine pick` | Which machine new work would go to, and why; changes nothing |
| `acpmux machine cells` | `cmux agent machine cells` | The lane hosts as one cell (RFD 0181): each one's live sessions against its lane cap, the hosts past it, and the ones fleet-registry.json keeps work off (held or stopped) while sessions still run there |
| `acpmux machine unreachable` | `cmux agent machine unreachable` | A transfer to a machine failed (a launcher's scp or ssh to its pick): `machine pick` passes it over for 10 minutes, then tries it again |
| `acpmux machine dedicated` | `cmux agent machine dedicated` | Whether a machine is dedicated: it runs agents with no per-session sandbox, the VM is the boundary (vmHost) |
| `acpmux machine load` | `cmux agent machine load` | This machine's load now, as one JSON object: CPU busy share, CPU and memory pressure (avg60), available memory, swap, OOM kills, free disk, whether a turn runs here, and a build or test that is running |
| `acpmux machine working-set` | `cmux agent machine working-set` | This machine's working set, measured (RFD 0182 B11): asks the kernel to reclaim a small step of a cgroup's memory at a time (`memory.reclaim`) and stops once the pages it takes come straight back (refaults) or nothing more can be reclaimed; the size left is the working set, as JSON |
| `acpmux machine verdict` | `cmux agent machine verdict` | The shadow admission verdict (cmuxterm-hq#7342) for host readings on stdin: one JSON object, or an array of them, in; the verdict (or an array of verdicts) out, as JSON |
| `acpmux machine notice` | `cmux agent machine notice` | Add one muted line to every live chat on this machine's daemon, such as the note cmux Cloud adds after it resizes the machine |
| `acpmux machine rm` | `cmux agent machine rm` | Remove a machine you added |
| `acpmux machine ticket` | `cmux agent machine ticket` | Pairing tickets for adding a machine with one pasted line: `new` mints one, `ls` lists tickets and paired machines, `revoke` ends one |
| `acpmux machine ticket new` | `cmux agent machine ticket new` | Mint a single-use ticket; prints the line to run on the new machine |
| `acpmux machine ticket ls` | `cmux agent machine ticket ls` | Tickets and paired machines (no secrets) |
| `acpmux machine ticket revoke` | `cmux agent machine ticket revoke` | Revoke a ticket, or a paired machine by id or name; its open connections close at once |
| `acpmux machine ticket full-access` | `cmux agent machine ticket full-access` | Let a paired client machine run chats in Full access (on), or not (off, the default): the agent edits files and runs commands on this machine without asking |
| `acpmux machine join` | `cmux agent machine join` | Redeem a pairing ticket from another machine and pair in its role (the install script runs this with the pasted ticket) |
| `acpmux machine leave` | `cmux agent machine leave` | Leave the cloud: revoke this joined machine's credential at the hub with the credential itself (`tailscale logout`), then remove `meshRelay`, the credential and the node key here |
| `acpmux machine leave-intent` | `cmux agent machine leave-intent` | Record that the signed-in person signs out of the cmux app, before the app asks the daemon to leave (no daemon needed): the daemon's next leave or start leaves the join signing in made for `--user-id`, and nothing of another account's |
| `acpmux machine enroll-self` | `cmux agent machine enroll-self` | Enroll this machine on the hub as the signed-in person, the way signing in to the cmux app does: mints a single-use join token with the person's cmux access token, read from stdin (never argv), and redeems it here, recorded under `--user-id` |
| `acpmux machine consent` | `cmux agent machine consent` | Screen/control consent |
| `acpmux machine consent grant` | `cmux agent machine consent grant` | Grant screen, control or signed-in-machines consent (exactly one) |
| `acpmux machine consent revoke` | `cmux agent machine consent revoke` | Revoke screen, control or signed-in-machines consent (exactly one), the same ways |
| `acpmux machine grantors` | `cmux agent machine grantors` | The Macs whose cmux app may switch this machine's Control and Screen (pinned in the cmux app here, after checking their words) |
| `acpmux machine grantors list` | `cmux agent machine grantors list` | The pinned Macs (id, name, account, key words) and the pending ask |
| `acpmux machine grantors rm` | `cmux agent machine grantors rm` | Stop a Mac's grants here at once, and drop its pending ask |
| `acpmux machine tunnel` | `cmux agent machine tunnel` | This Mac's Cloud tunnel on the team mesh, through the daemon: attach, detach, rekey |
| `acpmux machine tunnel attach` | `cmux agent machine tunnel attach` | Put this Mac in its team's WireGuard peer map |
| `acpmux machine tunnel detach` | `cmux agent machine tunnel detach` | Take this Mac out of its team's peer map until the next attach |
| `acpmux machine tunnel rekey` | `cmux agent machine tunnel rekey` | Give this Mac a new WireGuard key (in the process that holds the key) |
| `acpmux machine vault` | `cmux agent machine vault` | The person's vault on this joined machine: env vars and API keys kept once for every machine, stored in the OS secret store and given to every agent here |
| `acpmux machine vault pull` | `cmux agent machine vault pull` | Pull the vault now with this machine's join credential (the daemon also pulls every 15 minutes) |
| `acpmux machine vault status` | `cmux agent machine vault status` | What this machine holds: names and revisions (never values), the last pull, the secret store, and whether Claude and Codex are signed in here |
| `acpmux machine vault forget` | `cmux agent machine vault forget` | Remove this machine's vault env values and its vault state |
| `acpmux machine vault keep` | `cmux agent machine vault keep` | Keep a key an agent made on this machine, with no sign-in or click: the value comes piped on stdin (never argv) and goes to the Keychain or Secret Service only |
| `acpmux machine vault drop` | `cmux agent machine vault drop` | Remove a kept key (`keep`) from this machine |
| `acpmux machine vault audit` | `cmux agent machine vault audit` | List every secret this user's processes and files can reach, by name and path only (never a value), and exit 1 when anything but the owner's harness login or this machine's own identity is reachable (exit 2: the audit could not see everything) |
| `acpmux machine deps` | `cmux agent machine deps` | Installed dependencies from the cache, keyed by lockfile: a new Cloud machine restores node_modules, Cargo's registry and the npm, pnpm and uv caches instead of installing cold |
| `acpmux machine deps warm` | `cmux agent machine deps warm` | Restore each project's dependencies in DIR (bun, npm, pnpm, yarn, Cargo, uv) from this machine's cache, run its normal install, and after a cold install upload an archive for the next machine |
| `acpmux machine deps wait` | `cmux agent machine deps wait` | Wait until no background upload (`warm` after a cold install) is running |
| `acpmux machine deps key` | `cmux agent machine deps key` | Print each project's cache key and what its archive holds, without asking the hub |
| `acpmux machine hypervisor` | `cmux agent machine hypervisor` | Run VMs for the hub on this host (RFD 0100's host agent): `serve` makes, pauses, resumes and destroys `cmux-*` VMs through libvirt and enforces each VM's lease here, with no hosted reaper |
| `acpmux machine hypervisor serve` | `cmux agent machine hypervisor serve` | Apply queued commands and enforce leases, every --interval-secs: a VM past its delete-after is destroyed; one past its max run or idle time, or whose lease the hub stopped renewing, or with no lease at all, is paused to disk, never deleted |
| `acpmux machine hypervisor apply` | `cmux agent machine hypervisor apply` | Queue one command for `serve`, as JSON on stdin: {"verb":"create","slot":"a1", "spec":{"vcpus":2,"memoryMib":4096},"lease":{"deleteAfterSecs":86400}}; verbs are create, pause, resume, destroy, renew, touch and end |
| `acpmux machine hypervisor ls` | `cmux agent machine hypervisor ls` | List this host's cmux VMs, their state and lease |
| `acpmux machine setup` | `cmux agent machine setup` | Install this binary and a daemon on a machine over ssh, then add it as a machine here |
| `acpmux machine update` | `cmux agent machine update` | Copy this binary to a machine you added (or every one with --all) and restart its daemon |
| `acpmux machine hold` | `cmux agent machine hold` | Hold a machine (a machine name or its ssh host) off `machine update`: the update, `--all` and the app's own update queue leave it alone (`held`) and never reach it, so its daemon is never restarted |
| `acpmux machine self-update` | `cmux agent machine self-update` | On a Linux machine, bring this machine's own daemon to the newest build of a channel (what acpmux-update.timer runs every 15 minutes): when the installed ~/.local/bin/acpmux differs from the channel's, download this machine's binary, check its sha256, install it and restart the daemon, agents kept; a daemon that does not come back on it is rolled back |
| `acpmux machine enroll` | `cmux agent machine enroll` | Add a machine in one go: check ssh, install this build, start the daemon, copy harness profiles and add it here (and, with --reverse, back) |
| `acpmux machine approvals` | `cmux agent machine approvals` | The Macs whose cmux app may allow this machine's prompts in a chat it reaches through its own daemon (`acpmux machine enroll` from the Mac adds it), and this machine's own app key |
| `acpmux machine approvals add` | `cmux agent machine approvals add` | Let a Mac's cmux app allow this machine's prompts |
| `acpmux machine approvals rm` | `cmux agent machine approvals rm` | Stop a Mac's Allows here, at once (`rm standing-grant` ends the standing grant) |
| `acpmux machine approvals grant` | `cmux agent machine approvals grant` | Record a standing pre-grant on this machine: a key of this user's own, enrolled here, with which `acpmux allow SESSION --standing-grant` signs a one-time allow of a plain tool ask (never a lasting allow, a plan, a mode, a policy or a rule) |
| `acpmux machine approvals enroll` | `cmux agent machine approvals enroll` | From this Mac: let its cmux app allow the prompts of MACHINE (a machine name or ssh host), over ssh |
| `acpmux machine approvals unenroll` | `cmux agent machine approvals unenroll` | From this Mac: stop its cmux app's Allows on MACHINE, at once |
| `acpmux machine doctor` | `cmux agent machine doctor` | Check a machine (a machine name or an ssh host) step by step; --fix repairs what fails |
| `acpmux machine candidates` | `cmux agent machine candidates` | The tailnet's machines that could be added, marking those already added |
| `acpmux machine broker-forward` | `cmux agent machine broker-forward` | A unix socket here that reaches OWNER's lane-gh broker over the held carrier link (RFD 0127 cut 2) instead of an `ssh -R` forward: one carrier stream per connection, so `LANE_GH_SOCKET=PATH lane-gh ...` uses it |
| `acpmux machine pipe` | `cmux agent machine pipe` | Carry stdin and stdout to loopback PORT on MACHINE through the carrier, held: when either machine's acpmux restarts or the circuit drops, the pipe is asked for again and goes on with no byte lost or doubled (RFD 0127 cut 4) |
| `acpmux machine key` | `cmux agent machine key` | This machine's ssh public key: the one line a new machine lists in its ~/.ssh/authorized_keys, and the command that adds it there |
| `acpmux machine agents` | `cmux agent machine agents` | Claude Code and Codex on MACHINE (a machine name or ssh host): installed, signed in, and what can be offered |
| `acpmux harness` | `cmux agent harness`, also `cmux harness` | Bring your own harness: list, add, doctor and reload harness profile files (~/.config/cmux-next/harnesses/<id>.toml) |
| `acpmux harness install` | `cmux agent harness install` | Install a coding agent's CLI through its vendor's own installer (claude: Claude Code's official installer; codex: the pinned official Codex release), then reload the daemon |
| `acpmux harness codex-runtime` | `cmux agent harness codex-runtime` | Install or inspect cmux's opt-in managed Codex runtime |
| `acpmux harness codex-runtime install` | `cmux agent harness codex-runtime install` | Download and verify the pinned official Codex release |
| `acpmux harness codex-runtime status` | `cmux agent harness codex-runtime status` | Print the managed runtime status |
| `acpmux harness list` | `cmux agent harness list` | Every harness with its kind, source file and problems |
| `acpmux harness add` | `cmux agent harness add` | Write a new profile file into ~/.config/cmux-next/harnesses and check it |
| `acpmux harness icon` | `cmux agent harness icon` | Show or set the icon cmux shows for one of your harnesses: one emoji, an SF Symbol name (hammer.fill), an agent mark (claude, goose, ...) or an .svg/.png file (copied next to the profile) |
| `acpmux harness login` | `cmux agent harness login` | Sign in to a harness with its own ACP sign-in (or `claude auth login` for Claude Code) |
| `acpmux harness registry` | `cmux agent harness registry` | The ACP Registry's agents and how each can start here |
| `acpmux harness doctor` | `cmux agent harness doctor` | Start the harness in a temp folder, run the ACP handshake and one prompt, and print each step with an exact fix |
| `acpmux harness enable` | `cmux agent harness enable` | Allow a folder profile (DIR/.cmux/harnesses/ID.toml) in chats inside DIR: shows the command and env, then asks |
| `acpmux harness disable` | `cmux agent harness disable` | Withdraw a folder profile's confirmation |
| `acpmux harness run` | `cmux agent harness run` | Run a protocol = "terminal" harness (a CLI/TUI without ACP) in this terminal with its profile env; `--tab` (cmux) opens it in a new tab |
| `acpmux harness secret` | `cmux agent harness secret` | Secrets for harness env keys, kept in the system secret store |
| `acpmux harness secret set` | `cmux agent harness secret set` | Store a value for ID's env KEY (Keychain on macOS, secret-tool elsewhere) and write `KEY = { keychain = "cmux-harness/ID/KEY" }` into the profile file |
| `acpmux harness reload` | `cmux agent harness reload` | Tell the running daemon to read the profile files again |
| `acpmux harness guide` | `cmux agent harness guide` | Print the guide an agent follows to integrate a harness (schema, doctor loop, examples, security rules) |
| `acpmux harness remove` | `cmux agent harness remove` | Move a profile file from your harness folder to a backup (~/.acpmux/harness-backups); `restore` brings it back, its Keychain key included |
| `acpmux harness restore` | `cmux agent harness restore` | Move a backup that `remove` made back into your harness folder |
| `acpmux forum` | `cmux agent forum` | Forum rules: announce one, list the current ones, ack one |
| `acpmux forum announce` | `cmux agent forum announce` | Post a rule every session reads; a new post on the key replaces it |
| `acpmux forum rules` | `cmux agent forum rules` | The current rules, newest per key |
| `acpmux forum ack` | `cmux agent forum ack` | Mark a rule as read |
| `acpmux memory` | `cmux agent memory` | The memory mount shared by your machines (~/.cmux/memory): sync, put, get, ls, history, status, and link a harness's memory folder into it |
| `acpmux memory sync` | `cmux agent memory sync` | Sync the memory folders with the store: one pass, or keep syncing with --watch |
| `acpmux memory put` | `cmux agent memory put` | Write a memory file (from --file or stdin) into the mount and publish it |
| `acpmux memory get` | `cmux agent memory get` | Print a memory file as the store has it |
| `acpmux memory ls` | `cmux agent memory ls` | List the store's files |
| `acpmux memory history` | `cmux agent memory history` | A memory file's versions |
| `acpmux memory status` | `cmux agent memory status` | Last sequence number, lag behind the store, last error and pending changes per scope |
| `acpmux memory link` | `cmux agent memory link` | Point a harness's memory folder into the mount (dry run unless --apply) |
| `acpmux bridge` | `cmux agent bridge` | Bridge Claude Desktop, Codex Desktop and ChatGPT Desktop to each other and to cmux sessions: connect, send, inbox |
| `acpmux bridge connect` | `cmux agent bridge connect` | Add the cmux bridge to Claude Desktop and Codex Desktop, and print it for ChatGPT Desktop, so each can message the others and every cmux session |
| `acpmux bridge send` | `cmux agent bridge send` | Leave a message for Claude Desktop or Codex Desktop; its agent reads it with the bridge's inbox tool |
| `acpmux bridge inbox` | `cmux agent bridge inbox` | Read the messages left for Claude Desktop or Codex Desktop, and mark them read |
| `acpmux watch` | `cmux agent watch` | Wake a session with one message when others are done or blocked: add, ls, rm |
| `acpmux watch add` | `cmux agent watch add` | Wake a session once, with one message, when one of these sessions is done or blocked; or, with --at or --every, at a time, with --prompt |
| `acpmux watch ls` | `cmux agent watch ls` | The watches and the wakes they still owe (not yet accepted by the recipient) |
| `acpmux watch rm` | `cmux agent watch rm` | Remove a watch |
| `acpmux trigger` | `cmux agent trigger` | Cloud triggers: on a GitHub event (CI failure, PR comment) or a signed webhook, wake a Cloud chat with a prompt: create, ls, rm |
| `acpmux trigger create` | `cmux agent trigger create` | Register a trigger: a GitHub event in --repo (or a signed webhook) sends PROMPT to a Cloud chat |
| `acpmux trigger ls` | `cmux agent trigger ls` | The triggers this home registered (or the ids given), each read back from Cloud [alias: list] |
| `acpmux trigger rm` | `cmux agent trigger rm` | Disable a trigger (its pending runs lose their authority) and read it back disabled [alias: remove] |
| `acpmux desktop` | `cmux agent desktop` | Give the Claude desktop app, Claude Code and Codex the cmux tools: link, unlink, status |
| `acpmux desktop link` | `cmux agent desktop link` | Give an app (default: every one installed here) the cmux MCP server (pi, which has no MCP: a cmux skill over this CLI): its chats can then list the machines and sessions cmux reaches, read one and message it |
| `acpmux desktop unlink` | `cmux agent desktop unlink` | Remove the entry `link` wrote (and only that one) |
| `acpmux desktop status` | `cmux agent desktop status` | Which apps are here and which have the cmux server |
| `acpmux chats` | `cmux agent chats`, also `cmux chats` | Every chat on this device, from every harness: list, open, roots |
| `acpmux chats list` | `cmux agent chats list` | Chats on this device from every harness, newest first |
| `acpmux chats search` | `cmux agent chats search` | Chats whose prompts or answers hold every word, newest first, each with a snippet |
| `acpmux chats open` | `cmux agent chats open` | Open a chat again: KEY is `<harness>:<session id>` from `chats list` |
| `acpmux chats export` | `cmux agent chats export` | Export one or more chats, or every chat on this device, as one portable JSON bundle |
| `acpmux chats roots` | `cmux agent chats roots` | The folders the index reads, and the folders it refuses with the reason |
| `acpmux chats warm` | `cmux agent chats warm` | Bring back every part of a chat that Compress Long Chats compressed, as plain files |
| `acpmux board` | `cmux agent board`, also `cmux board` | Read-only local branch board (Labs > Show Preview Features) |
| `acpmux process` | `cmux agent process` | With no subcommand (`acpmux ps`): every process acpmux started on this machine and the state it keeps, with each one's owner now, session, age and state (in-use, idle, orphaned, unknown) and why, read from the processes' own marks and their hosts' locks |
| `acpmux process list` | `cmux agent process list` | Background processes agents started, with their state |
| `acpmux process owner` | `cmux agent process owner` | Which agent session owns each process on this machine (by pid), read from the process's own environment: yours, a background task's, another live session's, left behind by an agent host that ended, or not an agent's; and the next step for each |
| `acpmux process left-behind` | `cmux agent process left-behind` | Every process an ended agent host left running on this machine (nothing will end it), with its session; `kill --pid` ends one |
| `acpmux process show` | `cmux agent process show` | Everything a background process printed, with its command, folder, start and end |
| `acpmux process kill` | `cmux agent process kill` | Stop a background process |
| `acpmux process start` | `cmux agent process start` | Inside an agent chat: run COMMAND as a background task the daemon owns (`bg_start`), which keeps running while the agent hibernates; prints its id at once |
| `acpmux process background` | `cmux agent process background` | Move a Claude Code chat's running work to the background (Ctrl-B) |
| `acpmux gc` | `cmux agent gc` | End what acpmux proves is orphaned: processes an ended agent host left behind and lock files nothing holds |
| `acpmux worktree` | `cmux agent worktree` | This machine's git worktrees, cleaned up after the agents that made them: list, clean (archive work only there, then remove), restore, archives |
| `acpmux worktree list` | `cmux agent worktree list` | Every linked worktree and what a cleanup would do with it |
| `acpmux worktree clean` | `cmux agent worktree clean` | Archive and remove idle worktrees, trim build output of kept ones |
| `acpmux worktree restore` | `cmux agent worktree restore` | Put a reclaimed worktree back: by its folder, branch or archive id |
| `acpmux worktree archives` | `cmux agent worktree archives` | Reclaimed worktrees, newest first |
| `acpmux care` | `cmux agent care` | Keep this machine's disk under budget: status, clean, why, tick (the headless pass a timer runs), install-timer |
| `acpmux care status` | `cmux agent care status` | The disk, its budget and forecast, and what each family would free (as of the last pass) |
| `acpmux care clean` | `cmux agent care clean` | A pass now, under the disk budget |
| `acpmux care why` | `cmux agent care why` | Why a path was kept or removed: the ledger's rows and the never-delete list |
| `acpmux care tick` | `cmux agent care tick` | Sample the disk and run a pass if one is due (what the timer runs) |
| `acpmux care install-timer` | `cmux agent care install-timer` | Install the timer that runs `tick` every five minutes (idempotent) |
| `acpmux care paused-clean` | `cmux agent care paused-clean` | A paused agent machine's auto-clean (RFD 0144): build output and week-old caches |
| `acpmux fetch` | `cmux agent fetch` | Download one large file over parallel range requests (16 by default), for a path where one stream is slow (a Cloud VM's IPv4 from GitHub) |
| `acpmux ci` | `cmux agent ci` | GitHub CI: wait for a workflow run (or a pull request's checks) with conditional reads that cost no quota while nothing changes (`cli/ci_wait.rs`) |
| `acpmux ci wait` | `cmux agent ci wait` | Wait until a pull request's checks or a workflow run finish, with conditional reads that cost no GitHub quota while nothing changes |
| `acpmux group` | `cmux agent group` | The cmux app's sidebar groups: ls, move a session's workspace into one, tidy (one group per name in a space; a dry run unless --apply) |
| `acpmux group ls` | `cmux agent group ls` | Every sidebar group: its space, name, members, and DUP when another group in its space has its name |
| `acpmux group move` | `cmux agent group move` | Put SESSION's workspace in group GROUP, made only when its space has none |
| `acpmux group tidy` | `cmux agent group tidy` | Make same-named groups in one space one group: members join the first (a pinned one first), in their order, and each emptied duplicate goes |
| `acpmux account` | `cmux agent account` | Accounts the agents here run on: sign in (again or a new one, GitHub too), sign out, switch the default, remove, list, and which providers are ready |
| `acpmux account sign-in` | `cmux agent account sign-in` | Sign in: an account again (`--account ID`) or a new one (`--family codex\|claude\|github`) |
| `acpmux account sign-out` | `cmux agent account sign-out` | Sign an account out (its CLI's own logout); it stays listed |
| `acpmux account switch` | `cmux agent account switch` | Make an account its family's default (GitHub: gh's active account) |
| `acpmux account remove` | `cmux agent account remove` | Remove an account: its route goes and its login folder stays; GitHub: gh signs it out |
| `acpmux account list` | `cmux agent account list` | Every account: id, family, name, signed in, default |
| `acpmux account readiness` | `cmux agent account readiness` | Whether GitHub, Codex and Claude are installed and signed in, and on which account |
| `acpmux session` | `cmux agent session` | Everything else about one session: info, cancel, stop, rename, fork, set, allow, deny, answer, export, import, tail, queue |
| `acpmux session start` | `cmux agent session start` | Queue a new session on a mesh host; prints a receipt, not completed execution |
| `acpmux session receipt` | `cmux agent session receipt` | Read one mesh lifecycle receipt without waiting |
| `acpmux session info` | `cmux agent session info` | Show session details |
| `acpmux session cancel` | `cmux agent session cancel` | Cancel the running turn |
| `acpmux session stop` | `cmux agent session stop` | Stop the agent process |
| `acpmux session undelete` | `cmux agent session undelete` | Bring back a chat deleted with `session stop --purge` inside its 7 days, closed, with its whole log |
| `acpmux session deleted` | `cmux agent session deleted` | The deleted chats that may still be brought back, and until when |
| `acpmux session pause` | `cmux agent session pause` | Pause an idle session: its agent process and MCP servers exit now, as after 2 idle minutes, and the chat keeps its transcript and conversation |
| `acpmux session wake` | `cmux agent session wake` | Resume a paused session now: its agent starts on the same conversation, and the time it took is printed |
| `acpmux session hold` | `cmux agent session hold` | Hold a session: it takes no turn until the person asks for it |
| `acpmux session release` | `cmux agent session release` | Release a held session (`session hold`): it runs its next prompt as usual |
| `acpmux session restart` | `cmux agent session restart` | Restart the agent process in the same conversation: now when the session is between turns, else when its turn ends (never cancelled) |
| `acpmux session route` | `cmux agent session route` | Decide what happens next to a session that died while it owned work: restart it in place, move it, start its host, start it again on a healthy host, start a successor, wait, or hand its work off |
| `acpmux session rename` | `cmux agent session rename` | Rename a session |
| `acpmux session icon` | `cmux agent session icon` | Set the icon every surface draws for a session (as `acpmux icon`) |
| `acpmux session detach` | `cmux agent session detach` | Detach a session from the session that started it: its turns stop showing in that session's chat, and its `lane.reportsTo` tag goes |
| `acpmux session resume` | `cmux agent session resume` | Run the queued prompts a failed turn held |
| `acpmux session fork` | `cmux agent session fork` | Fork a session into a new one that shares the history so far |
| `acpmux session set` | `cmux agent session set` | Change mode, model, a config option, or the permission policy: key=value |
| `acpmux session allow` | `cmux agent session allow` | Answer a pending permission request |
| `acpmux session deny` | `cmux agent session deny` | Reject a pending permission request |
| `acpmux session answer` | `cmux agent session answer` | Answer a pending agent question: one --answer per question, keyed by question text, id or header; the choice is option labels or ids (comma-separated for multi-select) or your own text |
| `acpmux session place` | `cmux agent session place` | Move a chat between Local (this Mac), Cloud (stays in cmux Cloud) and AutoCloud (here while the Mac is up, in the Cloud while it sleeps), through Auto mode's fenced handoff |
| `acpmux session export` | `cmux agent session export` | Export a session bundle |
| `acpmux session import` | `cmux agent session import` | Import a session bundle directory |
| `acpmux session move` | `cmux agent session move`, also `cmux move` | Move chats to another machine's daemon (one you added), with their history, queue and draft: the branch of a chat's worktree is pushed and checked out there as a fresh worktree, a plain folder under the home maps to the same path under the machine's home |
| `acpmux session place-set` | `cmux agent session place-set` | Place an existing chat as the place menu does: `--mode auto`, `--mode cloud` or `--mode machine --machine NAME` |
| `acpmux session rebalance` | `cmux agent session rebalance` | Move this machine's excess chats off when it holds more live chats than its lanes.max_lanes: only chats between turns with no work running below them, at most a few a pass, to the machines placement gives room |
| `acpmux session transfer` | `cmux agent session transfer` | Move a chat, with its history, queue and draft, to the daemon at another socket |
| `acpmux session last-message` | `cmux agent session last-message` | Print a chat's last agent reply from the daemon's per-chat slot: no read of its log (`hub/reply_slot.rs`) |
| `acpmux session tail` | `cmux agent session tail` | Print the last raw events as JSON lines; -f keeps following |
| `acpmux session settle` | `cmux agent session settle` | Settle a chat now: archived, off every list, on the Settled shelf (`hub/auto_settle.rs`) |
| `acpmux session unsettle` | `cmux agent session unsettle` | Bring a settled (or archived) chat back to the lists |
| `acpmux session auto-settle` | `cmux agent session auto-settle` | Whether the auto-settle settings (`agents.autoSettle.*`) apply to this chat |
| `acpmux session tag` | `cmux agent session tag` | Label a session: key=value pairs, `--remove key`, `--ttl seconds` |
| `acpmux session rules` | `cmux agent session rules` | Per-tool permission rules above the policy: a JSON object, `@file`, or `--clear`; omit to show |
| `acpmux session limits` | `cmux agent session limits` | How many of its sub-sessions run at once (more wait their turn), how many run and wait now, and its other sub-session limits |
| `acpmux session turn-cap` | `cmux agent session turn-cap` | The turn cap: past it, the running turn takes no other agent's message (they wait for the next turn, and the agent is told once to end its turn); the person's still go in |
| `acpmux session inbox` | `cmux agent session inbox` | The chat's inbox: other agents' messages, in threads, which take no turn of its own |
| `acpmux session history` | `cmux agent session history` | One line per turn |
| `acpmux session search` | `cmux agent session search` | Find the session's messages that hold every word of TEXT, newest first |
| `acpmux session queue` | `cmux agent session queue` | The prompts waiting for the running turn: list, remove PROMPT_ID..., clear --from-agents |
| `acpmux session queue list` | `cmux agent session queue list` | One row per queued prompt: its id, who sent it, how long it has waited and its first line, in the order they run |
| `acpmux session queue remove` | `cmux agent session queue remove` | Take these queued prompts out; each is reported removed or not found |
| `acpmux session queue clear` | `cmux agent session queue clear` | Take out every queued message another agent sent (`--from-agents`); the person's own prompts stay queued |
| `acpmux hand` | `cmux agent hand` | This machine as a hand of a Cloud Chief: pair, run, status |
| `acpmux hand pair` | `cmux agent hand pair` | Register this machine with a single-use pairing code (10 minutes) |
| `acpmux hand run` | `cmux agent hand run` | Connect and serve requests until stopped (the user service runs this) |
| `acpmux hand status` | `cmux agent hand status` | Print this hand's id, API, profile and roots (never the key) |
| `acpmux share-host` | `cmux agent share-host`, also `cmux share screens` | This Mac's share host: the daemon serves screen shares with no app running |
| `acpmux share-host status` | `cmux agent share-host status` | Whether this Mac's share host runs (or why not), its hub link, device, sharing switch, live shares, helper and whether the app is attached; read from the running daemon |
| `acpmux share-host on` | `cmux agent share-host on` | Turn sharing this Mac's screen on (`PUT /v1/devices/:id/mac-screen`): the person's switch |
| `acpmux share-host off` | `cmux agent share-host off` | Turn sharing this Mac's screen off |
| `acpmux share-host screens` | `cmux agent share-host screens` | The live screen shares this machine hosts or views, as the device hub keeps them |
| `acpmux share-host start` | `cmux agent share-host start` | Share this machine's screen to another of your devices; its app opens it with no click |
| `acpmux share-host stop` | `cmux agent share-host stop` | End a share this machine hosts |
| `acpmux share-host move` | `cmux agent share-host move` | Hand a live share to another device: `--to` the viewer side, `--host` the host side |
| `acpmux share-host link` | `cmux agent share-host link` | The link that opens this Mac's screen, view-only, in cmux on a Mac or iPhone; with `--display`, that display (a run's virtual display, by its CGDirectDisplayID) |
| `acpmux daemon` | `cmux agent daemon` | The daemon: run, status, start, restart, shutdown (also stop), config, harnesses, reload, models, schema |
| `acpmux daemon run` | `cmux agent daemon run` | Run the daemon in the foreground |
| `acpmux daemon status` | `cmux agent daemon status` | Daemon status, hosts, and the web URL (without its token) |
| `acpmux daemon start` | `cmux agent daemon start` | Start the daemon unless one runs, wait until it accepts clients, and print its status |
| `acpmux daemon stats` | `cmux agent daemon stats` | The busiest callers of the running daemon over a recent window (at most the last 10 minutes): requests, bytes in and out, and each caller's client name, origin, pid and session, so a client that asks too often can be found |
| `acpmux daemon heap-dump` | `cmux agent daemon heap-dump` | The running daemon's heap by allocation site, from the shipped build (no ptrace): `--start` samples one allocation per about BYTES (default 512 KiB) from now on, and each run after shows the stacks holding the most bytes now, estimated from the samples, with the biggest resident mappings |
| `acpmux daemon felt` | `cmux agent daemon felt` | The felt-latency histograms of the running daemon (the net graph): p50, p90 and p99 of what a person feels (a prompt's send to ack, a typed key's echo) over the last minute and since start |
| `acpmux daemon placement` | `cmux agent daemon placement` | Tell the stable tailnet node's front where a workspace runs now: one placement message as JSON (`{"kind":"moved","workspace":"default","placement":{"ssh":"10.0.0.5:22"}}`; kinds set, moved, removed) |
| `acpmux daemon restart` | `cmux agent daemon restart` | Restart the daemon, preserving hosted sessions so they resume on startup |
| `acpmux daemon expect-relaunch` | `cmux agent daemon expect-relaunch` | Before an update quits the app: its relaunch is expected, so the daemon waits for it (up to `--within` seconds) instead of stopping 2 s after the app is gone, and follows the relaunched app once it connects |
| `acpmux daemon prune` | `cmux agent daemon prune` | Clear what dead daemons left: for the shared home and each per-build home, the socket and pid file of a daemon whose lock nobody holds and whose pid is gone |
| `acpmux daemon service` | `cmux agent daemon service` | The service that keeps this machine's daemon running: the LaunchAgent on macOS, the user systemd unit on Linux (the files `host setup` writes on an ssh host) |
| `acpmux daemon service install` | `cmux agent daemon service install` | Install (or refresh) the LaunchAgent, user systemd unit or Windows logon task, and start the daemon under it (on Windows it starts at the next logon; `daemon start` starts it now) |
| `acpmux daemon service uninstall` | `cmux agent daemon service uninstall` | Stop the service's daemon (hosted agents keep running) and remove the service |
| `acpmux daemon service status` | `cmux agent daemon service status` | Whether the service is installed and running |
| `acpmux daemon shutdown` | `cmux agent daemon shutdown` | Stop the daemon |
| `acpmux daemon config` | `cmux agent daemon config` | Print the config path and contents (without its tokens) |
| `acpmux daemon harnesses` | `cmux agent daemon harnesses` | Show configured harnesses with their family and defaults |
| `acpmux daemon reload` | `cmux agent daemon reload` | Reload catalog configuration without stopping sessions |
| `acpmux daemon retention` | `cmux agent daemon retention` | Compact the event logs of chats closed for longer than `store.closedLogDays` (default 14): their raw harness lines and long tool output go, their messages stay |
| `acpmux daemon history-delete` | `cmux agent daemon history-delete` | Delete the history of chats unchanged for longer than `agents.chats.deleteHistoryAfterDays` (or --older-than-days): closed or archived, not pinned, nothing using them |
| `acpmux daemon history-offload` | `cmux agent daemon history-offload` | Move old cold-archived chats to cloud history (`agents.chats.cloudOffload`), keeping a stub that fetches them back on open |
| `acpmux daemon lifecycle` | `cmux agent daemon lifecycle` | Run one lifecycle pass now (`agents.chats.lifecycle`): done chats (closed, or idle past `agents.chats.lifecycleIdleHours`) archived, cold, and offloaded when cloud history is set up |
| `acpmux daemon transcript-offload` | `cmux agent daemon transcript-offload` | Copy Claude's and Codex's transcripts to cloud history, read-only (setting `agents.chats.transcriptOffload`, off by default) |
| `acpmux daemon schema` | `cmux agent daemon schema` | Print the RPC schema (methods, notifications, types, exit codes) as JSON |
| `acpmux daemon models` | `cmux agent daemon models` | Every model id each harness declares or reports (`provider/model` for OpenCode and pi) |
| `acpmux icon` | `cmux agent icon` | Set the icon every surface draws for a session (tab, sidebar row, lists, chat header, a message's sender): one emoji, an SF Symbol (`leaf.fill`, `sf:NAME`), an agent mark (`claude`), an .svg/.png/.ico file, or a URL (an image, or a site whose favicon it takes) |
| `acpmux succeed` | `cmux agent succeed` | Make a session the successor of sessions that died or moved (a rotation, a restart under a new name, a move): a message to one of them reaches it, here and through the mesh hub |
| `acpmux role` | `cmux agent role` | Role addresses a session answers to: `goal:SLUG`, `area:NAME`, `topic:NAME` |
| `acpmux role claim` | `cmux agent role claim` | Claim ADDRESS: every other session here gives it up |
| `acpmux role release` | `cmux agent role release` | Give ADDRESS up |
| `acpmux role ls` | `cmux agent role ls` | Every role and successor entry the sessions here hold |
| `acpmux register` | `cmux agent register` | Give the session this shell runs in a stable name every machine that peers this one sends to: a Claude Code session acpmux did not start (the Claude desktop app's Code tab, a terminal `claude`) |
