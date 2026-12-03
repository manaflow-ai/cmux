# cmux's own site opens signed in (billing, checkout, pricing, team pages, docs)

- Section: Account
- Mac sends: before a page of the sign-in web origin opens in a cmux browser tab, `cmux cloud web-session` mints the browser its own session (`POST /api/auth/session-handoff`) and trades it at `POST /handler/app-session-handoff` for the web's cookies, which go into the tab's profile; any failure opens the page as it is
- Phone: opens these pages in Safari, which keeps its own cookies; the app cannot write them
- State: missing
- Notes: first-time user walkthrough 2026-12-01 (the web asked a person signed in to the app to sign in again). The phone needs an in-app web view with its own cookie store, or the web's handoff page in an ASWebAuthenticationSession, to match; a phone path that hands a session to a browser is new trust policy, so it goes to Leo as one decision first.
