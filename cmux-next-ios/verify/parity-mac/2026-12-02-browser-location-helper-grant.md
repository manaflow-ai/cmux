# A Chromium page's location is read by the Screen Sharing helper, under its own Location Services grant (the prompt bar says when the helper can't read it; a grant never restarts cmux)

- Section: Browser
- Mac sends: none to the phone: the page's geolocation request is answered on the Mac by cmux's prompt bar and the helper's worker (`cmux-screen-sharing __browser-capture`, CoreLocation), never over the phone lane
- Phone: —
- State: not from a phone
- Notes: A page on the phone runs in the phone's own WKWebView and asks for location under iOS's own permission; the Mac's browser pane, its prompt bar and macOS's Location Services grant for the helper have no phone counterpart. A page's location request is answered only in the Mac's prompt bar, by the person at the Mac. Design: plans/cmux-next/browser-permissions-shared-helper.md §7.2; fork API 42 (manaflow-ai/cef#59).
