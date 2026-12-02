# cloud-ts

An experimental second implementation of cmux Cloud in TypeScript, built for iteration speed and startup time.
Read [DESIGN.md](DESIGN.md) for the architecture, where startup time is won, the parity checklist and the
measurements so far.

```sh
cd cloud-ts
env -u BUN_OPTIONS bun install      # BUN_OPTIONS=--preload breaks `bun install`
bun run dev                         # control plane + web app with hot reload, http://127.0.0.1:4780
bun test                            # start paths, resume, snapshot+tail, exec, PTY
bun bench/bench.ts -n 20            # platform overhead (echo agent)
bun bench/bench.ts --agent claude --model claude-haiku-5-5 -n 5 --paths pool,warm,resume,cold
bun bench/baseline-current.ts --target vm:vm_… -n 3   # the same marks on the current Cloud
```

## CLI and MCP in two lines

```sh
env -u BUN_OPTIONS bun run start                                    # the control plane: http://127.0.0.1:4780, local driver, data in ~/.cloud-ts
claude mcp add cloud-ts -- bun /path/to/cloud-ts/apps/cli/src/main.ts mcp   # its tools in Claude Code (stdio)
```

`bun apps/cli/src/main.ts` is the CLI (`bun run cli -- --help`); `bun build --compile apps/cli/src/main.ts --outfile cloud-ts`
makes it one binary, and then the MCP command is `cloud-ts mcp`. The MCP server has one tool per CLI verb
(`chat_start`, `chat_send`, `chat_state`, `machine_exec`, `file_read`, `environment_create`, ...), each the same
function as the verb.

The same server as a JSON config (Claude Code's `.mcp.json`, Cursor's `mcp.json`, cmux's MCP settings):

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
codex mcp add cloud-ts -- bun /path/to/cloud-ts/apps/cli/src/main.ts mcp
```

```json
{ "mcpServers": { "cloud-ts": { "type": "http", "url": "http://127.0.0.1:4780/mcp", "headers": { "Authorization": "Bearer cmux_pat_..." } } } }
```

A local control plane with no `CLOUD_TS_API_TOKEN` takes anyone on this computer, so no token is needed. One
that wants a sign-in: `cloud-ts signup` or `cloud-ts login` saves a token the stdio server then uses by itself;
for HTTP, or for a server started without a saved login, mint one with `cloud-ts token create NAME --email YOU
--password-stdin` and pass it as `CLOUD_TS_TOKEN` (stdio `env`) or the `Authorization` header (HTTP). A tool
call that waits (`wait: true`) is held open for up to `CLOUD_TS_MCP_MAX_WAIT_S` seconds (default 900) over HTTP.

`env -u BUN_OPTIONS bun run e2e` proves all of it end to end: it starts a real control plane on a random port
with a temp data folder and drives the whole product through the compiled CLI binary and through MCP (stdio
and HTTP), including the stdio config above exactly as written. `-- --only NAME` runs some steps, `-- --claude`
adds one chat on the real Claude harness.

Environment: `CLOUD_TS_POOL` (`sm:1`), `CLOUD_TS_WARM` (`claude:1`: warm harnesses per machine),
`CLOUD_TS_IDLE_PAUSE_MS`, `CLOUD_TS_API_TOKEN`, `CLOUD_TS_DATA` (`~/.cloud-ts`), `CLOUD_TS_CLAUDE_ACP` and
`CLOUD_TS_CODEX_ACP` (adapter commands on the machine).

Machine lifecycle: `CLOUD_TS_PAUSED_POOL` (`sm:2`: paused spares kept per size, resumed on claim),
`CLOUD_TS_MAX_MACHINES` and `CLOUD_TS_MAX_RUNNING` (default caps per team; unset: no limit).

## Terminals, files, SSH

```sh
bun bench/term-latency.ts -n 2000                       # keystroke round trip and bulk output, binary vs JSON path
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

## From the cmux next composer

`apps/cmux-bridge` presents a Cloud v2 thread to cmux as a chat of the `cloud-v2` harness, and the composer's Cloud
pick starts such a chat while that harness is listed. [docs/composer-integration.md](docs/composer-integration.md)
has the map, the switch, what works and what the bridge still needs.

```sh
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts enable     # on (CMUX_CLOUD_V2_URL, CMUX_CLOUD_V2_TOKEN)
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts disable    # off
CMUX_ACPMUX_BIN=<app>/Contents/Resources/bin/acpmux bun test test/cmux-daemon.test.ts   # through a real agent daemon
```

A machine agent that starts from an image (`apps/machine/src/boot.ts`) takes `CLOUD_TS_BOOT_FILE` instead of
the machine id, token and control URL: it warms its harnesses, waits for that file and dials when it arrives.
`CLOUD_TS_INSTANCE_PROBE` (a command printing the host's instance id) keeps a clone from dialing as its source,
and `CLOUD_TS_PID_FILE` lets the host signal `SIGUSR1` to close the link before a pause. Real machines:
`server/control/src/drivers/` (driver, conformance suite), `server/image/` (image build), `server/bench/`.
