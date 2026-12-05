# A new Cloud chat picks its team and environment in the composer's folder menu (the team's environments)

- Section: Creation
- Mac sends: `cloud.startChat {team?, environment?}` from the folder menu's Environment and Team sections while Cloud is picked; the page reads `cloud.environment.list {team?}` (the app mints the access token for that team). The Cloud options chip beside Where is its icon only
- Phone: none yet; New Task starts in the account's Default environment of its active team
- State: missing
- Notes: cmux#74463. Phone follow-up: New Task's folder row lists the team's environments and, with more than one team, the teams, read with the phone's own sign-in (`GET /v1/cloud-environments` with a token for that team).
