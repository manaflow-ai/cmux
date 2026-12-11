# Extensions read the streams they open (`terminal.attach` with an item callback)

- Section: Extensions
- Mac sends: app host `open {cb, sub, name, params}` and `consumed {sub}` lines; the daemon answers the open, then sends each item as `event {sub, body: {item}}` (at most 4 unanswered) and an end as `event {sub, body: {end}}`; `unsubscribe {sub}` closes it. Only `terminal.attach` opens today, read-only (no lease, never sizes the terminal), scope `terminal:execute`
- Phone: none; the phone runs no extension hosts
- State: not from a phone
- Notes: extensions run in the Mac's or a Cloud machine's daemon, never on the phone.
