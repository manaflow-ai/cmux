# Agent chat thinking (Normal level: no thought rows, a "Thinking" live line, inline `<think>` reasoning out of the reply)

- Section: Agent chat
- Mac sends: acpmux `agent_thought_chunk` and `agent_message_chunk`; the pane's Normal level draws no thought (`chatDetail.ts`, `thoughts.ts` `withoutThoughts`) and lifts `<think>`/`<thought>` blocks out of the reply (`inlineThoughts.ts`)
- Phone: the chat transcript draws no thought row, its live line reads "Thinking", and inline reasoning is neither drawn nor copied as the answer
- State: partial
- Notes: cmux#74479. No thought rows and the "Worked for" folds came with cmux#74733 (I55); this row adds the "Thinking" live line and lifts inline `<think>`/`<thought>` reasoning out of the reply, its Copy, Share and list preview. The Mac's Thinking and Verbose levels (thoughts shown and opened) have no phone setting yet.
