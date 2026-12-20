#!/usr/bin/env python3
"""The nightly-next track builds thin arm64 and optional x86_64 variants.

Two nightly-next runs in a row (37648507383, 37667249069) lost all three DMG
notarizations to Apple's queue. Intel is optional there, so a failed Intel leg
never holds the arm64 publish. Main's nightly remains arm64-only, while RC
can publish the thin pair by default and include universal on request.
"""

import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
from pathlib import Path

from test_ci_nightly_push_throttle import NEXT_ENV, run_decide
from nightly_workflow_text import nightly_text, write_out_step_aliases

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"


def write_out_scalar_aliases(text):
    """Put each one-line env anchor's value in place of its aliases (#80393 shares
    `NIGHTLY_COMPILE_ARCHS: &same-nightly-compile-archs-14 ${{ ... }}` that way)."""
    anchors = dict(re.findall(r"(?m)^ +[A-Z][A-Z0-9_]*: &([A-Za-z0-9_-]+) (\S.*)$", text))
    text = re.sub(r"(?m)^( +[A-Z][A-Z0-9_]*: )&[A-Za-z0-9_-]+ (?=\S)", r"\1", text)
    for name, value in anchors.items():
        text = re.sub(r"(?m)(: )\*" + re.escape(name) + r"$", lambda m: m.group(1) + value, text)
    return text


TEXT = write_out_scalar_aliases(write_out_step_aliases(nightly_text()))
FOUR = ["appcast-arm64.xml", "appcast-x86_64.xml", "appcast-universal.xml", "appcast.xml"]


def step(name):
    start = TEXT.index(f"      - name: {name}\n")
    end = TEXT.find("\n      - name:", start + 10)
    return TEXT[start:] if end < 0 else TEXT[start:end]


failures = []

# decide: nightly-next ships thin arm64 + x86_64, with x86_64 optional;
# main stays arm64-only; RC dispatches can select the split pair or all variants.
decide = TEXT[TEXT.index("  decide:\n"):TEXT.index("\n  promote-nightly-next:\n")]
if "const variants = fastBuild" not in decide or "const optionalVariants" not in decide:
    failures.append("decide must expose track-aware variants and optional nightly-next Intel")
if "core.setOutput('feeds'" not in decide or "feeds: ${{ steps.decide.outputs.feeds }}" not in TEXT:
    failures.append("decide must output the feeds this track publishes")
if decide.index("const track =") > decide.index("const variants ="):
    failures.append("decide must choose the variants after it knows the track")

# publish: every feed list comes from the chosen variants, so a failed optional
# Intel leg leaves its previous feed and assets untouched.
for name in ("Guard nightly-next publication", "Upload nightly-next appcasts to R2", "Upload nightly appcasts to R2"):
    body = step(name)
    if "appcast-x86_64.xml" in body or "$NIGHTLY_FEEDS" not in body:
        failures.append(f"{name!r} must loop over the selected feed list")
publish = step("Publish nightly release assets")
if "NIGHTLY_PUBLISH_VARIANTS" not in publish or "NIGHTLY_FEEDS" not in publish:
    failures.append("'Publish nightly release assets' must publish the selected variants and feeds")
assemble = step("Assemble legacy nightly names")
assemble_script = (Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/publish-assemble-legacy-names.sh")
if "publish-assemble-legacy-names.sh" in assemble:
    assemble += assemble_script.read_text()
if "NIGHTLY_PUBLISH_VARIANTS" not in assemble or "NIGHTLY_FEEDS" not in assemble:
    failures.append("'Assemble legacy nightly names' must check the selected variants and feeds")
notes = step("Prepare nightly release notes and appcast summaries")
if "--feeds" not in notes or "$NIGHTLY_FEEDS" not in notes:
    failures.append("the release notes step must pass --feeds $NIGHTLY_FEEDS")

if "cmux-nightly-signed-verified-*" not in TEXT or "signed-verified/signed-verified-${NIGHTLY_VARIANT}" not in TEXT:
    failures.append("the publish job must consume per-variant signed verification receipts")


def run_choose(variants, optional, source, files, build="123"):
    """Execute the variant chooser against a fixture publication directory."""
    body = step("Choose variants that passed this run")
    script = textwrap.dedent(body.split("        run: |\n", 1)[1])
    with tempfile.TemporaryDirectory(prefix="nightly-choose-") as directory:
        root = Path(directory)
        for name, value in files.items():
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(value)
        env = {
            "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "VARIANTS": json.dumps(variants),
            "OPTIONAL_VARIANTS": optional,
            "SOURCE": source,
            "NIGHTLY_FEEDS": "appcast-arm64.xml appcast-x86_64.xml",
            "NIGHTLY_BUILD": build,
            "CHANNEL_DMG_PREFIX": "p",
            "GITHUB_ENV": str(root / "env"),
            "GITHUB_OUTPUT": str(root / "out"),
        }
        subprocess.run(["/bin/bash", "-c", script], cwd=root, env=env,
                       capture_output=True, text=True, check=True)
        output_env = dict(line.split("=", 1) for line in (root / "env").read_text().splitlines())
        left = sorted(str(path.relative_to(root)) for path in root.glob("nightly-out/*"))
        return output_env["NIGHTLY_PUBLISH_VARIANTS"], output_env["NIGHTLY_PUBLISH_FEEDS"], left


both = {f"nightly-out/{name}": "x" for name in (
    "p-arm64-123.dmg", "p-arm64.dmg", "appcast-arm64.xml",
    "p-x86_64-123.dmg", "p-x86_64.dmg", "p-x86_64-123.delta",
    "appcast-x86_64.xml")}
passed = {**both, "tested/tested-x86_64.sha256": "d",
          "signed-verified/signed-verified-x86_64": "123\n"}
cases = {
    "x86_64 passed every leg": (passed, "own", "arm64 x86_64", "appcast-arm64.xml appcast-x86_64.xml", False),
    "x86_64 final DMG not verified": ({k: v for k, v in passed.items() if not k.startswith("tested/")}, "own", "arm64", "appcast-arm64.xml", True),
    "x86_64 signed app not verified": ({k: v for k, v in passed.items() if not k.startswith("signed-verified/")}, "own", "arm64", "appcast-arm64.xml", True),
    "x86_64 record from another build": ({**passed, "signed-verified/signed-verified-x86_64": "122\n"}, "own", "arm64", "appcast-arm64.xml", True),
    "recovered build": (passed, "recovered", "arm64", "appcast-arm64.xml", True),
}
for label, (files, source, want_variants, want_feeds, removed_intel) in cases.items():
    got_variants, got_feeds, left = run_choose(["arm64", "x86_64"], "x86_64", source, files)
    if got_variants != want_variants or got_feeds != want_feeds or (removed_intel and any("x86_64" in name for name in left)):
        failures.append(f"choose variants {label}: got {got_variants!r} {got_feeds!r} {left}")
main_variants, _, _ = run_choose(["arm64", "x86_64", "universal"], "", "own", {"nightly-out/p-arm64.dmg": "x"})
if main_variants != "arm64 x86_64 universal":
    failures.append(f"required variants must remain publishable, got {main_variants!r}")

for name in ("Publish verified nightly release metadata", "Record verified nightly publication"):
    if "x86_64.dmg" in step(name):
        failures.append(f"{name!r} must take its download list from the notes step, which knows the track")


def job(name):
    start = TEXT.index(f"  {name}:\n")
    end = re.search(r"^  [a-zA-Z0-9_-]+:", TEXT[start + len(name) + 4:], re.M)
    return TEXT[start:] if end is None else TEXT[start:start + len(name) + 4 + end.start()]


# The resolved cmux-tui publication includes a checksum-verified acpmux
# companion. Fetch it before the app job's acpmux start step so the existing
# commit-addressed helper cache can reuse it instead of starting Cargo.
app_job = job("build-nightly-app")
try:
    tree_fetch_at = app_job.index("      - name: Fetch the resolved cmux-tui tree companions\n")
except ValueError:
    tree_fetch_at = -1
try:
    acpmux_at = app_job.index("      - name: Start building in-tree acpmux for the compilation cache\n")
except ValueError:
    acpmux_at = -1
if tree_fetch_at < 0:
    failures.append("build-nightly-app must fetch resolved cmux-tui tree companions")
elif acpmux_at < 0 or tree_fetch_at > acpmux_at:
    failures.append("resolved cmux-tui tree companions must be fetched before the acpmux start step")
else:
    fetch_end = app_job.find("\n      - name:", tree_fetch_at + 10)
    fetch_step = app_job[tree_fetch_at:fetch_end if fetch_end >= 0 else None]
    if (
        "pin-cmux-tui.sh fetch" not in fetch_step
        or "CMUX_TUI_TREE_KEY" not in fetch_step
        or "CMUX_TUI_TREE_TARGET: aarch64-apple-darwin" not in fetch_step
        or "pin-cmux-tui.sh acpmux-path" not in fetch_step
        or "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" not in fetch_step
        or "needs.decide.outputs.fast_build != 'true'" not in fetch_step
        or "needs.decide.outputs.build_only != 'true'" not in fetch_step
        or "inputs.nightly_next_unsigned_run == ''" not in fetch_step
    ):
        failures.append("resolved tree companion fetch must hand its verified acpmux path to the app build")

build_step = app_job[acpmux_at:]
acpmux_script = (ROOT / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh").read_text()
if "Reusing the attested same-tree acpmux companion" not in acpmux_script or "CMUX_NEXT_ACPMUX_BIN:-" not in acpmux_script:
    failures.append("acpmux build step must reuse a verified companion before its Cargo fallback")
if "app-build-in-tree-acpmux.sh start" not in build_step or "app-build-in-tree-acpmux.sh join" not in app_job:
    failures.append("acpmux must start in the background and join before the Release build")


def build_env(body, outputs):
    values = {}
    for key, value in re.findall(r"^ +([A-Z_]+): (.+)$", body, re.M):
        if key not in ("NIGHTLY_FAST_BUILD", "NIGHTLY_COMPILE_ARCHS", "CMUX_NEXT_ACPMUX_ARCHS"):
            continue
        value = value.strip('"')
        match = re.fullmatch(r"\$\{\{ needs\.decide\.outputs\.([a-z_]+) \}\}", value)
        values[key] = str(outputs.get(match[1], "")) if match else value
    return values


def _prepare_compile_root(root: Path) -> None:
    stubs = {
        # The recorder invokes the workflow snippets without running a
        # compiler.  Keep any nightly_build_state.py call a no-op,
        # while still forwarding the helper's `python3 -- command`
        # shape to the command recorder.
        "bin/python3": 'case "${1:-}" in scripts/ci/nightly_build_state.py) exit 0;; scripts/ci/run-with-helper-prebuild.py) script="$1"; shift; exec "$script" "$@";; --) shift; exec "$@";; *) exec /usr/bin/python3 "$@";; esac',
        "bin/xcodebuild": 'printf "%s\\n" "$@" > "$CAPTURE/app"',
        "bin/lipo": 'exit 0',
        "bin/git": 'if [ "${1:-}" = rev-parse ]; then echo test-head; else exit 0; fi',
        "bin/rustup": 'exit 0',
        "scripts/ci/run-xcodebuild-with-diagnostics.sh": 'shift; exec "$@"',
        "scripts/ci/run-with-helper-prebuild.py": 'while [ "${1:-}" != -- ]; do shift; done; shift; exec "$@"',
        "scripts/cmux-next/build-acpmux.sh": 'printf "%s" "$CMUX_NEXT_ACPMUX_ARCHS" > "$CAPTURE/acpmux"',
        "scripts/cmux-next/build-optchat-chief.sh": 'printf "%s" "$CMUX_NEXT_OPTCHAT_CHIEF_ARCHS" > "$CAPTURE/chief"',
        "scripts/cmux-next/build-mobile-host.sh": 'printf "%s" "$CMUX_NEXT_MOBILE_HOST_ARCHS" > "$CAPTURE/mobile"',
        "scripts/build-ghostty-cli-helper.sh": 'printf "%s\\n" "$@" > "$CAPTURE/ghostty"',
    }
    for path, body in stubs.items():
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
        target.chmod(0o755)
    # The Chief step installs its toolchain, then builds in the background
    # (background_build.py); the recorder joins it before reading.
    (root / "cmux-tui").mkdir()
    (root / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n')
    (root / "cmux-next-ios/rust").mkdir(parents=True)
    (root / "scripts/ci/background_build.py").write_text((ROOT / "scripts/ci/background_build.py").read_text())
    (root / "scripts/ci/nightly-steps").mkdir(parents=True, exist_ok=True)
    (root / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh").write_text(
        (ROOT / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh").read_text())
    (root / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh").chmod(0o755)
    (root / "scripts/lib").mkdir(parents=True)
    (root / "scripts/lib/rust-targets.sh").write_text((ROOT / "scripts/lib/rust-targets.sh").read_text())
    # The Release step sources the shared cache-failure classifier (#30107).
    (root / "scripts/cmux-next/lib").mkdir(parents=True)
    (root / "scripts/cmux-next/lib/compilation-cache.sh").write_text(
        (ROOT / "scripts/cmux-next/lib/compilation-cache.sh").read_text())
    # And the Release Swift optimization settings (-Osize, hot targets at -O).
    (root / "scripts/cmux-next/lib/swift-size-opt.sh").write_text(
        (ROOT / "scripts/cmux-next/lib/swift-size-opt.sh").read_text())
    # It also sources the per-Mac build root (#32514). With no BUILD_TRACK here the script keeps
    # the slot's own tree, so xcodebuild still runs in this recorder root.
    (root / "scripts/ci/nightly-steps").mkdir(parents=True, exist_ok=True)
    (root / "scripts/ci/nightly-steps/app-host-build-root.sh").write_text(
        (ROOT / "scripts/ci/nightly-steps/app-host-build-root.sh").read_text())
    # And the optional compile-output adapter (#75352); with no adapter installed it runs nothing.
    (root / "scripts/ci/lib").mkdir(parents=True, exist_ok=True)
    for helper in ("scripts/ci/lib/compile-output-cache.sh", "scripts/ci/lib/compile-output-execution.py"):
        (root / helper).write_text((ROOT / helper).read_text())
    # And the SourcePackages preflight; with no .spm-cache in this root it resolves nothing.
    (root / "scripts/ci/spm_artifact_preflight.py").write_text(
        (ROOT / "scripts/ci/spm_artifact_preflight.py").read_text())
    # The Release step sources the direct-route helper (github-egress-direct.sh): a no-op here, nothing is fetched.
    (root / "scripts/ci/github-egress-direct.sh").write_text(
        "github_egress_probe() { :; }\ngithub_egress_retry_direct() { return 1; }\n")
    # And the fleet's compilation-cache settings: one harmless setting so macOS bash 3.2 set -u keeps the array non-empty.
    (root / "scripts/ci/fleet-compilation-cache.sh").write_text("echo COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES\n")


def _run_compile_commands_in(root: Path, outputs):
    capture = root / "capture"
    capture.mkdir()
    steps = (
        ("build-nightly-ghostty-cli-helper", "Build Ghostty CLI helper"),
        ("build-nightly-app", "Start building in-tree acpmux for the compilation cache"),
        ("build-nightly-app", "Finish building in-tree acpmux for the compilation cache"),
        ("build-nightly-app", "Build the OptChat Chief (cmux-next)"),
        ("build-nightly-app", "Build the cmux-next iPhone host (cmux-mobile-host)"),
        ("build-nightly-app", "Build nightly app (Release)"),
    )
    for owner, name in steps:
        body = job(owner)
        start = body.index(f"      - name: {name}\n")
        next_step = body.find("\n      - name:", start + 10)
        body_step = body[start:] if next_step < 0 else body[start:next_step]
        if "        run: |\n" in body_step:
            script = textwrap.dedent(body_step.split("        run: |\n", 1)[1])
        else:
            script = body_step.split("        run: ", 1)[1].strip()
        home = root / "home"
        home.mkdir(exist_ok=True)
        base_env = {k: v for k, v in os.environ.items()
                    if k not in ("RUNNER_NAME", "RUNNER_TRACKING_ID", "GITHUB_JOB")}
        env = {**base_env, **build_env(body.split("    steps:", 1)[0], outputs),
               **build_env(body_step, outputs),
               "HOME": str(home), "TMPDIR": str(root),
               "CMUX_XCODEBUILD_STALL_DIR": str(root / "xcodebuild-stall"),
               "PATH": str(root / "bin") + ":/usr/bin:/bin",
               "CAPTURE": str(capture), "RUNNER_TEMP": str(root),
               "GITHUB_ENV": str(root / "github-env"), "GITHUB_STEP_SUMMARY": str(root / "summary"),
               "CHANNEL_ICON_NAME": "AppIcon-Nightly",
               "DECIDE_COLD_CACHE_DISABLE": "",  # needs.decide.outputs.cold_cache: not a cold measurement run
               "IMPORT_VARIANT": "full", "SWIFT_IMPORT_FLAGS": "", "EMPTY_BROWSER_SOURCES": "false"}
        done = subprocess.run(["/bin/bash", "-c", script], cwd=root, env=env,
                              capture_output=True, text=True, timeout=60)
        if done.returncode:
            # Name the step and show what it printed: a bare CalledProcessError hides which line of the workflow drifted.
            raise SystemExit(f"{owner} / {name}: exit {done.returncode}\n--- stdout\n{done.stdout[-4000:]}\n--- stderr\n{done.stderr[-4000:]}")
        if "background_build.py start" in script:
            name = "acpmux" if "acpmux" in script else ("mobile-host" if "build-mobile-host.sh" in script else "optchat-chief")
            subprocess.run(["/usr/bin/python3", "scripts/ci/background_build.py", "join", "--state",
                            str(root / "nightly-helper-builds"),
                            name],
                           cwd=root, env=env, capture_output=True, text=True, check=True, timeout=60)
    return {path.name: path.read_text() for path in capture.iterdir()}


def compile_commands(outputs, prebuilt_root=None):
    """Run the actual helper and app build steps with recorder executables, never compilers."""
    if prebuilt_root is not None:
        return _run_compile_commands_in(prebuilt_root, outputs)
    with tempfile.TemporaryDirectory(prefix="nightly-compile-archs-") as directory:
        root = Path(directory)
        _prepare_compile_root(root)
        return _run_compile_commands_in(root, outputs)


# The publish matrix has been arm64-only since #18424, but the producer still
# paid for both Swift whole-module compiles and universal embedded helpers.
# Execute its commands with recorders so this catches the actual requested
# architectures without building on a developer Mac.
arm_feed = "appcast-arm64.xml"
split_feeds = "appcast-arm64.xml appcast-x86_64.xml"
all_feeds = split_feeds + " appcast.xml"
matrix = [
    ("nightly-next", False, "auto", ["arm64", "x86_64"], split_feeds),
    ("main", False, "auto", ["arm64"], arm_feed),
    ("main", True, "auto", ["arm64"], arm_feed),
    ("rc/v2.0.0", True, "auto", ["arm64"], arm_feed),
]
# The in-tree decision script predates the dispatch selector. Keep checking
# its exact RC order and legacy feed until it catches up with the CI overlay.
if "process.env.RC_VARIANTS" in decide:
    matrix.extend([
        ("rc/v2.0.0", False, "auto", ["arm64", "x86_64"], split_feeds),
        ("rc/v2.0.0", False, "all", ["arm64", "x86_64", "universal"], all_feeds),
    ])
else:
    matrix.append(("rc/v2.0.0", False, "auto", ["universal", "arm64", "x86_64"], all_feeds))

with tempfile.TemporaryDirectory(prefix="nightly-compile-archs-batch-") as _batch_dir:
    _batch_path = Path(_batch_dir)
    _tmpl_root = _batch_path / "tmpl"
    _tmpl_root.mkdir()
    _prepare_compile_root(_tmpl_root)
    # Pre-clone all per-case executable trees on the main thread before ThreadPoolExecutor
    # to avoid Linux multithreaded fork/exec ETXTBSY races.
    _case_roots = []
    for _idx in range(len(matrix)):
        _croot = _batch_path / f"case-{_idx}"
        shutil.copytree(_tmpl_root, _croot)
        _case_roots.append(_croot)

    def _eval_matrix_case(item):
        (ref, fast, mode, _want_variants, _want_feeds), croot = item
        outputs = run_decide(
            event="workflow_dispatch",
            ref=f"refs/heads/{ref}",
            extra_env={**NEXT_ENV, "FAST_BUILD": str(fast).lower(),
                       "RC_VARIANTS": mode, "RC_INCLUDE_UNIVERSAL": "false"},
        )["outputs"]
        commands = compile_commands(outputs, prebuilt_root=croot)
        return outputs, commands

    with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(matrix), os.cpu_count() or 4)) as _pool:
        _matrix_results = list(_pool.map(_eval_matrix_case, zip(matrix, _case_roots)))

for (ref, fast, mode, want_variants, want_feeds), (outputs, commands) in zip(matrix, _matrix_results):
    case = f"{ref} fast={fast} variants={mode}"
    if json.loads(outputs["variants"]) != want_variants:
        failures.append(f"{case}: variants={outputs['variants']!r}, expected {want_variants!r}")
    if outputs["feeds"] != want_feeds:
        failures.append(f"{case}: feeds={outputs['feeds']!r}, expected {want_feeds!r}")
    arm64_only = want_variants == ["arm64"]
    expected = "arm64" if arm64_only else "arm64 x86_64"
    if f"ARCHS={expected}" not in commands["app"].splitlines():
        failures.append(f"{case}: Xcode compiled an architecture the publish matrix does not need")
    for helper in ("acpmux", "chief", "mobile"):
        if commands[helper].replace(",", " ").split() != expected.split():
            failures.append(f"{case}: {helper} built {commands[helper]!r}, expected {expected!r}")
    helper_args = commands["ghostty"].splitlines()
    if ("--universal" in helper_args) == arm64_only:
        failures.append(f"{case}: Ghostty CLI helper does not follow the publish architectures")


if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if failures:
        print("FAIL: nightly-next arm64 only\n  " + "\n  ".join(failures))
        sys.exit(1)
    print(f"PASS: nightly-next arm64 only ({len(matrix)} build cases)")
