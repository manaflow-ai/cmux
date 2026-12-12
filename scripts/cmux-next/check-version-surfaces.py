#!/usr/bin/env python3
"""Body of check-version-surfaces.sh: check-version-surfaces.py <app> <expected version>."""
import concurrent.futures, errno, os, plistlib, re, subprocess, sys

app, expected = sys.argv[1], sys.argv[2]
bad = []
checked = []

plist_path = os.path.join(app, "Contents", "Info.plist")
try:
    with open(plist_path, "rb") as f:
        short = plistlib.load(f).get("CFBundleShortVersionString")
except (OSError, plistlib.InvalidFileException) as error:
    short = None
    bad.append(f"Contents/Info.plist: unreadable ({error})")
if short is not None:
    base = str(short).split("-", 1)[0]
    if base != expected:
        bad.append(f"Contents/Info.plist CFBundleShortVersionString is {short!r}, want {expected} or {expected}-<channel>.<build>")
    else:
        checked.append(f"CFBundleShortVersionString {short}")

bin_dir = os.path.join(app, "Contents", "Resources", "bin")
# (binary, program name its --version line starts with, required)
surfaces = [
    ("cmux", "cmux", True),
    ("cmux-tui", "cmux", False),
    ("acpmux", "acpmux", False),
    ("cmux-browser-host", "cmux-browser-host", False),
]


def version_of(path):
    """(stdout, None) of `path --version`, or (None, the error)."""
    try:
        return subprocess.run([path, "--version"], stdin=subprocess.DEVNULL, capture_output=True, text=True,
                              timeout=20).stdout, None
    except (OSError, subprocess.TimeoutExpired) as error:
        return None, error


# A freshly signed binary's first run waits on the system's code assessment, so the four run side by side
# (cmux#77567: post-build checks ~15 s); the verdicts are read in the list's order.
present = [(name, program, os.path.join(bin_dir, name)) for name, program, required in surfaces
           if os.access(os.path.join(bin_dir, name), os.X_OK)]
for name, program, required in surfaces:
    if required and not os.access(os.path.join(bin_dir, name), os.X_OK):
        bad.append(f"Contents/Resources/bin/{name}: missing")
with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(present))) as pool:
    results = list(pool.map(lambda entry: version_of(entry[2]), present))
for (name, program, path), (out, error) in zip(present, results):
    # Thin cross-arch variant (e.g. x86_64 verified on an arm64 runner without Rosetta): the matching
    # and universal variants verify --version on the same binary.
    if isinstance(error, OSError) and error.errno == getattr(errno, "EBADARCH", 86):
        checked.append(f"bin/{name} skipped (non-host arch)")
        continue
    if error is not None:
        bad.append(f"Contents/Resources/bin/{name} --version: {error}")
        continue
    line = out.strip().splitlines()[0] if out.strip() else ""
    match = re.match(rf"^{re.escape(program)} (\S+)", line)
    if not match:
        bad.append(f"Contents/Resources/bin/{name} --version printed {line!r}, want '{program} {expected} …'")
    elif match.group(1) != expected:
        bad.append(f"Contents/Resources/bin/{name} --version says {match.group(1)}, want {expected} ({line})")
    else:
        checked.append(f"bin/{name} {match.group(1)}")

if bad:
    print(f"check-version-surfaces: the app's versions disagree with the cmux-next version {expected} (cmux-tui/Cargo.toml [workspace.package]):", file=sys.stderr)
    for line in bad:
        print(f"  {line}", file=sys.stderr)
    sys.exit(1)
print(f"check-version-surfaces: {expected} everywhere ({'; '.join(checked)})")
