# Notice to PL-acpmux: local Seatbelt protects Git roots from code-running metadata

RFD 0211 Mac item 5, cmux#84968 (open draft, head
`572141d1e07981574434a8182033fd0d21e33dc0`), owner
`cmux35/rfd-0211-seatbelt-for-local-agents`.

`local_sandbox.rs` now tracks discovered Git roots separately from writable folder grants.
The generated Seatbelt profile denies writes to each root's metadata, including `commondir`,
`gitdir`, `config`, `config.worktree`, hooks, and nested module configs and hooks. Git objects,
refs, and the index remain writable so normal commit and push flows continue to work.

The focused tests cover multiple roots, ordering, regex escaping, and the writable metadata
that remains allowed. The exact-head cmux-ci receipt `2ee0d6be626547398a4bdf0b07e57aa7`
passed `cd cmux-tui && cargo test -p acpmux local_sandbox --lib` with 29 tests passed.

This notice records the local-agent slice; approval-time grant resolution and the help-page
escape list remain separate RFD 0211 pieces owned by their active lanes.
