# cloud-ts

An experimental second implementation of cmux Cloud in TypeScript, built for iteration speed and startup time.
[DESIGN.md](DESIGN.md) has the architecture, the measurements and the parity checklist (what works, what is
partial, and how each row was checked).

## Quick start

Everything runs on this computer: the control plane is one Bun process, and with the default (local) driver a
machine is a process with its own home folder. `BUN_OPTIONS` set to a preload breaks `bun install` and
`bun test`, hence `env -u BUN_OPTIONS` throughout.

### 1. Run it

```sh
cd cloud-ts
env -u BUN_OPTIONS bun install
env -u BUN_OPTIONS bun run dev       # control plane + web app with hot reload: http://127.0.0.1:4780
```

Open http://127.0.0.1:4780. With no `CLOUD_TS_API_TOKEN` set, anyone on this computer is let in and there is one
local team; create an account on the sign-in page to get teams, members and API tokens. Data is in `~/.cloud-ts`
(`CLOUD_TS_DATA`).

`env -u BUN_OPTIONS NODE_ENV=production bun run start` serves the web app as a split, compressed build instead
of the hot-reload one. `PORT` changes the port.

A chat needs an agent on the machine. `echo` is always there. The others are found when installed
(`GET /v1/harnesses` or `bun run cli -- harness ls` shows which); `CLOUD_TS_<NAME>_ACP` overrides the command
that starts one, for example `CLOUD_TS_CLAUDE_ACP`.

### 2. Run the tests

```sh
env -u BUN_OPTIONS bunx tsc --noEmit -p .
env -u BUN_OPTIONS bun test                       # everything; each test file uses its own temp folder and removes it
env -u BUN_OPTIONS bun test test/web.test.tsx     # one file
```

### 3. Run the smoke

```sh
env -u BUN_OPTIONS bun run e2e                    # the whole product, end to end
env -u BUN_OPTIONS bun run e2e -- --only chat     # only the steps whose name contains "chat"
env -u BUN_OPTIONS bun run e2e -- --claude        # adds one chat on the real Claude Code harness
```

The smoke starts a real control plane on a random port with a temp data folder, a fake GitHub and a fake model
upstream, and drives the product through the compiled CLI binary and through MCP (stdio and HTTP), including
the stdio config below exactly as written.

### 4. The CLI

```sh
env -u BUN_OPTIONS bun run cli -- --help
env -u BUN_OPTIONS bun run cli -- start-chat --agent echo -p "hello" -w      # a chat, wait for the reply
env -u BUN_OPTIONS bun run cli -- chat send <thread> -w "and again"
env -u BUN_OPTIONS bun run cli -- machine ls
env -u BUN_OPTIONS bun run cli -- machine exec <machine> -- uname -a
env -u BUN_OPTIONS bun build --compile apps/cli/src/main.ts --outfile cloud-ts   # one binary: ./cloud-ts <verb>
```

Verbs: `start-chat`, `chat`, `harness`, `machine` (`vm`), `limits`, `usage`, `move`, `host`, `repo`, `env`,
`github`, `login`, `signup`, `logout`, `whoami`, `token`, `team`, `mcp`. The CLI reads `CLOUD_TS_URL` (default
`http://127.0.0.1:4780`) and `CLOUD_TS_TOKEN`; `login` and `signup` save a token so neither is needed after.

### 5. MCP

The MCP server has one tool per CLI verb (`chat_start`, `chat_send`, `chat_state`, `machine_exec`, `file_read`,
`environment_create`, ...), each the same function as the verb. Over stdio:

```sh
claude mcp add cloud-ts -- bun /path/to/cloud-ts/apps/cli/src/main.ts mcp
codex mcp add cloud-ts -- bun /path/to/cloud-ts/apps/cli/src/main.ts mcp
```

The same server as a JSON config (a project's `.mcp.json`, an editor's `mcp.json`, cmux's MCP settings):

<!-- mcp-stdio-config -->
```json
{
  "mcpServers": {
    "cloud-ts": {
      "command": "bun",
      "args": ["/path/to/cloud-ts/apps/cli/src/main.ts", "mcp"],
      "env": { "CLOUD_TS_URL": "http://127.0.0.1:4780" }
    }
  }
}
```

Over HTTP there is nothing to run: the control plane serves MCP itself at `/mcp` (Streamable HTTP).

```sh
claude mcp add --transport http cloud-ts http://127.0.0.1:4780/mcp
claude mcp add --transport http cloud-ts https://cloud.example.com/mcp --header "Authorization: Bearer $CLOUD_TS_TOKEN"
```

```json
{ "mcpServers": { "cloud-ts": { "type": "http", "url": "http://127.0.0.1:4780/mcp", "headers": { "Authorization": "Bearer cmux_pat_..." } } } }
```

A local control plane with no `CLOUD_TS_API_TOKEN` needs no token. One that wants a sign-in: `cloud-ts signup`
or `cloud-ts login` saves a token the stdio server then uses by itself; for HTTP, or for a server started
without a saved login, make one in the web app (Settings, API tokens) or with `cloud-ts token create NAME
--email YOU --password-stdin`, and pass it as `CLOUD_TS_TOKEN` (stdio `env`) or the `Authorization` header
(HTTP). A tool call that waits (`wait: true`) is held open for up to `CLOUD_TS_MCP_MAX_WAIT_S` seconds (default
900) over HTTP.

### 6. Turn on the composer bridge

`apps/cmux-bridge` presents a thread to cmux as a chat of the `cloud-v2` harness; the composer's Cloud pick
starts such a chat while that harness is listed.

```sh
export CMUX_CLOUD_V2_URL=http://127.0.0.1:4780       # the control plane from step 1
export CMUX_CLOUD_V2_TOKEN=cmux_pat_...              # only if it wants a sign-in
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts enable     # on
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts disable    # off
```

[docs/composer-integration.md](docs/composer-integration.md) has the map, what works and what the bridge still
needs. Its test through a real agent daemon:
`CMUX_ACPMUX_BIN=<app>/Contents/Resources/bin/acpmux bun test test/cmux-daemon.test.ts`.

## Settings

| Variable | Meaning |
| --- | --- |
| `PORT`, `CLOUD_TS_DATA`, `CLOUD_TS_PUBLIC_URL` | Port (4780), data folder (`~/.cloud-ts`), the address people and machines reach it at. |
| `CLOUD_TS_API_TOKEN` | The operator token. Unset: a local server that lets this computer in. |
| `CLOUD_TS_AUTH_REQUIRED` | Refuse callers with neither an account nor the operator token. |
| `CLOUD_TS_POOL`, `CLOUD_TS_PAUSED_POOL` | Spares kept per size, running (`sm:1`) and paused (`sm:2`). |
| `CLOUD_TS_WARM` | Warm agent sessions per machine (`claude:1`). |
| `CLOUD_TS_IDLE_PAUSE_MS` | Pause a machine idle this long; `0`: never. |
| `CLOUD_TS_MAX_MACHINES`, `CLOUD_TS_MAX_RUNNING` | Default caps per team; unset: no limit. |
| `CLOUD_TS_MODEL_ROUTE`, `CLOUD_TS_MODEL_ROUTE_TTL_MS` | The model route (`on`, `off`) and how long a machine's token lives. |
| `CLOUD_TS_INCLUDED_UPSTREAM` | The cmux platform's model router (`https://<platform>/v1/inference`): a Claude chat with no login of its own runs on the models the person's cmux plan includes. Unset or `off`: none. |
| `CLOUD_TS_INCLUDED_MODEL`, `CLOUD_TS_INCLUDED_OPUS_MODEL`, `CLOUD_TS_INCLUDED_FAST_MODEL` | Router model ids for Claude's default, Opus and Haiku slots (`deepseek/deepseek-v4-pro`, `anthropic/claude-opus-5.5`, `deepseek/deepseek-v4-flash`). |
| `CLOUD_TS_GITHUB_APP_ID`, `CLOUD_TS_GITHUB_APP_PRIVATE_KEY` | The GitHub App that Integrations connects. |
| `CLOUD_TS_<NAME>_ACP` | The command that starts an agent's ACP adapter on a machine. |

## Benches

```sh
bun bench/bench.ts -n 20            # platform overhead (echo agent)
bun bench/bench.ts --agent claude --model claude-haiku-5-5 -n 5 --paths pool,warm,resume,cold
bun bench/baseline-current.ts --target vm:vm_… -n 3   # the same marks on the current Cloud
bun bench/term-latency.ts -n 2000   # keystroke round trip and bulk output, binary vs JSON path
```

## Terminals, files, SSH

```sh
bun apps/tunnel/src/main.ts ssh <machine> [command]     # ssh with a short-lived key, tunnelled through the control plane
bun apps/tunnel/src/main.ts scp <machine> file m:file   # scp; `m:` is the machine
bun apps/tunnel/src/main.ts ssh-config <machine>        # an ssh config for ssh/scp/rsync -F
bun apps/tunnel/src/main.ts forward <machine> 8080:3000 # 127.0.0.1:8080 -> the machine's port 3000
```

The tunnel reads `CLOUD_TS_URL` and `CLOUD_TS_API_TOKEN`. On the machine: `CLOUD_TS_TERM_SCROLLBACK` (bytes of
scrollback per terminal, 2 MiB), `CLOUD_TS_FS_ROOT` (what the files API may touch; default the machine's home,
`/` on a real VM), `CLOUD_TS_SSH_PORT` (use the machine's own sshd on that port; unset: a private sshd is
started on first use), `CLOUD_TS_SSHD` (path to sshd).

HTTP: `GET|POST /v1/machines/:id/terminals`, `/v1/machines/:id/files/{list,stat,content,mkdir,delete,rename,watch}`,
`POST /v1/machines/:id/ssh`, `GET /v1/machines/:id/preview/:port?path=`. Terminal and tunnel bytes travel as
binary frames on `/v1/live` (`packages/protocol/src/ext/bin.ts`); `packages/client/src/streams.ts` is the client.

## Real machines

A machine agent that starts from an image (`apps/machine/src/boot.ts`) takes `CLOUD_TS_BOOT_FILE` instead of
the machine id, token and control URL: it warms its harnesses, waits for that file and dials when it arrives.
`CLOUD_TS_INSTANCE_PROBE` (a command printing the host's instance id) keeps a clone from dialing as its source,
and `CLOUD_TS_PID_FILE` lets the host signal `SIGUSR1` to close the link before a pause. Real machines:
`server/control/src/drivers/` (driver, conformance suite), `server/image/` (image build), `server/bench/`.

## Hosted web build

`bun apps/web/scripts/build-hosted.ts [--out DIR]` writes a static directory (default `out/web-hosted`): `index.html` and hashed files under `assets/`. The host serves the page and the `/v1` API from one origin, signs people in at `/auth/sign-in` and keeps the credential in an HttpOnly cookie. The page never holds a token. Every `/v1` request names the account the page was opened for (`x-cmux-web-user`, or `?as=` on a socket); the host answers 409 `cloud_web.other_account` when the cookie is another account's, and the page then starts again as that account. The build fails if the page would break its content security policy (`CSP` in the script). The local app does not change.
