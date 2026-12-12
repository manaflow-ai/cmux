# Cloud v2 in the composer: status

Updated at each commit. "Works" names its evidence; anything else is not proven.

## Seen in the app copy (screenshots here)

- Pick Cloud in the composer's Where menu: `01-where-menu-cloud.png`, `02-cloud-picked.png`.
- Before the fix, the current Cloud's gate card blocked a v2 send: `03-before-fix-v1-gate-blocks-send.png`.
- First prompt starts a v2 thread and a real Claude turn answers: `04-first-prompt-claude-reply-before-chrome-fix.png`.
  Taken before the chip changes: the machine chip and the model chip are still wrong in it.

The Mac locked after that. Computer Use and the copy's window do not answer on a locked Mac, so nothing below was
seen in the app.

## Proven by tests only

- A Cloud send reaches v2 (the start reads the fetched catalog), and with v2 off the host's start is untouched:
  `webviews/src/agent-session/acpmux/cloudV2.test.ts`, `cloudV2Chat.test.ts`.
- A v2 chat draws as a Cloud chat: machine chip, model name, picker entries, start card steps, terminal button:
  `cloudV2Chat.test.ts`.
- Streaming, thinking, tool calls with diffs and terminal output, permission and question cards, queue, steer,
  cancel, pickers at start and mid-chat, machine size, history reload, images: `cloud-ts/test/cmux-bridge.test.ts`.
- Sign-in as the cmux account against a control plane with a test JWKS; stage, status and terminal command sent to
  cmux: `cloud-ts/test/cmux-bridge-auth.test.ts`.

## Written, not run

- `cloud.backend` setting and the daemon's built-in bridge harness (`discover.rs`, `discover_cloud_v2_tests.rs`):
  this Mac refuses local cargo builds.

## Not done

- Wake card after a pause; a Cloud default mode when the person picked none; a compiled bridge in an app.
