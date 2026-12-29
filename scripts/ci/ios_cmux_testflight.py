#!/usr/bin/env python3
"""Version, build number and hand-off of cmux-next's continuous TestFlight builds of the plain cmux record.

.github/workflows/ios-cmux-testflight.yml builds each feat-cmux-next head that cmux INTERNAL builds, with the
AppStore configuration (bundle com.cmux.app, App Store Connect app 6783338052 "cmux": the bundle id,
entitlements and feature flags the App Store build ships), and hands it to that record's internal TestFlight
group. Aziz, 2026-12-05: "set up the `cmux` (plain, not INTERNAL) to now receive cmux next builds in the same
way that INTERNAL receives them. This will allow us to verify everything works in the prod bundle id and
entitlements etc."

The rule: these builds are the newest TestFlight build of the record (TestFlight lists the highest version
first, then the highest build number), and they never get in the way of an App Store upload
(ios-appstore-next-review.yml on rc/cnx-ios-appstore-review, which picks yyyymmddHHMMSS build numbers by hand):

- Marketing version: one patch above the highest version anything else holds on the record: the AppStore
  configuration's MARKETING_VERSION and the base MARKETING_VERSION (cmux INTERNAL's) in
  cmux-next-ios/project.yml, every App Store version whatever its state, and every TestFlight train with a
  build another lane uploaded (an all-digit build number). The record keeps the retired app's train 1.2.0 above
  the App Store version 1.0.0, so these builds are 1.2.1 (2026-12-05: a 1.0.1 build sat under 1.2.0 and
  TestFlight showed the old app first). This lane's own train counts only as itself, so the version holds
  until something else moves above it. App Store Connect orders build numbers within one train, so a train of
  their own means a build of this lane never refuses an App Store upload's hand-picked lower number, and an
  App Store version's build picker never lists them.
- Build number: the UTC time yyyymmddHHMMSS (or one second above the record's newest build, if that is
  later), then `.1`, e.g. 20261205031500.1 (16 characters; App Store Connect allows 18). testflight-build.sh
  floors an all-digit build on the record's all-digit builds, which a dotted number never is, and a dotted
  build on its own train's builds, so neither lane's floor counts the other's builds; TestFlight compares the
  parts in order, so both lanes still sort by time.

    ios_cmux_testflight.py stamp --project-yml cmux-next-ios/project.yml
        writes marketing= and build_number= to $GITHUB_OUTPUT (read only: App Store Connect lists)
    ios_cmux_testflight.py distribute --build-number N --group "cmux-next continuous"
        after the upload processed: the build's export compliance (usesNonExemptEncryption false, set when
        App Store Connect left it empty) and its internal group, both read back. Refuses a group that is not
        internal: these builds never reach external testers or Beta App Review.

Credentials: ASC_KEY_ID, ASC_ISSUER_ID and ASC_PRIVATE_KEY_PATH. Prints no secret.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import importlib.util
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

CI = Path(__file__).resolve().parent
sys.path.insert(0, str(CI))
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_ASC_POOL = deadline_http.ConnectionPool(max_per_host=4)

APP_ID = "6783338052"  # App Store Connect "cmux", com.cmux.app
BUNDLE_ID = "com.cmux.app"
LANE_SUFFIX = ".1"  # this lane's build numbers: <yyyymmddHHMMSS>.1
GROUP = "cmux-next continuous"  # the record's internal TestFlight group for these builds
API = "https://api.appstoreconnect.apple.com"
VERSION = re.compile(r"^\d+\.\d+(\.\d+)?$")
BUILD = re.compile(r"^(\d+)(\.\d+)?$")
# buildBetaDetail.internalBuildState of a build internal testers can install.
TESTABLE = frozenset({"READY_FOR_BETA_TESTING", "IN_BETA_TESTING"})


def parse(version: str) -> tuple[int, int, int]:
    if not VERSION.match(version or ""):
        raise ValueError(f"marketing version {version!r} is not X.Y.Z")
    parts = [int(p) for p in version.split(".")]
    return tuple((parts + [0])[:3])  # type: ignore[return-value]


def show(version: tuple[int, int, int]) -> str:
    return ".".join(map(str, version))


def appstore_marketing(project_yml: str) -> str:
    """The AppStore configuration's MARKETING_VERSION (`settings: configs: AppStore:` in project.yml)."""
    inside = False
    for line in project_yml.splitlines():
        if line == "    AppStore:":
            inside = True
            continue
        if inside:
            indent = len(line) - len(line.lstrip(" "))
            if line.strip() and indent <= 4:
                break
            match = re.match(r"^      MARKETING_VERSION:\s*(\S+)", line)
            if match:
                return match.group(1)
    raise ValueError("project.yml's AppStore configuration sets no MARKETING_VERSION")


def internal_marketing(project_yml: str) -> str | None:
    """project.yml's base MARKETING_VERSION (`settings: base:`, what cmux INTERNAL ships), as testflight-build.sh
    reads it."""
    match = re.search(r"^    MARKETING_VERSION:\s*(\S+)", project_yml, re.M)
    return match.group(1) if match else None


def lane_build(number: str) -> bool:
    """A build number this lane stamps: <digits>.1."""
    match = BUILD.match(number or "")
    return bool(match) and match.group(2) == LANE_SUFFIX


def marketing_for(base: str, store_versions: list[str], trains: dict[str, list[str]] | None = None,
                  internal: str | None = None) -> tuple[str, str]:
    """(this lane's marketing version, why): one patch above the highest version anything else holds: BASE (the
    AppStore MARKETING_VERSION), INTERNAL (the base MARKETING_VERSION), the App Store versions and every TestFlight
    train (version -> its build numbers) with a build another lane uploaded; never below this lane's own train."""
    top, source = parse(base), f"project.yml's AppStore MARKETING_VERSION {base}"
    others = [(v, f"App Store version {v}") for v in store_versions]
    if internal:
        others.append((internal, f"project.yml's MARKETING_VERSION {internal} (cmux INTERNAL's)"))
    own: tuple[int, int, int] | None = None
    for version, builds in (trains or {}).items():
        if not VERSION.match(version or "") or not builds:
            continue
        if all(lane_build(b) for b in builds):
            own = max(own or parse(version), parse(version))
        else:
            others.append((version, f"TestFlight train {version}"))
    for version, why in others:
        if VERSION.match(version or "") and parse(version) > top:
            top, source = parse(version), why
    lane = (top[0], top[1], top[2] + 1)
    if own and own >= lane:
        return show(own), f"this lane's own train {show(own)}, above {source}"
    return show(lane), f"one patch above {source}, the highest version on the record"


def build_number(now: dt.datetime, recent: list[str]) -> str:
    """<yyyymmddHHMMSS>.1 at NOW, or one second's number above the newest of RECENT builds if that is later."""
    stamp = int(now.astimezone(dt.timezone.utc).strftime("%Y%m%d%H%M%S"))
    heads = [int(m.group(1)) for m in (BUILD.match(v or "") for v in recent) if m]
    if heads and max(heads) >= stamp:
        stamp = max(heads) + 1
    return f"{stamp}{LANE_SUFFIX}"


# ---- App Store Connect ----

class Asc:
    def __init__(self, token: str):
        self.token = token

    def call(self, method: str, path: str, body: dict | None = None, seconds: float = 90) -> dict:
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(f"{API}{path}", data=data, method=method, headers={
            "Authorization": f"Bearer {self.token}", "Accept": "application/json",
            **({"Content-Type": "application/json"} if data is not None else {})})
        if deadline_http.request is _ORIG_DEADLINE_REQUEST:
            status, raw, _ = _ASC_POOL.request(req, seconds)
        else:
            status, raw, _ = deadline_http.request(req, seconds)
        if status >= 300:
            # Apple's error codes only; never the request.
            try:
                codes = [e.get("code") for e in json.loads(raw).get("errors", [])]
            except ValueError:
                codes = []
            raise RuntimeError(f"App Store Connect {method} {path.split('?')[0]} answered {status} {codes}")
        return json.loads(raw) if raw.strip() else {}

    def get(self, path: str, **query: str) -> dict:
        return self.call("GET", f"{path}?{urllib.parse.urlencode(query)}" if query else path)


def asc_from_env() -> Asc:
    key_id, issuer, key_path = (os.environ.get(k, "") for k in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_PRIVATE_KEY_PATH"))
    if not (key_id and issuer and key_path and Path(key_path).is_file()):
        raise SystemExit("ASC_KEY_ID, ASC_ISSUER_ID and ASC_PRIVATE_KEY_PATH are required")
    spec = importlib.util.spec_from_file_location("ios_internal_notes", CI / "ios_internal_notes.py")
    notes = importlib.util.module_from_spec(spec)
    sys.modules.setdefault("ios_internal_notes", notes)  # its dataclasses look their module up by name
    spec.loader.exec_module(notes)
    return Asc(notes.asc_token(key_id, issuer, key_path))


def check_record(asc: Asc, app_id: str) -> None:
    attrs = asc.get(f"/v1/apps/{app_id}", **{"fields[apps]": "name,bundleId"})["data"]["attributes"]
    if (attrs.get("name"), attrs.get("bundleId")) != ("cmux", BUNDLE_ID):
        raise SystemExit(f"app {app_id} is {attrs.get('name')!r} ({attrs.get('bundleId')}), not 'cmux' ({BUNDLE_ID})")


def _output(**values: str) -> None:
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a") as fh:
            for key, value in values.items():
                fh.write(f"{key}={value}\n")


def _summary(line: str) -> None:
    print(line)
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a") as fh:
            fh.write(line + "\n")


def cmd_stamp(project_yml: Path, app_id: str, asc: Asc | None = None, now: dt.datetime | None = None) -> int:
    text = project_yml.read_text()
    base, internal = appstore_marketing(text), internal_marketing(text)
    asc = asc or asc_from_env()
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        rec_fut = pool.submit(check_record, asc, app_id)
        ver_fut = pool.submit(
            asc.get, f"/v1/apps/{app_id}/appStoreVersions",
            **{"filter[platform]": "IOS", "limit": "200", "fields[appStoreVersions]": "versionString"},
        )
        listed_fut = pool.submit(
            asc.get, "/v1/preReleaseVersions",
            **{"filter[app]": app_id, "filter[platform]": "IOS", "limit": "200",
               "fields[preReleaseVersions]": "version"},
        )
        recent_fut = pool.submit(
            asc.get, "/v1/builds",
            **{"filter[app]": app_id, "sort": "-uploadedDate", "limit": "50", "fields[builds]": "version"},
        )
        rec_fut.result()
        versions = ver_fut.result()["data"]
        listed = listed_fut.result()["data"]
        recent = recent_fut.result()["data"]
    store = [v["attributes"].get("versionString", "") for v in versions]
    # Only a train above every other floor can decide the version; read the builds of those alone.
    floor = max([parse(v) for v in [base, internal, *store] if v and VERSION.match(v)])
    eligible_versions = [
        version for train in listed
        if (version := train["attributes"].get("version", "")) and VERSION.match(version) and parse(version) >= floor
    ]

    def _train_builds(version: str) -> tuple[str, list[str]]:
        data = asc.get("/v1/builds", **{
            "filter[app]": app_id, "filter[preReleaseVersion.version]": version, "limit": "200",
            "fields[builds]": "version"})["data"]
        return version, [b["attributes"].get("version", "") for b in data]

    trains: dict[str, list[str]] = {}
    if len(eligible_versions) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(eligible_versions))) as pool:
            for version, builds in pool.map(_train_builds, eligible_versions):
                trains[version] = builds
    elif eligible_versions:
        version, builds = _train_builds(eligible_versions[0])
        trains[version] = builds
    marketing, why = marketing_for(base, store, trains, internal)
    number = build_number(now or dt.datetime.now(dt.timezone.utc), [b["attributes"].get("version", "") for b in recent])
    _output(marketing=marketing, build_number=number)
    _summary(f"cmux ({BUNDLE_ID}) TestFlight build {marketing} ({number}): {why}; App Store versions: "
             f"{', '.join(store) or 'none'}; TestFlight trains: {', '.join(sorted(v['attributes'].get('version', '') for v in listed)) or 'none'}")
    return 0


def find_build(asc: Asc, app_id: str, number: str, wait_seconds: int, sleep=time.sleep) -> dict:
    deadline = time.monotonic() + wait_seconds
    while True:
        data = asc.get("/v1/builds", **{"filter[app]": app_id, "filter[version]": number, "limit": "5",
                                        "fields[builds]": "version,processingState,usesNonExemptEncryption,expired"})["data"]
        build = next((b for b in data if b["attributes"].get("version") == number), None)
        state = build and build["attributes"].get("processingState")
        if state == "VALID":
            return build
        if state in ("FAILED", "INVALID"):
            raise SystemExit(f"build {number} is {state} in App Store Connect")
        if time.monotonic() >= deadline:
            raise SystemExit(f"build {number} is {state or 'not listed'} after {wait_seconds} s")
        sleep(15)


def internal_group(asc: Asc, app_id: str, name: str) -> dict:
    groups = asc.get(f"/v1/apps/{app_id}/betaGroups", **{
        "limit": "200", "fields[betaGroups]": "name,isInternalGroup,hasAccessToAllBuilds"})["data"]
    group = next((g for g in groups if g["attributes"].get("name") == name), None)
    if group is None:
        raise SystemExit(f"app {app_id} has no TestFlight group named {name!r}")
    if group["attributes"].get("isInternalGroup") is not True:
        raise SystemExit(f"TestFlight group {name!r} is not an internal group; these builds never go to external testers")
    return group


def cmd_distribute(app_id: str, number: str, group_name: str, asc: Asc | None = None, wait_seconds: int = 900,
                   sleep=time.sleep) -> int:
    if not BUILD.match(number) or not number.endswith(LANE_SUFFIX):
        raise SystemExit(f"build number {number!r} is not this lane's (<yyyymmddHHMMSS>{LANE_SUFFIX})")
    asc = asc or asc_from_env()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        rec_fut = pool.submit(check_record, asc, app_id)
        group_fut = pool.submit(internal_group, asc, app_id, group_name)
        rec_fut.result()
        group = group_fut.result()
    build = find_build(asc, app_id, number, wait_seconds, sleep=sleep)
    build_id = build["id"]
    # Export compliance: Info.plist's ITSAppUsesNonExemptEncryption=false (testflight-build.sh checks it) normally
    # answers it on processing; a build App Store Connect left without an answer is set here, never left in
    # "Missing Compliance".
    if build["attributes"].get("usesNonExemptEncryption") is None:
        asc.call("PATCH", f"/v1/builds/{build_id}", {"data": {
            "type": "builds", "id": build_id, "attributes": {"usesNonExemptEncryption": False}}})
    compliance = asc.get(f"/v1/builds/{build_id}", **{"fields[builds]": "usesNonExemptEncryption"})["data"]["attributes"]
    if compliance.get("usesNonExemptEncryption") is not False:
        raise SystemExit(f"build {number}: usesNonExemptEncryption reads {compliance.get('usesNonExemptEncryption')!r}, not false")
    if group["attributes"].get("hasAccessToAllBuilds") is True:
        # Automatic distribution (the group gets every build, like cmux INTERNAL's): nothing to add.
        how = "automatic distribution"
    else:
        asc.call("POST", f"/v1/betaGroups/{group['id']}/relationships/builds",
                 {"data": [{"type": "builds", "id": build_id}]})
        linked = asc.get(f"/v1/betaGroups/{group['id']}/relationships/builds", limit="200")["data"]
        if not any(link.get("id") == build_id for link in linked):
            raise SystemExit(f"build {number} is not in TestFlight group {group_name!r} after the add")
        how = "added to the group"
    # The internal state turns testable once App Store Connect has the compliance answer (seconds).
    deadline = time.monotonic() + 180
    while True:
        detail = asc.get(f"/v1/builds/{build_id}/buildBetaDetail")["data"]["attributes"]
        if detail.get("internalBuildState") in TESTABLE:
            break
        if time.monotonic() >= deadline:
            raise SystemExit(f"build {number}: internal TestFlight state {detail.get('internalBuildState')!r}, not testable")
        sleep(10)
    _output(build_id=build_id, internal_state=detail.get("internalBuildState") or "")
    _summary(f"build {number} ({build_id}): usesNonExemptEncryption false; internal group {group_name!r} ({how}); "
             f"internal state {detail.get('internalBuildState')}, external state {detail.get('externalBuildState')}")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("stamp")
    s.add_argument("--project-yml", type=Path, required=True)
    s.add_argument("--app-id", default=APP_ID)
    d = sub.add_parser("distribute")
    d.add_argument("--build-number", required=True)
    d.add_argument("--group", default=GROUP)
    d.add_argument("--app-id", default=APP_ID)
    d.add_argument("--wait-seconds", type=int, default=900)
    args = ap.parse_args(argv)
    if args.cmd == "stamp":
        return cmd_stamp(args.project_yml, args.app_id)
    return cmd_distribute(args.app_id, args.build_number, args.group, wait_seconds=args.wait_seconds)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
