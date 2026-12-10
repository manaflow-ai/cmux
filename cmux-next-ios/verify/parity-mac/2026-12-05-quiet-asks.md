# An agent's ask reaches the phone quietly while the person is at the Mac

- Section: Notifications
- Mac sends: hostd reads where the person is itself (away when the screen is locked, no input for 2 minutes, or the Mac goes to sleep) and puts `alert: "quiet"` or `"ring"` on each question and permission push, and rings each still-open quiet ask once when the person leaves; the app sends only `mobile.phoneAlerts` (`phone_alerts` on stdin) (PROTOCOL.md "Quiet asks while the person is at the Mac", API 0.21.0)
- Phone: a quiet ask arrives as a passive notification (Notification Center and the Needs-you list, no sound, no banner); a ring is the time-sensitive alert it was before, and replaces the quiet banner (same collapse id). No app change: iOS shows the interruption level the Worker sets
- State: works
- Notes: CMUX-2252. Setting `mobile.phoneAlerts` (`whenAway` by default, or `always`), Mac only: the phone is where the ask lands, not where presence is read.
