# A started Cloud chat's pick of another model forks it at the next message, as a local chat's does

- Section: Agent chat
- Mac sends: the next message's `chat.switchModel {harness: "cloud-v2", model: "<agent>/<model>"}`, acpmux `acp.session.fork {live, harness, model}` onto the Cloud bridge (`ComposerPickers.tsx` `forks`, `cloudV2Inference.ts` `cloudV2ForkTarget`); the fork stays on the chat's Cloud machine with its conversation
- Phone: a started chat's pick opens a new chat on that agent and model beside it, Cloud chats included (`2026-12-05-composer-harness-switch-and-fork.md`)
- State: partial
- Notes: cmux#76325. The phone does not hold a pick and fork at the next message yet, for local or Cloud chats; that row's note covers both.
