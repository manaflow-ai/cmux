# New Agent Chat buttons show the person's three most used agents (trio logo)

- Section: Agents
- Mac sends: acpmux `_acpmux/harnesses` reply's `newChatTrio` (0-3 harness ids, most used first, padded and deduplicated by the daemon); the phone draws it with `AgentTrio` (`Packages/Shared/CmuxAgentBrands`)
- Phone: the tab strip's + menu row New Agent Chat, the tab overview's (+) menu (system menu, the trio as an image), the Command Palette's New Agent Chat and Ask in New Agent Chat rows, the New Workspace panel's New Agent Chat row, the folder browser's New Agent Chat button, and a Cloud machine's New Chat toolbar button. Kept with each Mac's catalog on disk (`AgentCatalogCache`), so a launch shows the Mac's trio at once; the placeholder (Claude, Codex, Gemini) only before any catalog was read; an empty trio keeps the old glyph
- State: phone only
- Notes: phone only by design (Aziz 2026-12-18: "dont make this change to the mac app, its only for the ios app"): the Mac's New Agent Chat buttons keep their single icon. Not on the phone: the Siri App Shortcut (system symbols only). A Cloud machine's New Chat shows the trio of the Mac its chats are read through, not the machine's own agents. An older Mac without `newChatTrio` gets a trio from its last pick, default and startable agents. DEBUG gallery: `-cmux-mobile-recovery-gallery trio`
