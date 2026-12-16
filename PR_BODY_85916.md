Fixes the `cmux-next swift test` sidebar layout reducer failure from run `49845871783`.

The pinned TUI setup action now exports the resolved absolute `rustup` path as `CMUX_TUI_RUSTUP`, and the Swift workflow step invokes that path directly. This keeps the target install working across the wrapped overmac job-shell boundary where implicit `rustup` lookup can disappear.

Focused fleet checks passed for the changed action test and workflow assertion. The mirrored CI-copy assertion is staged separately in manaflow-ai/cmux-infra#9668.

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-df10dd14d32eebf33cfa)
