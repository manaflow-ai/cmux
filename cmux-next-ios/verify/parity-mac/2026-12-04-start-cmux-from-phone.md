# Let Your Phone Start cmux (`mobile.startFromPhone`, on by default since 2026-12-06) and Stay Awake While a Phone Is Connected (`phone.keepAwakeWhileConnected`, off by default)

- Section: Mobile; Sessions
- Mac sends: `standby: true` in every Mac listing and presence while the Mac's standby helper is connected (PROTOCOL.md "Starting cmux from a phone"); the phone sends `POST /v1/devices/:id/wake`, signed with its identity key
- Phone: Workspaces, for an offline Mac in standby: Start cmux, "Starting cmux on <Mac>…", "cmux didn't start on <Mac>" with why, and Start cmux again only where that can help
- State: the start is from a phone; both settings are set on the Mac only
- Notes: the settings stay on the Mac (SECURITY.md "Starting cmux from a phone": the helper and its login item live there, and a phone may not turn on a way to start software on the Mac). `phone.keepAwakeWhileConnected` is Mac-only: it holds the Mac's idle sleep while a phone is linked. A phone cannot wake a sleeping Mac; the Mac's Mobile card says so.
