# Lifecycle flow: cmux account sign in, sign out, team join, plan and limits (NIGHTLY)

Part 2 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

The session state machine is Rust: `cmux-tui/crates/cmux-auth-coordinator` (a pure reducer, its transition table
committed as `schemas/auth-coordinator/table.json`). Swift `AuthCoordinator` (`Packages/Shared/CmuxAuthRuntime`)
runs its effects. Sign-in window choice, invites and seat facts are in `cmux-tui/crates/cmux-cloud-config/src/auth.rs`.

## The path

| # | Step | What it should look like | Code |
|---|------|--------------------------|------|
| 1 | Signed out, first launch | No sign-in wall: local features work. Settings > Accounts and the profile menu offer Sign In | `AccountsPageState+Cmux.swift`, `ProfileMenuBuilder.swift` |
| 2 | Sign In clicked | In-app browser tab when the app can open one, else the popup (Safari only), else the default browser | `CloudSignInWindow.swift`, cloud-config `auth::POPUP_BROWSERS` |
| 3 | Hosted sign-in | Email code, password, Google or GitHub on cmux.com; the callback returns to this build's scheme | `CloudConfiguration+SignInBackend.swift`, coordinator `sign_in.rs` |
| 4 | Signed in | Within 2 s of the callback: account row shows name, email, avatar; team list loads; the selected team is the saved one, else the first | coordinator `teams.rs`, `ActiveTeam.swift` |
| 5 | Relaunch | Signed in on the first frame from the cached user; the session check runs behind it (8 s budget) | coordinator `restore.rs` |
| 6 | Invite a teammate | Invite to Team shows the seat cost line, sends, and says sent, already a member, not allowed or unreachable | `CloudTeamSeatFacts.swift`, `CloudTeamInviteAnswer.swift` |
| 7 | Join a team | Invitee opens `cmux.com/join/<token>`, accepts; on returning to the app the new team is listed and selectable | `web/app/[locale]/join/[token]`, `ActiveTeam.refresh()` |
| 8 | Switch active team | Settings, palette Switch Active Team and CLI all switch the same `ActiveTeam`; Cloud, CodeRouter and phone access follow | `ActiveTeam.select(_:)` |
| 9 | Plan and limits | A paywall (Cloud create, Cloud refusal, palette Upgrade, model router See plans) opens one Checkout bound to the account; on return the welcome step shows and limits lift | `PaidPlanUpgrade.swift`, `PaidPlanOnboarding.swift` |
| 10 | Sign out | Local first: identity and team scope clear at once, then server teardown; no stale team or account rows remain | coordinator `sign_out` (tests/sign_out.rs) |
| 11 | Sign back in | Same or another account; no state from the previous account (team, cached user, pending code) leaks | coordinator `session.rs` |

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty profile, NIGHTLY build, signed out.
- Existing profile: the same, starting signed in with two teams and a paid plan on one.

Record each step that is slow, wrong, unclear or off-style here, with a screenshot.

The walk runs on a fleet Mac as the CI step `lifecycle-accounts-walk` (`ci/steps.d/lifecycle-accounts-walk.toml`):
`cmux-ci run --step lifecycle-accounts-walk --ref SHA` (on a lane VM, at an open PR's head). Its screenshots, the
fresh-profile video and the step timings are in the run's `.build/accounts-walk/report.tgz`.

| Step | Fresh | Existing | Bug | PR |
|------|-------|----------|-----|----|
| 1-5, 10-11 sign in, relaunch, sign out, back in | Two probes. Typed sign-in from signed out (steps 2-4 with the test account's email and password): `accounts-cmux-signin-probe.py`, flow `cmux-sign-in` of `accounts-nightly-probe.yml`, which holds the account secrets and runs on its cron once on main. Seeded fleet walk: `accounts-signin-seeded-walk.sh` (cmux-ci `--sign-in agent`, display worker, video) covers 4 signed in, 5 relaunch, 10 sign out, relaunch signed out and the hosted page opening in-app at a cmux origin, typing nothing | Same | none yet | #70809, #71702 |
| 6 invite | Code read: seat cost line, then sent, member, not allowed or unreachable from the Rust `InviteAnswer` | Same | none | n/a |
| 7 join, return to app | Code read: the team list re-read only on Settings appear, Refresh or reauth, so a team joined in the browser stayed missing | Same | Fixed: re-read on app activation (30 s throttle), 2 tests | #70801 |
| 8 switch team | Code read: Settings, palette and CLI all call `ActiveTeam.select` | Same | none | n/a |
| 9 launch | Launches signed out on a private state root (run 46567950481) | Blocked: needs the stack secrets, held only by `accounts-nightly-probe.yml`, which is not on main | The launcher died on one 10 s identify timeout | #70799 |
| 9 palette Upgrade, Cloud create | Not reached: the CI Mac had no `cmux` on PATH for Computer Use, then checks-mac checkout timed out | Blocked | No CU host CLI: probes now fall back to the app's bundled CLI | #70799 |
| 9 mid-chat usage limit | `turn.failure.usageLimitUntil` carries the reset time; the offered action is switch model, not upgrade; `usage_limit_move` passes | Same | none | n/a |
| 9 return, welcome, limits lift | Not walked (no test-mode Checkout reachable). Code read: welcome once per account and plan within 24 h; the plan is re-read after 3, 5, 10, 20, 30 and 60 s | Blocked | none found | n/a |

No price or amount was changed, and no payment was made.

## Journey test

`cmux-tui/crates/cmux-auth-coordinator/tests/journey.rs` walks steps 3 to 11 through the reducer in one session:
sign in, teams, relaunch restore, a team joined elsewhere showing up on foreground, switch, sign out, and a second
account signing in with nothing left from the first. A GUI matrix run on cmux-ci covers the real windows.
