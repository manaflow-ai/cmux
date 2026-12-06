# New Agent Chat in any folder (the home folder, a folder no workspace has, Browse Folders… ▸ New Agent Chat)

- Section: Agents
- Mac sends: daemon `create-workspace`, `new-conversation-tab`, then the first send's `agent-session-start {surface, cwd, home_confirmed?}`
- Phone: New Workspace ▸ New Agent Chat ▸ a Mac ▸ any of its folders, Home included; Browse Folders… ▸ New Agent Chat
- State: partial
- Notes: the phone refuses no folder on a Mac with `agent-session-start-app-tab-v1`; the Mac's daemon judges it as for its own pane (home after "Start in your home folder?"). New Task (a chat with a first prompt) still starts only in a workspace folder of the Mac, and an older Mac keeps the old refusal. Test: `AnyFolderChatCreationTests`.
