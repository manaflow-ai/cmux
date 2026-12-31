# Check one part of Cloud continuation

From `clients/ts/cloud`, run just the check for the boundary you changed. Use a clean
checkout, Python 3.10+ and Git. Each command writes a new local receipt on success.
No device, provider login, fleet access or running cmux service is required.

```sh
out=$(mktemp -d)
python3 verify/check.py client "$out/client.json"
python3 verify/check.py terminal "$out/terminal.json"
python3 verify/check.py preview "$out/preview.json"

# These two checks use separate, optional inputs.
python3 verify/check.py home "$out/home.json" --platform /path/to/cmux-platform
python3 verify/check.py mux "$out/mux.json" --mux /path/to/cmux-acpmux-v3-mux
```

| Check | What it exercises | Requirements |
| --- | --- | --- |
| client | V3 controller, tail pagination, offline outbox, same-ID retries and stale epochs against stand-ins | Bun |
| terminal | Cloud TS local driver, real shell, exact-offset reattach with output produced while away, another team's refusal | Bun, Unix PTY and `cloud-ts` dependencies |
| preview | Cloud TS local driver and loopback HTTP server, response body, sandbox, cookies and missing path | Bun and `cloud-ts` dependencies |
| home | Existing Worker day fixture with independent synthetic logins, restart, same Home ID and epoch, wrong owner and build-space denial | Authorized platform checkout with its Node 24, Miniflare and esbuild dependencies |
| mux | Real V3 TypeScript client against a real local Rust mux. Only the framed echo guest and its identities are synthetic | Bun on Unix and a trusted local mux executable |

Install Cloud TS dependencies with `(cd ../../../cloud-ts && bun install --frozen-lockfile)`.
The Home check runs `node fixtures/check-dev-home.cjs --day` in the platform Cloud v2
Worker directory. Its development Home is command-only. Discovery grants no attachment.
For the mux check, build with `cargo build --locked` in the platform
`crates/cmux-acpmux-v3-mux` directory and pass its `target/debug/cmux-acpmux-v3-mux`.
The check starts that binary on a private socket and ephemeral loopback port.
A second client without the first response retries the same intent, loads history
and reads the cursor. A new intent with identical text must execute again.
`replyMs` measures local send to first complete echo reply, excluding startup.

Receipts use `cmux.continuation.v1`, name one component and record the cmux revision,
runtime, duration and observed evidence. Home also records the platform revision,
mux the executable SHA-256. Missing inputs, unmatched required tests and failures
exit nonzero. Use a new path for each run. These write-once local records are
neither signed attestations nor evidence that a different revision passed.

## Optional signed-device smoke

Only when the product offers an authorized iOS route, use separately signed-in
disposable profiles. Move a started chat, disconnect the Mac, open the same
Home and session on the phone, continue with a unique prompt and check one reply
and executor. Verify the live shell, preview, local draft and return destination.
Record build identities and first useful reply time. Keep the smoke unavailable
while the iOS route is disabled. None of these component checks proves native
attachment, device permissions, background suspension or real network handoff.
