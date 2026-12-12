# MCP gateway: one server start per launch shape, whatever the chats' folders

A new chat's harness asks its `cmux` server `initialize` and `tools/list` before anything else.
The gateway (`mcp_gateway.rs`) answers both from another chat's answers when the two launches
have one shape, so that only a tool call starts a chat's `cmux mcp serve`.

In a session of 1,484 workspaces (2026-12-06) that did not hold: 86 `cmux mcp serve` processes
(1.1 GB) ran beside about 200 restarted chats, none of which had called a cmux tool. Two causes,
both in the gateway:

- The shape held the launch's folder. Each chat has its own (a workspace, a worktree), so no two
  chats had one shape. In that home's 400 newest launch files the launches differed only by their
  secrets and their folder; 176 Codex chats in 171 folders had kept byte-identical answers.
- An answer was shared only after a server gave it. Chats that started together each found none,
  each started a server, and each server stayed for the 10 minute idle window.

Now (`mcp_gateway_one_start.rs`):

- The folder is not part of the shape. `cmux mcp serve` keys its own stored `tools/list` by its
  build, the chat's other servers and its client, never by a folder (`cli/mcp/exec_listing.rs`).
- The first chat to ask a start question leads; the others of its shape wait for its answer (once,
  at most the 20 s a start is given) and take it. A lead that has nothing to share leaves each
  waiting chat to its own server.
- A new chat starts no server ahead of its harness while another chat of its shape did within
  those 20 s.

A tool call still starts the chat's own server, in the chat's own folder, as the chat's session.

Detector: `mcp_gateway::one_start_tests` counts the server processes that N new chats in N folders
start when their harnesses start together: 2 chats and 200 chats, counted, never timed.
