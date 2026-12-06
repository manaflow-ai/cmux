#!/usr/bin/env python3
"""Give a binary target's changed headers a fresh mtime, so a kept DerivedData rebuilds their modules.

Usage: restamp-binary-headers.py DERIVED_DATA [--source-packages DIR]

Why: Xcode copies a binary target's headers (CCmuxAppFFI.xcframework's Headers/CCmuxPaletteRankerFFI/...)
into DERIVED_DATA/Build/Products/<config>/include with the mtime they had in the artifact, and SwiftPM
unpacks a downloaded artifact with the mtimes of its zip: the time of the release, not of the unpack.
The build decides that an explicit precompiled module (.pcm) is current when none of its inputs is newer
than it. So after a pin moves to an artifact released before the kept module was built (a branch switch to
an older commit, a related PR, or any release older than the last build), the build keeps the old .pcm and
the compile fails: "file '.../include/CCmuxPaletteRankerFFI/cmux_palette_ranker.h' has been modified since
the module file '.../SwiftExplicitPrecompiledModules/CCmuxPaletteRankerFFI-....pcm' was built" (exit 65),
on every retry. A header with fresh mtime makes the build rebuild that module and what imports it, an
incremental build instead of a cleared DerivedData.

Run it after the packages are resolved (the artifact unpacked) and before the build. Every header, module
map and API notes file under SOURCE_PACKAGES/artifacts whose content differs from its copy in any
DERIVED_DATA/Build/Products/*/include gets the current time. A file with no copy there (no build used it
yet) and a file whose content is unchanged keep their mtime: a module built from the same content stays
valid. SOURCE_PACKAGES defaults to DERIVED_DATA/SourcePackages (xcodebuild -clonedSourcePackagesDirPath
moves it). Prints the number of files it touched; exits 0 when there is nothing to compare.
"""
import argparse
import hashlib
import os
import sys
import time

SUFFIXES = (".h", ".hpp", ".modulemap", ".apinotes")


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.digest()


def artifact_headers(artifacts):
    """(path, path relative to its Headers folder) for each header under an xcframework slice's Headers."""
    for dirpath, dirnames, filenames in os.walk(artifacts):
        parts = dirpath.split(os.sep)
        if "Headers" not in parts:
            continue
        rel_root = os.sep.join(parts[len(parts) - parts[::-1].index("Headers"):])
        for name in filenames:
            if name.endswith(SUFFIXES):
                yield os.path.join(dirpath, name), os.path.join(rel_root, name)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("derived_data")
    ap.add_argument("--source-packages")
    args = ap.parse_args(argv)
    products = os.path.join(args.derived_data, "Build", "Products")
    artifacts = os.path.join(args.source_packages or os.path.join(args.derived_data, "SourcePackages"), "artifacts")
    if not os.path.isdir(products) or not os.path.isdir(artifacts):
        print("restamp-binary-headers: 0 (no kept build or no artifacts)")
        return 0
    includes = [os.path.join(products, d, "include") for d in sorted(os.listdir(products))]
    includes = [d for d in includes if os.path.isdir(d)]
    now = time.time()
    touched = []
    for path, rel in artifact_headers(artifacts):
        try:
            mine = None
            for inc in includes:
                copy = os.path.join(inc, rel)
                if not os.path.isfile(copy):
                    continue
                if mine is None:
                    mine = digest(path)
                if digest(copy) != mine:
                    os.utime(path, (now, now))
                    touched.append(rel)
                    break
        except OSError as err:  # an artifact being replaced under us: the build's own resolve decides
            print(f"restamp-binary-headers: skipped {path}: {err}", file=sys.stderr)
    print(f"restamp-binary-headers: {len(touched)}" + (f" ({', '.join(sorted(set(touched))[:8])})" if touched else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
