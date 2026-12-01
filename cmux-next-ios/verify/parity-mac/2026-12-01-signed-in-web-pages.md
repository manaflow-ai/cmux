# cmux's own site opens signed in (billing, checkout, pricing, team pages, docs)

- Section: Account
- Mac sends: before a page of the sign-in web origin opens in a cmux browser tab, `cmux cloud web-session` asks cmux's platform (`POST /v1/web-session`, the app's access and refresh tokens, the page) for the web's session cookies of a new session of the same person, which go into the tab's profile; any failure opens the page as it is
- Phone: opens these pages in Safari, which keeps its own cookies; the app cannot write them
- State: missing
- Notes: first-time user walkthrough 2026-12-01 (the web asked a person signed in to the app to sign in again). Recorded reason the phone has no path (2026-12-01): the Mac's handoff works because the app owns its browser tabs' cookie store and writes the session into it. The phone opens these pages in Safari, whose cookies no app can write, and a link cannot set a session there either: the session cookie is host-only, so only the web's own host can set it, and the web has no route that takes a one-time code. Matching the Mac takes an in-app web view with its own cookie store (the same platform call, then the same cookie write), or a one-time-code route on the web itself; a phone path that hands a session to a browser is new trust policy, so it goes to Leo as one decision first.
