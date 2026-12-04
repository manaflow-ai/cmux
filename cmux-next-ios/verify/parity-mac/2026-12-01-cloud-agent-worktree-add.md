# A Cloud machine's agent makes a second checkout in seconds (`cmux worktree add NAME`; dependencies shared copy-on-write)

- Section: Agent chats
- Mac sends: nothing: the agent on the machine runs `cmux worktree add` (acpmux `worktree add`) or the `worktree_add` tool in its own chat
- Phone: the same chat shows the call and the new folder as any tool call; there is no control to add
- State: not from a phone
- Notes: an agent's own verb on the machine (`cloud/agent_scope.rs` `worktree`); a person's worktree for a workspace stays `workspace create --worktree`, whose row is the table's
