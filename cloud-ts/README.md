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

Environment: `CLOUD_TS_POOL` (`sm:1`), `CLOUD_TS_WARM` (`claude:1`: warm harnesses per machine),
`CLOUD_TS_IDLE_PAUSE_MS`, `CLOUD_TS_API_TOKEN`, `CLOUD_TS_DATA` (`~/.cloud-ts`), `CLOUD_TS_CLAUDE_ACP` and
`CLOUD_TS_CODEX_ACP` (adapter commands on the machine).

## From the cmux next composer

`apps/cmux-bridge` presents a Cloud v2 thread to cmux as a chat of the `cloud-v2` harness, and the composer's Cloud
pick starts such a chat while that harness is listed. [docs/composer-integration.md](docs/composer-integration.md)
has the map, the switch, what works and what the bridge still needs.

```sh
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts enable     # on (CMUX_CLOUD_V2_URL, CMUX_CLOUD_V2_TOKEN)
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts disable    # off
CMUX_ACPMUX_BIN=<app>/Contents/Resources/bin/acpmux bun test test/cmux-daemon.test.ts   # through a real agent daemon
```
