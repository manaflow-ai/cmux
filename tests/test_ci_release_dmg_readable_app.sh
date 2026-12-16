#!/usr/bin/env bash
# Exercise the Release workflow's actual permission step, without signing an app.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import os
from pathlib import Path
import subprocess
import tempfile

import yaml

jobs = yaml.safe_load(Path(".github/workflows/release.yml").read_text())["jobs"]
steps = jobs["build-sign-notarize"]["steps"]
assert steps == jobs["build-sign-notarize-blacksmith"]["steps"]
names = [step.get("name") for step in steps]
prepare = names.index("Prepare public app permissions")
assert names.index("Strip release binaries") < prepare < names.index("Import signing cert") < names.index("Codesign app")
assert steps[prepare]["if"] == steps[names.index("Codesign app")]["if"]
assert "steps.checkpoint.outputs.restored != 'true'" in steps[prepare]["if"]
profile = steps[names.index("Embed release provisioning profile")]["run"]
assert 'install -m 0644 "$TMP_PROFILE" "$PROFILE_PATH"' in profile
notary = steps[names.index("Notarize app")]["run"]
assert notary.index("check the app is readable by every user") < notary.index("notarytool submit")
assert 'chmod -R' not in notary

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "scripts").symlink_to(Path("scripts").resolve(), target_is_directory=True)
    app = root / "build-universal/Build/Products/Release/cmux.app"
    folder = app / "Contents/Resources/bin"
    folder.mkdir(parents=True)
    data = folder / "version with spaces"
    binary = folder / "cmux"
    outside = root / "private"
    helper_plists = []
    for kind in ("", " (GPU)", " (Renderer)", " (Plugin)", " (Alerts)"):
        hp = app / f"Contents/Frameworks/cmux Helper{kind}.app/Contents/Info.plist"
        hp.parent.mkdir(parents=True)
        hp.write_bytes(b"plist")
        hp.chmod(0o600)
        helper_plists.append(hp)
    for path, mode in [(data, 0o600), (binary, 0o700), (outside, 0o600)]:
        path.write_bytes(b"fixture")
        path.chmod(mode)
    folder.chmod(0o700)
    (folder / "alias").symlink_to(outside)

    def run():
        return subprocess.run(["bash", "-eo", "pipefail", "-c", steps[prepare]["run"]],
                              cwd=root, capture_output=True, text=True, timeout=10)

    seal = app / "Contents/_CodeSignature"
    seal.mkdir()
    assert run().returncode != 0
    assert data.stat().st_mode & 0o777 == 0o600
    seal.rmdir()
    result = run()
    assert result.returncode == 0, result.stderr
    for path, mode in [(folder, 0o755), (data, 0o644), (binary, 0o755), (outside, 0o600)] + [(hp, 0o644) for hp in helper_plists]:
        assert path.stat().st_mode & 0o777 == mode, path
    embed_cef = Path("scripts/cmux-next/embed-cef.sh").read_text()
    assert embed_cef.count("chmod 0644 \"$tmp_plist\"") == 2
    assert "chmod 0644 \"$plist\"" in embed_cef
    assert "chmod 0644 \"$host_app/Contents/Info.plist\"" in embed_cef
    assert data.read_bytes() == binary.read_bytes() == b"fixture"
    assert (folder / "alias").is_symlink()
    os.link(outside, folder / "shared")
    result = run()
    assert result.returncode != 0 and "shared" in result.stderr, result
    assert outside.stat().st_mode & 0o777 == 0o600
PY
echo "PASS: the release bundle is ready before signing"
