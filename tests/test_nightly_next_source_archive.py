#!/usr/bin/env python3
"""nightly-next stops when the cmux-next source archive cannot be built.

The source archive step collects the Ghostty dependency licenses. Until every
Ghostty Zig package had a reviewed text the step ran with continue-on-error,
so a package with no license text gave a red step and an app with no Ghostty
license tree, and the build still shipped. Now the step is blocking: a missing
text fails the helper job, the sign job does not run, and the step tells the
maintainer to pin the text in pinned-licenses/MANIFEST.json. The sign job
downloads the tree without continue-on-error and always injects it.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from nightly_workflow_text import expand, write_out_step_aliases

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
NEXT_FULL_BUILD = (
    "(needs.decide.outputs.track == 'nightly-next' || needs.decide.outputs.track == 'rc') && needs.decide.outputs.fast_build != 'true'"
)
NEXT_FRESH_FULL_BUILD = f"inputs.nightly_next_unsigned_run == '' && ({NEXT_FULL_BUILD})"
# Shared with nightly-next-one, whose steps also skip once its run left the push slot (LEFT_SLOT).
FRESH_FULL_BUILD_IFS = (NEXT_FRESH_FULL_BUILD, f"{NEXT_FRESH_FULL_BUILD} && !env.LEFT_SLOT")
# The preparation runs as two jobs (prepare-nightly-variant-primary and -fallback) with the
# same steps; each step also skips when the fallback leg reuses the primary's prepared app.
PREPARE_REUSE_GUARD = "(env.PREPARE_FALLBACK != 'true' || steps.reuse.outputs.exists != 'true') && "


def prepare_steps(name: str) -> list[str]:
    """Every copy of the preparation step `name`: one in the primary job, one in the fallback."""
    blocks = steps(name)
    assert len(blocks) == 2, f"expected the primary and fallback copies of {name!r}, found {len(blocks)}"
    return blocks


def prepare_if(block: str) -> str | None:
    """A preparation step's `if`, without the `${{ }}` and the fallback's reuse guard."""
    condition = field(block, "if")
    if condition and condition.startswith("${{ ") and condition.endswith(" }}"):
        condition = condition[4:-3]
    # Shared with nightly-next-one, whose steps also skip once its run left the push slot (LEFT_SLOT).
    if condition and condition.startswith("(") and condition.endswith(") && !env.LEFT_SLOT"):
        condition = condition[1:-len(") && !env.LEFT_SLOT")]
    if condition and condition.startswith(PREPARE_REUSE_GUARD + "(") and condition.endswith(")"):
        condition = condition[len(PREPARE_REUSE_GUARD) + 1:-1]
    return condition


def step(name: str, *, expand_scripts: bool = True) -> str:
    """The text of the one step called `name` (dash line through the next step)."""
    blocks = steps(name, expand_scripts=expand_scripts)
    assert len(blocks) == 1, f"expected one step {name!r}, found {len(blocks)}"
    return blocks[0]


def steps(name: str, *, expand_scripts: bool = True) -> list[str]:
    """The text of every step called `name` (dash line through the next step)."""
    raw = WORKFLOW.read_text(encoding="utf-8")
    text = write_out_step_aliases(expand(raw) if expand_scripts else raw)
    # nightly-next-one runs these same steps as YAML aliases of the split jobs' (tests/test_nightly_next_one_job.py),
    # and nightly-next-hedge (the unsigned hedge compile on the other signer Mac) and nightly-next-prebuild (#66768,
    # the compile a pick's guest runs ahead) alias nightly-next-one's.
    for job in ("nightly-next-one", "nightly-next-hedge", "nightly-next-prebuild", "nightly-next-build"):
        text = re.sub(rf"^  {job}:\n.*?(?=^  [A-Za-z0-9_-]+:\n)", "", text, count=1, flags=re.MULTILINE | re.DOTALL)
    starts = [m.start() for m in re.finditer(r"^      - name: ", text, re.MULTILINE)]
    blocks = []
    for index, start in enumerate(starts):
        end = starts[index + 1] if index + 1 < len(starts) else len(text)
        block = text[start:end]
        # A job header ends the step too.
        job = re.search(r"^  [A-Za-z0-9_-]+:\s*$", block, re.MULTILINE)
        if job:
            block = block[: job.start()]
        if block.splitlines()[0] == f"      - name: {name}":
            blocks.append(block)
    return blocks


# nightly.yml writes a value it repeats once, as a YAML scalar anchor (`if: &shared-if-14 VALUE`, later
# `if: *shared-if-14`; #73944, to stay under the workflow size limit). A step's field reads the value either way.
SCALAR_ANCHOR = re.compile(r"^ *[A-Za-z0-9_-]+: &([A-Za-z0-9_-]+) (\S.*)$", re.MULTILINE)


def scalar_anchors() -> dict[str, str]:
    """Every `key: &name value` anchor in the workflow: name -> value."""
    found = SCALAR_ANCHOR.findall(expand(WORKFLOW.read_text(encoding="utf-8")))
    names = [name for name, _ in found]
    assert len(names) == len(set(names)), "a scalar anchor name is defined twice"
    return {name: value.strip() for name, value in found}


def field(block: str, key: str) -> str | None:
    match = re.search(rf"^        {key}: (.*)$", block, re.MULTILINE)
    if not match:
        return None
    value = match.group(1).strip()
    alias = re.fullmatch(r"\*([A-Za-z0-9_-]+)", value)
    if alias:
        return scalar_anchors()[alias.group(1)]
    return re.sub(r"^&[A-Za-z0-9_-]+ ", "", value)


def with_field(block: str, key: str) -> str | None:
    match = re.search(rf"^          {key}: (.*)$", block, re.MULTILINE)
    return match.group(1).strip() if match else None


def test_source_archive_step_blocks() -> None:
    build = step("Build the cmux-next source archive")
    assert field(build, "continue-on-error") is None, "the source archive step must be blocking"
    assert field(build, "if") in FRESH_FULL_BUILD_IFS, field(build, "if")
    assert "pinned-licenses/MANIFEST.json" in build, (
        "a failed source archive step must say to pin the license in pinned-licenses/MANIFEST.json"
    )
    assert "::error" in build, "the pin instruction must be a workflow error annotation"
    assert "CMUX_NEXT_SOURCE_ARCHIVE_TARBALL: ${{ vars.CMUX_NEXT_PUBLISH_SOURCE_ARCHIVE == '1' && '1' || '0' }}" in build, (
        "the tarball is built exactly when the publish job may attach it"
    )
    script = (ROOT / "scripts/cmux-next/build-ghostty-source-archive.sh").read_text()
    licenses, gate = script.index("verify-ghostty-license-bundle.py"), script.index('CMUX_NEXT_SOURCE_ARCHIVE_TARBALL:-1}" == 0')
    assert licenses < gate < script.index('archive="$out/cmux-next-source-'), "the license trees come before the tarball gate"


def test_upload_and_inject_do_not_depend_on_a_soft_outcome() -> None:
    # The first try may fail softly: its retry (tests/test_nightly_artifact_uploads_retry.py) fails the job.
    upload = step("Upload the cmux-next source archive")
    assert field(upload, "if") in FRESH_FULL_BUILD_IFS, field(upload, "if")
    retry = step("Upload the cmux-next source archive (retry)")
    assert field(retry, "continue-on-error") is None, "a failed retry must stop the helper job"
    assert any(f"({c})" in field(retry, "if") for c in FRESH_FULL_BUILD_IFS), field(retry, "if")
    for download in prepare_steps("Download the Ghostty dependency license trees (cmux-next)"):
        assert field(download, "continue-on-error") is None, "a missing license tree must stop the sign job"
        assert prepare_if(download) == NEXT_FULL_BUILD, field(download, "if")
        assert with_field(download, "name") == "cmux-next-license-trees"
        assert with_field(download, "path") == "nightly-inputs/license-trees"
    for inject in prepare_steps("Inject the Ghostty dependency licenses (cmux-next)"):
        assert field(inject, "continue-on-error") is None
        assert prepare_if(inject) == NEXT_FULL_BUILD, field(inject, "if")


def test_signing_handoff_is_license_only() -> None:
    upload = step("Upload cmux-next license trees")
    assert field(upload, "if") in FRESH_FULL_BUILD_IFS, field(upload, "if")
    assert with_field(upload, "name") == "cmux-next-license-trees"
    assert with_field(upload, "path") == "${{ runner.temp }}/source-archive/*-licenses"
    for inject in prepare_steps("Inject the Ghostty dependency licenses (cmux-next)"):
        assert "nightly-inputs/license-trees/ghostty-licenses" in inject
        assert "nightly-inputs/source-archive" not in inject


def test_the_ghostty_next_license_tree_ships_too() -> None:
    # bin/cmux links libghostty-vt from the submodule ghostty-vt-sys's build.rs
    # names; its license tree ships beside Ghostty's, resolved from the tree.
    for inject in prepare_steps("Inject the Ghostty dependency licenses (cmux-next)"):
        assert "ghostty-next-licenses" in inject
        assert "check_ghostty_vt_notices.py --print-source" in inject


def test_libghostty_vt_check_blocks() -> None:
    # Every Zig package of the libghostty-vt in bin/cmux must be covered by a
    # shipped license tree; a gap stops nightly-next and the dry run.
    check = step("libghostty-vt Zig packages are covered by the notices")
    assert field(check, "continue-on-error") is None, "the libghostty-vt check must be blocking"
    assert field(check, "if") in FRESH_FULL_BUILD_IFS, field(check, "if")
    assert "check_ghostty_vt_notices.py" in check
    assert "--ghostty-revision" not in check, "cmux-next follows the gitlink"
    dry_run = (ROOT / ".github" / "workflows" / "cmux-next-source-archive.yml").read_text(encoding="utf-8")
    block = dry_run[dry_run.index("- name: libghostty-vt Zig packages are covered by the notices"):]
    block = block[: block.index("\n      - name:", 1)]
    assert "continue-on-error" not in block, "the dry-run libghostty-vt check must be blocking"


def test_the_link_graph_blocks() -> None:
    # The linked set (vt-link-graph.json) is checked with the declared set, in
    # nightly-next and in the dry run, with no continue-on-error.
    check = step("libghostty-vt Zig packages are covered by the notices")
    assert "--link-graph scripts/cmux-next/notices/vt-link-graph.json" in check
    dry_run = (ROOT / ".github" / "workflows" / "cmux-next-source-archive.yml").read_text(encoding="utf-8")
    block = dry_run[dry_run.index("- name: libghostty-vt Zig packages are covered by the notices"):]
    block = block[: block.index("\n      - name:", 1)]
    assert "--link-graph scripts/cmux-next/notices/vt-link-graph.json" in block
    assert "continue-on-error" not in dry_run, "no dry-run notices step may be soft"
    notices = (ROOT / ".github" / "workflows" / "cmux-next-notices.yml").read_text(encoding="utf-8")
    assert "--check-link-graph scripts/cmux-next/notices/vt-link-graph.json" in notices


def test_no_other_step_reads_the_soft_outcome() -> None:
    text = write_out_step_aliases(expand(WORKFLOW.read_text(encoding="utf-8")))
    assert "steps.source_archive.outcome" not in text
    assert "steps.ghostty_licenses.outcome" not in text


def _source_archive_script_path() -> Path:
    build = step("Build the cmux-next source archive", expand_scripts=False)
    match = re.search(r"(?:^|\s)bash (\.github/scripts/nightly/\S+\.sh|scripts/ci/nightly-steps/\S+\.sh)", build)
    assert match, f"Build the cmux-next source archive step must invoke a bash script: {build!r}"
    return ROOT / match.group(1)


def _run_source_archive_wrapper(
    fake_build_body: str,
    *,
    env_extra: dict[str, str] | None = None,
    unset_zig_cache: bool = False,
) -> tuple[subprocess.CompletedProcess[str], Path, Path]:
    script = _source_archive_script_path()
    with tempfile.TemporaryDirectory() as tmp_str:
        tmp = Path(tmp_str)
        work = tmp / "repo"
        fake_build = work / "scripts" / "cmux-next" / "build-ghostty-source-archive.sh"
        fake_build.parent.mkdir(parents=True)
        fake_build.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + fake_build_body, encoding="utf-8")
        fake_build.chmod(0o755)
        home = tmp / "home"
        runner_temp = tmp / "runner-temp"
        home.mkdir()
        runner_temp.mkdir()
        env = {k: v for k, v in os.environ.items() if not (unset_zig_cache and k == "ZIG_GLOBAL_CACHE_DIR")}
        env["HOME"] = str(home)
        env["RUNNER_TEMP"] = str(runner_temp)
        if env_extra:
            env.update(env_extra)
        result = subprocess.run(
            ["bash", str(script)],
            cwd=work,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        return result, home, runner_temp


def test_source_archive_step_reuses_runner_zig_cache() -> None:
    runner_cache = "/tmp/cmux-runner-prebuilt-zig-cache"
    result, _, _ = _run_source_archive_wrapper(
        "printf 'CACHE=%s\\n' \"${ZIG_GLOBAL_CACHE_DIR:-}\"\n",
        env_extra={"ZIG_GLOBAL_CACHE_DIR": runner_cache},
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert f"CACHE={runner_cache}" in result.stdout, (
        f"source archive wrapper must preserve runner ZIG_GLOBAL_CACHE_DIR; got: {result.stdout!r}"
    )

    result_default, home, _ = _run_source_archive_wrapper(
        "printf 'CACHE=%s\\n' \"${ZIG_GLOBAL_CACHE_DIR:-}\"\n",
        unset_zig_cache=True,
    )
    assert result_default.returncode == 0, result_default.stdout + result_default.stderr
    assert f"CACHE={home / '.cache' / 'zig'}" in result_default.stdout, result_default.stdout


def test_source_archive_step_distinguishes_fetch_error_from_missing_license() -> None:
    fetch_fail, _, _ = _run_source_archive_wrapper(
        "echo './build.zig.zon:20:20: error: server connection failed: ConnectionRefused' >&2\n"
        "echo 'Ghostty archive phase: ghostty-next.fetch seconds=5 status=1'\n"
        "exit 1\n",
        env_extra={"ZIG_GLOBAL_CACHE_DIR": "/tmp/cmux-runner-zig-cache"},
    )
    assert fetch_fail.returncode != 0
    combined_fetch = fetch_fail.stdout + fetch_fail.stderr
    assert "::error title=cmux-next source archive fetch failed::" in combined_fetch, combined_fetch
    assert "pinned-licenses/MANIFEST.json" not in combined_fetch, (
        f"network/fetch failure must not emit misleading license-pin instructions: {combined_fetch!r}"
    )

    license_fail, _, _ = _run_source_archive_wrapper(
        "echo 'Ghostty dependency packages or vendored directories without discoverable license files:' >&2\n"
        "echo '  example-pkg-1.0' >&2\n"
        "echo 'Ghostty archive phase: ghostty-next.collect seconds=1 status=1'\n"
        "exit 1\n",
        env_extra={"ZIG_GLOBAL_CACHE_DIR": "/tmp/cmux-runner-zig-cache"},
    )
    assert license_fail.returncode != 0
    combined_license = license_fail.stdout + license_fail.stderr
    assert "::error title=cmux-next source archive failed::" in combined_license, combined_license
    assert "pinned-licenses/MANIFEST.json" in combined_license, combined_license


def main() -> int:
    test_source_archive_step_blocks()
    test_source_archive_step_reuses_runner_zig_cache()
    test_source_archive_step_distinguishes_fetch_error_from_missing_license()
    test_upload_and_inject_do_not_depend_on_a_soft_outcome()
    test_the_ghostty_next_license_tree_ships_too()
    test_libghostty_vt_check_blocks()
    test_the_link_graph_blocks()
    test_no_other_step_reads_the_soft_outcome()
    print("nightly-next source archive workflow tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
