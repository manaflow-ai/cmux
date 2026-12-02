# Cloud v2 in the composer: status

Updated at each commit. "Works" names its evidence; anything else is not proven yet.

## Works

- Pick Cloud in the composer's Where menu: `01-where-menu-cloud.png`, `02-cloud-picked.png`.
- First prompt starts a v2 thread and a real Claude turn answers: `04-first-prompt-claude-reply-before-chrome-fix.png`
  (taken before the chip fix: the machine chip and the model chip are still wrong in it).

## Fixed, not yet re-checked in the app

- A Cloud send never reached v2 in the app: the start read an always-empty catalog, so the v1 "Connect Claude"
  card blocked it (`03-before-fix-v1-gate-blocks-send.png`). Fixed in `App.tsx` (the start reads the fetched catalog).
- A v2 chat drew as a local chat on an agent called "Cloud v2": machine chip, model chip name, model picker entries,
  start card steps and the terminal button now read the v2 thread (`cloudV2.ts`). Web edits only, no tests yet,
  and the bridge does not send the thread's stage, status or terminal command yet.

## Not yet

- Tests for the web edits.
- Bridge: stage/status/terminal in `session_info_update`, token from the cmux account.
- `cloud.backend` setting, `CMUX_CLOUD_V2*` overrides, the `discover.rs` shim.
- Walkthrough of streaming, cards, queue/steer/cancel, pickers mid-chat, machine size, history after restart,
  follow-up after pause, terminal button, images.
