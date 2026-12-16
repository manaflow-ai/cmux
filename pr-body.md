RFD 0271: carry a durable resize intent boundary for the agent's own machine.

Leo, 2026-12-04: "what else do we need to get it actually good and fast and reliable and idk percievably sub-second? i imagine there are like... database transaction type paradigms we can think about?"

This focused boundary change:

- Adds a deterministic `ResizeIntent` containing `key` and `from_epoch` to every `machine_resize` request.
- Derives the key from the bound machine, epoch, target shape fields, apply mode, and reason. Usage readings are excluded so retries with a new reading keep the same identity.
- Passes the bound machine epoch through `CloudClient::machine_resize`.
- Keeps the existing resize fields, platform grow/shrink classification, and local usage preflight unchanged. The platform consumer for intent fencing and shrink moves remains a separate follow-up.

Tests cover retry stability, epoch changes, machine/target/reason changes, usage-independent identity, and the emitted request shape.

Verification:

- Pre-push checks passed for `b3d8d4f7a2764fbc060e750fdd6d79245d6071b0`.
- Focused CI test passed at this exact head with `cmux-ci test -- bash -c 'set -o pipefail; cd cmux-tui/crates/cmux-host && cargo test -p cmux-host machine_resize'`.

RFD: `docs/rfd/0271-cloud-moves-as-transactions.md`

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-d2214993ae692c11fd11)
