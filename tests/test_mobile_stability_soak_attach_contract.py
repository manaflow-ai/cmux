#!/usr/bin/env python3
"""Behavioral contract tests for the mobile simulator soak."""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "mobile-stability-soak" / "mobile-soak.py"
TEST_BUNDLE_ID = "dev.cmux.ios.contract-test"
ISOLATED_ENV = ("SIMULATOR_ID", "MOBILE_APP_BUNDLE_ID", "MOBILE_ATTACH_URL_SCHEME")


def load_mobile_soak_module():
    previous_env = {name: os.environ.get(name) for name in ISOLATED_ENV}
    os.environ["SIMULATOR_ID"] = "mobile-soak-contract-test"
    os.environ["MOBILE_APP_BUNDLE_ID"] = TEST_BUNDLE_ID
    os.environ.pop("MOBILE_ATTACH_URL_SCHEME", None)
    try:
        spec = importlib.util.spec_from_file_location("mobile_soak_contract", SCRIPT)
        assert spec and spec.loader
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    finally:
        for name, value in previous_env.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value
    module.external_ticket_path = ""
    module.attach_route_id = "debug_loopback"
    module.attach_route_kind = ""
    return module


def test_create_ticket_requests_simulator_injection_url_contract() -> None:
    mobile_soak = load_mobile_soak_module()
    observed_params = None
    ticket = {
        "version": 1,
        "workspaceID": "workspace-test",
        "auth_token": "token-test",
        "routes": [
            {
                "id": "debug_loopback",
                "kind": "debug_loopback",
                "endpoint": {"host": "127.0.0.1", "port": 58465},
            }
        ],
    }

    def fake_cmux_rpc(method, params):
        nonlocal observed_params
        assert method == "mobile.attach_ticket.create"
        observed_params = params
        payload = {"ticket": ticket}
        if params.get("target") == "simulator_injection":
            payload["attach_url"] = mobile_soak.attach_url_for_ticket(ticket)
        return payload

    mobile_soak.cmux_rpc = fake_cmux_rpc

    created = mobile_soak.create_ticket("workspace-test")

    assert observed_params == {
        "ttl_seconds": mobile_soak.ticket_ttl_seconds,
        "target": "simulator_injection",
        "workspace_id": "workspace-test",
    }
    assert created["workspace_id"] == "workspace-test"
    assert created["host"] == "127.0.0.1"
    assert created["port"] == 58465
    assert created["attach_url"].startswith(f"cmux-ios-{TEST_BUNDLE_ID}://attach?v=1&payload=")
    assert not created["attach_url"].startswith("cmux-ios-dev://")


if __name__ == "__main__":
    test_create_ticket_requests_simulator_injection_url_contract()
