# A Mac whose app signed out says so on the phone ("This Mac is signed out of cmux. Sign in on the Mac.")

- Section: Connection
- Mac sends: hostd control `{"type":"signed_out"}` from the app when its session ends while hostd runs; hostd adds `"signedOut":true` to each linked phone's `needs-you` stream and sends `signed_out` on its signaling socket (PROTOCOL.md "Signed-out Macs")
- Phone: the Mac's view, row dot and status read Signed out, with "This Mac is signed out of cmux. Sign in on the Mac." and Retry
- State: partial
- Notes: Leo, 2026-11-30 ("why would an update sign me out?"). Covers a session that ends while the app runs (the person's sign-out, a refused refresh, an expiry). A Mac launched with no session never starts hostd, so it cannot say this; that needs a signed-out Mac to keep its phone service for already-paired phones, a trust decision for Leo. The fix is on the Mac by design: the phone offers no sign-in for it.
