#!/usr/bin/env python3
"""Pick the runner for cmux-next-media.yml's tour: an owned Mac's session or gui runner, or none.

The tour launches cmux-next and screenshots it, so it needs a logged-in
console session that can come to the front and be captured. Blacksmith's
macOS sessions sit at a locked screen (e2e_runner_pool.py on main has the
runs), so the tour never falls back to Blacksmith: with no owned gui runner it
does not run, and the comment says why.

The label is the gui runner of the owned pool for the pull request lane's
Xcode pin (pr_runner_pool.gui_label(), `glaeda-gui-<class>-xcode-<version>`),
one per mini, the runner that holds the mini's console session. The tour
needs the logged-in session but not the console gui token, so where the pool's
session label (pr_runner_pool.session_label(), `glaeda-session-<class>-xcode-<version>`,
glaeda#1530) has runners online in the CI_RUNNER_STATE census (else in
CI_OWNED_POOL_SLOTS, when the census cannot be read) it takes that instead and runs
beside a console GUI job. Each mini's console gui runner carries it too, and
with `guiRunners` 2 a session runner carries only it. Until the slots name a
session count the tour keeps the gui label: a label no runner carries would
leave it queued for good. Workflows
never name an owned label (tests/test_ci_self_hosted_guard.sh), so it reaches
runs-on only as this script's output.

With --paths-file (the changed paths, read on Linux by the route job), a change
the Mac tour would not capture takes no Mac: no UI paths, or only webview code,
whose look the gallery advisory run checks in Linux Chromium (path_map.py). A
missing or unreadable file, or a path map that fails to load, leaves the pick
as it was, so the tour never skips for want of the paths. --force-mac (the
`media-tour-mac` label) tours on a Mac whatever changed.

Rules, in order: a change with nothing to tour gets nothing; a fork head gets nothing (owned Macs run trusted code only);
CI_PR_POOL_OWNED must be 1; the first owned pool class whose gui label has
runners online in the CI_RUNNER_STATE census (else machines in CI_OWNED_POOL_SLOTS,
when the census cannot be read) wins, its session label first.

--idle-now (the nightly visual gate, docs/ci/nightly-next-visual-gate.md)
places the job only on a runner that is online and idle now, read live from
the runners API with ROUTE_TOKEN (side_lane_placement.py's rule): the first
owned pool class with an idle session runner, else an idle gui runner. With
none idle, or runners that cannot be read, it picks nothing, so the job is
skipped rather than queued: a queued self-hosted job waits up to a day, and
the nightly's publication waits on it.

--gui-only (with --idle-now: the autofix workflows' Mac action exports) takes only an
idle gui runner, never the session label: those jobs need the logged-in session
the gui runners hold, and a session label held jobs for hours with its runners
online and busy (cmux#24295). With none idle the job takes Blacksmith macOS
instead of queueing on an owned label nothing moves it off: on 2026-11-10 the
office minis were dark all day, every base autofix Mac export queued on the gui
label until the rescue cancelled it without a re-run (feat-cmux-next had moved),
and feat-cmux-next's settings export stayed stale from 14:21Z.

Without --idle-now the CI controller places the tour (CI v2 step 9, hq#49042): `runs_on` is the JSON label
array `["cmux-mac","cmux-gui-ready","xcode-<version>"]` (grant_runs_on()), which the controller grants only on
a console carrier with a granted CuaDriver, one display job per GUI user session, never a whole Mac. pick() still
says whether an owned pool has session or gui runners for an Xcode, which tour_xcode_app() reads.

Writes `runs_on` (a label or a JSON label array, or "") and `reason` to $GITHUB_OUTPUT, and prints them.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mac_grants  # noqa: E402
# gui/session routing stays on the glaeda pools until the gui-only plain label lands; then drop the legacy module.
import pr_runner_pool_legacy as pr_runner_pool  # noqa: E402

MEDIA = Path(__file__).resolve().parents[1] / "cmux-next" / "media"


def scope_reason(paths: list[str] | None) -> str | None:
    """Why the change needs no Mac tour, or None when it does (or the paths are unknown)."""
    if paths is None:
        return None
    try:
        sys.path.insert(0, str(MEDIA))
        import path_map  # noqa: PLC0415 - a broken map must not fail the route
        mapping = path_map.map_paths(paths)
    except Exception as error:  # noqa: BLE001
        print(f"path map unavailable ({error}); picking a Mac", file=sys.stderr)
        return None
    if mapping["is_ui"]:
        return None
    if mapping["gallery"]:
        return (f"only webview code changed ({len(mapping['gallery'])} path(s)), which the gallery advisory "
                "run checks in Linux Chromium on the pull request (its artifact holds any captures); add the "
                "media-tour-mac label, then re-add media-tour, to tour it on a Mac")
    return "no UI paths changed"


def read_paths(path: Path | None) -> list[str] | None:
    if path is None:
        return None
    try:
        return path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError):
        return None


def pick(*, same_repo: bool, owned: str | None, owned_slots: str | None,
         pr_xcode_app: str | None, runners: list | None = None) -> tuple[str, str]:
    """(label, reason); the label is "" when the tour should not run.

    With `runners` (the CI_RUNNER_STATE census, census_runners()), a label counts the runners online and
    carrying it, busy or idle (live_online()), as pr_runner_pool.routing_slots() does for every other owned
    job; the hand-set CI_OWNED_POOL_SLOTS is only the fallback when the census cannot be read. The variable
    named only xcode-26.6 labels after the lane's Xcode pin moved to 27.2, so from 2026-11-28 every nightly
    tour was skipped ("no owned pool has session or gui runners") with 27.2 session and gui runners online."""
    if not same_repo:
        return "", "a fork head never runs on an owned Mac"
    if (owned or "").strip() != "1":
        return "", "owned Macs are off (CI_PR_POOL_OWNED is not 1)"
    pools = pr_runner_pool.owned_pools(pr_xcode_app)
    if not pools:
        return "", f"no owned pool for the lane's Xcode pin ({pr_xcode_app or 'unset'})"
    if runners is not None:
        mac_gui = pr_runner_pool.live_online(runners, [pr_runner_pool.MAC_GUI])[pr_runner_pool.MAC_GUI]
        if mac_gui > 0:
            return pr_runner_pool.MAC_GUI, f"{mac_gui} {pr_runner_pool.MAC_GUI} runner(s) online now"
        labels = [label for pool in pools
                  for label in (pr_runner_pool.session_label(pool), pr_runner_pool.gui_label(pool)) if label]
        slots, source = pr_runner_pool.live_online(runners, labels), "online now"
    else:
        slots, source = pr_runner_pool.slots(owned_slots, pr_xcode_app), "in CI_OWNED_POOL_SLOTS"
    for pool in pools:
        session = pr_runner_pool.session_label(pool)
        if session and slots.get(session, 0) > 0:
            return session, f"{slots[session]} session runner(s) on {pool} {source}"
        gui = pr_runner_pool.gui_label(pool)
        if gui and slots.get(gui, 0) > 0:
            return gui, f"{slots[gui]} gui runner(s) on {pool} {source}"
    return "", f"no owned pool has session or gui runners {source}"


# The labels the CI controller grants a display job on: a Mac (mac_grants.MAC_LABEL) whose console session has a
# granted CuaDriver (hq build-fleet sched.GUINeed), one job per GUI user session.
GUI_GRANT = (mac_grants.MAC_LABEL, "cmux-gui-ready")


def grant_runs_on(*, same_repo: bool, owned: str | None, pr_xcode_app: str | None) -> tuple[str, str]:
    """(runs_on, reason) for the tour on the CI controller's grant: a JSON label array, "" when it should not
    run. The controller, not a runner census, decides which Mac and session (CI v2 step 9)."""
    if not same_repo:
        return "", "a fork head never runs on an owned Mac"
    if (owned or "").strip() != "1":
        return "", "owned Macs are off (CI_PR_POOL_OWNED is not 1)"
    labels = [*GUI_GRANT]
    xcode = mac_grants.xcode_label([pr_xcode_app])
    if xcode:
        labels.append(xcode)
    return json.dumps(labels, separators=(",", ":")), f"the CI controller grants a GUI session ({', '.join(labels)})"


# The operator command that gives an Xcode's labels gui and session runners on the minis (the fleet repo).
SET_OWNED_SLOTS = "cmuxterm-hq build-fleet/mini-ops/set-owned-slots.sh"
XCODE_FLOOR_FILE = Path(__file__).resolve().parents[2] / ".xcode-version"


def xcode_floor_major(path: Path = XCODE_FLOOR_FILE) -> int:
    """The oldest Xcode major the tip builds with (.xcode-version), 0 when unreadable."""
    try:
        return int(path.read_text(encoding="utf-8").strip().split(".")[0])
    except (OSError, ValueError, IndexError):
        return 0


def _label_versions(owned_slots: str | None, runners: list | None) -> set[str]:
    """Every Xcode version an owned gui or session label names, in the census (else the slots variable)."""
    if runners is not None:
        names = {label.get("name", "") if isinstance(label, dict) else str(label)
                 for runner in runners for label in (runner.get("labels") or [])}
    else:
        names, _ = pr_runner_pool._slots(owned_slots, None)
    versions = set()
    for name in names:
        role = pr_runner_pool._role_name(name) if "-xcode-" in name else ""
        if role in ("gui", "session"):
            versions.add(name.rsplit("-xcode-", 1)[1])
    return versions


def tour_xcode_app(*, same_repo: bool, owned: str | None, owned_slots: str | None, pr_xcode_app: str | None,
                   runners: list | None = None, floor_major: int | None = None) -> tuple[str, str]:
    """(Xcode app, note): the Xcode whose owned labels have session or gui runners, which the tour builds both
    trees with. The pin first; else every other version an owned gui or session label names, newest first,
    that the tip still builds with (.xcode-version's major or newer). Runs 46407060369 and 46409970234
    (2026-11-30): CMUX_CI_XCODE_APP_PR pinned 27.2, every gui label was xcode-26.6 (one std-xcode-27.2 slot kept
    the pin routable), and the tour was skipped with ten 26.6 gui runners online. With none, the pin and an
    error naming SET_OWNED_SLOTS: the tour must not stop silently."""
    pin = (pr_xcode_app or "").strip()
    match = pr_runner_pool.XCODE_APP.search(pin)
    if not same_repo or (owned or "").strip() != "1" or not match:
        return pin, ""
    floor = xcode_floor_major() if floor_major is None else floor_major
    others = sorted((v for v in _label_versions(owned_slots, runners) if v != match.group(1)),
                    key=pr_runner_pool._xcode_key, reverse=True)
    for version in [match.group(1), *others]:
        if version != match.group(1) and pr_runner_pool._xcode_key(version)[0] < floor:
            continue
        app = pin.replace(match.group(0), f"/Xcode_{version}.app")
        label, _ = pick(same_repo=True, owned=owned, owned_slots=owned_slots, pr_xcode_app=app, runners=runners)
        if label:
            if version == match.group(1):
                return app, ""
            return app, (f"no session or gui runner carries Xcode {match.group(1)} (the pin); the tour builds "
                         f"both trees with Xcode {version}, whose {label} has runners")
    return pin, (f"no owned session or gui runner for Xcode {match.group(1)} or any Xcode {floor} or newer, so "
                 f"the tour cannot run; give one Xcode's gui labels their minis: {SET_OWNED_SLOTS}")


def pick_idle(*, same_repo: bool, owned: str | None, pr_xcode_app: str | None,
              runners: list[dict] | None, gui_only: bool = False) -> tuple[str, str]:
    """(label, reason) for a job that must not queue: an owned session runner idle now, else a gui one
    (with `gui_only`, only a gui one)."""
    if not same_repo:
        return "", "a fork head never runs on an owned Mac"
    if (owned or "").strip() != "1":
        return "", "owned Macs are off (CI_PR_POOL_OWNED is not 1)"
    pools = pr_runner_pool.owned_pools(pr_xcode_app)
    if not pools:
        return "", f"no owned pool for the lane's Xcode pin ({pr_xcode_app or 'unset'})"
    if runners is None:
        return "", "the owned runners could not be read, so no idle session runner is known"
    mac_gui_free = pr_runner_pool.live_owned_free(runners, [pr_runner_pool.MAC_GUI])[pr_runner_pool.MAC_GUI]
    if mac_gui_free > 0:
        return pr_runner_pool.MAC_GUI, f"{mac_gui_free} idle runner(s) carry {pr_runner_pool.MAC_GUI} now"
    roles = (pr_runner_pool.gui_label,) if gui_only else (pr_runner_pool.session_label, pr_runner_pool.gui_label)
    for role in roles:
        for pool in pools:
            label = role(pool)
            free = pr_runner_pool.live_owned_free(runners, [label])[label] if label else 0
            if free > 0:
                return label, f"{free} idle runner(s) carry {label} now"
    return "", "no owned gui runner is idle now" if gui_only else "no owned session or gui runner is idle now"


def read_runners(token: str, repo: str) -> list[dict] | None:
    """The self-hosted runners, live; None when they cannot be read."""
    if not token or not repo:
        return None
    try:
        return list(pr_runner_pool.GitHub(token, repo).runners())
    except Exception as error:  # noqa: BLE001 - unreadable runners place nothing
        print(f"could not list runners ({error})", file=sys.stderr)
        return None


# The census's age the tour pick accepts. Run 46217839956 (2026-11-29 02:53Z) read a census 576 s old against the
# pool's 5 min, so census() returned None, the pick fell back to the stale CI_OWNED_POOL_SLOTS, and the tour was
# skipped as before #66137. The pick counts runners online, busy or idle, which change on the scale of a mini's
# reboot, not a job; nightly_next_signer_pick.py takes 50 min for the same reason (runs 44990363506 et al.).
CENSUS_MAX_AGE_SECONDS = 50 * 60


def census(env, *, now=None) -> list | None:
    """The runners of a complete CI_RUNNER_STATE census at most CENSUS_MAX_AGE_SECONDS old, or None to fall back
    to the slots variable."""
    try:
        document = pr_runner_pool.runner_state(env.get("GITHUB_REPOSITORY", ""), raw=env.get("CI_RUNNER_STATE", ""),
                                               now=now, max_age_seconds=CENSUS_MAX_AGE_SECONDS)
        if not document:
            print(f"runner census missing, incomplete or over {CENSUS_MAX_AGE_SECONDS // 60} min old; "
                  "using CI_OWNED_POOL_SLOTS", file=sys.stderr)
            return None
        return list(pr_runner_pool.census_runners(document))
    except Exception as error:  # noqa: BLE001 - an unreadable census falls back to the variable
        print(f"runner census unreadable ({type(error).__name__}: {error}); using CI_OWNED_POOL_SLOTS",
              file=sys.stderr)
        return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--same-repo", required=True, choices=("true", "false"))
    parser.add_argument("--paths-file", type=Path, help="newline-delimited changed paths, when known")
    parser.add_argument("--force-mac", action="store_true", help="tour on a Mac whatever changed")
    parser.add_argument("--idle-now", action="store_true",
                        help="only a runner idle now (runners read with ROUTE_TOKEN), else none")
    parser.add_argument("--gui-only", action="store_true",
                        help="with --idle-now: an idle gui runner only, never the session label")
    parser.add_argument("--xcode-only", action="store_true",
                        help="only write xcode_app, the Xcode the tour builds with (tour_xcode_app())")
    args = parser.parse_args(argv)
    if args.gui_only and not args.idle_now:
        parser.error("--gui-only needs --idle-now")
    if args.xcode_only and args.idle_now:
        parser.error("--xcode-only takes no --idle-now")
    skip = None if args.force_mac else scope_reason(read_paths(args.paths_file))
    pr_xcode_app, drift = pr_runner_pool.routable_xcode_app(os.environ.get("PR_XCODE_APP"),
                                                            os.environ.get("OWNED_SLOTS"))
    if drift:
        print(f"::warning title={pr_runner_pool.PR_XCODE_VARIABLE}::{drift}", file=sys.stderr)
    runners = None if args.idle_now else census(os.environ)
    if not args.idle_now:
        pr_xcode_app, note = tour_xcode_app(same_repo=args.same_repo == "true", owned=os.environ.get("POOL_OWNED"),
                                            owned_slots=os.environ.get("OWNED_SLOTS"), pr_xcode_app=pr_xcode_app,
                                            runners=runners)
        # A change with nothing to tour needs no Xcode, so it reports nothing.
        if note and not skip and not args.xcode_only:
            kind = "error" if SET_OWNED_SLOTS in note else "warning"
            print(f"::{kind} title=media tour Xcode::{note}", file=sys.stderr)
    if args.xcode_only:
        return write_output([f"xcode_app={pr_xcode_app}"])
    if args.idle_now:
        label, reason = pick_idle(
            same_repo=args.same_repo == "true",
            owned=os.environ.get("POOL_OWNED"),
            pr_xcode_app=pr_xcode_app,
            runners=read_runners(os.environ.get("ROUTE_TOKEN", ""), os.environ.get("GITHUB_REPOSITORY", "")),
            gui_only=args.gui_only,
        )
    elif skip:
        label, reason = "", skip
    else:
        label, reason = grant_runs_on(same_repo=args.same_repo == "true", owned=os.environ.get("POOL_OWNED"),
                                      pr_xcode_app=pr_xcode_app)
    return write_output([f"runs_on={label}", f"reason={reason}", f"xcode_app={pr_xcode_app}"])


def write_output(lines: list[str]) -> int:
    print("\n".join(lines))
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
