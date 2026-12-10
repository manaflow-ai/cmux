# Phone tab: an iOS Simulator live in a cmux pane (frames, touch, typing with Shift, trackpad scroll, paste, Home, App Switcher, Lock, swipe up)

- Section: Tabs
- Mac sends: daemon `new-conversation-tab {pane, page: "phone", route?}` (route `sim:<udid>`; none: the Mac's first booted simulator); hostd `surface` streams the tab's simulator to the phone (`surface-stream-v1`)
- Phone: the tab's live view (touch, text; Home, App Switcher, Lock and the keyboard in its accessory bar; a finger down in the bottom strip starts iOS's swipe up, as a click there does on the Mac; with the keyboard up the screen shrinks above it); New Tab > **New Simulator** (only when the Mac says `surface-stream-v1`, else the row says why), New Tab to the Right / of the Same Kind / at Start / at End on a phone tab, and Duplicate Tab (same device when the Mac's tab names one) open a phone tab on the Mac
- State: partial
- Notes: cmux#24461 and this PR. Limits: rotation is on neither side; picking or booting a device is the Mac's tab picker (the phone opens the Mac's booted default); no multi-touch from the phone; Duplicate Workspace leaves phone tabs out, as the Mac's blueprint does
