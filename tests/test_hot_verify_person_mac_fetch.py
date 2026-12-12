#!/usr/bin/env python3
"""On a person's own Mac (the fleet registry's role leo-mac, attended or leo-apps) hot-verify's fetch into a checkout
is the light one and says so in one warning line; elsewhere it is unchanged. Never a refusal.

A `--source pr:N` fetch into a person's checkout ran for minutes at GBs of RSS on a loaded laptop.
"""
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load():
    hv = sys.modules.get("hot_verify")  # one module object per file (tests/test_script_module_loads.py)
    if hv is None:
        spec = importlib.util.spec_from_file_location("hot_verify", ROOT / "scripts/cmux-next/hot-verify.py")
        hv = importlib.util.module_from_spec(spec)
        sys.modules["hot_verify"] = hv
        spec.loader.exec_module(hv)
    return hv


class PersonMacFetch(unittest.TestCase):
    def test_a_person_mac_fetch_is_light_and_warns_once_elsewhere_unchanged(self) -> None:
        main()


def main() -> int:
    hv = load()
    reg = {"machines": {"newmac": {"hostnames": ["Someones-MBP.local"], "aliases": ["mbp2"]},
                        "sharedmac": {"roles": ["attended"]}, "fleetmac": {"roles": ["capture"]}},
           "role_holders": {"leo-mac": ["newmac"]}}
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "fleet-registry.json"
        path.write_text(json.dumps(reg))
        with mock.patch.object(hv, "fleet_registry_paths", return_value=[path]):
            hv._PERSON_MAC.clear()
            for name in ("newmac", "Someones-MBP.local", "mbp2", "sharedmac"):
                assert hv.person_mac(name), name
            assert hv.person_mac("fleetmac") is None
            assert hv.person_mac("unlisted-host") is None

            for host, light in (("Someones-MBP.local", True), ("fleetmac", False)):
                hv._PERSON_MAC.clear()
                calls = []

                def fake_git(repo, *args, **kw):
                    calls.append(args)
                    return "x" if args[:1] == ("rev-parse",) else ""

                err = io.StringIO()
                with mock.patch.object(hv.socket, "gethostname", return_value=host), \
                        mock.patch.object(hv, "git", side_effect=fake_git), \
                        mock.patch.object(hv, "fetch_remotes", return_value=["origin"]), redirect_stderr(err):
                    hv.fetch_upstream(Path("/r"), "+refs/pull/81136/head:refs/hot-verify/pr-81136")
                    hv.fetch_upstream(Path("/r"), "+refs/pull/81137/head:refs/hot-verify/pr-81137")
                fetches = [c for c in calls if "fetch" in c]
                assert len(fetches) == 2, calls
                for fetch in fetches:
                    assert ("pack.threads=1" in fetch) is light, fetch
                    assert ("--negotiation-tip=refs/remotes/origin/feat-cmux-next" in fetch) is light, fetch
                    assert fetch[-1].startswith("+refs/pull/"), fetch
                warned = err.getvalue().count("person's Mac")
                assert warned == (1 if light else 0), err.getvalue()
    hv._PERSON_MAC.clear()
    return 0


if __name__ == "__main__":
    unittest.main()
