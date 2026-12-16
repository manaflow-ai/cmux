# cmux/: manaflow-ai/cmux's CI scripts and workflow guard tests

Leo, 2026-12-07: "i merged all those things. those 99% feel like infra/ci. so idk why it's still going in the
monorepo."

CI code leaves the product repository. This folder holds cmux's `scripts/ci/**` and the tests that guard its CI (the
`tests/test_*` files that read only `.github/` and `scripts/ci/`, listed with the `scripts/ci` tests in `guards.txt`).
`imported-from.txt` names the cmux commit they were copied from.
`guards.txt` is the owner runner's actual execution manifest. `tests/fixtures/ci_infra_guards.txt` is the published
inventory; update both when adding a published guard. `test_unwired_guards_run.py` checks for omitted owner
execution lanes, including tests listed in the published inventory.
When retiring a guard, remove its entry from `guards.txt` and from `infra-only.txt` if listed there.
`run_guards.py` reports a missing registered guard as a new failure.

- GitHub reads workflow YAML only from the repository it runs in, so `.github/workflows/*.yml` stays in cmux. cmux's
  jobs overlay this folder at run time from the `ci-stable` ref (`infra_overlay.py`; RFD 0284): no copy, manifest or pin
  lives in cmux.
- `run_guards.py --cmux PATH` copies `scripts/ci` and `tests` from here over a cmux checkout (every test's ROOT is
  `parents[1]`, so it reads that tree's workflows) and runs each file in `guards.txt`. A file red on the base too is
  base red: named, not the change's. `.github/workflows/cmux-guards.yml` runs it against cmux `feat-cmux-next` on every
  pull request that touches `cmux/` and every push to main.
- Product tests (app, webviews, Rust crates) stay in cmux.
- Edit CI scripts and guards here, land on green; `publish_stable.py` and `advance_stable.py` carry them to cmux's jobs through `ci-stable`.

## Live ref (ci-stable): no pin bump on the path

Leo, 2026-12-09, on fixes that reach NIGHTLY only once the pin bump lands: "man ok i want us to not need ot rely on
this tho". Design: cmuxterm-hq `docs/design/cmux-ci-live-infra-ref.md`.

- `ci-stable` is a branch here that `.github/workflows/cmux-guards.yml` job `advance-ci-stable` moves to a main commit
  after its guards pass against cmux `feat-cmux-next` (push, hourly schedule), forward only (`ci_stable.py`).
- In cmux, a step after each checkout ("Run cmux-infra's CI scripts at ci-stable") fetches `cmux/scripts/ci` from here
  at `ci-stable` with the read-only `CI_INFRA_READ_TOKEN` (contents: read on this repository alone, pushed by the key
  home like `CI_POOL_TOKEN_*`) and lays it over the job's `scripts/ci`. The resolved sha goes to the job summary and
  `CI_INFRA_SHA`. A pull request in cmux never picks the ref: it is `ci-stable` or the freeze below.
- Recovery: `cmux-ci-stable-reconcile.yml` checks every five minutes and after a failed main guard run. It selects
  the newest verified main commits ahead of the live ref (bounded recent run and job reads), including a completed
  guard suite whose publisher failed. A separate successful-run search protects the last green candidate from newer
  reds. Every candidate still goes through the public scan and forward-only writer. The exact six-shard receipt
  inventory is required; update the recovery detector if guard fan-out changes. No newer proof means hold and report,
  never promote a red or unverified revision. The normal direct promotion remains the primary path.
- Freeze: set cmux repository variable `CI_INFRA_PIN` to a full sha of this repository; every job runs that commit
  until it is cleared.
- After a skipped optional mirror checkout, the live-ref step finds no `scripts/ci` directory and lets the fallback
  checkout run; that checkout has its own overlay step. Once scripts exist, the step stops the job if its token or fetch
  is unavailable, the pin is malformed, or no checkout accepts the trusted scripts. It fetches fresh for each overlay
  step and never trusts a shared host cache. The pin bump still refreshes the copy used by workflows without live ref.

## Staged test copies: a cmux pull request runs its own guarded test edit

Since cmux#80017 cmux jobs lay ci-stable's `cmux/tests` over a pull request's tests, so a legitimate edit of a guarded
test ran the old copy (cmux#79289 needed #4979 and a ci-stable advance). Leo, 2026-12-01: "you guys need to be more
proactive and creative and just taking action".

- `cmux/staged/tests/X` is the infra-reviewed copy of a cmux pull request's `tests/X`. Wherever a run's tree holds those
  exact bytes (sha256), the run keeps its own `tests/X`: cmux's `ci-infra-overlay.yml` leaves it out of the tests
  artifact, a rerun's re-resolve does the same, and `run_guards.py` keeps cmux's copy once the pull request lands, so
  ci-stable never holds on it. The copy reaches cmux only through ci-stable and `publish_stable.py`, so a cmux pull
  request cannot bless its own test.
- Stage, from a cmux-infra checkout: `python3 cmux/scripts/ci/staged_tests.py stage --pr N --open` (writes the PR's
  changed guarded tests to `cmux/staged/tests` and opens the cmux-infra PR). Land it; the cmux PR's next run (or a full
  rerun) runs its own version. It stages the file as GitHub's merge onto the base branch has it and records that base
  beside it (`X.base`), so a later base edit to the same test merges on at the land gate with no restage; a PR whose
  own edit moved restages (the gate prints the line).
- After the cmux PR lands: `staged_tests.py promote --cmux PATH` moves each staged copy cmux now holds over `cmux/tests`.
- Detector: `test_staged_tests.py`; cmux's twin is `tests/test_ci_changed_tests_lay_copied_tests.py`.
