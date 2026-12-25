# Required checks (feat-cmux-next and main)

What has to pass before a pull request lands here, in one place. Written in the 2026-12-15 CI value/cost pass
(Leo, 2026-12-15: "i feel like we need to make more passes on ANYTHING ci related and improving what we have to get
only the necessary stuff and having speeeeeeeeeeeedy stuff!!!").

## The lists

- **`ci/required-checks.toml`** is the hand-written list land-judge reads from the base tip instead of asking GitHub
  (RFD 0265, GitHub Zero). Today: `CLA Assistant`, `CLA policy guard`, `backend migrations applied`,
  `web / Web status`. cmux-infra `tools/required_checks_drift.py` goes red when GitHub requires a check this list
  lacks, so the file can be stricter than GitHub, never looser.
- **GitHub** requires no status check on `feat-cmux-next` by itself: ruleset 26534979 ("feat-cmux-next: required
  checks": `clippy (changed cmux-tui packages)`, `React Doctor (changed React projects)`) is disabled, and the branch
  has no classic protection. Rulesets 25150521 and 28526612 block force-pushes and deletion and ask for one review.
- **land-judge** (`cmux-gh land`) holds a `feat-cmux-next` head on every check the head ran, required or not: a check
  still running refuses, and a red lands only when `scripts/ci/base_red_excuse.py` excuses it as a base red. So a
  check that starts on a pull request is a gate in practice. The way to take one out of the gate is to stop starting
  it (path or test-impact scoping, or the post-merge batch), not to call it optional.

## The minimal set

What a pull request into `feat-cmux-next` needs, and nothing past it:

| Check | Why it is in the set |
|---|---|
| `CLA Assistant`, `CLA policy guard` | Every committer signed the CLA. Security: never cut. |
| `private-names / check` | No private project's name reaches a pull request. Security: never cut. |
| `classic-api-guard` | The classic API stays frozen unless the body has a `Classic API change:` line. |
| `pr router` and the pipelines it routes (`pr pipeline / linux`, `ios`, `ios macos`) | The changed areas' own steps (`ci/steps.toml`). |
| `cmux-next fast gates` (static checks, compile typescript, compile changed cmux-tui crates, compile route) | next-autoland lands only on these. |
| `Changed test files run` | Each changed test file runs once on the head. |
| `Swift logic ratchet` | Swift logic and the mirror do not grow without a `Swift-growth:` line. |
| `web / react-apps-check` (shard 1 and the shards the pick names), `web / Web status` | The webviews checks and the touched tests; every shard runs in the post-merge batch. |
| `backend migrations applied` | A migration the change needs is applied. |

Everything else is advisory, post-merge, or scoped by its own paths. Security checks (secret scans, private names,
CLA, auth and token lints, dependency review) are never cut, only made faster.

## Changing the set

One pull request per change, with the before and after (runner minutes a pull request, push-to-verdict p50/p95,
checks a pull request). A change to `ci/required-checks.toml` is an infra change: land it. Taking a check off a pull
request's path goes with the data that it caught nothing another check did not (the pass's per-job table: failures,
unique catches, flakes, infra reds).
