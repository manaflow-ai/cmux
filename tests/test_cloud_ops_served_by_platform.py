#!/usr/bin/env python3
"""scripts/ci/cloud_ops_served_by_platform.py's readers on fixtures, and its wiring.

The real comparison needs a cmux-platform checkout; cloud-ops-served-by-platform.yml runs it. Here:
a client op the fixture platform lacks fails, an op in AHEAD_WITH_FALLBACK passes until the platform
defines it, and every op definition shape the platform writes today is read.
"""

from __future__ import annotations

import json
import sys
import tempfile
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import cloud_ops_served_by_platform as guard  # noqa: E402

PLATFORM_TS = '''
export const CloudMachinePlaceOp = cloudMutation(
  "cloud.machine.place",
  "money",
)
export const CloudMachineGet = cloudRead("cloud.machine.get", Schema.Struct({}))
export const CloudVmSelfGet = vmDef("cloud.vm.self.get", "read")
export const Link = def({
  name: "cloud.machine.link_token", owner: "cloud:CloudDO",
})
const notAnOp = reject("cloud.machine.not_found", "no such machine")
'''


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def fixture(base: Path, *, catalog_ops: list[str], served: list[str], rust: str) -> tuple[Path, Path]:
    client = base / "cmux"
    write(client / "backend/catalog/cloud-operations.json",
          json.dumps({"operations": {op: {} for op in catalog_ops + ["feed.list"]}}))
    write(client / "first-party-apps/cloud/cmux-app.v2.json", json.dumps({"serves": {"ops": served}}))
    write(client / "cmux-tui/crates/start/src/flow.rs", rust)
    write(client / "cmux-tui/crates/start/src/flow_tests.rs", 'const OP: &str = "cloud.only.in_a_test";\n')
    platform = base / "platform"
    write(platform / "src/server/cloud/domain/Ops.ts", PLATFORM_TS)
    write(platform / "src/server/cloud/domain/Ops.test.ts", 'cloudMutation("cloud.machine.test_only")\n')
    return client, platform


def check(failures: list[str], cond: bool, what: str) -> None:
    if not cond:
        failures.append(what)


def main() -> int:
    failures: list[str] = []
    # The fixture checks run with the real allow list empty: a real entry (cmux#76665 added cloud.machine.place)
    # must not change what the readers report on the fixtures.
    with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(guard.AHEAD_WITH_FALLBACK, clear=True):
        base = Path(tmp)
        client, platform = fixture(
            base,
            catalog_ops=["cloud.machine.get"],
            served=["cloud.machine.place"],
            rust='pub const PLACE_OP: &str = "cloud.machine.place";\n'
                 'impl Op for X { const NAME: &\'static str = "cloud.machine.unshipped"; }\n',
        )
        served = guard.platform_ops(platform)
        check(failures, served == {"cloud.machine.place", "cloud.machine.get", "cloud.vm.self.get",
                                   "cloud.machine.link_token"}, f"platform reader read {sorted(served)}")
        ops = guard.client_ops(client)
        check(failures, "cloud.only.in_a_test" not in ops, "a test file's op counted as a client op")
        check(failures, "feed.list" not in ops, "a non-cloud catalog op counted")
        check(failures, ops.get("cloud.machine.unshipped", "").endswith("flow.rs:2"),
              f"hand-written impl Op NAME not read: {ops}")
        found = guard.problems(ops, served)
        check(failures, found == ["cloud.machine.unshipped (cmux-tui/crates/start/src/flow.rs:2) is not an op "
                                  "cmux-platform defines"], f"problems: {found}")

        # The 2026-12-01 shape: the client names place, the server lacks it.
        check(failures, any(p.startswith("cloud.machine.place ")
                            for p in guard.problems(ops, served - {"cloud.machine.place"})),
              "a client op missing from the platform passed")

        # Ahead with a fallback passes; once the platform ships it, the stale line fails.
        saved = dict(guard.AHEAD_WITH_FALLBACK)
        try:
            guard.AHEAD_WITH_FALLBACK.clear()
            guard.AHEAD_WITH_FALLBACK["cloud.machine.unshipped"] = "fixture fallback"
            check(failures, guard.problems(ops, served) == [], "an allowed ahead op failed")
            stale = guard.problems(ops, served | {"cloud.machine.unshipped"})
            check(failures, len(stale) == 1 and "remove the line" in stale[0], f"stale allow line passed: {stale}")
        finally:
            guard.AHEAD_WITH_FALLBACK.clear()
            guard.AHEAD_WITH_FALLBACK.update(saved)

    # The client's copy of the platform's spec: what differs is said, and only said.
    with tempfile.TemporaryDirectory() as tmp:
        client, platform = Path(tmp) / "cmux", Path(tmp) / "platform"

        def spec(base: Path, size: str, *more: str) -> None:
            answer = {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Machine"}}}}
            op = {"tags": ["Machines"], "responses": {"200": answer, "404": {"description": base.name}}}
            other = {"tags": ["Billing"], "responses": {}}
            write(base, json.dumps({"paths": {"/v1/billing": {"get": other}, **{p: {"get": op} for p in ("/v1/a", *more)}},
                                    "components": {"schemas": {"Machine": {"properties": {"size": {"type": size}}}}}}))

        ours, theirs = client / guard.CLIENT_SPEC / "openapi.json", platform / "openapi.json"
        write(ours.with_name("tags.txt"), "# the groups\nMachines\n")
        spec(ours, "string")
        check(failures, "not compared" in (guard.spec_behind(client, platform) or ""), "a missing spec said nothing")
        spec(theirs, "string")
        check(failures, guard.spec_behind(client, platform) is None, "the same spec with other refusals was called behind")
        spec(theirs, "string", "/v1/secret-new-route")
        said = guard.spec_behind(client, platform) or ""
        check(failures, "1 routes missing here" in said and "secret-new-route" not in said, f"a new route: {said}")
        spec(theirs, "integer")
        said = guard.spec_behind(client, platform) or ""
        check(failures, "changed (1): GET /v1/a" in said, f"a schema the answer reaches changed: {said}")

    # Every allowed op names its fallback, and the workflow runs the script against a platform checkout.
    for op, why in guard.AHEAD_WITH_FALLBACK.items():
        check(failures, op.startswith("cloud.") and len(why) > 20, f"{op}: AHEAD_WITH_FALLBACK needs its reason")
    workflow = (ROOT / ".github/workflows/cloud-ops-served-by-platform.yml").read_text(encoding="utf-8")
    check(failures, "repository: manaflow-ai/cmux-platform" in workflow
          and "scripts/ci/cloud_ops_served_by_platform.py --platform" in workflow,
          "cloud-ops-served-by-platform.yml no longer runs the script on a cmux-platform checkout")
    check(failures, "tests/test_cloud_ops_served_by_platform.py" in workflow,
          "cloud-ops-served-by-platform.yml no longer runs this test")

    for f in failures:
        print(f"FAIL: {f}")
    print("ok" if not failures else f"{len(failures)} failures")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
