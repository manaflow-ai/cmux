# A new chat the Mac couldn't start keeps what was sent, with one line over the box, as the Mac's New Tab page

- Section: Agent Chat
- Mac sends: the tab request's refusal (`createTab`, `WorkspaceCreationError`); the Mac's New Tab page shows a failed start as one line over the box and keeps the draft (`webviews/src/agent-session/acpmux/newtab/StartFailure.tsx`)
- Phone: a new chat opened from the paged strip's New Tab menu before its Mac made it (`WorkspaceTabsSource+NewTabNow.swift`, `PendingTabAgentSource.giveBack(reason:)`)
- State: partial
- Notes: Aziz, 2026-12-03 (I17, I37): a refused new chat looked hung, and the card, alert and toast for the refusal go. Now a prompt sent before the Mac answered comes back to the composer with the Mac's reason on the chat's one error line, and Send asks the Mac again; a refused terminal closes. The Mac's line also offers Install and Details, which the phone does not. NewChatRefusedUITests, PendingTabAgentSourceTests.
