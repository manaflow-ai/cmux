"""Every actions/create-github-app-token step names only inputs the action declares, and at least one permission.

The class (cmuxterm-hq docs/handbook/app-token-input-the-action-ignores.md): the runner drops a `with:` input the
action does not declare, with only a warning in the log, and create-github-app-token mints a token with every
permission of the App's installation when no `permission-*` input reaches it. In cmuxterm-hq a "read-only" variables
token (`permission-actions-variables: read`, an input v3.2.0 lacks) carried the whole installation (Codex review of
hq#9110, F4), and one workflow pinned a sha of the action that does not exist.

DECLARED is the action's inputs at the one pinned sha, from its action.yml (v3.2.0); a new pin needs its list here.
WHOLE_INSTALLATION names the steps that mint with no permission today because they need Actions variables, which the
action cannot ask for; each must still exist, and no new step may join without a line here saying why.
"""
from __future__ import annotations

from pathlib import Path
import unittest

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
ACTION = "actions/create-github-app-token"
PERMISSIONS_V3_2_0 = (
    "actions administration artifact-metadata attestations checks codespaces contents "
    "custom-properties-for-organizations dependabot-secrets deployments discussions email-addresses "
    "enterprise-custom-properties-for-organizations environments followers git-ssh-keys gpg-keys interaction-limits "
    "issues members merge-queues metadata organization-administration organization-announcement-banners "
    "organization-copilot-seat-management organization-custom-org-roles organization-custom-properties "
    "organization-custom-roles organization-events organization-hooks organization-packages "
    "organization-personal-access-token-requests organization-personal-access-tokens organization-plan "
    "organization-projects organization-secrets organization-self-hosted-runners organization-user-blocking packages "
    "pages profile pull-requests repository-custom-properties repository-hooks repository-projects "
    "secret-scanning-alerts secrets security-events single-file starring statuses team-discussions "
    "vulnerability-alerts workflows").split()
DECLARED = {
    "bcd2ba49218906704ab6c1aa796996da409d3eb1": frozenset(
        ["client-id", "app-id", "private-key", "owner", "repositories", "enterprise", "skip-token-revoke",
         "github-api-url"] + [f"permission-{p}" for p in PERMISSIONS_V3_2_0]),
}
# (workflow, step name): why it names no permission. All three read or write a repository variable.
WHOLE_INSTALLATION = {
    ("nightly.yml", "Mint release App token", "writer-token"): "reads NIGHTLY_NEXT_WRITER live before publishing",
    ("nightly.yml", "Mint the release App token that reads the Dev ring switch", "ring-token"):
        "reads the Dev ring switch variable",
}


def app_token_steps(doc):
    if isinstance(doc, dict):
        uses = doc.get("uses")
        if isinstance(uses, str) and uses.startswith(ACTION + "@"):
            yield doc
        for value in doc.values():
            yield from app_token_steps(value)
    elif isinstance(doc, list):
        for value in doc:
            yield from app_token_steps(value)


def problems(name: str, doc, allowed=frozenset()) -> tuple[list[str], set]:
    out, excused = [], set()
    for step in app_token_steps(doc):
        label = f"{name}: {step.get('name') or step.get('id') or ACTION}"
        sha = step["uses"].split("@", 1)[1].split()[0]
        declared = DECLARED.get(sha)
        if declared is None:
            out.append(f"{label}: pinned to {sha}, not a sha whose inputs this test lists ({', '.join(DECLARED)})")
            continue
        given = set((step.get("with") or {}).keys())
        for key in sorted(given - declared):
            out.append(f"{label}: `{key}` is not an input of {ACTION}; the runner drops it and the token gets more "
                       "than asked")
        if not any(k.startswith("permission-") and k in declared for k in given):
            key = (name, step.get("name"), step.get("id"))
            if key in allowed:
                excused.add(key)
            else:
                out.append(f"{label}: names no permission, so the token carries the App's whole installation")
    return out, excused


class EveryStep(unittest.TestCase):
    def test_every_workflow_names_only_declared_inputs_and_some_permission(self):
        found, excused = [], set()
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            more, ok = problems(path.name, _safe_load_yaml(path.read_text(encoding="utf-8")), WHOLE_INSTALLATION)
            found += more
            excused |= ok
        self.assertEqual(found, [])
        # An exception whose step was fixed or renamed comes off the list.
        self.assertEqual(excused, set(WHOLE_INSTALLATION))

    def test_the_detector_catches_the_three_shapes(self):
        sha = next(iter(DECLARED))
        doc = {"jobs": {"a": {"steps": [
            {"name": "vars", "uses": f"{ACTION}@{sha}", "with": {"app-id": 1, "permission-actions-variables": "read"}},
            {"name": "none", "uses": f"{ACTION}@{sha}", "with": {"app-id": 1, "repositories": "x"}},
            {"name": "typo", "uses": f"{ACTION}@bcd2ba49218906704ec6b1aa796996da409d3eb1",
             "with": {"permission-actions": "read"}},
            {"name": "fine", "uses": f"{ACTION}@{sha}", "with": {"app-id": 1, "permission-actions": "read"}}]}}}
        got, _ = problems("w.yml", doc)
        self.assertEqual(len(got), 4, got)  # vars: undeclared input and no permission; none; typo
        self.assertTrue(any("`permission-actions-variables` is not an input" in p for p in got))
        self.assertTrue(any("w.yml: none: names no permission" in p for p in got))
        self.assertTrue(any("w.yml: typo: pinned to bcd2ba49218906704ec6b1aa" in p for p in got))


_LEVEL = {"read": 1, "write": 2, "admin": 3}
# What an App's installation is granted (GET /apps/SLUG, 2026-12-04), keyed by the vars.* that names its id. A mint
# that asks for more is refused with HTTP 422 "The level of access for permissions requested are not granted to
# this installation" (cmux#44292's ui proof status: the routing App asked statuses: write, granted read). A grant that
# changes in the App's settings changes here too.
GRANTED = {
    "GLAEDA_ROUTE_APP_ID": {
        "actions": "write", "actions-variables": "write", "administration": "write", "checks": "read",
        "contents": "write", "issues": "write", "metadata": "read", "organization-hooks": "write",
        "pull-requests": "write", "repository-hooks": "write", "statuses": "read", "workflows": "write",
        "organization-self-hosted-runners": "write"},
}


def over_grant(name: str, doc) -> list[str]:
    """Steps whose app-id names exactly one App in GRANTED (no `||` fallback to another) and ask a permission
    above that App's grant."""
    out = []
    for step in app_token_steps(doc):
        app = str((step.get("with") or {}).get("app-id") or "")
        for var, granted in GRANTED.items():
            if app.replace(" ", "") != "${{vars.%s}}" % var:
                continue
            for key, level in (step.get("with") or {}).items():
                if not key.startswith("permission-"):
                    continue
                perm = key[len("permission-"):]
                if _LEVEL.get(str(level), 9) > _LEVEL.get(granted.get(perm, ""), 0):
                    out.append(f"{name}: {step.get('name') or step.get('id')}: asks {perm}: {level}, but {var}'s "
                               f"App is granted {granted.get(perm, 'nothing')}; the mint answers 422")
    return out


class GrantedOnly(unittest.TestCase):
    def test_no_mint_asks_an_app_for_more_than_it_is_granted(self):
        found = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            found += over_grant(path.name, _safe_load_yaml(path.read_text(encoding="utf-8")))
        self.assertEqual(found, [])

    def test_the_detector_catches_the_ui_proof_status_shape(self):
        sha = next(iter(DECLARED))
        doc = {"jobs": {"a": {"steps": [
            {"name": "route", "uses": f"{ACTION}@{sha}",
             "with": {"app-id": "${{ vars.GLAEDA_ROUTE_APP_ID }}", "permission-statuses": "write"}},
            {"name": "read", "uses": f"{ACTION}@{sha}",
             "with": {"app-id": "${{ vars.GLAEDA_ROUTE_APP_ID }}", "permission-statuses": "read"}},
            {"name": "bot first", "uses": f"{ACTION}@{sha}",
             "with": {"app-id": "${{ vars.CMUX_BOT_APP_ID || vars.GLAEDA_ROUTE_APP_ID }}",
                      "permission-statuses": "write"}}]}}}
        got = over_grant("w.yml", doc)
        self.assertEqual(len(got), 1, got)
        self.assertIn("w.yml: route: asks statuses: write", got[0])


if __name__ == "__main__":
    unittest.main()
