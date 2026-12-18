# Import settings and setup from another cmux install on this Mac (Settings › Import row, first-launch offer)

- Section: Settings
- Mac sends: the bundled `cmux import [--from KEY [--apply [--replace --yes]]] --json`, `cmux import offer [--answered] --json`
- Phone: none
- State: not from a phone
- Notes: it reads other cmux builds' state roots on the same Mac (DEV, NIGHTLY, RC, the release) and writes this build's; a phone has no other Mac installs to read and no Mac state roots of its own
