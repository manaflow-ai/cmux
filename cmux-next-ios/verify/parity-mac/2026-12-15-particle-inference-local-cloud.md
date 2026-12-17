# Particle model selection and data retention on Mac and Cloud

- Section: Agents
- Mac sends: The built-in `cmux` profile declares four model IDs. The Mac picker checks the account's offers and sends the chosen `_meta.acpmux.inferenceMode` with the chat.
- Phone: New chats skip profiles the paired Mac marks `requiresInferenceMode`. An empty tab names the agent shown if the Mac's default requires a mode. A custom endpoint can keep its name and models. Existing chat history stays accessible.
- State: partial
- Notes: The paired phone still needs a current offer for the Mac's account and team, verification and consent handling, and a typed mode on both start paths. Standalone iPhone Cloud stays disabled. See `AgentCatalogReader.swift`, `AgentNewChatChoices.swift`, `LiveWorkspaceCreation.swift` and `CloudGate.swift`. The `agent-inference-mode` flow covers the paired picker.
