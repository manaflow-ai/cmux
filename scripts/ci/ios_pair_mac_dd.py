#!/usr/bin/env python3
"""pair-e2e's kept Mac DerivedData: one per slot, reused by the next run of the same tree.

cmux-next-ios-sim.sh pair-e2e builds a tagged Mac app (reload.sh --tag iospair-<sha8>-<pid>), and used to build it
in $work/mac-dd and delete it at the end of every run. The tag carried the run's PID, so a rerun of the same tree
paid the whole Mac build again (#74771 run 21 at f2e6e6dd, the tree of run 20's f9726c71: about 46 min on a fleet mini,
2026-12-06). Now the step keeps the last Mac DerivedData of its slot in DD_ROOT/mac-dd (DD_ROOT is the step's kept
DerivedData root: CMUX_DERIVED_DATA_SLOT, an ios-live slot's test-dd, or the checkout's .build/ios-sim-dd), with
DD_ROOT/mac-dd.key naming the tree (`git rev-parse HEAD^{tree}`), the Xcode and the tag it was built with. A run of
the same tree on the same Xcode reuses that tag and builds into that DerivedData (reload.sh, incremental: nothing to
compile); any other run removes it first, so a slot holds at most one. The key is written only after a build that
passed, and the step's EXIT removes a DerivedData with no key, or keeps it only while the volume has MIN_GIB free.

  ios_pair_mac_dd.py pick DD_ROOT TREE XCODE NEW_TAG   prints "reuse TAG" (the kept one) or "fresh NEW_TAG"
                                                       (after removing any kept one); TREE "" keeps nothing
  ios_pair_mac_dd.py keep DD_ROOT TREE XCODE TAG COMMIT  writes DD_ROOT/mac-dd.key after a build that passed
  ios_pair_mac_dd.py room PATH MIN_GIB                 exit 0 when PATH's volume has MIN_GIB GiB free, else 1 and why

Guard: tests/test_ios_pair_mac_dd.py.
"""

import json
import os
import re
import shutil
import sys
import time

# The step's own tag form (cmux_next_pair_e2e.py OWN_TAG's iospair half).
TAG = re.compile(r"iospair-[0-9a-f]+-\d+")


def paths(dd_root):
    return os.path.join(dd_root, "mac-dd"), os.path.join(dd_root, "mac-dd.key")


def app_dir(dd, tag):
    return os.path.join(dd, "Build", "Products", "Debug", f"cmux DEV {tag}.app")


def forget(dd_root):
    dd, key = paths(dd_root)
    try:
        os.unlink(key)
    except FileNotFoundError:
        pass
    shutil.rmtree(dd, ignore_errors=True)


def reusable(dd_root, tree, xcode):
    """The kept tag when DD_ROOT/mac-dd holds a passed build of TREE on XCODE, else None."""
    dd, key = paths(dd_root)
    if not tree:
        return None
    try:
        with open(key) as f:
            kept = json.load(f)
    except (OSError, ValueError):
        return None
    tag = kept.get("tag") if isinstance(kept, dict) else None
    if not isinstance(tag, str) or not TAG.fullmatch(tag):
        return None
    if kept.get("tree") != tree or kept.get("xcode") != xcode:
        return None
    if not os.path.isdir(app_dir(dd, tag)):
        return None
    # A run of this tag cut short with no EXIT (SIGKILL) left its rig keychain next to the app: the rig refuses to
    # set one up over it (RigKeychain.start), so that DerivedData is not reused.
    if os.path.exists(os.path.join(os.path.dirname(app_dir(dd, tag)), f"pair-rig-keychain-{tag}")):
        return None
    return tag


def pick(dd_root, tree, xcode, new_tag):
    tag = reusable(dd_root, tree, xcode)
    if tag:
        return f"reuse {tag}"
    forget(dd_root)
    return f"fresh {new_tag}"


def keep(dd_root, tree, xcode, tag, commit):
    if not tree or not TAG.fullmatch(tag):
        return
    _, key = paths(dd_root)
    tmp = key + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"tree": tree, "xcode": xcode, "tag": tag, "commit": commit,
                   "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}, f)
    os.replace(tmp, key)


def free_gib(path):
    while path and not os.path.exists(path):
        path = os.path.dirname(path)
    st = os.statvfs(path or "/")
    return st.f_bavail * st.f_frsize // (1 << 30)


def main(argv):
    sub, args = (argv[1], argv[2:]) if len(argv) > 1 else ("", [])
    if sub == "pick" and len(args) == 4:
        print(pick(*args))
        return 0
    if sub == "keep" and len(args) == 5:
        keep(*args)
        return 0
    if sub == "room" and len(args) == 2 and args[1].isdigit():
        free = free_gib(args[0])
        if free >= int(args[1]):
            return 0
        print(f"{free} GiB free, under the {args[1]} GiB a kept Mac DerivedData leaves free")
        return 1
    print(__doc__.split("\n\n")[-2], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
