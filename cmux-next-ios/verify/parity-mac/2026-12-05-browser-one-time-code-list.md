# A browser page's code field shows macOS's one-time code list (codes from Messages and Mail), in WebKit and Chromium tabs

- Section: Browser
- Mac sends: none to the phone: the page's focus watcher reports to the Mac's own browser pane, and macOS draws the list
- Phone: —
- State: not from a phone
- Notes: A page on the phone runs in the phone's own WKWebView, where iOS's keyboard already offers codes from Messages and Mail over a code field with no help from cmux. The Mac's list is macOS's own AutoFill window under the Mac's pane, so it has no phone counterpart to send. CMUX-1254.
