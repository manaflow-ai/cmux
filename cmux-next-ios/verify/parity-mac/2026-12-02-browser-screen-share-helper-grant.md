# A Chromium page's screen share runs in the Screen Sharing helper, under its own grant (pick a display or window in the prompt bar; a grant never restarts cmux)

- Section: Browser
- Mac sends: none to the phone: the page's getDisplayMedia() is answered on the Mac by cmux's prompt bar and the helper's capture worker (`cmux-screen-sharing __browser-capture`), never over the phone lane
- Phone: —
- State: not from a phone
- Notes: A page on the phone runs in the phone's own WKWebView, under iOS's own screen and camera permissions; the Mac's browser pane, its prompt bar and macOS's Screen Recording grant have no phone counterpart. A phone's browser commands drive the Mac's tabs; a Mac page's screen-share request captures the Mac's screen under macOS's Screen Recording grant and is answered in the Mac's prompt bar, which no route carries to the phone. Design: plans/cmux-next/browser-permissions-shared-helper.md; fork API 42 (manaflow-ai/cef#59).
