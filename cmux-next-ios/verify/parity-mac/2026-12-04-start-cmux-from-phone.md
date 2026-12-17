# Let Your Phone Start cmux (`mobile.startFromPhone`, on by default since T45, 2026-12-06) and Stay Awake While a Phone Is Connected (`phone.keepAwakeWhileConnected`, off by default)

- Section: Mobile; Sessions
- Mac sends: `standby: true` in every Mac listing and presence while the Mac's standby helper is connected (PROTOCOL.md "Starting cmux from a phone"); the phone sends `POST /v1/devices/:id/wake`, signed with its identity key
- Phone: Workspaces, for an offline Mac in standby: Start cmux, "Starting cmux on <Mac>…", "cmux didn't start on <Mac>" with why, and Start cmux again only where that can help
- State: partial
- Notes: the start works from a phone. `mobile.startFromPhone` is on by default since T45 (2026-12-06): an approved phone has the Mac app's rights ([SECURITY.md](../../SECURITY.md) "An approved phone has the Mac app's rights"), and a value the person set on the Mac stays. On, the Mac installs the standby helper and its login item. Limit: the phone has no row for either setting yet (a follow-up). `phone.keepAwakeWhileConnected` holds the Mac's idle sleep while a phone is linked. A phone cannot wake a sleeping Mac; the Mac's Mobile card says so.
