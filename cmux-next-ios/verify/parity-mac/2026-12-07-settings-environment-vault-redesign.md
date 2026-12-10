# Settings › Cloud › Environment: Variables and Secrets explained side by side, an always-open add row under each list, .env paste and Import .env read into rows to check before one Save, Edit replaces a value, Delete asks first; Machines with access removed

- Section: Settings
- Mac sends: daemon `vault-env` `set`, `policy`, `rm`, `list` (unchanged; `grants` is still read by the Mac but no longer drawn)
- Phone: none yet
- State: missing
- Notes: cmux#76199. The phone has no vault page yet. A phone version is the same account's own vault writes with the phone's own Cloud token, no Mac and no new trust; values stay write-only as on the Mac, and the shared `.env` parser (`webviews/src/pages/shared/dotenv.ts`) is plain text logic a SwiftUI list can mirror.
