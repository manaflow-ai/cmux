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

A machine agent that starts from an image (`apps/machine/src/boot.ts`) takes `CLOUD_TS_BOOT_FILE` instead of
the machine id, token and control URL: it warms its harnesses, waits for that file and dials when it arrives.
`CLOUD_TS_INSTANCE_PROBE` (a command printing the host's instance id) keeps a clone from dialing as its source,
and `CLOUD_TS_PID_FILE` lets the host signal `SIGUSR1` to close the link before a pause. Real machines:
`server/control/src/drivers/` (driver, conformance suite), `server/image/` (image build), `server/bench/`.
