## Ask

> Implement the CLI piece of RFD 0243. Add cmux api list, describe, and llms behavior using the versioned registry.

## What changed

- Adds `cmux api list` and `cmux api llms` discovery commands.
- Adds `cmux api describe METHOD` for per-method schema discovery.
- Adds `cmux api call [REQUEST_JSON]`, with stdin fallback, forwarding a validated `WorkspaceRequest` over the existing RPC path.
- Keeps API dispatch within the existing token command module and handles invalid or empty arguments without panics.

The commands use the versioned `WorkspaceRequest::{ApiList, ApiDescribe, ApiLlms}` registry responses served by the connected daemon.

## Verification

- `rustfmt --edition 2024 --check cmux-tui/crates/cmux-tui/src/cli.rs cmux-tui/crates/cmux-tui/src/cli/api_registry.rs cmux-tui/crates/cmux-tui/src/cli/api_tokens.rs` — passed.
- `python3 scripts/cmux-next/prepush-gate.py --base origin/feat-cmux-next --head HEAD --own-range origin/feat-cmux-next..HEAD --timings` — passed with no new violations.
- `python3.13 .github/scripts/cmux-tui-clippy-changed.py ...` — could not start because this sparse worktree does not contain `first-party-apps/cloud/server/Cargo.toml`; the CI-fleet committed test supplies the complete repository setup.
- CI-fleet focused test is running against exact head `6e9cb379f681b8ab7ef3949e3ce7a19458397fc6`.

No port: this CLI-only change targets `feat-cmux-next`; the corresponding daemon registry is already on this branch.

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-1ddf8d694899c1d71a83)
