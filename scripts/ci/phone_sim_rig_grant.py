#!/usr/bin/env python3
"""Verify the phone-sim-34 rig's own production test account and give it the operator Cloud plan.

The always-on phone simulator rig (cmuxterm-hq goals/phone-sim-34.md) signs its NIGHTLY try copy and its iPhone
simulator app in as an account of its own, never the production probe account: the probe account's census revokes its
devices older than 210 minutes, which would unpair an always-on rig. The rig makes that account itself on its Mac with
the production project's normal password sign-up; the password is generated there, kept in that Mac's login Keychain
and never leaves it. Nothing here makes, reads or changes a password, and nothing is sealed or uploaded.

This is the sibling of cloud_capture_provision.py's `--grant-only` for production. With the production Stack server
key it:
1. finds the one production user whose primary email is RIG_EMAIL (the same `cmux-cloud-capture…@manaflow.dev`
   test-account pattern the probe accounts use); it never creates one, and refuses when there are none or several;
2. sets the operator plan grant `cmuxVmPlan: "pro"` (the plan cloud_capture_provision.py grants) on that user's
   client_read_only_metadata, keeping its other metadata, and marks its primary email verified;
3. reads both back. Rerunning is harmless.

Runs in .github/workflows/phone-sim-rig-grant.yml (environment cloud-vm-canary: production Stack keys, main only).
Stack's response bodies are never echoed, only status codes. Standard library only.
"""
from __future__ import annotations

import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

# The production Stack project (cloud_probe_team_grant.py PRODUCTION_PROJECT_ID). Any other refuses.
PRODUCTION_PROJECT_ID = "9790718f-14cd-4f7e-824d-eaf527a82b82"
STACK_API = "https://api.stack-auth.com/api/v1"
RIG_EMAIL = "cmux-cloud-capture-phone-sim-34@manaflow.dev"
# The test accounts' pattern (cloud_capture_provision.py GRANT_ONLY_EMAIL): never a person's.
TEST_EMAIL = re.compile(r"cmux-cloud-capture(-[a-z0-9]+)*@manaflow\.dev")
PLAN_KEY, PLAN = "cmuxVmPlan", "pro"
REQUEST_SECONDS = 30
assert TEST_EMAIL.fullmatch(RIG_EMAIL)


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

    def find(self, email):
        """The one user whose primary email is EMAIL. None or several refuse: this never creates or picks."""
        items = self.server("GET", f"/users?query={urllib.parse.quote(email)}&limit=100").get("items")
        if not isinstance(items, list):
            raise GrantError("Stack's user search returned no items list")
        matches = [u for u in items if isinstance(u, dict) and isinstance(u.get("id"), str)
                   and str(u.get("primary_email") or "").lower() == email.lower()]
        if not matches:
            raise GrantError("no production user has the rig's email yet: the rig makes it on its Mac first")
        if len(matches) > 1:
            raise GrantError(f"{len(matches)} production users have the rig's email; refusing to pick one")
        return matches[0]


def grant(stack, email=RIG_EMAIL, log=print):
    """Plan grant and verified email for the rig account EMAIL; read back. Returns the plan value it had before."""
    if not TEST_EMAIL.fullmatch(email):
        raise GrantError("only a cmux-cloud-capture test account is ever granted")
    user = stack.find(email)
    path = f"/users/{urllib.parse.quote(user['id'])}"
    record = stack.server("GET", path)
    if str(record.get("primary_email") or "").lower() != email.lower():
        raise GrantError("the user's record does not carry the rig's email")
    metadata = record.get("client_read_only_metadata")
    metadata = dict(metadata) if isinstance(metadata, dict) else {}
    before = metadata.get(PLAN_KEY)
    if before != PLAN or record.get("primary_email_verified") is not True:
        metadata[PLAN_KEY] = PLAN
        stack.server("PATCH", path, {"client_read_only_metadata": metadata, "primary_email_verified": True})
    after = stack.server("GET", path)
    read = after.get("client_read_only_metadata")
    if (read.get(PLAN_KEY) if isinstance(read, dict) else None) != PLAN:
        raise GrantError(f"the rig account's {PLAN_KEY} did not read back as {PLAN!r}")
    if after.get("primary_email_verified") is not True:
        raise GrantError("the rig account's primary email did not read back as verified")
    log(f"phone-sim-34 rig account: {PLAN_KEY} was {before!r}, reads back {PLAN!r}; primary email verified; "
        "its password and other metadata are unchanged")
    return before


def main():
    try:
        stack = Stack(os.environ.get("NEXT_PUBLIC_STACK_PROJECT_ID", ""), os.environ.get("STACK_SECRET_SERVER_KEY", ""))
        grant(stack)
    except GrantError as error:
        print(f"::error::phone-sim rig grant: {error}", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
