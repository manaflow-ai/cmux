# A Cloud machine's agent waits on CI (`cmux wait pr N`, `cmux wait run ID`; a red wait names the failing check and step)

- Section: Agent chats
- Mac sends: nothing: the agent on the Cloud machine runs `cmux wait pr|run` (acpmux `ci wait`) or the `pr_wait` tool in its own chat
- Phone: the same chat shows the agent's wait and its answer as any tool call; there is no control to add
- State: not from a phone
- Notes: an agent's own verb on the machine (`cloud/agent_scope.rs` `wait-ci`), not a person's action in either app; the Mac app has no surface for it either
