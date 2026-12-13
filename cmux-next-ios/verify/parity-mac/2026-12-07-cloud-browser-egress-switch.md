# Cloud browser egress switch in the omnibar (Automatic / Cloud / This Mac)

- Section: Browser
- Mac sends: none (the Mac app's in-process Chromium proxy `RemoteLocalhostProxy` and per-machine `UserDefaults` key `cmux.next.browser.cloudEgress`)
- Phone: —
- State: not from a phone
- Notes: cmux#76303; Mac-only omnibar chrome and local proxy egress routing for the Mac's embedded Chromium Cloud browser tabs. The phone does not run the Mac's embedded Chromium proxy.
