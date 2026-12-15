# Flow contract tests

One file per user flow; each plays every kind of answer a server or CLI can give
(`harness::every_case`: ok, unauthenticated, timeout, malformed, offline, slow then ok) through the
flow's real state machine on a virtual clock, and asserts what the person sees. No sleep, no
network, no app: the whole set runs in milliseconds, on every pull request, in the fast tier
(`scripts/cmux-next/fast-tier.json`, entry "acpmux flow contracts": `check_budget.py` runs them all
and fails at 1 s or more).

| Flow | Machine (`src/`) | Called from acpmux | Test |
| --- | --- | --- | --- |
| Model picker load | `probe_retry` | `hub/probe_retry.rs` | `picker_load.rs` |
| Sign-in (Log In, Add account, the card) | `offer_wait`, `account` | `agent_login.rs`, `account_lifecycle.rs` | `login.rs` |
| Connect a provider (device code) | `device_poll` | `subscriptions/oauth.rs` | `connect.rs` |
| Account switch | `account` | `account_lifecycle.rs` | `account_switch.rs` |

## Add a canned answer

`FakeTransport::new([Canned::Timeout, Canned::Ok(x)])` answers the first request with a timeout,
the second with `x`, and repeats the last one after that. `Canned::slow(d, answer)` answers after
`d` of virtual time. In the flow's driver, map the new `Canned` to the machine's event, and assert
the shown state.

## Advance the clock

`VirtualClock::advance(d)` for each wait the machine asks for (a retry delay, a poll interval, a
timeout); `advance_to(t)` to look at the state at time `t`. Machines take elapsed time as an
argument and never read a clock.

## Add a flow

1. Move the flow's decision out of the IO in acpmux into a pure machine here: (state, event) ->
   (state, what to do). acpmux calls it; behavior must not change (its own tests still pass).
2. Write `tests/<flow>.rs`: a driver that loops machine -> clock -> transport -> machine, a
   `Shown` reading of what the person sees, one test per canned answer, and one loop over
   `every_case` asserting the flow always ends within its bound.
3. Mutate the machine (flip a branch, drop a transition) and check a test fails.
