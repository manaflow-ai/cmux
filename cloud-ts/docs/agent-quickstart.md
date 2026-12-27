# Cloud v2 for an agent: prove a machine works without the app's window

The bridge program is also Cloud v2's command line and its MCP server. An agent or a Chief with a shell runs
`cmux-cloud-v2-bridge cloud <command>`; one with MCP adds `cmux-cloud-v2-bridge mcp`. Both run the same table of
operations (`apps/cmux-bridge/src/cli-cloud.ts`, `CLOUD_OPS`), so a command and its tool never differ.

The program is `cmux-cloud-v2-bridge` beside `cmux` in the app (`Contents/Resources/bin/`), or from source
`env -u BUN_OPTIONS bun cloud-ts/apps/cmux-bridge/src/main.ts`.

## The six commands

```sh
B=cmux-cloud-v2-bridge

# 1. Is Cloud usable from here? Backend, account, team, plan. Prints the backend URL and build space, never a token.
$B cloud doctor --json

# 2. A chat on a folder of this computer, and its reply. Answers thread_id, machine_id, reply, stages (ms).
$B cloud start-chat --folder ~/code/app --prompt 'Reply READY, then the output of pwd.' --wait --json

# 3. The machine has the folder and the GitHub login.
$B cloud exec --chat th_… --json -- pwd
$B cloud exec --chat th_… --json -- 'ls -la; gh auth status; echo "$HOME"'

# 4. A follow-up, and its reply.
$B cloud send th_… 'How many files are in src?' --wait --json

# 5. Machines: list, pause, wake.
$B cloud machines list --json
$B cloud machines pause m_… --json
$B cloud machines wake m_… --json

# 6. Put it away.
$B cloud machines delete m_… --json
```

`--repo OWNER/NAME[@REF]` in place of `--folder` clones a GitHub repository on the machine; with neither, the chat
has no folder. `--environment ID|NAME` starts from an environment made with `cmux env`.

## Every command

| Command | MCP tool | What it does |
| --- | --- | --- |
| `cloud doctor [--size S]` | `cloud_doctor` | Backend reachable, signed in, team, plan, whether a start would be let in. |
| `cloud start-chat` (`start`) | `cloud_start_chat` | Starts a chat. `--prompt`, `--folder` (`--from-folder`, `--cwd`), `--repo`, `--ref`, `--environment`, `--size`, `--agent`, `--model`, `--effort`, `--mode`, `--machine`, `--title`, `--no-github-login`, `--no-model-login`, `--wait`, `--timeout`. |
| `cloud send CHAT PROMPT` | `cloud_send` | A follow-up prompt. `--wait`, `--timeout`, `--steer`. |
| `cloud status CHAT` | `cloud_status` | The newest turn: state, reply, machine, folder. `--wait-s N` waits for it to end. |
| `cloud events CHAT` | `cloud_events` | The transcript as events. `--after SEQ`, `--limit N`, `--raw`. |
| `cloud stop CHAT` | `cloud_stop` | Stops the running turn. |
| `cloud chats` | `cloud_chats` | The caller's chats. |
| `cloud machines list` (`list-machines`) | `cloud_machine_list` | Machines with id, name, state, size. |
| `cloud prewarm [--size S] [--agent A]` | `cloud_prewarm` | Makes a standby machine the next `start-chat` of that size takes (a first reply in seconds). `state: off` on a backend that makes none. |
| `cloud machines wake M` (`resume-machine`) | `cloud_machine_wake` | Wakes a paused machine. |
| `cloud machines pause M` | `cloud_machine_pause` | Pauses a machine. |
| `cloud machines delete M` | `cloud_machine_delete` | Deletes a machine. |
| `cloud exec (--chat C \| --machine M) -- CMD…` | `cloud_exec` | Runs a command there: `exit_code`, `stdout`, `stderr`. One word is a shell line. |
| `cloud github status [CHAT]` | `cloud_github_status` | The gh login on a chat's machine, or the team's GitHub App. |
| `cloud github connect` | `cloud_github_connect` | The page that connects GitHub. |
| `cloud serve` | | Keeps answering for projected folders until stopped (below). |

Environments stay `cmux env`; `start-chat --environment` takes their ids and names.

## What an agent can rely on

- `--json` prints one JSON object on stdout. Field names are the ones above and in `packages/client/src/ops.ts`
  (`thread_id`, `machine_id`, `state`, `reply`, `stages`, `timed_out`, `exit_code`, ...).
- `start-chat --machine` resolves the name once and checks that machine by ID before submitting the prompt.
  Without `--wait`, `sent: true` means Cloud accepted the prompt. Placement can still fail, for example if
  the machine disappears after that check. Use `--wait` or `cloud status CHAT` to check the turn. In MCP,
  a failed turn has `state: "failed"`, while a refused tool call has `isError: true`.
- A refusal prints `{"error": "...", "code": "..."}` and exits non-zero. `code` is the backend's own when it gave
  one (`cloud_plan_required`, `cloud_environment.not_found`, `not_signed_in`, ...), else this layer's
  (`chat.not_found`, `machine.not_found`, `usage`, `server.unreachable`, ...).
- Exit: 0 ok, 1 refused or failed, 2 usage, 3 timed out, 4 not signed in, 5 not found, 6 not on this backend,
  7 unreachable. `cloud exec` exits 1 when the command's `exit_code` is not 0.
- `doctor` answers every check even when it fails, with `ok: false`, `code` and `error`.
- No command prints a token. Lines about a folder's packing go to stderr.
- `start-chat` runs the agent in `bypassPermissions` unless `--mode` says otherwise: nobody answers a permission
  card of a chat started here. `--mode default` is the agent's own default.

## Signing in and which backend

Nothing here has a config of its own. It is the bridge's (`config.ts`, `auth.ts`):

| Environment | Meaning |
| --- | --- |
| `CMUX_CLOUD_V2_URL` | The backend. Without it, it is Cloud on the API the cmux account is signed in to (`<api origin>/v1/cloud/v2`, read from the token command's `api_origin`); signed out or with no token command, `http://127.0.0.1:4780`. `--url` names it for one command. |
| `CMUX_CLOUD_V2_TOKEN` | A fixed bearer token. |
| `CMUX_CLOUD_V2_TOKEN_COMMAND` | With no token: a JSON argv that prints the account's token. Default here: `cmux --json auth token`, with the `cmux` beside the program when there is one. |
| `CMUX_CLOUD_V2_TEAM` | The team to act in (`--team` for one command). Default: the one the token command names. |
| `CMUX_BUILD_SPACE` | A dev build's data space, sent as `x-cmux-build-space`. The app sets it for everything it starts. |
| `CMUX_CLOUD_V2_GITHUB_LOGIN` | `off`: this computer's gh login stays here. |
| `CMUX_CLOUD_V2_GIT_IDENTITY` | `off`: this computer's git name and email (`git config --global user.name`, `user.email`) stay here; a commit on the machine is then by the GitHub account, when a login was carried. |
| `CMUX_CLOUD_V2_LOAD_WAIT_MS` | How long opening a chat waits for Cloud before it fails in words (default 20000). |
| `CMUX_CLOUD_V2_CREDENTIALS_COMMAND` | A JSON argv that prints the agent's model login as `{"env": {"NAME": "value"}, "expires_at": seconds}`. It is sent with a start and again before a follow-up, kept in the backend's memory for the chat and never put on the machine. With none, a command sends the login it runs on itself (`CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`); a chat started in the app gets the person's Cloud connection from cmux's agent daemon. Sent only to an https backend or this computer. |

In a terminal or agent session of the app, `CMUX_BUILD_SPACE` is already set, so the only thing to name is the
backend when it is not the default.

## Folders

A folder is copied as a git snapshot when the copy can take it. One it cannot take (too big, mid-merge, no
commits) is projected: the machine reads it from this computer as it goes, which works only while a bridge runs
here. `start-chat` answers `folder.mode` (`copied` or `projected`). With `--wait` a projected folder is served
until the reply; to keep it served afterwards run `cloud serve`, or keep the `mcp` server or the app running.

## MCP

```sh
claude mcp add cmux-cloud-v2 -- /path/to/cmux-cloud-v2-bridge mcp     # Claude Code
```

Any other harness takes the same thing in its own MCP settings: the command `cmux-cloud-v2-bridge` with the one
argument `mcp`. The server speaks MCP on stdio and reads the same environment. `mcp --all` also lists the wider Cloud catalog
(`packages/client/src/mcp.ts`: files, snapshots, environments, teams). A refused call answers `isError` with
`{"error": {"code", "message"}}` in the same codes as the command line.

cmux's built-in `cmux` MCP server and `cmux cloud start-chat` are Rust and do not call this yet. Until they do,
an agent session reaches Cloud v2 through the program directly (every agent with a shell) or by adding the stdio
server above.

## Tests

`cloud-ts/test/cmux-bridge-cloud-cli.test.ts` runs every command and its refusals against the in-tree control
plane: `env -u BUN_OPTIONS bun test test/cmux-bridge-cloud-cli.test.ts` in `cloud-ts`.
