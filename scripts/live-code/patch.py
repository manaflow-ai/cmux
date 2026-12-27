#!/usr/bin/env python3
"""Live code patch for the app (Packages/Shared/CmuxLiveCode: the macOS app, and the iPhone app in the
iOS Simulator, scripts/live-code/ios-sim.sh; the frontend command's -target and -sdk pick the platform).

Compiles edited Swift files, of any CmuxNext module, with the frontend command Xcode used for each
file's module in the running app's build (scripts/live-code/build.sh keeps it in its xcodebuild log),
with the edited files as the only primaries: every file of the module is read, only the edited ones
are compiled. Links their objects alone into one dylib, signs it ad hoc and moves it into the live folder
the app watches (CMUX_LIVE_CODE_DIR). The app repoints its functions to the patch's and redraws.

  scripts/live-code/patch.py --log OUT/xcodebuild.log --live DIR FILE.swift...
  scripts/live-code/patch.py --log LOG --live DIR --tree TREE Packages/.../FILE.swift...

--tree reads the module's sources from TREE instead of the build's checkout (try-pr.sh: the build's
commit with a pull request applied); FILE is then a path relative to the checkout's root, and the
build's generated sources (outside the checkout) stay as built.

Hot optimize: the live code build you edited, optimized while it runs, with no rebuild or relaunch.

  scripts/live-code/patch.py --log LOG --live DIR --optimize --all

--optimize compiles at -O instead of the build's -Onone; --all takes every file of the module, the
edits on disk included. A file that defines stored global or static state is left out: a patch
would bring its own copy of that state, empty, and the app's would be lost. That file's functions
keep the code they run now (the build's, or an earlier patch's).

Prints `patch.py: DIR/patch-....dylib lookup_s=... compile_s=... link_s=... place_s=... total_s=...`: finding
the build's command (cached beside the log in LOG.commands.json, so after the first save it is a JSON read), the
compile, the link and signing, the move into the live folder.

  scripts/live-code/patch.py --log LOG --module MODULE --warm

--warm only fills that cache (live mode runs it when its watcher starts).
"""
import argparse
import concurrent.futures
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

# Options whose value is an output of the build (or a temporary file the driver removed): the patch
# writes one object and nothing else.
DROP_WITH_VALUE = {
    "-o", "-supplementary-output-file-map", "-output-filelist", "-filelist", "-primary-filelist",
    "-primary-file", "-num-threads", "-index-store-path", "-index-unit-output-path",
    "-emit-module-path", "-emit-module-doc-path", "-emit-module-source-info-path", "-emit-objc-header-path",
    "-emit-dependencies-path", "-emit-reference-dependencies-path", "-serialize-diagnostics-path",
    "-emit-const-values-path", "-const-gather-protocols-file", "-emit-abi-descriptor-path",
    "-emit-api-descriptor-path", "-emit-module-interface-path", "-emit-private-module-interface-path",
    "-emit-package-module-interface-path", "-emit-loaded-module-trace-path", "-emit-tbd-path",
    "-pch-output-dir", "-emit-module-summary-path",
}
DROP = {
    "-whole-module-optimization", "-emit-module", "-emit-objc-header", "-frontend-parseable-output",
    "-index-system-modules", "-index-ignore-system-modules", "-enable-batch-mode", "-emit-dependencies",
    "-experimental-emit-module-separately",
}


def scan_commands(log, module):
    """The last frontend compile argv for `module` in the log, and its driver's .SwiftFileList.

    A cheap substring test picks the candidate lines and only the last of each kind is split: a live
    code build logs one long frontend line per batch, and splitting them all cost seconds a save."""
    needle = f"-module-name {module} "
    frontends, drivers = [], []
    with open(log, errors="replace") as lines:
        for raw in lines:
            if needle not in raw:
                continue
            text = raw.strip()
            if text.startswith("builtin-SwiftDriver "):
                if ".SwiftFileList" in text:
                    drivers.append(text)
            elif "/swift-frontend" in text and " -frontend" in text and " -c" in text:
                frontends.append(text)
    frontend, filelist = None, None
    for text in reversed(frontends):
        try:
            argv = shlex.split(text)
        except ValueError:
            continue
        start = next((i for i, a in enumerate(argv) if a.endswith("/swift-frontend")), None)
        if start is not None and "-frontend" in argv and "-c" in argv:
            frontend = argv[start:]
            break
    for text in reversed(drivers):
        try:
            argv = shlex.split(text)
        except ValueError:
            continue
        filelist = next((a[1:] for a in argv if a.startswith("@") and a.endswith(".SwiftFileList")), None)
        if filelist:
            break
    if frontend and not filelist:
        # No driver line: the frontend's own list of the module's files (a file-at-a-time build).
        filelist = next((frontend[i + 1] for i, a in enumerate(frontend[:-1]) if a == "-filelist"), None)
    return frontend, filelist


MODULE_NAME_RE = re.compile(r"-module-name\s+(\S+)")


def scan_all_commands(log):
    """One pass over `log`: the last parsable frontend and driver filelist for every module in it."""
    frontends, drivers = {}, {}
    with open(log, errors="replace") as lines:
        for raw in lines:
            if "-module-name " not in raw:
                continue
            m = MODULE_NAME_RE.search(raw)
            if not m:
                continue
            mod = m.group(1)
            text = raw.strip()
            if text.startswith("builtin-SwiftDriver "):
                if ".SwiftFileList" in text:
                    drivers.setdefault(mod, []).append(text)
            elif "/swift-frontend" in text and " -frontend" in text and " -c" in text:
                frontends.setdefault(mod, []).append(text)
    result = {}
    for mod, lines in frontends.items():
        frontend, filelist = None, None
        for text in reversed(lines):
            try:
                argv = shlex.split(text)
            except ValueError:
                continue
            start = next((i for i, a in enumerate(argv) if a.endswith("/swift-frontend")), None)
            if start is not None and "-frontend" in argv and "-c" in argv:
                frontend = argv[start:]
                break
        if not frontend:
            continue
        for text in reversed(drivers.get(mod, ())):
            try:
                argv = shlex.split(text)
            except ValueError:
                continue
            filelist = next((a[1:] for a in argv if a.startswith("@") and a.endswith(".SwiftFileList")), None)
            if filelist:
                break
        if not filelist:
            filelist = next((frontend[i + 1] for i, a in enumerate(frontend[:-1]) if a == "-filelist"), None)
        result[mod] = {"frontend": frontend, "filelist": filelist}
    return result


def commands_cache(log):
    return f"{log}.commands.json"


def _write_commands_cache(cache, known):
    temp = f"{cache}.{os.getpid()}.tmp"
    try:
        with open(temp, "w") as f:
            json.dump(known, f)
        os.replace(temp, cache)  # whole or not at all: two saves at once never read half of it
    except OSError:  # a log in a folder this user cannot write: no cache, the scan still answers
        try:
            os.unlink(temp)
        except OSError:
            pass


def warm_all_commands(log):
    """Populate LOG.commands.json for every module in `log` in one pass. Returns the module map."""
    try:
        st = os.stat(log)
    except OSError:
        return {}
    key = [st.st_size, st.st_mtime_ns]
    cache = commands_cache(log)
    try:
        with open(cache) as f:
            known = json.load(f)
    except (OSError, ValueError):
        known = {}
    if known.get("log") == key and known.get("all_scanned"):
        return known.get("modules", {})
    modules = scan_all_commands(log)
    known = {"log": key, "all_scanned": True, "modules": modules}
    _write_commands_cache(cache, known)
    return modules


def module_commands(log, module):
    """scan_commands, kept beside the log (LOG.commands.json) for every module in one pass and read
    again only when the log's size or mtime moved: each save of a live mode compiles with the same build's command."""
    try:
        st = os.stat(log)
    except OSError:
        return None, None
    key = [st.st_size, st.st_mtime_ns]
    cache = commands_cache(log)
    try:
        with open(cache) as f:
            known = json.load(f)
    except (OSError, ValueError):
        known = {}
    if known.get("log") != key:
        known = {"log": key, "modules": {}}
    hit = known["modules"].get(module)
    if hit and hit.get("frontend"):
        return hit["frontend"], hit.get("filelist")
    if known.get("all_scanned"):
        return None, None
    modules = scan_all_commands(log)
    if modules:
        known["modules"].update(modules)
        known["all_scanned"] = True
        _write_commands_cache(cache, known)
        hit = known["modules"].get(module)
        if hit and hit.get("frontend"):
            return hit["frontend"], hit.get("filelist")
        return None, None
    frontend, filelist = scan_commands(log, module)
    if frontend:
        known["modules"][module] = {"frontend": frontend, "filelist": filelist}
        _write_commands_cache(cache, known)
    return frontend, filelist


def read_filelist(path):
    with open(path) as f:
        return [line.strip().replace("\\ ", " ") for line in f if line.strip()]


def source_root(edited):
    """The git checkout the edited files are in, or None."""
    run = subprocess.run(["git", "-C", os.path.dirname(edited[0]), "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    return run.stdout.strip() if run.returncode == 0 else None


def source_commit(edited):
    """The checkout's commit, with `+dirty` when the edited files differ from it."""
    root = source_root(edited)
    if not root:
        return None
    head = subprocess.run(["git", "-C", root, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    dirty = subprocess.run(["git", "-C", root, "diff", "--quiet", "HEAD", "--", *edited]).returncode != 0
    return head + ("+dirty" if dirty else "") if head else None


def sidecar_record(edited):
    """What `cmux live-code status` shows of a patch: its commit and files."""
    return {"commit": source_commit(edited), "files": [os.path.relpath(p, source_root(edited) or "/") for p in edited]}


def checkout_root(files, module):
    """The build's checkout: the folder its module sources sit under (.../Packages/.../<module>/)."""
    for path in files:
        at = path.find("/Packages/")
        if at > 0 and f"/{module}/" in path[at:]:
            return path[:at]
    return None


def from_tree(files, tree, root):
    """The build's file list with every file of the checkout read from TREE at the same path.

    A file under the checkout that TREE lacks and ignores is a build product (Xcode's DerivedSources, when
    DerivedData sits inside the checkout, as on a fleet step) and is read from the build; one it lacks and
    does not ignore was deleted, which needs a rebuild."""
    rels = {path: path[len(root) + 1:] for path in files if path.startswith(root + "/")}
    missing = [rel for rel in rels.values() if not os.path.exists(os.path.join(tree, rel))]
    ignored = set()
    if missing:
        # Only the repository's own rules: a person's global or system excludes could name a deleted source.
        env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        listed = subprocess.run(["git", "-C", tree, "-c", "core.excludesFile=" + os.devnull, "check-ignore", "--no-index",
                                 "--stdin"], input="\n".join(missing), capture_output=True, text=True, env=env)
        ignored = set(listed.stdout.splitlines())
    moved = []
    for path in files:
        rel = rels.get(path)
        if rel is None or rel in ignored:
            moved.append(path)
        elif not os.path.exists(os.path.join(tree, rel)):
            sys.exit(f"patch.py: {rel} is in the build but not in {tree} (a deleted file needs a rebuild)")
        else:
            moved.append(os.path.join(tree, rel))
    return moved


# A Swift variable's storage (`...vp`, a static's `...vpZ`): a defined data symbol of that name means
# the object holds state of its own.
STORAGE = re.compile(r"^_\$s\S*vpZ?$")


def holds_state(obj):
    """Whether the object defines storage for a global or static variable."""
    listing = subprocess.run(["nm", "-U", obj], capture_output=True, text=True, check=True).stdout
    for line in listing.splitlines():
        fields = line.split()
        if len(fields) == 3 and fields[1] not in ("T", "t") and STORAGE.match(fields[2]):
            return True
    return False


def module_source_root(files, module):
    """The module's Sources/<module> folder on disk (or in --tree), from its file list."""
    marker = f"{os.sep}Sources{os.sep}{module}{os.sep}"
    for path in files:
        at = path.find(marker)
        if at >= 0:
            return path[:at + len(marker) - 1]
    return None


def merge_new_files(files, edited, module, explicit_module=False):
    """Include newly added Swift files under `module`'s source folder in `files` so swift-frontend
    sees new files (and existing files edited to call them) without a rebuild.
    Returns (updated_files, real_map, missing_paths)."""
    real = {path: path for path in files}
    need_realpath = any(path not in real for path in edited)
    if need_realpath:
        real = {os.path.realpath(path): path for path in files}
    src_root = module_source_root(files, module)
    src_root_real = os.path.realpath(src_root) if src_root and os.path.isdir(src_root) else None
    updated = list(files)
    # Also discover sibling new .swift files on disk under Sources/<module> (e.g. a new file added
    # in an earlier live patch that this edited file references).
    if src_root_real:
        existing_real = {os.path.realpath(p) for p in updated}
        discovered = []
        for dirpath, dirnames, filenames in os.walk(src_root_real):
            dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
            for fname in sorted(filenames):
                if not fname.endswith(".swift"):
                    continue
                full = os.path.join(dirpath, fname)
                if full not in existing_real:
                    discovered.append(full)
                    existing_real.add(full)
        for full in discovered:
            updated.append(full)
            real[full] = full
    missing = []
    for path in edited:
        if path in real:
            continue
        rpath = os.path.realpath(path)
        if rpath in real:
            real[path] = real[rpath]
            continue
        if os.path.isfile(rpath) and path.endswith(".swift"):
            in_mod = src_root_real is not None and rpath.startswith(src_root_real + os.sep)
            if in_mod or explicit_module:
                updated.append(rpath)
                real[rpath] = rpath
                real[path] = rpath
                continue
        missing.append(path)
    return updated, real, missing


INTERPOSABLE_SYM = re.compile(r"(_\$s\S+)$")


def patch_interposable_symbols(objects):
    """External (non-private-external) Swift text symbols defined by `objects`, for `-interposable_list`.
    Making the patch dylib's own Swift functions interposable lets a *subsequent* patch repoint calls
    inside this patch (e.g. editing a newly added Swift file on a later save) in one link pass."""
    if not objects:
        return []
    try:
        run = subprocess.run(["nm", "-m", "-U", *objects], stdin=subprocess.DEVNULL, capture_output=True, text=True)
    except OSError:
        return []
    if run.returncode != 0:
        return []
    syms = set()
    for line in run.stdout.splitlines():
        if "(__TEXT,__text) external " not in line or "private external" in line:
            continue
        m = INTERPOSABLE_SYM.search(line)
        if m:
            syms.add(m.group(1))
    return sorted(syms)


def compile_all(argv, work, jobs):
    """Runs the patch command once per chunk of its primaries, `jobs` at a time (one frontend compiles
    its primaries one after another). Returns the failed runs' stderr."""
    primaries = read_filelist(argv[argv.index("-primary-filelist") + 1])
    outputs = [argv[i + 1] for i, a in enumerate(argv) if a == "-o"]
    base, skip = [], False
    for arg in argv:
        if skip:
            skip = False
            continue
        if arg in ("-o", "-primary-filelist"):
            skip = True
            continue
        base.append(arg)
    size = max(1, -(-len(primaries) // jobs))
    runs = []
    for start in range(0, len(primaries), size):
        listing = os.path.join(work, f"primaries-{start}")
        with open(listing, "w") as f:
            f.write("\n".join(primaries[start:start + size]) + "\n")
        chunk = base + ["-primary-filelist", listing]
        for out in outputs[start:start + size]:
            chunk += ["-o", out]
        runs.append(chunk)
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        done = pool.map(lambda chunk: subprocess.run(chunk, capture_output=True, text=True), runs)
        return [run.stderr for run in done if run.returncode != 0]


def patch_argv(frontend, files, edited, work, optimize=False):
    """The build's command, rewritten to compile `edited` (inside `files`) into one object each."""
    argv, skip = [], False
    for arg in frontend:
        if skip:
            skip = False
            continue
        if arg in DROP_WITH_VALUE:
            skip = True
            continue
        if arg in DROP or arg.endswith(".swift"):
            continue
        argv.append("-O" if optimize and arg == "-Onone" else arg)
    listing = os.path.join(work, "sources")
    primaries = os.path.join(work, "primaries")
    with open(listing, "w") as f:
        f.write("\n".join(files) + "\n")
    with open(primaries, "w") as f:
        f.write("\n".join(edited) + "\n")
    # Numbered: two files of a module may share a name in different folders.
    objects = [os.path.join(work, f"{index}-{os.path.basename(path)[:-len('.swift')]}.o") for index, path in enumerate(edited)]
    argv += ["-filelist", listing, "-primary-filelist", primaries]
    for obj in objects:
        argv += ["-o", obj]
    return argv, objects


def module_of(path):
    """The CmuxNext module a source file belongs to: its folder under Sources/."""
    parts = os.path.realpath(path).split(os.sep)
    at = len(parts) - 1 - parts[::-1].index("Sources") if "Sources" in parts else -1
    return parts[at + 1] if 0 <= at < len(parts) - 2 else None


def module_in_log(log, path):
    """The module whose file list in the build's log holds `path`: an Xcode target's sources are in no
    Sources/ folder (the iPhone app's cmux-next-ios/App, scripts/live-code/ios-sim.sh)."""
    real = os.path.realpath(path)
    seen = set()
    with open(log, errors="replace") as lines:
        for raw in lines:
            text = raw.strip()
            if not text.startswith("builtin-SwiftDriver ") or "-module-name " not in text:
                continue
            try:
                argv = shlex.split(text)
            except ValueError:
                continue
            at = argv.index("-module-name") if "-module-name" in argv else len(argv)
            module = argv[at + 1] if at + 1 < len(argv) else None
            filelist = next((a[1:] for a in argv if a.startswith("@") and a.endswith(".SwiftFileList")), None)
            if not module or not filelist or (module, filelist) in seen or not os.path.exists(filelist):
                continue
            seen.add((module, filelist))
            if real in (os.path.realpath(f) for f in read_filelist(filelist)):
                return module
    return None


def is_device_target(target):
    """An iPhone or iPad, not its Simulator: arm64-apple-ios18.0, never arm64-apple-ios18.0-simulator."""
    return "-apple-ios" in target and not target.endswith("-simulator")


def device_sign_refusal(target, identity):
    """Why a patch for `target` cannot be signed with `identity`, or None. A device's kernel maps only
    code its app's team signed, and cmux Dev refuses an ad hoc patch (DevicePatchSignature.swift)."""
    if is_device_target(target) and identity == "-":
        return (f"patch.py: {target} is a device: an ad hoc patch never loads there; pass --sign with this Mac's "
                "Apple Development identity (scripts/live-code/ios-device.sh patch does)")
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--log", required=True, help="reload.sh's xcodebuild log of the running build")
    parser.add_argument("--module", help="every file's module (default: each file's folder under Sources/)")
    parser.add_argument("--live", required=True, help="the live folder the app watches")
    parser.add_argument("--tree", help="read the module's sources from this tree; FILE is relative to its root")
    parser.add_argument("--sign", default=os.environ.get("CMUX_LIVE_CODE_SIGN_IDENTITY", "-"),
                        help="codesign identity (default: CMUX_LIVE_CODE_SIGN_IDENTITY, else - for ad hoc); outside Debug "
                             "and bench an app signed by a team loads only a patch signed by that team")
    parser.add_argument("--unsigned", action="store_true",
                        help="leave the patch unsigned, for a Mac that signs it later (ios-device.sh with "
                             "IOS_DEVICE_COMPILE_HOST: the fleet Mac compiles, the phone's own Mac signs); --live is then a "
                             "staging folder no app watches")
    parser.add_argument("--optimize", action="store_true", help="compile at -O instead of the build's -Onone")
    parser.add_argument("--all", action="store_true", help="every file of the module, not only FILE")
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 4, help="compiles at once")
    parser.add_argument("--warm", action="store_true",
                        help="only read --module's (or with --all-modules, every module's) command from the log into LOG.commands.json")
    parser.add_argument("--all-modules", action="store_true",
                        help="with --warm: populate LOG.commands.json for every module in the log in one pass")
    parser.add_argument("files", nargs="*")
    opts = parser.parse_args()
    if opts.warm:
        if opts.all_modules:
            found = warm_all_commands(opts.log)
            if not found:
                sys.exit(f"patch.py: no frontend compile of any module in {opts.log}")
            return
        module = opts.module or "CmuxNextApp"
        frontend, _ = module_commands(opts.log, module)
        if not frontend:
            sys.exit(f"patch.py: no frontend compile of {module} in {opts.log}")
        return
    if not opts.files and not opts.all:
        parser.error("name the edited FILEs, or --all")
    started = time.time()
    # Each module's edited files compile with that module's own command; one dylib holds them all.
    # --all is one module's every file: --module's, else CmuxNextApp's.
    modules = {}
    for path in opts.files:
        module = opts.module or module_of(path) or module_in_log(opts.log, path)
        if not module:
            sys.exit(f"patch.py: {path} is in no module's Sources/ folder; pass --module")
        modules.setdefault(module, []).append(path)
    if opts.all and not modules:
        modules[opts.module or "CmuxNextApp"] = []
    if opts.all and len(modules) > 1:
        sys.exit("patch.py: --all is one module's files; these are in " + ", ".join(sorted(modules)))
    work = tempfile.mkdtemp(prefix="cmux-live-code-patch.")
    # The sidecar's commit (git, up to a few hundred ms in a big checkout) is read while the compile runs.
    sidecar_pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
    sidecar = None
    lookup_s = 0.0
    compile_started = None
    objects, argv, frontend = [], None, None
    # Every module's edited files, for the sidecar.
    all_edited = []
    plans = []
    for module, edited in modules.items():
        looked = time.time()
        frontend, filelist = module_commands(opts.log, module)
        if not frontend:
            sys.exit(f"patch.py: no frontend compile of {module} in {opts.log} (built with scripts/live-code/build.sh?)")
        if not filelist or not os.path.exists(filelist):
            sys.exit(f"patch.py: the {module} driver's file list is missing ({filelist})")
        files = read_filelist(filelist)
        if opts.tree:
            root = checkout_root(files, module)
            if not root:
                sys.exit(f"patch.py: no checkout folder in {module}'s file list")
            tree = os.path.realpath(opts.tree)
            files = from_tree(files, tree, root)
            edited = [os.path.join(tree, path) for path in edited]
        else:
            edited = [os.path.realpath(path) for path in edited]
        if opts.all:
            real = {os.path.realpath(path): path for path in files} if not opts.tree else {path: path for path in files}
            edited = list(real)
            missing = []
        else:
            files, real, missing = merge_new_files(files, edited, module, explicit_module=bool(opts.module))
        if missing:
            sys.exit(f"patch.py: not in {module}'s build: {', '.join(missing)}")
        if "-Onone" not in frontend or "-enable-testing" not in frontend:
            print(f"patch.py: warning: {module} was not built -Onone and testable; a patch may not show", file=sys.stderr)
        lookup_s += time.time() - looked  # the command, the module's file list and its real paths
        module_work = os.path.join(work, module)
        os.makedirs(module_work)
        mod_argv, module_objects = patch_argv(frontend, files, [real[path] for path in edited], module_work, optimize=opts.optimize)
        with open(os.path.join(module_work, "command"), "w") as f:
            f.write(shlex.join(mod_argv) + "\n")
        argv = mod_argv
        all_edited += edited
        plans.append((module, mod_argv, module_work, module_objects))
    if not opts.all and all_edited:
        sidecar = sidecar_pool.submit(sidecar_record, list(all_edited))
    compile_started = time.time()
    if len(plans) == 1:
        module, mod_argv, module_work, module_objects = plans[0]
        failed = compile_all(mod_argv, module_work, max(1, opts.jobs))
        if failed:
            sys.stderr.write(failed[0][-6000:])
            sys.exit(f"patch.py: the compile of {module} failed (command in {module_work}/command)")
        objects += module_objects
    else:
        per_module_jobs = max(1, opts.jobs // len(plans))
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(plans)) as mod_pool:
            futures = [(m, mw, mo, mod_pool.submit(compile_all, ma, mw, per_module_jobs))
                       for m, ma, mw, mo in plans]
            for m, mw, mo, fut in futures:
                failed = fut.result()
                if failed:
                    sys.stderr.write(failed[0][-6000:])
                    sys.exit(f"patch.py: the compile of {m} failed (command in {mw}/command)")
                objects += mo
    compiled = time.time()
    kept = 0
    if opts.all:
        # The whole module: leave out each file with state of its own (the docstring says why).
        stateless = [obj for obj in objects if not holds_state(obj)]
        kept = len(objects) - len(stateless)
        objects = stateless
        if not objects:
            sys.exit(f"patch.py: every file of {next(iter(modules))} holds state; nothing to patch")
    target = argv[argv.index("-target") + 1]
    sdk = argv[argv.index("-sdk") + 1] if "-sdk" in argv else None
    refusal = None if opts.unsigned else device_sign_refusal(target, opts.sign)
    if refusal:
        sys.exit(refusal)
    name = f"patch-{time.time_ns()}-{os.getpid()}.dylib"  # unique and in order, even for two saves in a second
    dylib = os.path.join(work, name)
    # The swiftc beside the build's frontend: the same toolchain compiles and links.
    swiftc = os.path.join(os.path.dirname(frontend[0]), "swiftc")
    link = [swiftc if os.path.exists(swiftc) else "swiftc", "-emit-library", *objects, "-o", dylib, "-target", target,
            "-module-name", "CmuxNextLiveCodePatch", "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"]
    interposable = patch_interposable_symbols(objects)
    if interposable:
        interposable_file = os.path.join(work, "interposable.txt")
        with open(interposable_file, "w") as f:
            f.write("\n".join(interposable) + "\n")
        link += ["-Xlinker", "-no_fixup_chains", "-Xlinker", "-no_deduplicate",
                 "-Xlinker", "-interposable_list", "-Xlinker", interposable_file]
    if sdk:
        link += ["-sdk", sdk]
    link_run = subprocess.run(link, capture_output=True, text=True)
    if link_run.returncode != 0:
        sys.stderr.write(link_run.stderr[-6000:])
        sys.exit("patch.py: the link failed")
    if not opts.unsigned:
        sign = subprocess.run(["codesign", "--force", "--timestamp=none", "--sign", opts.sign, dylib],
                              capture_output=True, text=True)
        if sign.returncode != 0:
            sys.stderr.write(sign.stderr[-2000:])
            sys.exit(f"patch.py: codesign --sign {opts.sign} failed")
    if opts.unsigned:
        print("patch.py: left unsigned: sign it with the app's team identity before it goes in a live folder",
              file=sys.stderr)
    elif opts.sign == "-":
        print("patch.py: signed ad hoc: only a Debug or bench build loads it (a live code NIGHTLY needs "
              "--sign with the app's team identity)", file=sys.stderr)
    linked = time.time()
    os.makedirs(opts.live, exist_ok=True)
    # The sidecar first (`cmux live-code status` shows its commit and files), then the dylib.
    record = sidecar.result() if sidecar else sidecar_record(all_edited)
    sidecar_pool.shutdown(wait=False)
    with open(os.path.join(opts.live, name[:-len(".dylib")] + ".json"), "w") as f:
        json.dump(record, f)
    # Moved into place in one step, so the app never reads a half-written file.
    hidden = os.path.join(opts.live, "." + name)
    shutil.move(dylib, hidden)
    os.replace(hidden, os.path.join(opts.live, name))
    placed = time.time()
    print(f"patch.py: {os.path.join(opts.live, name)} lookup_s={lookup_s:.3f} "
          f"compile_s={compiled - (compile_started or started):.2f} link_s={linked - compiled:.2f} "
          f"place_s={placed - linked:.3f} total_s={placed - started:.2f} "
          f"started={started:.3f} files={len(objects)} kept_for_state={kept} optimized={int(opts.optimize)}")


if __name__ == "__main__":
    main()
