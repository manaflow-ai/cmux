# A Chromium page's camera and microphone run in the Screen Sharing helper, under its own Camera and Microphone access (a grant never restarts cmux)

- Section: Browser
- Mac sends: none to the phone: the page's getUserMedia() is answered on the Mac by cmux's prompt bar, and each device it opens starts in the helper's capture worker (`cmux-screen-sharing __browser-capture`), never over the phone lane
- Phone: —
- State: not from a phone
- Notes: A page on the phone runs in the phone's own WKWebView, under iOS's own camera and microphone permissions; the Mac's browser pane, its prompt bar and macOS's Camera and Microphone access for the helper have no phone counterpart. A page's camera or microphone request is answered only in the Mac's prompt bar, by the person at the Mac. Design: plans/cmux-next/browser-permissions-shared-helper.md §7.3, §7.4; fork API 42 (manaflow-ai/cef#59).
