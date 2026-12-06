# A paired iPhone has the Mac app's own agent powers (pairing is the only gate)

- Section: Agents
- Mac sends: acpmux serves a phone credential as `Origin::LocalApp` (`pairing.rs` `origin_of`); daemon `agent-session-trust {surface, cwd, level: trusted}`
- Phone: New Agent Chat and New Task in any folder (home included); every mode (auto, bypass), every harness (Codex, opencode, codex-acp), every permission option (Always allow); Trust on an untrusted folder; Browse Folders… with no first-use alert
- State: works
- Notes: Aziz with Lawrence and Leo, 2026-12-05. What the Mac app's pane itself can't send (MCP servers, spawn env) stays unix-socket only; per-chat phone visibility stays. SECURITY.md "A paired phone has the Mac app's own powers". Tests: `AnyFolderChatCreationTests`, `StartOnSendAgentSourceTests` (trust ask), `PhoneFullAccessModeTests`, `PushAlwaysAllowTests`, `MacFolderBrowsingTests`, `TaskComposerTests`, `AgentCatalogTests`, `HarnessSwitchTests`, `EmptyChatPickerTests`.
