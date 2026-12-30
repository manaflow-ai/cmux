#!/usr/bin/env python3
"""Fail a nightly in minutes when a runner label it is about to wait on has no online runner.

2026-11-10: someone set CI_NIGHTLY_MINI=<host>-light, CI_NIGHTLY_MINI_BUILDER=<host> and
CI_NIGHTLY_SIGN_RUNNER=<host> at about 21:31Z. That host is not in the fleet registry; its runners went
offline at 00:45Z, and every nightly job then sat queued on a label no online runner carried, for over 3 h, while
the dedicated nightly Macs (two minis, label glaeda-nightly-only-m4pro) stood idle. GitHub keeps a
queued job for up to 24 h and never says why, and the run holds its concurrency group the whole time.

This runs first, before `decide`, on decide's own runner (so it never waits longer than decide), and reads only
vars.CI_RUNNER_STATE: the runner census runner-heal publishes every two minutes (schema runner-state/v1; gzip,
base64 JSON). It fails the job, and so the run, when the census is fresh and a label the run's routing variables
name is carried by no runner, or only by offline ones (compared case-insensitively, as GitHub matches runs-on). It
never cancels anything. A census that is missing, incomplete, older than MAX_AGE_S (10 min), or that lists this
job's own runner (RUNNER_NAME) as offline says nothing either way:
a warning, and the run goes on. On a failure, and only then, it makes its one kind of API call: with the job's
GITHUB_TOKEN (issues: write, no other secret) it opens or comments on the nightly's failure incident (notify()), the
issue its owner watches, since report-nightly-failure never runs for a run that stopped here.

Labels judged (the run's `runs-on` reads, nightly.yml):
- decide's label: vars.CI_NIGHTLY_MINI when set, else vars.CI_NIGHTLY_ONLY_RUNNER, else glaeda-nightly-only-m4pro;
- vars.CI_NIGHTLY_MINI_BUILDER, when CI_NIGHTLY_MINI is set (build-nightly-app's route then), except on the cache-seed
  schedule, which builds no app.
vars.CI_NIGHTLY_SIGN_RUNNER routes only the promote jobs, which run in a promote dispatch this job does not run in.
A GitHub-hosted (ubuntu-*, macos-N*, the macOS latest alias, windows-*) or Blacksmith label is not ours to count and is
skipped; a custom label that merely ends in -latest is judged.

HQ's hourly detector (cmuxterm-hq tools/fleet-reconcilers/now_runner_vars.py, docs/handbook/
runner-var-points-at-dead-host.md) pages the same drift between runs.
"""
from __future__ import annotations

import base64
import concurrent.futures
import datetime as dt
import gzip
import io
import json
import math
import os
import re
import sys
import threading

_HTTP_POOL = None
_HTTP_POOL_LOCK = threading.Lock()


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        with _HTTP_POOL_LOCK:
            if _HTTP_POOL is None:
                ci_dir = os.path.dirname(os.path.abspath(__file__))
                if ci_dir not in sys.path:
                    sys.path.insert(0, ci_dir)
                import deadline_http  # noqa: PLC0415

                _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
    return _HTTP_POOL

SCHEMA = "runner-state/v1"
REPOSITORY = "manaflow-ai/cmux"
# The census refreshes every 2 min; past 10 it says nothing about now. It was 30, which let a census that had stopped
# refreshing fail a run for a runner that had come back since (review of #40992; the pool readers allow 5).
MAX_AGE_S = 10 * 60
MAX_BYTES = 2 * 1024 * 1024
DEDICATED = "mac-nightly-only"  # leo-workspace machines/fleet-registry.json nightly_dedicated
DEDICATED_HOSTS = "its two dedicated minis"
CACHE_SEED_CRON = "17 */6 * * *"  # nightly.yml: the scheduled cache seed, which builds no app
# GitHub's hosted families and Blacksmith only: a custom label that merely ends in -latest is ours to judge. Labels
# compare case-insensitively, as GitHub matches runs-on.
NOT_OURS = re.compile(r"^(?:ubuntu-|macos-(?:\d|latest)|windows-|blacksmith-)", re.I)
ANNOTATION = re.compile(r"^::\w+ title=[^:]*::")


def parse_ts(value) -> dt.datetime | None:
    try:
        t = dt.datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


def decode(raw: str | None) -> tuple[dict | None, str | None]:
    """(census, why unread): the runner-state/v1 document for manaflow-ai/cmux, else None and the reason."""
    if not raw:
        return None, "vars.CI_RUNNER_STATE is empty"
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(base64.b64decode(raw, validate=True))) as src:
            body = src.read(MAX_BYTES + 1)
        if len(body) > MAX_BYTES:
            return None, "vars.CI_RUNNER_STATE is too large"
        doc = json.loads(body)
    except Exception as err:  # noqa: BLE001 - binascii, zlib, OSError, ValueError: all mean unread
        return None, f"vars.CI_RUNNER_STATE does not decode ({type(err).__name__})"
    if not isinstance(doc, dict) or doc.get("schema") != SCHEMA or doc.get("repository") != REPOSITORY:
        return None, "vars.CI_RUNNER_STATE is not a runner-state/v1 census of manaflow-ai/cmux"
    if doc.get("complete") is not True:
        return None, "vars.CI_RUNNER_STATE is an incomplete census"
    if not parse_ts(doc.get("generated_at")) or not isinstance(doc.get("repository_runners"), list) \
            or not isinstance(doc.get("runner_groups"), dict):
        return None, "vars.CI_RUNNER_STATE lacks its time or runner lists"
    return doc, None


def read_census(env: dict) -> tuple[dict | None, str | None]:
    """decode(), plus one self-check: this job runs on a runner, so a census that lists that runner (RUNNER_NAME) as
    anything but online is not a picture of now, and says nothing either way (the same as a stale one).
    2026-12-10 run 48450814012: the 01:41Z census listed every glaeda-nightly-only-m4pro runner offline, the preflight
    ran on one of them at 01:46Z and failed the run as if none were online."""
    doc, why = decode(env.get("CI_RUNNER_STATE"))
    if doc is None:
        return None, why
    me = (env.get("RUNNER_NAME") or "").strip()
    if me:
        for r in runners(doc):
            if r["name"] == me and r["status"] != "online":
                return None, (f"vars.CI_RUNNER_STATE (generated {doc['generated_at']}) lists this job's own runner {me} "
                              f"as {r['status']}, so it is not a picture of now")
    return doc, None


def runners(doc: dict) -> list[dict]:
    """Every runner of the census (the repository's and each runner group's): name, status, labels."""
    rows = list(doc.get("repository_runners") or [])
    for group in (doc.get("runner_groups") or {}).values():
        rows += group if isinstance(group, list) else []
    out = []
    for r in rows:
        if not isinstance(r, dict) or not isinstance(r.get("name"), str):
            continue
        labels = [l.get("name") if isinstance(l, dict) else l for l in r.get("labels") or []]
        out.append({"name": r["name"], "status": r.get("status"), "labels": [l for l in labels if isinstance(l, str)]})
    return out


def targets(env: dict) -> list[tuple[str, str]]:
    """[(variable, label)] this run's routing will wait on, from the workflow's env (see the module doc)."""
    mini = (env.get("CI_NIGHTLY_MINI") or "").strip()
    only = (env.get("CI_NIGHTLY_ONLY_RUNNER") or "").strip()
    out = [("CI_NIGHTLY_MINI", mini) if mini else ("CI_NIGHTLY_ONLY_RUNNER", only) if only
           else ("(default)", DEDICATED)]
    builder = (env.get("CI_NIGHTLY_MINI_BUILDER") or "").strip()
    # build-nightly-app never runs on the 6-hourly cache-seed schedule, so its builder is not waited on there.
    seed = env.get("GITHUB_EVENT_NAME") == "schedule" and env.get("NIGHTLY_SCHEDULE") == CACHE_SEED_CRON
    if mini and builder and not seed:
        out.append(("CI_NIGHTLY_MINI_BUILDER", builder))
    # CI_NIGHTLY_SIGN_RUNNER routes only the promote jobs, which run in a promote dispatch this preflight skips: not
    # judged here (the hourly HQ detector covers it).
    return out


def fix(variable: str, label: str) -> str:
    if variable.startswith("CI_NIGHTLY_MINI"):
        return (f"if {label} is not coming back, `gh variable delete {variable} -R {REPOSITORY}`: the nightly then "
                f"takes its default route (the dedicated nightly Macs, {DEDICATED} on {DEDICATED_HOSTS})")
    if variable == "CI_NIGHTLY_ONLY_RUNNER" and label not in (DEDICATED, "glaeda-nightly-only-m4pro"):  # glaeda alias while runners carry it
        return (f"`gh variable set {variable} -R {REPOSITORY} --body {DEDICATED}` (the dedicated nightly Macs on "
                f"{DEDICATED_HOSTS}), or bring {label}'s runners back")
    return f"bring the runners of {label} back online ({DEDICATED_HOSTS} for {DEDICATED})"


def judge(env: dict, now: dt.datetime) -> tuple[bool, list[str]]:
    """(ok, lines). ok is False only on proof: a fresh, complete census in which a judged label has no online runner.
    Lines are GitHub annotations (::error:: / ::warning:: / plain)."""
    checks = [(v, l) for v, l in targets(env) if not NOT_OURS.search(l)]
    if not checks:
        return True, ["every routing label of this run is GitHub-hosted or Blacksmith: nothing to judge"]
    doc, why = read_census(env)
    if doc is None:
        return True, [f"::warning title=Nightly runner preflight::{why}; the run goes on unjudged"]
    at = parse_ts(doc["generated_at"])
    age = (now - at).total_seconds()
    if age > MAX_AGE_S or age < -120:
        return True, [f"::warning title=Nightly runner preflight::the runner census is {int(age // 60)} min old "
                      f"(generated {doc['generated_at']}); the run goes on unjudged"]
    rows = runners(doc)
    ok, lines = True, []
    for variable, label in checks:
        carrying = [r for r in rows if label.lower() in {name.lower() for name in r["labels"]}]
        online = [r for r in carrying if r["status"] == "online"]
        source = f"{variable}={label}" if variable != "(default)" else f"the default label {label}"
        if online:
            lines.append(f"{source}: {len(online)} of {len(carrying)} runners online")
            continue
        ok = False
        if carrying:
            names = ", ".join(sorted(r["name"] for r in carrying)[:6])
            state = f"all {len(carrying)} runners that carry it are offline ({names})"
        else:
            state = "no runner registered with manaflow-ai/cmux carries it"
        lines.append(f"::error title=Nightly runner preflight::{source}: {state} (census {doc['generated_at']}). "
                     f"Every job on it would sit queued for up to 24 h. Fix: {fix(variable, label)}.")
    return ok, lines


def label_state(env: dict, now: dt.datetime, label: str) -> str:
    """`offline` only on proof (a fresh, complete census in which no runner carrying `label` is online), `online`
    when one is, `unknown` without a usable census. nightly.yml skips the macOS matrix job when its VM host label is
    offline, so that job never sits queued for up to 24 h; the build is then not published (the matrix fails closed),
    and the run itself goes on: this never fails the preflight."""
    doc, _ = read_census(env)
    if doc is None:
        return "unknown"
    age = (now - parse_ts(doc["generated_at"])).total_seconds()
    if age > MAX_AGE_S or age < -120:
        return "unknown"
    carrying = [r for r in runners(doc) if label.lower() in {name.lower() for name in r["labels"]}]
    return "online" if any(r["status"] == "online" for r in carrying) else "offline"


# --- the notice: a failed preflight opens or updates the nightly's failure incident ---------------------------------
# report-nightly-failure (nightly.yml) never runs for this failure: it is keyed on decide's should_publish, and it runs
# on the very label the preflight found dead. So the preflight files the incident itself, under the same label
# (`<release tag>-failure`) and title, which close-nightly-failure-issue closes at the next good publication.
CHANNELS = {"nightly-next": ("nightly-next", "cmux NIGHTLY")}  # ref -> (release tag, app name), as decide sets them
NOTICE_TIMEOUT_S = 20


def github(method: str, path: str, token: str, body: dict | None = None, *, http=None):
    """One GitHub REST call by one deadline (deadline_http): (status, parsed JSON or None)."""
    import urllib.request
    if http is None:
        pool = _http_pool()
        http = lambda req, timeout: pool.request(req, timeout)
    req = urllib.request.Request(f"https://api.github.com/repos/{REPOSITORY}/{path}", method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
                                          "Content-Type": "application/json", "User-Agent": "cmux-nightly-preflight"})
    status, raw, _ = http(req, NOTICE_TIMEOUT_S)
    try:
        return status, json.loads(raw) if raw else None
    except ValueError:
        return status, None


def notify(lines: list[str], env: dict, *, call=github) -> str:
    """Open or comment on the channel's failure issue with the preflight's error lines; what it did, for the log."""
    channel = CHANNELS.get(env.get("GITHUB_REF_NAME") or "")
    token = env.get("GITHUB_TOKEN") or ""
    if not channel or not token:
        return f"no failure issue: {'no token' if channel else 'not a nightly-next run'}"
    tag, app = channel
    label, ref = f"{tag}-failure", env["GITHUB_REF_NAME"]
    run_url = (f"{env.get('GITHUB_SERVER_URL') or 'https://github.com'}/{REPOSITORY}/actions/runs/"
               f"{env.get('GITHUB_RUN_ID') or '?'}")
    errors = [ANNOTATION.sub("", line) for line in lines if line.startswith("::error")]
    body = (f"{app} run {run_url} stopped in runner-preflight on {env.get('GITHUB_SHA') or '?'} ({ref}): a runner "
            "label it would wait on has no online runner, so it failed in minutes instead of queueing for hours.\n\n"
            + "".join(f"- {line}\n" for line in errors)
            + f"\nThe next successful publication closes this incident. Run: {run_url}")
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        label_fut = pool.submit(call, "GET", f"labels/{label}", token)
        issues_fut = pool.submit(call, "GET", f"issues?labels={label}&state=open&per_page=1", token)
        label_status, _ = label_fut.result()
        status, found = issues_fut.result()
    if label_status == 404:
        call("POST", "labels", token, {"name": label, "color": "b60205", "description": f"{app} publish failing"})
    if status != 200 or not isinstance(found, list):
        raise RuntimeError(f"listing the {label} issues answered {status}")
    if found:
        number = found[0].get("number")
        status, _ = call("POST", f"issues/{number}/comments", token, {"body": body})
        what = f"commented on #{number}"
    else:
        status, made = call("POST", "issues", token, {"title": f"{app} build is failing on {ref}", "labels": [label],
                                                      "body": body})
        what = f"opened #{(made or {}).get('number')}"
    if status not in (200, 201):
        raise RuntimeError(f"the {label} issue write answered {status}")
    return f"{what} ({label})"


VM_LABEL = re.compile(r"^cmux-macos-vm-(\d+)$")
TART_VM_LIMIT = 2  # macOS lets one Mac run two macOS guests at a time
# The legs nightly.yml can place: its runs-on reads vm_host_0 .. vm_host_<VM_LEGS_MAX - 1> by the leg's index (a
# placement job's output, so the single-host-fallbacks check settles it). A major past it gets no leg, and the
# aggregator holds the build (no leg reported it). tests/test_nightly_runner_preflight.py keeps images.json within.
VM_LEGS_MAX = 6


def live_runners(env: dict, *, call=github) -> list[dict] | None:
    """The repository's runners as the runner API lists them now (the census rows' shape), or None when it cannot be
    read (no token, or the token lacks the right to list runners: the answer is not 200). One call per 100 runners."""
    token = env.get("GITHUB_TOKEN") or ""
    if not token:
        return None

    def _read_page(page: int) -> tuple[list[dict] | None, int | None]:
        try:
            status, body = call("GET", f"actions/runners?per_page=100&page={page}", token)
        except Exception:  # noqa: BLE001 - a read that failed is a read that did not happen
            return None, None
        batch = (body or {}).get("runners") if status == 200 and isinstance(body, dict) else None
        if not isinstance(batch, list):
            return None, None
        parsed = []
        for r in batch:
            if isinstance(r, dict) and isinstance(r.get("name"), str):
                labels = [l.get("name") if isinstance(l, dict) else l for l in r.get("labels") or []]
                parsed.append({"name": r["name"], "status": r.get("status"),
                               "labels": [l for l in labels if isinstance(l, str)]})
        total = body.get("total_count") if isinstance(body, dict) else None
        return parsed, (total if isinstance(total, int) else None)

    first, total_count = _read_page(1)
    if first is None:
        return None
    rows = list(first)
    if len(first) < 100:
        return rows
    if total_count is not None and total_count > 100:
        last_page = min(5, math.ceil(total_count / 100))
        pages = list(range(2, last_page + 1))
        if pages:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(pages))) as pool:
                for parsed, _ in pool.map(_read_page, pages):
                    if parsed is None:
                        return None
                    rows.extend(parsed)
        return rows
    for page in range(2, 6):
        parsed, _ = _read_page(page)
        if parsed is None:
            return None
        rows.extend(parsed)
        if len(parsed) < 100:
            return rows
    return rows


def vm_routes(env: dict, now: dt.datetime, pool: dict, images: dict, *, live=None) -> tuple[str, list[dict], list[str]]:
    """(vm_host, routes, lines) for the macOS VM matrix's pool (.github/macos-vm-pool.json).

    The pool names runner labels only (which Mac carries one is the fleet's). The ring is the pool's `ring`, then any
    other cmux-macos-vm-N label the census shows, in number order. Each images.json major gets {i, major, host, slots,
    leg: primary, fallback, fallback_slots} (nightly.yml macos-matrix-vm's matrix): host is its affinity label when
    the census says a runner carrying it is online, else the next online label in the ring; fallback is the next
    online label after the host (never the host; "" when there is none). A label's slots are its online runners
    (1 to 2: two macOS guests per Mac), so legs on one host share its VM slots. vm_host is `offline` only on proof
    that no pool label is online (no routes then: nightly.yml skips the matrix and the build is not published),
    `online` when one is, `offline` too without a usable census (named in the lines): a leg is never queued on a label nobody
    proved online.
    Why: docs/ci/nightly-workflow-notes/2026-12-04-macos-matrix-pool.md"""
    ring = [label for label in pool.get("ring") or [] if isinstance(label, str) and label]
    affinity = pool.get("affinity") or {}
    doc, _ = read_census(env)
    census_fresh = False
    if doc is not None:
        age = (now - parse_ts(doc["generated_at"])).total_seconds()
        census_fresh = -120 <= age <= MAX_AGE_S
    census = runners(doc) if doc is not None else []
    seen = {name for r in census for name in r["labels"] if VM_LABEL.match(name)}
    ring += sorted((name for name in seen if name.lower() not in {l.lower() for l in ring}),
                   key=lambda name: int(VM_LABEL.match(name).group(1)))
    if census_fresh:
        online_labels = {name.lower() for r in census if r["status"] == "online" for name in r["labels"]}
        states = {label: ("online" if label.lower() in online_labels else "offline") for label in ring}
    else:
        states = {label: "unknown" for label in ring}
    known = any(state != "unknown" for state in states.values())
    lines = []
    if not known:
        # 2026-12-04 run 47336874707: a 17 min old census read `unknown`, every leg was routed to its home label blind,
        # no runner carried any of them, and five legs sat queued 40+ min. A label nobody proved online is not queued
        # on: read the live runner list instead of the census, and with neither skip the matrix (an infra skip).
        rows = (live or live_runners)(env)
        if rows is None:
            lines.append("::warning title=Nightly runner preflight::no usable runner census (empty, incomplete or older "
                         f"than {MAX_AGE_S // 60} min) and the live runner list could not be read, so no macOS VM label is "
                         "proven online: the matrix is skipped (an infra skip, not a hold) instead of queueing legs on "
                         "labels that may have no runner")
            return "offline", [], lines
        census = [{"name": r.get("name"), "status": r.get("status"),
                   "labels": [l.get("name") if isinstance(l, dict) else l for l in r.get("labels") or []]} for r in rows]
        seen = {name for r in census for name in r["labels"] if VM_LABEL.match(name)}
        ring += sorted((name for name in seen if name.lower() not in {l.lower() for l in ring}),
                       key=lambda name: int(VM_LABEL.match(name).group(1)))
        states = {label: "online" if any(r["status"] == "online" and label.lower() in {n.lower() for n in r["labels"]}
                                         for r in census) else "offline" for label in ring}
        known = True
        lines.append("::warning title=Nightly runner preflight::the runner census is unusable (empty, incomplete or older "
                     f"than {MAX_AGE_S // 60} min): the macOS VM pool is read from the live runner list")
    usable = [label for label in ring if states[label] == "online"]
    lines.append(f"the macOS VM pool: {', '.join(f'{label} {states[label]}' for label in ring)}")
    if not usable:
        lines.append("no host of the macOS VM pool is online: the matrix is skipped and this run publishes nothing")
        return "offline", [], lines

    def slots(label: str) -> int:
        online = sum(1 for r in census if r["status"] == "online"
                     and label.lower() in {name.lower() for name in r["labels"]})
        return max(1, min(TART_VM_LIMIT, online)) if known else 1

    def after(label: str, skip: set[str]) -> str:
        start = ring.index(label) + 1 if label in ring else 0
        for candidate in ring[start:] + ring[:start]:
            if candidate in usable and candidate not in skip:
                return candidate
        return ""

    routes = []
    wanted = images.get("images") or []
    if len(wanted) > VM_LEGS_MAX:
        lines.append(f"::error title=Nightly runner preflight::images.json has {len(wanted)} majors; nightly.yml places "
                     f"{VM_LEGS_MAX} legs (VM_LEGS_MAX): the rest get no leg and the matrix holds the build")
    for image in wanted[:VM_LEGS_MAX]:
        major = str(image["major"])
        home = affinity.get(major) or ring[0]
        primary = home if home in usable else after(home, set())
        fallback = after(primary, {primary})
        routes.append({"i": len(routes), "major": major, "host": primary, "slots": slots(primary), "leg": "primary",
                       "fallback": fallback, "fallback_slots": slots(fallback) if fallback else 0})
        lines.append(f"macOS {major}: {primary}" + (f" (its home {home} is {states.get(home, 'not in the pool')})"
                                                   if primary != home else "")
                     + f", fallback {fallback or 'none'}")
    return ("online" if known else "unknown"), routes, lines


def main() -> int:
    env = dict(os.environ)
    now = dt.datetime.now(dt.timezone.utc)
    ok, lines = judge(env, now)
    outputs = []
    pool_path = (env.get("NIGHTLY_VM_POOL") or "").strip()
    vm_label = (env.get("NIGHTLY_VM_HOST_LABEL") or "").strip()
    if pool_path:
        try:
            pool = json.loads(open(pool_path, encoding="utf-8").read())
            images = json.loads(open(env.get("NIGHTLY_VM_IMAGES") or "scripts/fuzz/macos-matrix/images.json",
                                     encoding="utf-8").read())
            state, routes, vm_lines = vm_routes(env, now, pool, images)
        except (OSError, ValueError, KeyError, TypeError) as err:
            # No route: the matrix is skipped, and the publish waits fail closed (nothing is published).
            state, routes = "offline", []
            vm_lines = [f"::warning title=Nightly runner preflight::the macOS VM pool could not be read ({type(err).__name__}: "
                        f"{str(err)[:160]}); the matrix is skipped and this run publishes nothing"]
        lines += vm_lines
        outputs += [f"vm_host={state}", f"vm_route={json.dumps(routes, separators=(',', ':'))}"]
        outputs += [f"vm_host_{r['i']}={r['host']}" for r in routes]
    elif vm_label:
        state = label_state(env, now, vm_label)
        lines.append(f"the VM host label {vm_label} (the macOS matrix job): {state}"
                     + ("; the matrix job is skipped and this run publishes nothing" if state == "offline" else ""))
        outputs.append(f"vm_host={state}")
    if outputs and os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
            out.write("".join(f"{line}\n" for line in outputs))
    print("\n".join(lines))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        plain = [ANNOTATION.sub("", line) for line in lines]
        with open(summary, "a", encoding="utf-8") as out:
            out.write("### Nightly runner preflight\n\n" + "".join(f"- {line}\n" for line in plain))
    if not ok:
        try:
            print(f"nightly runner preflight: {notify(lines, env)}")
        except Exception as err:  # noqa: BLE001 - the red run is the notice of last resort
            print(f"::warning title=Nightly runner preflight::the failure issue was not written ({type(err).__name__}: "
                  f"{str(err)[:160]}); this red run is the only notice")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
