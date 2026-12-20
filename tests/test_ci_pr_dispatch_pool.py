"""A pull request's workflow dispatch never rests on github.token alone.

github.token is the repository's GitHub Actions installation: one API hour that every workflow's every job shares.
On 2026-11-29 it read "API rate limit exceeded for installation" 40 s after a reset (run 46206389886, cmux#65985),
and the `request cmux ios verify` dispatch, the only identity it had, went red for an hour on a PR with nothing
wrong. The CI pool Apps (quota-goblin-N, secrets.CI_POOL_TOKEN_*) and cmux-bot each have their own hour.

Detector: every step of a job that can run on a pull request and calls `gh workflow run` (or POSTs /dispatches)
must hold a second identity: a CI pool token or a spare (GH_TOKEN_SPARE(S), TOKENS, POOL_*, CMUX_BOT), not only
github.token. A job that runs only on a dispatch, a push or a schedule (its `if`, or a job it needs, says so) is
not a pull request's check. Then the steps written this way are run against a fake `gh`: a spent identity hands
off at once, and every identity spent waits once for the soonest reset (media) or ends with a notice
(motion-golden, which only warns).
"""
from __future__ import annotations

import functools
import os
import re
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
PR_EVENTS = {"pull_request", "pull_request_target", "merge_group"}
DISPATCH = re.compile(r"gh workflow run|/dispatches\b")
LONE_JOB_TOKEN = re.compile(r"^\$\{\{\s*(github\.token|secrets\.GITHUB_TOKEN)\s*\}\}$")
SECOND_IDENTITY = re.compile(r"CI_POOL_TOKEN_|CI_POOL_GH_TOKEN|steps\.[\w-]+\.outputs\.token")
SPARE_KEYS = {"GH_TOKEN_SPARE", "GH_TOKEN_SPARES", "TOKENS"}
# The leading conjunct of a job's `if` that pins it to an event that is not a pull request's.
NOT_PR_ONLY = re.compile(r"^\$\{\{\s*\(*\s*(?:always\(\)\s*&&\s*)?github\.event_name\s*==\s*'(\w+)'")
NOT_PR_ANYWHERE = re.compile(r"github\.event_name\s*!=\s*'pull_request'\s*&&")

# Steps that dispatch on github.token alone, with why that cannot red a pull request. Keep this empty.
ALLOWED: dict[str, str] = {}


def triggers(doc: dict) -> set[str]:
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on}
    return set(on or [])


def not_on_a_pr(job: dict) -> bool:
    cond = str(job.get("if") or "")
    if NOT_PR_ANYWHERE.search(cond.replace("always() && ", "")):
        return True
    m = NOT_PR_ONLY.match(cond if cond.startswith("${{") else "${{ " + cond)
    return bool(m and m.group(1) not in PR_EVENTS)


def pr_jobs(doc: dict) -> set[str]:
    jobs = doc.get("jobs") or {}
    memo: dict[str, bool] = {}

    def reachable(jid: str) -> bool:
        if jid not in memo:
            memo[jid] = False  # a cycle is not a job graph GitHub runs
            job = jobs.get(jid) or {}
            needs = job.get("needs") or []
            needs = [needs] if isinstance(needs, str) else needs
            memo[jid] = not not_on_a_pr(job) and all(reachable(n) for n in needs if n in jobs)
        return memo[jid]

    return {jid for jid in jobs if reachable(jid)}


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _lone_token_dispatches_in(root: Path) -> list[str]:
    found = []
    for wf in sorted(root.glob("*.y*ml")):
        raw = wf.read_text(encoding="utf-8")
        if "\\" not in raw and "gh workflow run" not in raw and "/dispatches" not in raw:
            continue
        doc = yaml.load(raw, Loader=_YAML_LOADER)
        if not isinstance(doc, dict) or not (triggers(doc) & PR_EVENTS):
            continue
        for jid in sorted(pr_jobs(doc)):
            job = doc["jobs"][jid]
            for step in job.get("steps") or []:
                run = step.get("run") or ""
                if not DISPATCH.search(run):
                    continue
                env = {**(doc.get("env") or {}), **(job.get("env") or {}), **(step.get("env") or {})}
                values = " ".join(str(v) for v in env.values())
                if SPARE_KEYS & set(env) or SECOND_IDENTITY.search(values):
                    continue
                token = str(env.get("GH_TOKEN") or env.get("GITHUB_TOKEN") or "${{ github.token }}").strip()
                if LONE_JOB_TOKEN.match(token):
                    found.append(f"{wf.name}#{jid}: {step.get('name')}")
    return found


@functools.lru_cache(maxsize=1)
def _cached_default_dispatches() -> tuple[str, ...]:
    return tuple(_lone_token_dispatches_in(WORKFLOWS))


def lone_token_dispatches(root: Path = WORKFLOWS) -> list[str]:
    if root == WORKFLOWS:
        return list(_cached_default_dispatches())
    return _lone_token_dispatches_in(root)


class NoLoneJobTokenDispatch(unittest.TestCase):
    def test_no_pull_request_dispatch_rests_on_github_token_alone(self) -> None:
        found = [f for f in lone_token_dispatches() if f not in ALLOWED]
        self.assertFalse(found, "give these dispatches the CI pool and cmux-bot before github.token "
                         "(see cmux-next-ios-verify-auto.yml's request job): " + "; ".join(found))

    def test_the_allowlist_has_no_stale_entries(self) -> None:
        self.assertFalse(sorted(set(ALLOWED) - set(lone_token_dispatches())))

    def test_the_detector_finds_the_run_46206389886_shape(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "x.yml").write_text(yaml.safe_dump({
                "on": {"pull_request": {}},
                "jobs": {"request": {"if": "${{ github.event_name == 'pull_request' }}", "steps": [{
                    "name": "Dispatch", "env": {"GH_TOKEN": "${{ github.token }}"},
                    "run": "gh workflow run x.yml --ref feat-cmux-next"}]},
                    "dispatched": {"if": "${{ github.event_name == 'workflow_dispatch' }}", "steps": [{
                        "name": "Dispatch", "env": {"GH_TOKEN": "${{ github.token }}"},
                        "run": "gh workflow run y.yml"}]},
                    "after": {"needs": "dispatched", "steps": [{
                        "name": "Dispatch", "env": {"GH_TOKEN": "${{ github.token }}"},
                        "run": "gh workflow run z.yml"}]},
                    "pooled": {"steps": [{
                        "name": "Dispatch", "env": {"GH_TOKEN": "${{ github.token }}",
                                                    "POOL_1": "${{ secrets.CI_POOL_TOKEN_1 }}"},
                        "run": "gh workflow run w.yml"}]}}}))
            self.assertEqual(lone_token_dispatches(Path(tmp)), ["x.yml#request: Dispatch"])


# A dispatch reads the outcome for $GH_TOKEN from $FAKE_DIR/<token> (consumed in order: ok, ratelimit, other;
# none left answers ratelimit). `api rate_limit` prints $FAKE_DIR/reset-<token>.
FAKE_GH = """#!/usr/bin/env bash
if [ "$1" = "workflow" ] || [ "$1 $2 $3" = "api -X POST" ]; then
  echo "$GH_TOKEN" >> "$FAKE_DIR/tries"
  f="$FAKE_DIR/$GH_TOKEN"; touch "$f"
  outcome="$(head -n 1 "$f")"; tail -n +2 "$f" > "$f.next"; mv "$f.next" "$f"
  case "${outcome:-ratelimit}" in
    ok) exit 0 ;;
    ratelimit) echo "HTTP 403: API rate limit exceeded for installation." >&2; exit 1 ;;
    expired) echo "gh: Bad credentials (HTTP 401)" >&2; exit 1 ;;
    ambiguous) echo "gh: context deadline exceeded" >&2; exit 1 ;;
    *) echo "HTTP 403: Resource not accessible by integration" >&2; exit 1 ;;
  esac
fi
if [ "$1" = "api" ]; then cat "$FAKE_DIR/reset-$GH_TOKEN" 2>/dev/null; exit 0; fi
exit 2
"""
FAKE_SLEEP = '#!/usr/bin/env bash\necho "$1" >> "$FAKE_DIR/slept"\n'
IDENTITIES = {"POOL_1": "p1", "POOL_2": "p2", "CMUX_BOT": "bot", "JOB_TOKEN": "job"}


@functools.lru_cache(maxsize=16)
def _load_wf(workflow: str) -> dict:
    return yaml.load((WORKFLOWS / workflow).read_text(encoding="utf-8"), Loader=_YAML_LOADER)


def step(workflow: str, job: str, name: str) -> dict:
    doc = _load_wf(workflow)
    return next(s for s in doc["jobs"][job]["steps"] if s.get("name") == name)


def run(step_: dict, outcomes: dict, resets: dict | None = None):
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "bin").mkdir()
        for name, body in (("gh", FAKE_GH), ("sleep", FAKE_SLEEP)):
            p = tmp / "bin" / name
            p.write_text(body)
            p.chmod(p.stat().st_mode | stat.S_IXUSR)
        for token, lines in outcomes.items():
            (tmp / token).write_text("".join(f"{x}\n" for x in lines))
        for token, reset_in in (resets or {}).items():
            (tmp / f"reset-{token}").write_text(str(int(time.time()) + reset_in))
        summary = tmp / "summary.md"
        summary.write_text("")
        env = dict(os.environ, PATH=f"{tmp / 'bin'}:{os.environ['PATH']}", FAKE_DIR=str(tmp), GITHUB_RUN_ID="8",
                   GITHUB_STEP_SUMMARY=str(summary), GITHUB_REPOSITORY="manaflow-ai/cmux", BRANCH="lane/x",
                   GITHUB_SERVER_URL="https://github.com", RUNNER_TEMP=str(tmp), REPO="manaflow-ai/cmux",
                   PR="42", SHA="a" * 40, ACTION="ready_for_review", BEFORE="", SIZE_EDIT="false",
                   UI_EDIT="false", DRAFT="false",
                   TOKENS="p1 p2 job", **IDENTITIES)
        proc = subprocess.run(["bash", "-e", "-c", step_["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        read = lambda n: (tmp / n).read_text().split() if (tmp / n).exists() else []  # noqa: E731
        return proc, read("tries"), read("slept")


class PooledDispatchSteps(unittest.TestCase):
    MEDIA = ("cmux-next-media.yml", "hand-off", "Start the publisher on feat-cmux-next")
    GOLDEN = ("cmux-next-motion-golden.yml", "dispatch", "Start the golden interactions on this branch")
    ADVISORY = ("pr-router.yml", "route", "Hand the advisory report to the base tip")

    def test_a_spent_identity_hands_off_at_once(self) -> None:
        for where in (self.MEDIA, self.GOLDEN, self.ADVISORY):
            with self.subTest(where[0]):
                proc, tries, slept = run(step(*where), {"p1": ["ratelimit"], "p2": ["ok"]})
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self.assertEqual((tries, slept), (["p1", "p2"], []))

    def test_advisory_dispatch_uses_the_job_token_if_both_pool_tokens_expired(self) -> None:
        proc, tries, slept = run(step(*self.ADVISORY), {"p1": ["expired"], "p2": ["expired"], "job": ["ok"]})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual((tries, slept), (["p1", "p2", "job"], []))

    def test_advisory_dispatch_stops_on_an_ambiguous_response_or_policy_refusal(self) -> None:
        for outcome in ("ambiguous", "other"):
            with self.subTest(outcome=outcome):
                proc, tries, slept = run(step(*self.ADVISORY), {"p1": [outcome], "p2": ["ok"]})
                self.assertEqual(proc.returncode, 1)
                self.assertEqual((tries, slept), (["p1"], []))

    def test_a_token_that_cannot_dispatch_never_blocks_github_token(self) -> None:
        for where in (self.MEDIA, self.GOLDEN):
            with self.subTest(where[0]):
                proc, tries, _ = run(step(*where), {"p1": ["other"], "p2": ["other"], "bot": ["other"],
                                                     "job": ["ok"]})
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self.assertEqual(tries, ["p1", "p2", "bot", "job"])

    def test_media_waits_once_for_the_soonest_reset(self) -> None:
        proc, tries, slept = run(step(*self.MEDIA), {"bot": ["ratelimit", "ok"]},
                                 resets={"p1": 3000, "bot": 300, "job": 3560})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(slept), 1)
        self.assertTrue(295 <= int(slept[0]) <= 306, slept)
        self.assertEqual(tries[-1], "bot")

    def test_media_job_timeout_covers_its_wait(self) -> None:
        doc = _load_wf("cmux-next-media.yml")
        self.assertGreaterEqual(doc["jobs"]["hand-off"]["timeout-minutes"] * 60, 3900 + 120)

    def test_golden_ends_green_with_a_notice_when_every_identity_is_spent(self) -> None:
        proc, tries, slept = run(step(*self.GOLDEN), {})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("rate limited; no golden run for this head", proc.stdout)
        self.assertEqual((len(tries), slept), (4, []))

    def test_other_refusals_stay_red(self) -> None:
        for where in (self.MEDIA, self.GOLDEN):
            with self.subTest(where[0]):
                proc, _, _ = run(step(*where), {t: ["other"] for t in IDENTITIES.values()})
                self.assertEqual(proc.returncode, 1)
                self.assertIn("::error::", proc.stdout)


if __name__ == "__main__":
    unittest.main()
