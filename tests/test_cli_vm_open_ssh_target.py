#!/usr/bin/env python3
"""`cmux vm open` must accept the ssh machine ids that `cmux surface ls` prints.

A machine reached over ssh is addressed as `ssh:<hex>` (see SurfaceMachineID),
and `cmux surface ls` / `cmux vm tree` print that id. The colon after `ssh` is
part of the machine id, not the start of a `:desktop` / `:port/<n>` selector,
so `ssh:<hex>/<workspace>/<terminal>[/<tab>]` has to parse like any other tree
address. The built CLI runs against a fake socket that plays the app's
`surface.catalog` / `surface.project` side, so the assertions are on the
requests the CLI sends, not on a live ssh link.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest

from fake_socket_env import cli_environment
from test_cli_vm_open_device_target import DeviceOpenSocket

SSH = "ssh:9f2c41d07ab35e68"
REMOTE_WORKSPACE = "ws_41d0c7e2a9b3"
TERMINAL = "term_51c8517fa86d8"
TAB = "tab_7c1e02b4d9aa"
LOCAL_WORKSPACE = "35623490-556B-4918-8529-C2621348A870"
RESOURCE = f"{SSH}/terminal/{TERMINAL}"

WORKSPACE_ROW = {"focused": False, "id": REMOTE_WORKSPACE, "index": 0, "name": "main"}
CATALOG = {
    "cloud_states": {},
    "projections": [],
    "machines": [
        {
            "id": SSH,
            "kind": "ssh",
            "link_state": "connected",
            "local": False,
            "name": "devbox",
            "remote_workspaces": [WORKSPACE_ROW],
        }
    ],
    "resources": [
        {
            "id": RESOURCE,
            "key": TERMINAL,
            "kind": "terminal",
            "machine": SSH,
            "title": "~",
            "detail": "/home/dev",
            "open": False,
            "open_surface_ids": [],
            "open_workspace_ids": [],
            "remote_workspace": WORKSPACE_ROW,
            "remote_views": [
                {"focused": False, "index": 0, "tab_id": TAB, "workspace": WORKSPACE_ROW}
            ],
        }
    ],
}
PROJECTED = {
    "panel_id": "80D1B122-F887-4A44-9E15-4D6FDFA12C4D",
    "surface_id": "80D1B122-F887-4A44-9E15-4D6FDFA12C4D",
    "workspace_id": LOCAL_WORKSPACE,
    "resource": RESOURCE,
    "remote_workspace_id": REMOTE_WORKSPACE,
    "remote_tab_id": TAB,
    "reused": False,
}


class SSHOpenSocket(DeviceOpenSocket):
    """The device fake socket, answering for an ssh machine instead."""

    def result(self, request: dict) -> dict:
        method = request.get("method")
        if method == "surface.catalog":
            return CATALOG
        if method == "surface.project":
            return PROJECTED
        return {}

    def params(self, method: str) -> list[dict]:
        return [request.get("params") or {} for request in self.requests if request.get("method") == method]


class VMOpenSSHTargetTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.cli = os.environ.get("CMUX_CLI_BIN", "")
        if not cls.cli or not os.access(cls.cli, os.X_OK):
            raise RuntimeError("Set CMUX_CLI_BIN to the built CLI")

    def run_cli(self, path: str, args: list[str]) -> subprocess.CompletedProcess[str]:
        # The bare-machine path reads device and helper state under the home
        # directory before it talks to the socket, so the CLI gets an empty one.
        with tempfile.TemporaryDirectory(prefix="vm-open-ssh-home-") as home:
            environment = {
                key: value
                for key, value in cli_environment(path, home=home).items()
                if key in ("CMUX_SOCKET_PATH", "CMUX_SOCKET", "CMUX_CLI_SENTRY_DISABLED") or not key.startswith("CMUX")
            }
            environment.update({"AppleLanguages": "(en)", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"})
            return subprocess.run(
                [self.cli, "--socket", path, *args],
                env=environment, stdin=subprocess.DEVNULL,
                capture_output=True, text=True, timeout=30, check=False,
            )

    def assert_projected(self, server: SSHOpenSocket, completed: subprocess.CompletedProcess[str]) -> dict:
        self.assertEqual(
            completed.returncode, 0,
            f"vm open rejected the ssh address\nstdout: {completed.stdout}\nstderr: {completed.stderr}",
        )
        self.assertNotIn("Usage:", completed.stderr)
        catalog_machines = [params.get("machine") for params in server.params("surface.catalog")]
        self.assertIn(SSH, catalog_machines, f"catalog was not asked for the ssh machine: {server.requests}")
        projected = server.params("surface.project")
        self.assertEqual(len(projected), 1, f"expected one surface.project call: {server.requests}")
        params = projected[0]
        self.assertEqual(params.get("resource"), RESOURCE)
        self.assertEqual(params.get("remote_workspace_id"), REMOTE_WORKSPACE)
        self.assertEqual(params.get("workspace_id"), LOCAL_WORKSPACE)
        return params

    def test_terminal_address_with_tab_opens_the_ssh_terminal(self) -> None:
        target = f"{SSH}/{REMOTE_WORKSPACE}/{TERMINAL}/{TAB}"
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", target, "--workspace", LOCAL_WORKSPACE])
            params = self.assert_projected(server, completed)
        self.assertEqual(params.get("remote_tab_id"), TAB)

    def test_terminal_address_without_tab_opens_the_ssh_terminal(self) -> None:
        # The second form from the report: ssh:<hex>/<workspace>/<term_id>.
        target = f"{SSH}/{REMOTE_WORKSPACE}/{TERMINAL}"
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", target, "--workspace", LOCAL_WORKSPACE])
            self.assert_projected(server, completed)

    def test_workspace_address_opens_its_terminal(self) -> None:
        target = f"{SSH}/main"
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", target, "--workspace", LOCAL_WORKSPACE])
            self.assert_projected(server, completed)

    def test_bare_machine_with_print_is_not_a_usage_error(self) -> None:
        # The first form from the report. A bare machine is the shell path; the
        # fake socket has no shell to hand back, so the only claim here is that
        # the whole id reached the attach request as one machine.
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", SSH, "--print"])
            self.assertNotIn("Usage: cmux vm open", completed.stderr, completed.stderr)
            attached = [params.get("id") for params in server.params("vm.cmux_remote_info")]
        self.assertEqual(attached, [SSH])

    def test_port_selector_still_splits_after_the_ssh_id(self) -> None:
        # Parse only: the selector is split off after the ssh id. Whether the
        # app can forward a port for an ssh machine is not claimed here.
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", f"{SSH}:port/3000", "--print"])
            self.assertNotIn("Usage:", completed.stderr, completed.stderr)
            ports = server.params("vm.open_port")
        self.assertEqual([(params.get("id"), params.get("port")) for params in ports], [(SSH, 3000)])

    def test_unknown_selector_after_the_ssh_id_is_still_a_usage_error(self) -> None:
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", f"{SSH}:nope"])
            self.assertNotEqual(completed.returncode, 0)
            self.assertIn("Usage: cmux vm open", completed.stderr)
            self.assertEqual(server.params("surface.catalog") + server.params("surface.project"), [])

    def test_cloud_machine_named_ssh_keeps_its_selectors(self) -> None:
        # `ssh:` starts an ssh id only when a digest follows. A cloud machine
        # that is itself called `ssh` still takes `:desktop` and `:port/<n>`.
        with SSHOpenSocket() as server:
            self.run_cli(server.path, ["vm", "open", "ssh:desktop"])
            desktops = [params.get("id") for params in server.params("vm.desktop_open")]
        self.assertEqual(desktops, ["ssh"])
        with SSHOpenSocket() as server:
            self.run_cli(server.path, ["vm", "open", "ssh:port/3000", "--print"])
            ports = server.params("vm.open_port")
        self.assertEqual([(params.get("id"), params.get("port")) for params in ports], [("ssh", 3000)])

    def test_ssh_prefix_without_an_id_is_a_usage_error(self) -> None:
        for target in ("ssh:", "ssh:/main"):
            with self.subTest(target=target), SSHOpenSocket() as server:
                completed = self.run_cli(server.path, ["vm", "open", target])
                self.assertNotEqual(completed.returncode, 0)
                self.assertIn("Usage: cmux vm open", completed.stderr)
                self.assertEqual(server.requests, [])

    def test_unknown_terminal_on_the_ssh_machine_is_reported_not_a_usage_error(self) -> None:
        target = f"{SSH}/{REMOTE_WORKSPACE}/term_deadbeef"
        with SSHOpenSocket() as server:
            completed = self.run_cli(server.path, ["vm", "open", target, "--workspace", LOCAL_WORKSPACE])
            self.assertNotEqual(completed.returncode, 0)
            self.assertNotIn("Usage:", completed.stderr, completed.stderr)
            self.assertIn("term_deadbeef", completed.stderr)
            self.assertEqual(server.params("surface.project"), [])


if __name__ == "__main__":
    unittest.main()
