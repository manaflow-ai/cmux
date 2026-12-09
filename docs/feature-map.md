# cmux NEXT feature map: local, cloud and in between

Leo, 2026-11-23: "just mapping out the various parts of the app, our various features,
capabilities, and what we want to do there". This page maps the parts of that ask that live in
code: what exists, where it lives (read from `feat-cmux-next` at e5daa5c24ee), and what comes
next. Each "Next" is a gap in the code as it stands, not a promise. Update a row when its code
moves.

## Who gets what

| Part | Exists | Where | Next |
| --- | --- | --- | --- |
| Pro-plan gate | Hybrid start is on for every Cloud grant at Pro rank or above: `pro`, `founders`, `team`, `next_pro`, `max`, `next_max`. A teammate on Team reads as `team`. The server's flag can turn it off per account. | `cmux-tui/crates/cmux-cloud-start-core/src/hybrid.rs` (`PLANS`, `enabled`, `Off`) | Keep in step with the platform's ranks (`backend/apps/api/src/cloud-vm-plan.ts`). |
| Kill switches | `CMUX_HYBRID_START=0` (every hybrid start), `CMUX_GUI_HYBRID_START=0` (the app's only). The app logs one probe line per Cloud send: `cloud hybrid gui start: here` or `... off <reason>`. | `cmux-cloud-start-core/src/hybrid_gui.rs` | None. |
| Place picker (Local, Cloud, Auto) and the rainbow cloud toggle | Behind the `experiments.cloudToggle` taste prototype, off by default. With it off, the app shows Move to Cloud and Bring Back Local only. Where a new chat starts is decided in Rust. | `schemas/settings/source/experiments.json` (`experiments.cloudToggle`), `cmux-tui/crates/acpmux/src/place_mode.rs` | Leo (11-27) said AutoCloud "MUST BE AN OPTION", not the default for every chat, so the default stays off until he says otherwise. |

## Starting a chat without waiting for a machine

| Part | Exists | Where | Next |
| --- | --- | --- | --- |
| Hybrid start | The chat answers on this Mac at once while its Cloud machine boots, then moves there. One writer at a time. A prompt sent mid-move is held and delivered once. Every wait ends on an event, never on a clock. | `cmux-cloud-start-core/src/hybrid.rs`, served as FFI ops `cloud_hybrid_*` | `crate::balance` simulates whether a start should be hybrid at all, but the rules don't consult it yet. |
| App Send with Cloud picked | Runs the first turn on this Mac, then runs `cmux cloud hybrid-begin SESSION new` (machine, then Move). | `cmux-cloud-start-core/src/hybrid_gui.rs` | None. |
| Tool calls while the machine boots ("an extended tool call") | acpmux's PreToolUse gate holds read, edit, search and execute calls until the machine is ready. Held at most 5 min (`HOLD_DEADLINE_MS`), then the call runs here with its reason. The agent sees one call, never an extra one. Once the machine is ready, `execute` calls run on it. | `cmux-cloud-start-core/src/hybrid_tools.rs` (`route`, `STAGE_TAG`, `MACHINE_TAG`) | Reads, edits and searches have no file route to the machine yet (`no-file-route`), so until the move they run here. |
| Warm machines | Claude Cloud starts take from the warm pool. | `cmux-cloud-start-core/src/spare_shapes.rs`, `keep_count.rs` | None. |
| Measurement | `scripts/cmux-next/hybrid-start-bench.py` (how long a new Cloud chat feels, hybrid vs Cloud only) and `scripts/cmux-next/hybrid-move-bench.py` (a move, idle and mid-turn). | `scripts/cmux-next/` | Run both on every release candidate and keep the numbers next to this page. |

## Moving a chat

| Part | Exists | Where | Next |
| --- | --- | --- | --- |
| Move to Cloud and Bring Back Local | Pure rules for each step: preflight, machine, sync, freeze, carry, commit, attach, release. With no turn running the handoff is immediate; with one running it waits for the next tool boundary or the turn's end, never mid-answer and never under a running tool. A failed move is tried again at the next boundary, at most `MOVE_TRIES` (3) times. | `cmux-cloud-start-core/src/moves.rs` and `moves/*` (FFI ops `cloud_move_*`), `Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppServices+ChatMoveHost.swift` | None. |
| Auto mode | The chat keeps running in the Cloud when the laptop goes away, and comes home when it returns. A lease means one holder at a time. | `cmux-tui/crates/cmux-auto-session` (contract: `plans/cmux-next/auto-mode/DESIGN.md`) | None. |
| Folder sync during a Cloud chat | Continuous two-way sync, Mac to VM, while the chat runs there. | `cmux-tui/crates/cmux-live-sync` | None. |
| History on demand ("just-in-time") | A cold chat's archive is encrypted locally and stored in the person's `/v1/sync` blob store, leaving a stub. The first read fetches it back. Packed offloads open the tail first and backfill older chunks as they're asked for. | `cmux-tui/crates/cmux-session-cloud` | The move carries the session whole today; have it carry only the tail and backfill the rest on demand. |

## Mac and VM split, pausing

| Part | Exists | Where | Next |
| --- | --- | --- | --- |
| Agent acts in its own VM | Cloud repository tools for agent sessions on a Cloud machine. acpmux proves which session is calling before any CLI runs. | `cmux-tui/crates/acpmux/src/cloud_repo_mcp.rs` | None. |
| Agent looks at the person's Mac from the VM ("the pipe") | Screen share and control of the person's own machines, with standing permission set in the device hub by a person's click. | `cmux-tui/crates/acpmux/src/share_host/`, `cmux-tui/crates/cmux-tui-core/src/remote_host/agent_share.rs` | No file-level route from a VM chat back to the Mac yet; the same gap as `no-file-route` above. |
| Idle pause (margin) | The Cloud pauses a machine with no open session and no recent input or agent action. A chat mid-turn counts as activity, so a running turn is never paused. A hybrid start whose chat stayed here pauses its unused machine (`Effect::PauseMachine`). | `cmux-tui/crates/acpmux/src/daemon/cloud_activity.rs`, `cmux-cloud-start-core/src/hybrid.rs` | None. |
| Opting out of pausing | `cmux machine keep-warm --hours N` (at most 24 h), or the agent's `machine_keep_warm` tool. `--persistent` machines never idle-pause. | `cmux-tui/crates/acpmux/src/acpmux_mcp_keep_warm.rs`, `cmux-tui/crates/cmux-action-catalog/src/catalog/cloud.rs` | None. |
| Manual pause and resume | `cloudPauseMachine`, and resume on open. Opening a terminal or workspace on a paused machine resumes it first. | `cmux-action-catalog/src/catalog/cloud.rs` | None. |
| Placement cost | Each host's cost on `acpmux machine pick`'s rows, from the `cmux-place-cost` program when installed. | `cmux-tui/crates/acpmux/src/placement_cost.rs` | None. |

## Sharing (Google Docs-like)

| Part | Exists | Where | Next |
| --- | --- | --- | --- |
| Invite People | A dialog over the active window that reads who is invited, live until it closes. | `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Share/AgentShareInviteSheet.swift`, `AppServices+AgentShareHost.swift` | The share dialog updating live on the daemon's share changes is in review (cmux#64311). |
| Invite by email | In review (cmux#64402), flagged off. | | Lands behind its flag. |
| Team access to shared chats | In review (cmux#68070), a port of #54122 with the share-team rules in Rust. | | Lands. |
| Share This Mac | The signed approval format the target Mac's acpmux admits and the iPhone signs. | `cmux-tui/crates/cmux-share-approval` | None. |

## New user, new Pro user

| Part | Exists | Where | Next |
| --- | --- | --- | --- |
| Journey tests | `first-user-journey-web.yml`, `first-user-journey-ios.yml`, `cloud-journey-teammate.yml`, `cloud-journey-prod.yml`, `cloud-journey-pr.yml`, `cloud-composer-journey.yml`, `auto-journey.yml` | `.github/workflows/` | Report each one's latest result next to this page. |
