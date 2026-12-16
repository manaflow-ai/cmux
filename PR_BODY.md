Implements the CLI piece of RFD 0243, exposing the connected daemon's versioned API registry through `cmux api`.

### What changed
- Adds `cmux api list` and `cmux api llms` discovery commands.
- Adds `cmux api describe METHOD` for per-method schema discovery.
- Adds `cmux api call [REQUEST_JSON]`, with stdin fallback, forwarding a validated `WorkspaceRequest` over the existing RPC path.
- Keeps API dispatch ahead of resource parsing and handles invalid or empty arguments without panics.

### Verification
- `python3 scripts/cmux-next/prepush-gate.py --base origin/feat-cmux-next --head HEAD --own-range origin/feat-cmux-next..HEAD --timings`
- Result: passed, no new violations.

RFD 0243 establishes one versioned method registry so every daemon can describe the same API surface. This CLI consumes that registry through the existing workspace RPC transport.

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-15442566e92da7ee2aa5)
