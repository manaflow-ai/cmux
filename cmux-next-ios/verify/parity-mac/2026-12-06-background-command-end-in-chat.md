# A background command's end in an agent chat (acpmux's `bg-done-<task>` notice)

- Section: Agent chat
- Mac sends: nothing; acpmux queues the notice as a prompt for the agent (`hub/bg_notify.rs`: prompt id `bg-done-<task>`, `_meta.provenance {kind: "notice", sender: "acpmux", bgTaskId}`), then runs it as the agent's own turn
- Phone: no queued row while it waits (`AcpmuxRecords` `isBackgroundEnd`); once it runs, an incoming notice card from acpmux
- State: partial
- Notes: While it waits behind the running turn the Mac draws nothing (`direct.ts` `bgDoneNotice`, `direct/queue.ts` `mergeQueue`) and, since this row, nor does the phone: before it, each one showed over the composer as a queued message with a clock and an X, as if the person had sent it (Aziz, 2026-12-05). Once it runs, the Mac draws one line, "Background task finished: <task>" (`bgDoneStarted`), that opens the command's tail; the phone still draws the notice's text as an incoming card. Verified: `ChatRowsParityLiveTests.aBackgroundCommandsEndIsNoQueuedPrompt`, `LinkNoticeCopyUITests.testBackgroundCommandEndsAreNoQueuedMessages*`.
