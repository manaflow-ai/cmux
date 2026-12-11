#!/usr/bin/env python3
"""Fleet facts (the controller's address, host names), read at run time from the private config a host already carries.

The CI scripts used to write the controller's tailnet address into their source as the default when no environment
variable named one. cmux is public, and the published scripts may name no fleet address (cmux-infra's public_scan.py
refuses them), so the default is read here instead, in this order:

1. CMUX_CI_CONTROLLER or CMUX_FLEET_CONTROLLER in the environment (a fleet step's worker sets the first; workflows
   pass vars.CMUX_FLEET_CONTROLLER as either);
2. CMUX_CI_CONTROLLER in a fleet worker's /etc/cmux-ci/worker.env;
3. the fleet client's client.json (`controller`), which the cmux-fleet-client install writes;
4. the fleet registry's `controller_api.url` (FLEET_REGISTRY, else the ws-sync deploy copy, else a leo-workspace
   checkout in ~/Projects);
5. the controller's public listener (PUBLIC), which answers from anywhere.

Each caller keeps its own environment variables first; this is only what used to be the literal behind them.

Host names come from the same registry (registry_machines): names() is every machine name, personal_hosts() the
machines whose owner is Leo (his own Macs take no builds). With no registry readable both are empty.

  fleet_config.py     print the controller default (for shell callers)
"""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path

PUBLIC = "https://gh-events.cmux.com"  # the controller's public listener (hq build-fleet/cmd/controller)
CLIENT_JSON = Path(".local/share/cmux-fleet-client/client.json")
WORKER_ENV = Path("/etc/cmux-ci/worker.env")
ENV_NAMES = ("CMUX_CI_CONTROLLER", "CMUX_FLEET_CONTROLLER")
REGISTRY_PATHS = (Path(".local/share/ws-sync/deploy/machines/fleet-registry.json"),
                  Path("Projects/leo-workspace/machines/fleet-registry.json"))


def _home(environ) -> Path:
    return Path(environ.get("HOME") or Path.home())


def from_env(environ=os.environ) -> str:
    for name in ENV_NAMES:
        value = (environ.get(name) or "").strip()
        if value.startswith(("http://", "https://")):
            return value
    return ""


def from_worker_env(path: Path | None = None) -> str:
    try:
        for line in (WORKER_ENV if path is None else path).read_text().splitlines():
            if line.startswith("CMUX_CI_CONTROLLER="):
                value = line.split("=", 1)[1].strip().strip('"')
                if value.startswith(("http://", "https://")):
                    return value
    except OSError:
        pass
    return ""


def from_client(environ=os.environ) -> str:
    try:
        return str(json.loads((_home(environ) / CLIENT_JSON).read_text()).get("controller") or "").strip()
    except (OSError, ValueError, AttributeError):
        return ""


def registry_machines(environ=os.environ) -> dict:
    """The fleet registry's `machines` (FLEET_REGISTRY, else the ws-sync deploy copy, else ~/Projects), or {}."""
    home = _home(environ)
    named = (environ.get("FLEET_REGISTRY") or "").strip()
    for path in ([Path(named)] if named else []) + [home / p for p in REGISTRY_PATHS]:
        try:
            machines = json.loads(path.read_text()).get("machines")
        except (OSError, ValueError, AttributeError):
            continue
        if isinstance(machines, dict):
            return machines
    return {}


def names(environ=os.environ) -> frozenset[str]:
    return frozenset(registry_machines(environ))


def personal_hosts(environ=os.environ) -> frozenset[str]:
    return frozenset(name for name, entry in registry_machines(environ).items()
                     if isinstance(entry, dict) and entry.get("owner") == "leo")


def from_registry(environ=os.environ) -> str:
    for entry in registry_machines(environ).values():
        api = entry.get("controller_api") if isinstance(entry, dict) else None
        url = str(api.get("url") or "").strip() if isinstance(api, dict) else ""
        if url.startswith(("http://", "https://")):
            return url
    return ""


def controller(environ=os.environ) -> str:
    """The controller URL with no trailing slash, from the first source above that names one."""
    return (from_env(environ) or from_worker_env() or from_client(environ) or from_registry(environ)
            or PUBLIC).rstrip("/")


if __name__ == "__main__":
    print(controller())
    sys.exit(0)
