# nightly.yml: RC no-cancel concurrency, publication evidence, and zero-network early gates

On 2026-12-11, `rc/v2.0.0` push run `48751133849` failed to start its build because `nightly-handoff-gate`
(job `149866893272`) had `timeout-minutes: 2` while running `actions/checkout` (26s+) and `*ci-infra-scripts`
(`timeout-minutes: 3`, network `git ls-remote` / `git fetch` / `codeload`). GitHub records a timed-out job
as `conclusion=cancelled`, causing every downstream job to skip.

Changes:
1. **Zero-network early gates**:
   - `nightly-handoff-gate` drops `actions/checkout`, `*github-token-for-git`, and `*ci-infra-scripts`, raises
     `timeout-minutes` to `10`, and runs the self-contained pure-Python handoff check inline (zero network,
     zero git/mirror dependency). Real handoff violations fail loudly with exit 1.
   - `runner-preflight` (timeout raised from 6 to 10 min), `decide`, and `pick-nightly-build-runner` use
     `&ci-infra-scripts-local` (zero network): checks pre-installed host paths, the warm runner tool-cache,
     and the local host git mirror, falling back non-blockingly to in-tree `scripts/ci` if none is present.
   - The full network-capable `&ci-infra-scripts` anchor moves to `promote-nightly-next` so later build,
     sign, and publish jobs keep it unchanged.
2. **RC no-cancel concurrency**:
   - Top-level `concurrency.group` keys `rc/**`, `rc-dry/**`, and `rc_dry=intel` runs by `format('rc-run-{0}', github.run_id)`
     (right after the `nightly-next` clause) so a newer RC push never displaces or cancels a pending RC run.
3. **Publication evidence for `rc/**`**:
   - Keep the existing `decide.cjs` exact-source publication-marker check and later publish recheck. An
     active same-SHA workflow can fail; a green workflow can have skipped publication. Neither alone
     may suppress an otherwise eligible RC build. This removes the redundant status-only API lookup
     introduced by #80391 while retaining its independent run concurrency and sweeper protections.
4. **Superseded-run sweepers**:
   - `ci-pr-superseded-cancel.yml` skips `rc/**` and `rc-dry/**` head refs at the job `if:` gate.
   - `scripts/ci/shed_superseded_runs.py` (owned by `manaflow-ai/cmux-infra`) adds `rc/.*|rc-dry/.*` to
     `PROTECTED_BRANCH`.
