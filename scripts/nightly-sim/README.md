# nightly-sim: nightly.yml without a nightly run

Leo, 2026-12-10: "can't you guys do simulations of nightlies based off the workflow code so it breaks less and you can
iterate without needing a true nightly run to deal with things?"

`sim.py` walks `.github/workflows/nightly.yml`'s job graph for a scenario and says which jobs run, skip or wait,
whether a publish happens, and why not. `lint.py` finds the structural mistakes that skip or fail a job with no error
in the file. Both run in seconds on Linux, with Python 3 and Node, and need no token or network.

`workflow_gate.py` applies the same checks to any workflow and exercises its event routes through the existing
simulator. It reports missing routes, undefined `needs` outputs, scripts absent from the checkout, and literal lock or
directory resources used by jobs that can overlap.

## Iterate locally

```bash
python3 scripts/nightly-sim/sim.py                       # every scenario; exit 1 when one breaks its expect
python3 scripts/nightly-sim/sim.py -v scripts/nightly-sim/scenarios/normal-publish.json   # + why each job skipped
python3 scripts/nightly-sim/sim.py --json SCENARIO       # the whole report: jobs, annotations, stubbed calls
python3 scripts/nightly-sim/sim.py --workflow /tmp/edited-nightly.yml --no-expect SCENARIO  # try an edit
python3 scripts/nightly-sim/lint.py                      # needs/outputs/steps/scripts; --runners FILE for labels
python3 scripts/nightly-sim/lint.py --runners-gh         # labels against the repository's online runners (admin)
python3 scripts/nightly-sim/lint.py --actionlint "$(command -v actionlint)"   # actionlint's findings beside ours
python3 scripts/nightly-sim/workflow_gate.py                       # named expensive workflow graphs
python3 scripts/nightly-sim/workflow_gate.py --workflow .github/workflows/ci.yml
python3 scripts/nightly-sim/test_expr.py                 # the expression rules
```

Change the workflow or a script, run the scenarios, read the `why:` lines. A new break gets a scenario before its fix.

## What is real and what is stubbed

Real: the workflow file (every `if:`, `needs`, job `outputs`, step `outputs` wiring, `continue-on-error`, `runs-on`,
the workflow and job `concurrency` groups with GitHub's one-pending rule, `cancel-in-progress` and `queue: max`), the
decide step (`scripts/ci/nightly-steps/decide.cjs`, through `decide_harness.cjs`, with its own exec of
`nightly-publication-marker.py` and the build-input classifiers), both "Leave the build slot" steps
(`resolve-leave-build-slot.sh`, which runs `nightly_next_same_sha.py` and `nightly_next_same_sha_run.py`), and the
check that every script a step starts is in the tree (a missing one fails its step with exit 127, or 2 for python).

Stubbed (`stubs/`): `gh` answers from the simulated state (branch refs over time, each run's jobs and steps as the
API would show them at that minute), `curl` refuses (a service reads as down), `codesign`, `security` and `xcrun`
(signer and notary) succeed, and the feed is a local appcast holding the published commit. Every stubbed call is in
the report's `calls`.

Modelled, not run: every other step succeeds with the outputs `scenarios/_baseline.json` gives it; the admission
step finds a commit already in the feed; the final gate refuses a build older than the feed; the recheck sees a
commit already published. A job a scenario sets (`"jobs": {"NAME": {"result", "outputs", "duration"}}`) takes those.

## Scenarios

| file | what |
| --- | --- |
| `normal-publish.json` | one push of a newer commit builds, signs and publishes |
| `duplicate-sha.json` | a loop retry of a commit the feed has builds nothing |
| `newest-wins.json` | three pushes, signer busy: the middle one's pending job is cancelled, first and newest publish |
| `two-signers.json` | two signer Macs: the older build's gate refuses it, the feed never goes backwards |
| `signer-missing.json` | no live runner with the signing label: the publish job queues, named in the report |
| `routing-capabilities.json` | the focused fixture covers workflow/job runs-on expressions, controller key-label fallback, served-label rejection and a too-small vCPU host |
| `claim-exit-127.json` | `signing-runner-claim.sh` absent: "Claim the whole Mac for signing" exits 127 |
| `silent-success.json` | a green run that wrote no feed and said nothing: flagged by the invariant |
| `racing-publish.json` | two publishes at once without the lease: flagged by the invariant |
| `today-2026-12-10-no-publish.json` | replay of nightly-next 04:03-04:50Z on 2026-12-10 |
| `retry-defers-to-stalled-owner.json` | a loop retry finds its commit's owner run building, which then fails: the retry ends red naming it, never green with nothing published |

A scenario may set `workflow` to a YAML path relative to the scenario file. Without it, `--workflow` or
`.github/workflows/nightly.yml` is used. It then names `runs` (event, sha, `at` minute, inputs, run_id, per-run
`steps`/`jobs`/`missing_files`), `state`
(`published_sha`), `refs` and `refs_timeline` (nightly-next and feat-cmux-next over time), `commits` (landing order),
`vars`, `runners.labels` (globs; absent: every label is live), `runners.hosts` (a list or name-keyed map of host
objects with `name`, `served_labels`, and `vcpu_fits` or `ncpu`), `controller_key_labels` (the labels used when a
rendered workflow/job `runs-on` value is empty), optional per-job `controller.key_labels` (or `runners.key_labels`,
`{"JOB": [labels]}`) for recorded-job label fallback, `missing_files`, `steps` (`{"JOB" or "*": {"STEP id or name":
{"outcome", "exit", "outputs", "env", "message"}}}`), and `expect` (per run `conclusion`, `published`, `jobs` states,
`why_contains`; `violations`). A job's `runs-on` takes precedence over the workflow-level `runs-on`. Both values use
`expr.py`; an empty or unrenderable value falls back to recorded/job labels, then controller key labels, and an
unrenderable one with neither to `cmux-linux` (the job's `why` names the fallback). When `runners.hosts` is present,
every requested label must be served by one host, and that host's `vcpu_fits` (or `ncpu`) must accept the job's
requested vCPU count: `cmux-linux-Nvcpu`, `cmux-owned-build-x64-Nvcpu`, `cmux-need-Nc`, the `cmux-s/m/l/xl/2xl`
aliases, or any `-Nvcpu` label. A host serving `cmux-linux` serves its `cmux-linux-Nvcpu` sizes. The legacy
`runners.labels` form remains glob matching, and omitting `runners` keeps every label live. A numeric `vcpu_fits` is
a host capacity, while a boolean is a direct fit result.
A host can specify `available_at` in simulated minutes (default 0). A job with a matching label and
capacity waits until that point; the replay jumps there without sleeping. This models a recorded runner
coming online. Set `slots` on a host to model a finite number of equal-sized runner slots;
a start reserves one until completion or cancellation. Without `slots`, readiness-only behavior is unchanged.
The simulator does not infer how many such slots fit a physical machine. Set `runners.ram_gib_by_job` to map
workflow job IDs to measured minimum slot RAM, and put `ram_gib` on compatible hosts. An idle slot
with unknown or insufficient RAM cannot admit a job with an explicit floor; unprofiled jobs retain
the existing routing behavior. The floor is scenario data, not a change to production job placement.
`test_routing.py` also fast-forwards a recorded docs fallback run using observed admission times, kept separately from the synthetic runner-registration scenarios.
That fixture validates timing readback, not whether the replay can predict a particular host's availability.

## Invariants

- `silent-success`: a run that concluded success and published nothing shows a reason on its page (a notice,
  warning or error from a step other than decide's "needs an app build").
- `racing-publish`: two publishes never overlap unless they share a concurrency group or both hold the publish lease.
- `duplicate-publish`: one commit is published once.
- `feed-backwards`: no publish puts an older commit over a newer one.

## Lint rules

`needs-missing`, `needs-not-direct` (GitHub's `needs` context holds direct needs only), `output-undefined`,
`step-undefined` (a step id that is not earlier in the job), `script-missing` (exit 127 at run time), `script-before-checkout` (a bare scripts/ path before a self-hosted runner's warm checkout: exit 127),
`label-not-live` (with live runner labels). The reusable workflows nightly.yml calls are linted too. actionlint itself
gates every workflow change in `workflow-file-lint.yml`; `--actionlint` shows its findings here as well.

## The step graph of one job (`stepgraph.py`)

Leo, 2026-12-11: "we should keep investigating these/be able to rapidly simulate and test correctness for these. in
fact, almost all of our ci should continue to pursue these".

`stepgraph.py` reads a job's steps, the scripts they run (one level deep, the dispatcher branch they name) and its
background work: a step that starts work (`background_build.py start`, `signed-app-checks.sh start`, `*-start`) and
the step that joins or stops it. For every change to step order or the critical path, it checks four things:

- `publish-before-staple`: no step that publishes (R2, the feed, a release) runs before the notarized DMG is stapled.
  With notarization in the background, that means after its join.
- `shared-resource`: no two pieces of work that run at once share a Cargo target dir, DerivedData, a lock file, a
  keychain or a host build root.
- `never-joined`: background work that no later step joins or stops.
- `resume-unsafe`: a strict join of work that a resume (`nom_runner.py --resume`) inside its window never started.
  A join that tolerates missing work (`[ -d state ] || exit 0`, `if ... join; then`, `|| stop`) is safe.

```bash
python3 scripts/nightly-sim/stepgraph.py show -v                       # steps, windows, resources
python3 scripts/nightly-sim/stepgraph.py check --baseline-rev HEAD^1   # only new violations fail
python3 scripts/nightly-sim/stepgraph.py check --overlay FILE --overlay-bin DIR   # the one-Mac runner's overlay
python3 scripts/nightly-sim/stepgraph.py compare --workflow NEW.yml --base-workflow OLD.yml --durations FILE
```

`--durations` takes recorded per-step times (`{"jobs": {JOB: {step: {p50, p90}}}, "runs": {JOB: [{"steps":
{step: s}}]}}`). Each recorded run is replayed through the new graph: a step moved to the background costs 2 s to
start, and its join waits for whatever the foreground did not cover. `compare` fails when p90 wall time or p90 time
to the first publish grows past max(10 %, 120 s). The recorded times are fleet data and live in private repos; the
one-Mac runner's tests run this with them.

## The RC Intel dry run chain (`rc_dry.py`)

Leo, 2026-12-11: "honestly these should probably be able to done in faster than real time too."

`rc-intel-dry-run.yml` lives on main and moves `rc-dry/intel-check` to a feat-cmux-next commit; cmux-tui artifacts
and then nightly.yml run on that ref as the publish-nothing RC. Live, a pass takes 15-40 min to its first signal.
`rc_dry.py` walks the chain from a tree in about 25 s:

```bash
curl -fsSL -o /tmp/rc.yml https://raw.githubusercontent.com/manaflow-ai/cmux/main/.github/workflows/rc-intel-dry-run.yml
python3 scripts/nightly-sim/rc_dry.py -v --workflow /tmp/rc.yml                  # this tree as the moved-to commit
python3 scripts/nightly-sim/rc_dry.py --workflow /tmp/rc.yml --baseline-rev HEAD^1  # only breaks new over HEAD^1
```

- routes: each job's `if:` and the workflow_run name/branch filter for every event of the chain. Each workflow_run
  event is what GitHub sends: `workflow_run.name` and `display_title` are the source run's rendered `run-name`
  (its `name:` only when it has none), `workflow_run.path` is `.github/workflows/<file>`. So a job `if:` comparing
  `workflow_run.name` to a workflow's `name:` fails here as it did live (run 49114865697); compare the path;
- triggers: the `on.workflow_run.workflows` names are the dispatched files' `name:` (that filter, alone, matches
  the workflow's `name:`); `gh workflow run` targets take a dispatch and the `-f` inputs passed;
- tokens: `git push` of the branch needs a token with contents and workflows write (github.token never has
  workflows: run 48715017552), `gh workflow run` needs actions write;
- the move step and both dispatch steps run under bash with `git`, `gh` and `sleep` stubbed from recorded answers
  (`MOVE_SCENARIOS`: the workflows-scope refusal, the refs 5xx, a push that errors after moving, an API rate limit
  that must not read as a refusal, a decide.cjs that predates rc-dry/), on a virtual clock held to the job's timeout;
- the dispatched cmux-tui artifacts and nightly.yml runs go through `sim.py` with the ref and inputs the stubs saw:
  decide reads the ref as the RC dry run, `build-nightly-app` builds, nothing publishes, the verdict job starts.

A new live failure of the chain gets a scenario in `MOVE_SCENARIOS` before its fix.

## Limits

The simulator does not run builds, signing or the publish steps' scripts; a scenario names their result. It runs the real
scripts of the steps in `sim.py` `DRIVEN_SCRIPTS` (the slot leave, and one-job.sh `paths`, which reads decide's
variants); cmux-infra's guards run `tests/test_nightly_sim_scenarios.py` with a candidate scripts/ci laid over this
tree, so a step-script change meets nightly.yml before it reaches ci-stable. A step's
outputs that come from a script it does not run are the baseline's. Job timing is the scenario's `durations`.
