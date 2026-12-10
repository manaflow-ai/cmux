# A Chromium tab whose protected media fails moves to WebKit in place, and the site is remembered

- Section: Browser
- Mac sends: none new to the phone; the Mac daemon gains `engine` on `update-frontend-browser-tab` (`frontend-browser-tab-engine-v1`) and reads `browser.learnedWebKitSites` for tabs it opens
- Phone: none
- State: exception (Mac-only)
- Notes: The fallback exists because the Mac's Chromium engine (CEF) has no Widevine VMP signature. The phone has no Chromium: every iPhone web view is WebKit, which plays FairPlay media, so a phone never meets the failure and has no engine to switch. A tab the Mac moved shows on the phone like any other browser tab (its `browser_engine` is `webkit`).
