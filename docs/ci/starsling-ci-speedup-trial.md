# StarSling ci-speedup skill on cmux-next: what we ran and what we should do

Leo relayed this ask from Lawrence (Slack #cmux-agent): "let’s try out there skill and see what we should do to improve cmux-next ci".
The skill is `skills/ci-speedup` in github.com/starslingdev/skills.
We ran it on 2026-11-28/29 against `feat-cmux-next` at fc620fcc, with 334 workflow files.

Each claim is marked **measured** (we ran it) or **assumed** (not yet checked).

## 1. Running the skill

- **Static scan (`scan.py`).**
  - As shipped, it did not finish in 15 min (**measured**).
  - Profiling showed its OPT102 detector re-parses the whole workflow file once per job. That came to 8,681 `yaml.safe_load` calls, and YAML parsing took 158 s of the first 190 s.
  - We memoized `safe_load` on its input text and parsed with libyaml. The scan then finished in 268 s with 187 findings.
  - This is an upstream bug. A note to the maintainers is drafted for Leo and has not been posted.
- **Run-history pass (`collect_runs.py`).**
  - It hard-codes the repo's default branch (`main`). We patched it to accept `feat-cmux-next`.
  - Its own estimate was 6,348–21,722 REST calls. The shared read pool had 6,803 left (**measured**).
  - We declined that estimate, because spending it would starve every lane VM.
  - The skill can't do this pass at our scale. Section 3 measures the same thing with about 10 GraphQL pages instead.

## 2. Static findings and our verdict

| Pattern | Hits | Verdict |
|---|---|---|
| OPT32 missing `paths:` filter | 52 | **Already covered.** cmux-next routes jobs through the `changes`/`pr router` planner, and skipped jobs cost seconds (measured: skipped runs finish in 1–10 s). |
| OPT21 unneeded `needs:` | 40 | Mostly gates on the planner job by design. **Reject** as a blanket change. Look at single cases only if they show up on the critical path (section 3). |
| OPT14 / OPT12 repeated checkout or setup | 22 | Fleet runners keep warm checkouts and toolchains (assumed). Low value. |
| OPT36 cron too frequent | 12 | Worth a pass. Every cron run is fleet load that competes with PR jobs. **Adopt:** review each one. |
| OPT6 cache-key entropy | 11 | **Adopt** case by case. |
| OPT33 no draft gating | 9 | **Reject.** Agents open drafts first by rule and need CI on them. |
| OPT45 missing `concurrency:` | 8 | Several are intentional (the batch queue has its own group; release and nightly must not cancel). **Adopt** only for PR-triggered checks. |
| OPT2 uncached Playwright install | 7 | Fleet runners may already seed browsers (assumed). **Check** on a hosted-runner fallback leg. |
| OPT9 `tsc` without incremental | 5 | Small. **Adopt** in `ci-guards.yml` and `ci-web.yml` if timing shows them on the path. |
| OPT28 `fetch-depth: 0` | 2 | **Reject** for `cmux-next-batch.yml`. The batch builds stacks and already uses `filter: blob:none`, so a full history is cheap and needed. |
| OPT19 test sleeps | ~27,000 s total | Mostly `cmux-tui/crates/acpmux/tests/fake_agent.py`. Static sleep totals overcount (assumed). Worth a look in the acpmux test lane. |

The static catalog mostly flags hygiene that cmux-next already handles with its planner and the fleet.
It does not see where time actually goes.

## 3. Where cmux-next merge time goes (measured)

These numbers cover the last commit of 60 recently merged `feat-cmux-next` PRs, read from GitHub check runs.

- **First check start to the last check before merge:** p50 **10.6 min**, p90 **80.9 min**.
- **Last check done to merge:** p50 **16.6 min**, p90 **78.2 min**.
  - This is time after CI is green, spent in landing: the batch queue and the lander bot (`cmux-agents-lander[bot]` merged the PRs we sampled).
- **GitHub-hosted check runs on the last commit average about 7 runner-min per PR.**
  - The checks that finish last are small: "merge closes issues" and "hot verify / plan the look".
- **One example, #65225:** its checks ran from 17:42 to 17:54 (risk tier was the longest at about 12 min), and it merged at 18:38. That is 12 min of CI and 44 min of waiting to land.

## 4. What we should do, ranked by measured impact

1. **Cut post-green landing wait (p50 16.6 min, p90 78 min).**
   - This is as large as all of CI. It belongs to the batch queue and lander, not to workflow hygiene.
   - Next step: log enqueue → batch start → merge times per PR in the batch sticky report, then fix the biggest gap. The candidates are batch cadence, the size of the batch window, and re-running the batch after a failed stack member.
2. **Attack the p90 CI tail (81 min), not the median (11 min).**
   - The tail is a few heavy legs on fleet Macs, so the next step is per-leg timing from ci-dash `jobs.json`.
   - The skill can't help here: its run-history pass is too expensive at our scale.
3. **Take the cheap static wins one by one:** cron frequency (OPT36), cache keys (OPT6), PR-only `concurrency:` (OPT45) and `tsc --incremental` (OPT9). Each is a small PR with a before/after time.
4. **Keep the skill as an occasional linter, not a service.** Run it with our patched loader (libyaml plus memo) and without `collect_runs.py`. This matches the earlier HQ read: "steal the judge and lints, not the service".
