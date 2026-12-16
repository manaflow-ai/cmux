"""A pull request head's dispatch publishes a darwin-only tree under a variant key (RFD 0275).

The variant is a different step definition (no Linux legs), so its key differs by construction from the
full tree's key; no full-key lookup can be served a tree without the Linux binaries.
"""
from __future__ import annotations

import hashlib
import tempfile
import unittest
import importlib.util
import sys
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = (ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text()


def _load(name: str, relative: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# One module object for cmux_tui_tree_key.py, whichever test imports it first (tests/test_script_module_loads.py).
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import cmux_tui_tree_key as keys  # noqa: E402
publisher = _load("publish_cmux_tui_tree", "scripts/ci/publish-cmux-tui-tree.py")


def _job(name: str) -> str:
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [a-z0-9-]+:\n)", WORKFLOW, re.S | re.M)
    assert match, name
    return match.group(1)


def test_a_darwin_only_key_is_never_a_full_key() -> None:
    seen = set()
    for index in range(200):
        full = hashlib.sha1(f"tree-{index}".encode()).hexdigest()
        variant = keys.variant_key(full, "darwin-only")
        assert re.fullmatch(r"[0-9a-f]{40}", variant)
        assert variant != full
        assert keys.variant_key(full, "full") == full
        assert keys.variant_key(full, "darwin-only") == variant
        seen.add(variant)
        seen.add(full)
    assert len(seen) == 400


def test_an_unknown_variant_is_refused() -> None:
    try:
        keys.variant_key("a" * 40, "linux-only")
    except RuntimeError:
        return
    raise AssertionError("an unknown variant must not map to a key")


def test_the_workflow_keys_a_branch_dispatch_by_variant_and_skips_the_linux_legs() -> None:
    preflight = _job("tree-preflight")
    assert "--variant \"$VARIANT\"" in preflight
    assert "refs/heads/*) variant=darwin-only" in preflight
    assert "FULL_TREE" in preflight and "full_tree:" in WORKFLOW
    # tags and every base ref keep the full tree
    for ref in ("refs/heads/main", "refs/heads/feat-cmux-next", "refs/heads/nightly-next"):
        assert ref in preflight.split("variant=darwin-only")[0].split("case")[-1]
    assert "needs.tree-preflight.outputs.variant != 'darwin-only'" in _job("build-linux")
    # a darwin-only pass never seeds the full key's reuse
    assert "needs.tree-preflight.outputs.variant != 'darwin-only'" in _job("record-input-pass")


def test_publish_requires_only_the_darwin_artifacts_for_the_variant() -> None:
    for name in ("publish", "adopt-commit-manifest"):
        job = _job(name)
        assert "CMUX_TUI_DARWIN_ONLY=" in job
        for line in job.splitlines():
            if "linux-musl" in line and ("--require-artifact" in line or "--machine-target" in line):
                assert "${CMUX_TUI_DARWIN_ONLY-" in line, f"{name}: {line.strip()}"
    assert "needs.tree-preflight.outputs.variant == 'darwin-only'" in _job("publish")
    tree = _job("publish-tree")
    assert "${CMUX_TUI_DARWIN_ONLY+--darwin-only}" in tree
    assert tree.count("variant != 'darwin-only'") >= 4


def _fixture(tmp_path: Path, names: tuple[str, ...]) -> tuple[Path, Path, Path, Path]:
    assets = tmp_path / "assets"
    assets.mkdir()
    binaries = {}
    for index, name in enumerate(names):
        path = assets / name
        path.write_bytes(f"binary-{index}".encode() * 9)
        binaries[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    commit = "a" * 40
    manifest = tmp_path / "manifest.json"
    manifest.write_text(json.dumps({"commit": commit, "binaries": binaries}))
    source = tmp_path / "source.json"
    source.write_text(json.dumps({"key": "b" * 40, "commit": commit, "binaries": {}}))
    uploader = tmp_path / "uploader.py"
    uploader.write_text(
        "#!/usr/bin/env python3\nimport json, pathlib, sys\nargs = sys.argv[1:]\n"
        "def value(name): return args[args.index(name) + 1]\n"
        'rec = {"key": value("--key")}\n'
        'if value("--key").endswith("completion.json"): rec["body"] = json.load(open(value("--file")))\n'
        'pathlib.Path(__file__).with_name("uploads.jsonl").open("a").write(json.dumps(rec) + "\\n")\n'
    )
    uploader.chmod(0o755)
    return assets, manifest, source, uploader


def _publish(tmp_path: Path, names: tuple[str, ...], darwin_only: bool):
    assets, manifest, source, uploader = _fixture(tmp_path, names)
    digests = publisher.publish_tree(
        key="b" * 40, source_commit="a" * 40, assets_dir=assets, uploader=uploader,
        endpoint_url="https://r2.example", bucket="cmux-binaries", manifest_file=manifest,
        source_file=source, darwin_only=darwin_only,
    )
    uploads = [json.loads(line) for line in (tmp_path / "uploads.jsonl").read_text().splitlines()]
    return digests, uploads


def test_a_darwin_only_tree_publishes_without_linux_and_says_so(tmp_path: Path) -> None:
    darwin = tuple(n for n in publisher.COMPANION_NAMES if "-linux-" not in n)
    digests, uploads = _publish(tmp_path, darwin, True)
    assert set(digests) == set(darwin)
    keys_up = {item["key"] for item in uploads}
    assert not any("linux" in key for key in keys_up)
    assert f"cmux-tui/tree/{'b' * 40}/completion-linux.json" not in keys_up
    completion = next(item["body"] for item in uploads if item["key"].endswith("/completion.json"))
    assert completion["variant"] == "darwin-only"
    assert uploads[-1]["key"].endswith("/completion.json"), "completion.json stays the last write"


def test_a_full_tree_still_requires_every_companion_and_carries_no_variant(tmp_path: Path) -> None:
    darwin = tuple(n for n in publisher.COMPANION_NAMES if "-linux-" not in n)
    try:
        _publish(tmp_path / "missing", darwin, False) if (tmp_path / "missing").mkdir() is None else None
    except publisher.PublicationError:
        pass
    else:
        raise AssertionError("a full tree without its Linux binaries must not publish")
    (tmp_path / "full").mkdir()
    _digests, uploads = _publish(tmp_path / "full", publisher.COMPANION_NAMES, False)
    completion = next(item["body"] for item in uploads if item["key"].endswith("/completion.json"))
    assert "variant" not in completion


def test_the_darwin_companion_list_has_no_linux_name() -> None:
    assert all("-linux-" not in n for n in publisher.COMPANION_NAMES if n in publisher.COMPANION_NAMES[:3])


def test_the_manifest_verifier_leaves_out_linux_only_for_a_darwin_only_variant() -> None:
    verifier = _load("verify_published_manifest_variant", "cmux-tui/scripts/verify_published_manifest.py")
    named = ["aarch64-apple-darwin"]
    assert verifier._machine_targets(named, True) == ("aarch64-apple-darwin",)
    for args in ((named, False), (["x86_64-apple-darwin"], True)):
        try:
            verifier._machine_targets(*args)
        except verifier.ManifestError:
            continue
        raise AssertionError("a full tree may not leave out Linux, and a variant may not leave out Apple Silicon")
    for line in re.findall(r"^ *\$\{CMUX_TUI_DARWIN_ONLY---machine-target aarch64-unknown-linux-musl\} \\\n( *)(.*)$", WORKFLOW, re.M):
        assert line[1].startswith("${CMUX_TUI_DARWIN_ONLY+--darwin-only}"), "every verify with the Linux targets left out says so"


def test_publish_tree_checks_the_variant_key_not_the_full_key() -> None:
    # The variant checks its own key; a full tree keeps pin-cmux-tui.sh's (the republish test stubs that one).
    assert 'local_key="$(python3 scripts/ci/cmux_tui_tree_key.py --version v2 --variant darwin-only HEAD)"' in WORKFLOW
    assert 'local_key="$(scripts/cmux-next/pin-cmux-tui.sh key --version "$version")"' in WORKFLOW
    assert '[[ "$local_key" == "$KEY" ]]' in WORKFLOW


class DarwinOnlyVariantTests(unittest.TestCase):
    def test_a_darwin_only_key_is_never_a_full_key(self) -> None:
        test_a_darwin_only_key_is_never_a_full_key()

    def test_an_unknown_variant_is_refused(self) -> None:
        test_an_unknown_variant_is_refused()

    def test_the_workflow_keys_a_branch_dispatch_by_variant_and_skips_the_linux_legs(self) -> None:
        test_the_workflow_keys_a_branch_dispatch_by_variant_and_skips_the_linux_legs()

    def test_publish_requires_only_the_darwin_artifacts_for_the_variant(self) -> None:
        test_publish_requires_only_the_darwin_artifacts_for_the_variant()

    def test_a_darwin_only_tree_publishes_without_linux_and_says_so(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            test_a_darwin_only_tree_publishes_without_linux_and_says_so(Path(d))

    def test_a_full_tree_still_requires_every_companion_and_carries_no_variant(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            test_a_full_tree_still_requires_every_companion_and_carries_no_variant(Path(d))

    def test_the_darwin_companion_list_has_no_linux_name(self) -> None:
        test_the_darwin_companion_list_has_no_linux_name()

    def test_the_manifest_verifier_leaves_out_linux_only_for_a_darwin_only_variant(self) -> None:
        test_the_manifest_verifier_leaves_out_linux_only_for_a_darwin_only_variant()

    def test_publish_tree_checks_the_variant_key_not_the_full_key(self) -> None:
        test_publish_tree_checks_the_variant_key_not_the_full_key()


if __name__ == "__main__":
    unittest.main()
