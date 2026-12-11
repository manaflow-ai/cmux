#!/usr/bin/env python3
"""Give two production test teams the operator Cloud plan grant `cmuxVmPlan: "pro"`: the probe's shared team
`paused-claim-probe`, and the shared team the Cloud MVP NIGHTLY readback signs in to (READBACK_STACK_TEAM).

cmuxterm-hq's production paused-claim probe (build-fleet/pr_capture/platform_probe.py, `Owner.named_team`) creates
its machines in one shared team, `paused-claim-probe`, so its spare is never claimed or kept warm by the other jobs
signed in as the same account. A shared team's Cloud grant is its own Stack team record's
client_read_only_metadata.cmuxVmPlan (cmux backend stack-server.ts getTeam, read by TeamDO.cloudVmPlan for
cmux-platform's Entitlements readGrant); the account's own grant does not reach it, so without this every
cloud.machine.create there answered cloud.plan.required (cmuxterm-hq run 45737788257, job 139635116929).

The Cloud MVP NIGHTLY readback (.github/workflows/cloud-mvp-nightly-readback.yml, the CMUX_DOGFOOD_STACK_* account)
signs in to the shared Stack team READBACK_STACK_TEAM. AutoCloud and the New Tab page's Runs On mount only on
plan_state active (webviews autoCloud.ts), and that team holds no plan, so the readback failed with no Runs On
(cmux run 46240302232). It is named by its fixed Stack id, not a name: the same checks apply to it.

This touches exactly these teams and refuses everything else, before any write:
- the Stack project must be production (PRODUCTION_PROJECT_ID);
- the team is found through the production probe test accounts (emails matching PROBE_EMAIL, the
  `cmux-cloud-capture…@manaflow.dev` test accounts; no person's account matches), among their teams;
- its cmux id (cmux-platform auth/Ids.ts stackTeamIdFor) must be the target's, and its display name TEAM_NAME
  (the probe team) or its Stack id READBACK_STACK_TEAM (the readback team);
- every member of the team must be such a test account.
Only `cmuxVmPlan` changes; the team's other metadata is kept. The grant is read back. Rerunning is harmless.

The probe team's members (the production probe account, CLOUD_PROBE_PRODUCTION_STACK_EMAIL in cmuxterm-hq) get the
same grant on their own Stack user record, when it holds no `cmuxVmPlan` yet (grant_members). A cmux NEXT Cloud start
on the account's personal team reads the plan from its owner's user record, not from any team record (cloud-ts
server/control features/plans.ts subjectOf: `personal_of` -> `{kind: "user"}`), so without it every Personal row of
cmuxterm-hq's start-matrix-production answered cloud_plan_required. A user record that
already holds a `cmuxVmPlan` value, a restriction included, is left as it is.

Stack's response bodies are never echoed (they hold account data), only status codes and the fields named here.
Runs in .github/workflows/cloud-probe-team-grant.yml (environment cloud-vm-canary: production Stack keys, main only).
Standard library only.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

# The production Stack project (cmux-platform wrangler.jsonc production STACK_PROJECT_ID). Any other refuses.
PRODUCTION_PROJECT_ID = "9790718f-14cd-4f7e-824d-eaf527a82b82"
STACK_API = "https://api.stack-auth.com/api/v1"
TEAM_NAME = "paused-claim-probe"
TEAM_ID = "team_0f8b004051872de73537"
# The Cloud MVP NIGHTLY readback's shared team (cmux run 46240302232 auth.status team_id), and its cmux id.
READBACK_STACK_TEAM = "c05ee6a0-813d-4348-944b-274bc64c2a5f"
READBACK_TEAM_ID = "team_fc1af64d783e7b20d058"
PLAN_KEY, PLAN = "cmuxVmPlan", "pro"
# The test accounts the probe signs in as (cloud_capture_provision.py GRANT_ONLY_EMAIL): never a person's.
PROBE_EMAIL = re.compile(r"cmux-cloud-capture(-[a-z0-9]+)*@manaflow\.dev")
PROBE_QUERY = "cmux-cloud-capture"
REQUEST_SECONDS = 30


class GrantError(Exception):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect: it would carry the server key to another URL."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def http(method, url, headers, body, timeout=REQUEST_SECONDS):
    """One HTTPS request to Stack's API host only, no redirects: (status, headers, parsed JSON or None)."""
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or parts.hostname != urllib.parse.urlsplit(STACK_API).hostname:
        raise GrantError("refusing a request outside Stack's API host")
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with OPENER.open(request, timeout=timeout) as response:
            status, reply_headers, text = response.status, dict(response.headers), response.read()
    except urllib.error.HTTPError as error:
        status, reply_headers, text = error.code, dict(error.headers or {}), error.read()
    try:
        parsed = json.loads(text) if text else None
    except ValueError:
        parsed = None
    return status, {k.lower(): v for k, v in reply_headers.items()}, parsed


def cmux_team_id(project, stack_team):
    """cmux-platform auth/Ids.ts stackTeamIdFor: the cmux id of the Stack (shared) team STACK_TEAM."""
    return f"team_{hashlib.sha256(f'stack-team:{project}:{stack_team}'.encode()).hexdigest()[:20]}"


class Stack:
    def __init__(self, project_id, server_key, transport=http):
        if project_id != PRODUCTION_PROJECT_ID:
            raise GrantError("the Stack project is not the production project; refusing to touch it")
        if not server_key:
            raise GrantError("STACK_SECRET_SERVER_KEY is empty")
        self.project_id, self.server_key, self.transport = project_id, server_key, transport

    def server(self, method, path, body=None):
        headers = {"content-type": "application/json", "x-stack-access-type": "server",
                   "x-stack-project-id": self.project_id, "x-stack-secret-server-key": self.server_key}
        status, reply_headers, parsed = self.transport(method, STACK_API + path, headers, body)
        if status not in (200, 201):
            known = reply_headers.get("x-stack-known-error", "")
            raise GrantError(f"Stack {method} {path.split('?')[0]} answered HTTP {status}" + (f" ({known})" if known else ""))
        return parsed if isinstance(parsed, dict) else {}

    def items(self, path):
        items = self.server("GET", path).get("items")
        if not isinstance(items, list):
            raise GrantError(f"Stack GET {path.split('?')[0]} returned no items list")
        return [i for i in items if isinstance(i, dict)]


def is_probe(user):
    return bool(PROBE_EMAIL.fullmatch(str(user.get("primary_email") or "").lower()))


def targets():
    """(label, display name or None, Stack id or None, cmux id) of each team granted: the probe's, then the readback's."""
    return [(TEAM_NAME, TEAM_NAME, None, TEAM_ID), ("cloud-mvp-readback", None, READBACK_STACK_TEAM, READBACK_TEAM_ID)]


def find_team(stack, target=None):
    """The one Stack team that is TARGET (default the probe's TEAM_NAME with cmux id TEAM_ID), among the probe
    accounts' teams: its display name when it names one, its Stack id when it names one, and its cmux id."""
    label, name, stack_id, team_id = target or targets()[0]
    probes = [u for u in stack.items(f"/users?query={urllib.parse.quote(PROBE_QUERY)}&limit=100")
              if is_probe(u) and isinstance(u.get("id"), str)]
    if not probes:
        raise GrantError("no production probe test account found")
    hits = {}
    for user in probes:
        for team in stack.items(f"/teams?user_id={urllib.parse.quote(user['id'])}"):
            tid = team.get("id")
            if (isinstance(tid, str) and (name is None or team.get("display_name") == name)
                    and (stack_id is None or tid == stack_id) and cmux_team_id(stack.project_id, tid) == team_id):
                hits[tid] = team
    if len(hits) != 1:
        raise GrantError(f"{len(hits)} probe-account teams match {label!r} (cmux id {team_id}); want exactly one")
    return next(iter(hits.values()))


def grant(stack, log=print, target=None):
    label, name, _, team_id = target = target or targets()[0]
    team = find_team(stack, target)
    tid = team["id"]
    members = stack.items(f"/users?team_id={urllib.parse.quote(tid)}&limit=100")
    if not members or not all(is_probe(m) for m in members):
        raise GrantError(f"the team {label!r} has a member that is not a probe test account; refusing")
    record = stack.server("GET", f"/teams/{urllib.parse.quote(tid)}")
    if name is not None and record.get("display_name") != name:
        raise GrantError("the team's record does not carry the expected name")
    metadata = record.get("client_read_only_metadata")
    metadata = dict(metadata) if isinstance(metadata, dict) else {}
    before = metadata.get(PLAN_KEY)
    if before != PLAN:
        metadata[PLAN_KEY] = PLAN
        stack.server("PATCH", f"/teams/{urllib.parse.quote(tid)}", {"client_read_only_metadata": metadata})
    after = stack.server("GET", f"/teams/{urllib.parse.quote(tid)}").get("client_read_only_metadata")
    read = after.get(PLAN_KEY) if isinstance(after, dict) else None
    if read != PLAN:
        raise GrantError(f"the team's {PLAN_KEY} did not read back as {PLAN!r}")
    log(f"team {label} ({team_id}, {len(members)} probe member(s)): {PLAN_KEY} was {before!r}, "
        f"reads back {read!r}" + ("" if before != PLAN else " (unchanged)"))
    return before


def grant_members(stack, log=print, target=None):
    """Give each probe member of TARGET's team (default the probe's) the grant on its own user record when the record
    holds no `cmuxVmPlan`; read it back. Returns the number written."""
    label = (target or targets()[0])[0]
    team = find_team(stack, target)
    members = stack.items(f"/users?team_id={urllib.parse.quote(team['id'])}&limit=100")
    if not members or not all(is_probe(m) and isinstance(m.get("id"), str) for m in members):
        raise GrantError(f"the team {label!r} has a member that is not a probe test account; refusing")
    written = 0
    for member in members:
        path = f"/users/{urllib.parse.quote(member['id'])}"
        metadata = stack.server("GET", path).get("client_read_only_metadata")
        metadata = dict(metadata) if isinstance(metadata, dict) else {}
        before = metadata.get(PLAN_KEY)
        if before is None:
            metadata[PLAN_KEY] = PLAN
            stack.server("PATCH", path, {"client_read_only_metadata": metadata})
            after = stack.server("GET", path).get("client_read_only_metadata")
            if not isinstance(after, dict) or after.get(PLAN_KEY) != PLAN:
                raise GrantError(f"a {label!r} member's {PLAN_KEY} did not read back as {PLAN!r}")
            written += 1
        log(f"team {label} member user record: {PLAN_KEY} was {before!r}, "
            + (f"reads back {PLAN!r}" if before is None else "kept (already set)"))
    return written


def main():
    """Each team on its own: one team's refusal never skips the other's grant; any refusal fails the run."""
    try:
        stack = Stack(os.environ.get("NEXT_PUBLIC_STACK_PROJECT_ID", ""), os.environ.get("STACK_SECRET_SERVER_KEY", ""))
    except GrantError as error:
        print(f"::error::probe team grant: {error}", flush=True)
        return 1
    failed = 0
    for target in targets():
        try:
            grant(stack, target=target)
        except GrantError as error:
            print(f"::error::probe team grant ({target[0]}): {error}", flush=True)
            failed = 1
    try:
        grant_members(stack)
    except GrantError as error:
        print(f"::error::probe member grant: {error}", flush=True)
        failed = 1
    return failed


if __name__ == "__main__":
    sys.exit(main())
