# Take over a browser tab from an agent, and hand it back

- Section: Browser
- Mac sends: browser host provider link `lease.user {op: take_over | hand_back, targetId}` (the page's Take Over and Hand Back)
- Phone: none
- State: not from a phone
- Notes: Mac-only chrome: the agent's browser tabs are the Mac app's own CEF and WebKit pages, which the phone does not show or drive; the phone has no agent browser lease to take over.
