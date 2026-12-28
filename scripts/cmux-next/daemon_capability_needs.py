#!/usr/bin/env python3
"""Which daemon capabilities a cmux-next app needs its bundled cmux-tui to advertise statically.

One answer for both checks that judge a cmux-tui tree against an app:
- check-daemon-capabilities.sh --static-only (the bundle step, on the installed binary's
  daemon-capabilities.json manifest: `manifest` below), and
- scripts/ci/nightly_fallback_covers.py (the nightly's resolver and the nightly-next tick, through
  scripts/cmux-next/fallback-tree-fits.sh, from git before any build).
They had two copies of the rule: the bundle check left out RUNTIME_ONLY, the git check did not, so a
tree the bundle accepts could be refused at resolve time and the other way round.

`needed` is the app's `required` and `optional` lists (plans/cmux-next/daemon-capabilities.json) less
RUNTIME_ONLY: the capabilities `identify_capabilities` in cmux-tui-core's server/capabilities.rs adds
at daemon startup, which the static manifest never lists (the daemon integration lane covers them).
tests/test_cmux_next_static_capability_runtime_only.py fails when identify_capabilities adds one the
app lists and RUNTIME_ONLY misses.

Usage: daemon_capability_needs.py manifest MANIFEST_JSON APP_CAPABILITIES_JSON
Exit 0: the manifest's cmuxTui list serves every needed capability; 1: it misses one or has none.
"""
from __future__ import annotations

import json
import sys

RUNTIME_ONLY = frozenset({
    "agent-inventory-watch-admission-v1", "agent-inventory-watch-v1",
    "agent-session-attach-v1", "agent-session-attention-v1", "agent-session-btw-v1", "agent-session-host-call-v1", "agent-session-children-v1", "agent-session-content-v1", "agent-session-context-v1", "agent-session-folders-v1", "agent-session-fork-v1", "agent-session-fork-live-v1", "agent-session-login-v1", "agent-session-login-machine-v1", "agent-session-login-settings-v1", "agent-session-observe-v1", "agent-session-page-bytes-v1",
    "agent-session-member-v1", "agent-session-queue-decision-v1", "agent-session-steer-v1",
    "agent-session-presence-v1", "agent-session-settings-v1", "agent-session-share-events-v1", "agent-session-side-v1", "agent-session-start-claude-team-route-v1", "agent-session-start-keyed-reason-v1", "agent-session-start-v1",
    "agent-session-start-vm-kind-v1", "agent-session-start-model-v1", "agent-session-start-permission-mode-v1", "agent-session-start-mode-v1", "agent-session-start-no-cwd-v1", "agent-session-trust-v1", "agent-session-trust-vm-kind-v1", "agent-session-visible-v1",
    "cloud-attachments-v1", "cloud-chief-live-v1",
    "cloud-conversation-runs-v1", "cloud-conversation-typing-v1", "cloud-conversations-v1",
    "cloud-host-replica-v1", "cloud-selfhost-v1", "history-v1", "terminal-reaper-active-v1",
    "ws-listen-v1", "ws-listen-origins-v1",
})


def needed(app: dict) -> set[str]:
    """The capabilities the app (a parsed daemon-capabilities.json) needs in the static manifest."""
    return (set(app.get("required", [])) | set(app.get("optional", []))) - RUNTIME_ONLY


def check_manifest(manifest_path: str, app_path: str) -> int:
    with open(manifest_path, encoding="utf-8") as handle:
        manifest = json.load(handle)
    served = set(manifest.get("cmuxTui") or [])
    if not served:
        print(f"check-daemon-capabilities: {manifest_path} has no cmuxTui capability list", file=sys.stderr)
        return 1
    with open(app_path, encoding="utf-8") as handle:
        need = needed(json.load(handle))
    missing = sorted(need - served)
    if missing:
        print("check-daemon-capabilities: the bundled static capability manifest is missing " + ", ".join(missing),
              file=sys.stderr)
        return 1
    print(f"check-daemon-capabilities: static bundled manifest serves all {len(need)} needed capabilities "
          f"({len(served)} served)")
    return 0


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[0] != "manifest":
        print("usage: daemon_capability_needs.py manifest MANIFEST_JSON APP_CAPABILITIES_JSON", file=sys.stderr)
        return 2
    return check_manifest(argv[1], argv[2])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
