#!/usr/bin/env python3
"""The fleet controller's address for scripts outside scripts/ci, or a loud failure when this host names none.

cmux is public, so no script may carry the controller's tailnet address as its default (cmux#85273 replaced it with
a documentation placeholder, which reaches nothing). This reads the address from what a host already carries, in
scripts/ci/fleet_config.py's order: CMUX_CI_CONTROLLER or CMUX_FLEET_CONTROLLER, a fleet worker's
/etc/cmux-ci/worker.env, the fleet client's client.json, the fleet registry. With none of them it fails with a
message that names what to set, instead of falling back to an address that answers nothing.

  fleet_controller.py     print the controller URL, or exit 2 with the reason (for shell callers)
"""
from __future__ import annotations

import importlib.util
import os
import sys
from pathlib import Path

MISSING = ("no fleet controller is configured on this host: set CMUX_CI_CONTROLLER (or CMUX_FLEET_CONTROLLER) "
           "to its URL, or install the cmux fleet client (cmux-ci), which writes "
           "~/.local/share/cmux-fleet-client/client.json")


class NoController(OSError):
    """No environment variable, worker config, client config or registry names the fleet controller."""


def _fleet_config():
    path = Path(__file__).resolve().parent.parent / "ci" / "fleet_config.py"
    spec = importlib.util.spec_from_file_location("cmux_fleet_config", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


CONFIG = _fleet_config()


def controller(environ=os.environ) -> str:
    """The controller URL with no trailing slash. Raises NoController when nothing on this host names one."""
    url = (CONFIG.from_env(environ) or CONFIG.from_worker_env() or CONFIG.from_client(environ)
           or CONFIG.from_registry(environ))
    if not url:
        raise NoController(MISSING)
    return url.rstrip("/")


def main(environ=os.environ) -> int:
    try:
        print(controller(environ))
    except NoController as error:
        print(f"fleet_controller: {error}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
