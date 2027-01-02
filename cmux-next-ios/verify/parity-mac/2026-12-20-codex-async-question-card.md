# Codex async questions (`request_user_input_async`) as a question card

- Section: Agents
- Mac sends: acpmux `_acpmux/permission_respond {sessionId, permissionId, optionId: "answer", answers: {q0: {answers: [..]}}}` on the card cmux-codex-acp raises with `_meta.codexAppServer.delivery: "async"`
- Phone: the same agent question card (CmuxAgentQuestion maps it as a Codex question from the shared fixture `codex-async.request.json`)
- State: partial
- Notes: cmux#86578; the phone shows and answers the card through the shared mapping (fixture mapping test); a cancellation without an answer reads “Question cancelled” on the phone and “Expired” on the Mac
