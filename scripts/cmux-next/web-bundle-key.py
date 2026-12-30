#!/usr/bin/env python3
"""The source key and output digest of the cmux-next web bundles.

build-web-bundles.sh stores `--stamp` in .web-bundles.key after a build and
skips the next build while it still matches. The stamp is three fields: the
source key (every file git sees, tracked and untracked but not ignored, under
the inputs below and under every path outside webviews/ that a webviews source
imports), the output digest (every file the build wrote) and the
version of bun on PATH. A changed input, an edited or deleted output or
another bun therefore makes it differ. `--verify-stamp` prints the first two
fields only: the Xcode verify phase runs with a PATH that may lack bun.

`--inputs` prints the checkout pathspecs, one per line. `--routed` prints the
pathspecs a change to which runs the web CI checks (routed_inputs below); `--checked` adds the paths a webviews
file reads by name (checked_inputs).

The source key includes the pinned Bun and Node toolchain identity: the bun
webviews/package.json declares and the node ROOT/.node-version declares (CMUX_WEB_BUN_VERSION
or CMUX_WEB_NODE_VERSION override them), so a toolchain change cannot reuse a published
manifest for the same sources.

Usage: web-bundle-key.py ROOT [--stamp | --verify-stamp | --source | --outputs | --inputs | --routed | --checked]
"""
import contextlib
import hashlib
import json
import os
import re
import stat
import subprocess
import time
import sys

# What the builders read, besides the files outside webviews/ that a webviews
# source imports (imported_inputs below finds those). webviews/ includes its scripts, lockfile and
# xcstrings catalogs (not the strings tables: build output, ignored since #21946, made from those
# catalogs and the settings schema); schemas/settings is imported by the settings page and read
# by gen-strings.mjs; the xcstrings catalogs feed gen-strings.mjs; the What's New highlights feed
# gen-feature-tips.mjs (the agent pane's feature tips, build output gen-strings.mjs makes);
# marked.min.js is inlined into the webviews app's agent-session.html; the design, type and motion
# scales feed gen-design-scale.mjs (its Tailwind theme and token list, build output gen-strings.mjs
# makes: motion-scale.json is imported by no source, so a change to it left this key unchanged, and a
# sparse checkout given these inputs had no file for it, 2026-11-22); the acpmux protocol IR is what
# webviews' postinstall and gen-strings.mjs generate the pane's protocol types from (#50853);
# .node-version is the Node the builds run on (toolchain_identity keys its value too; listing it routes a pin-only bump).
HIGHLIGHT_GLOB = ":(glob)release-notes/next/highlights/*.md"
INPUTS = [
    "webviews",
    "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
    "schemas/settings",
    "schemas/design-scale/design-scale.json",
    "schemas/type-scale/type-scale.json",
    "schemas/motion-scale/motion-scale.json",
    HIGHLIGHT_GLOB,
    "Resources/markdown-viewer/marked.min.js",
    "scripts/build-webviews-app.sh",
    "scripts/check-webviews-bun-version.sh",
    "scripts/webviews_bun_version.py",
    "scripts/cmux-next/build-agent-pane-web.sh",
    "scripts/cmux-next/build-agent-activity-web.sh",
    "scripts/cmux-next/build-pages-web.sh",
    "scripts/cmux-next/build-optchat-inspector-web.sh",
    "scripts/cmux-next/build-web-bundles.sh",
    "scripts/cmux-next/web-bundle-key.py",
    ".node-version",
    ":(glob)Packages/macOS/CmuxNext/Sources/**/*.xcstrings",
]
# Check out every CmuxNext catalog. Hash and route only the catalogs gen-strings.mjs reads.
CATALOG_GLOB = ":(glob)Packages/macOS/CmuxNext/Sources/**/*.xcstrings"
GEN_STRINGS = "webviews/scripts/pages/gen-strings.mjs"
# A catalog is a file or a one-file-per-key directory (`<Table>.xcstrings.d`, scripts/cmux-next/string_catalogs.py);
# a directory is a pathspec of every file in it.
GEN_STRINGS_FILE = re.compile(r"""\bfile:\s*["'`]([^"'`]+\.xcstrings(?:\.d)?)["'`]""")
GEN_STRINGS_CONST = re.compile(r"""^const (\w+) = ["']([^"'$]+)["'];""", re.M)

# What the builders write (build-web-bundles.sh).
OUTPUTS = [
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
    "Resources/markdown-viewer/webviews-app",
    "Native/OptChat/optchat-chief/inspector/index.html",
]

IGNORED_NAMES = {".DS_Store"}

# The bundlers resolve relative specifiers in these files. A specifier that
# leaves webviews/ (the agent pane imports web/data/model-catalog/snapshot.json,
# the webviews app imports Resources/markdown-viewer/viewer-navigation.js) names
# an input as real as webviews/ itself. Tests, benches, the dev server, the
# acpmux dev preview (preview:dev / preview:build) and gallery entries
# (`*.gallery.ts(x)`, `*.gallery.css`: read only by the dev server and gallery:build) never
# reach a shipped bundle.
SCANNED_SUFFIXES = (".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".css", ".html")
UNSCANNED = re.compile(
    r"(^webviews/(test|bench|dev-server)/)|(^webviews/src/agent-session/acpmux-preview/)|(\.(test|spec|gallery)\.[a-z]+$)")
# Files under webviews/ that never enter any shipped production web bundle (tests, benches,
# acpmux-preview, and *.test.*/*.spec.*/*.gallery.*). Kept in routed_inputs/checked_inputs so CI
# still runs bun test on test edits, but excluded from source_key() so test/bench/gallery-only
# edits hit the published R2/local web-bundle cache instead of rebuilding all 4 Vite bundles.
# webviews/dev-server/ stays in source_key() because webviews/reactCompiler.mjs imports
# ./dev-server/viteCacheDir.mjs.
NON_BUNDLE_SOURCE = re.compile(
    r"(^webviews/(test|bench)/)|(^webviews/src/agent-session/acpmux-preview/)|(\.(test|spec|gallery)\.[a-z]+$)")
SPECIFIER = re.compile(
    r"""(?:\bfrom|\bimport|\bimport\s*\(|@import|@source|\burl\(|\bnew\s+URL\()\s*["'`]?(\.{1,2}/[^"'`)\s]+)""")
# import.meta.glob("a") and import.meta.glob(["a", "b"], ...), across lines.
GLOB_CALL = re.compile(r"""import\.meta\.glob(?:<[^>]*>)?\(\s*(\[[^\]]*\]|["'`][^"'`]*["'`])""", re.S)
GLOB_STRING = re.compile(r"""["'`](!?\.{1,2}/[^"'`]+)["'`]""")
VITE_QUERY = re.compile(r"\?(raw|url|inline|worker|sharedworker|no-inline)(&.*)?$")
FILE_SUFFIXES = ("", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".json")
INDEX_FILES = ("/index.ts", "/index.tsx", "/index.js")
BRACES = re.compile(r"\{([^{}]*)\}")


def expand_braces(pattern):
    m = BRACES.search(pattern)
    if not m:
        return [pattern]
    return [x for alt in m.group(1).split(",") for x in expand_braces(pattern[:m.start()] + alt + pattern[m.end():])]


def unresolved(message):
    """A specifier the key cannot follow. Builds go on (stderr only); the CI check
    (tests/test_web_bundle_key_inputs.sh) sets WEB_BUNDLE_KEY_STRICT=1 and fails."""
    if os.environ.get("WEB_BUNDLE_KEY_STRICT") == "1":
        sys.exit(f"web-bundle-key: {message}")
    print(f"web-bundle-key: warning: {message}", file=sys.stderr)


_TRACKED = {}


def tracked_directories(files):
    """The ancestor directories of index paths, visiting each unique parent once."""
    dirs = set()
    for rel in files:
        parent = rel.rpartition("/")[0]
        # A seen directory already contributed every ancestor.
        while parent and parent not in dirs:
            dirs.add(parent)
            parent = parent.rpartition("/")[0]
    return dirs


def tracked(root):
    """(files, directories) git's index holds under ROOT, skip-worktree entries included: a sparse checkout (hot-verify's
    web tree, `cmux app try`'s, wt's) leaves most folders off disk, and an import into one resolved to no file, so
    the key and the sparse patterns named a bare `web/services/upstreamError` that matches nothing and the dev server
    served Vite's "Failed to resolve import" overlay (cmux#72893's look, 2026-12-03)."""
    if root not in _TRACKED:
        listed = subprocess.run(["git", "-C", root, "ls-files", "-z", "--cached"], capture_output=True)
        files = {os.fsdecode(p) for p in listed.stdout.split(b"\0") if p} if listed.returncode == 0 else set()
        _TRACKED[root] = (files, tracked_directories(files))
    return _TRACKED[root]


def resolve(root, target):
    """The file a bundler resolves `target` to (a file before a directory index), or the
    directory itself, or None. A file or folder the index tracks counts though a sparse checkout left it off disk."""
    files, dirs = tracked(root)
    for candidate in [target + s for s in FILE_SUFFIXES] + [target + s for s in INDEX_FILES]:
        if candidate in files or os.path.isfile(os.path.join(root, candidate)):
            return candidate
    return target if target in dirs or os.path.isdir(os.path.join(root, target)) else None


def read_source(root, rel):
    """REL's text: the file on disk, else its blob in the index (a sparse checkout's skipped file), else None. An
    import is followed through a file the checkout does not hold, so the inputs are the same on a sparse tree and a full one."""
    try:
        with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        pass
    if rel in tracked(root)[0]:
        blob = index_blob(root, rel)
        if blob is not None:
            return blob.decode("utf-8", errors="replace")
    return None


_BATCH = {}
_PREFETCHED = {}
_STAGED = {}
# Which named objects this clone lacks, never fetching (scripts/ci/git_tree.py's MISSING_ARGS).
MISSING_ARGS = ("rev-list", "--objects", "--no-walk", "--filter=tree:1", "--ignore-missing", "--missing=print",
                "--stdin")
PREFETCH_SECONDS = 300


def prefetch_blobs(root, rels):
    """Fetch, in one request, the blobs of RELS (paths ROOT's index tracks) that a sparse blob-less checkout left off
    disk and never fetched. Without it each `cat-file --batch` read of such a file was its own lazy fetch where git
    ignores GIT_NO_LAZY_FETCH (before 2.44: the lane-host runners' 2.43), one round trip, one promisor pack and one
    auto-gc each, and hot-verify's plan of cmux#80169 read webviews/ that way past its 600 s bound (2026-12-11).

    Only the files imported_inputs reads, one wave of its walk at a time: the first version fetched every scanned
    source of the whole index (16,104 blobs, web/, backend/, workers/ and webviews' tests included, where the walk
    reads 4,438), 129 s of fetch and index-pack on a Mac, and cmux#77485's plan still ran past 600 s on the lane-host
    runners twice (jobs 150315309803, 150388552444). Best effort: a failure leaves the lazy reads as they were."""
    done = _PREFETCHED.setdefault(root, set())
    rels = {rel for rel in rels if rel not in done}
    done.update(rels)
    if not rels:
        return
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0"}
    try:
        # The promisor remote: extensions.partialClone (a `clone --filter`), else a remote.NAME.promisor (an
        # `init` and `fetch --filter`, as the workflows' checkouts are made, sets only that).
        remote = subprocess.run(["git", "-C", root, "config", "--get", "extensions.partialClone"],
                                capture_output=True, text=True, timeout=30).stdout.strip()
        if not remote:
            listed = subprocess.run(["git", "-C", root, "config", "--bool", "--get-regexp", r"^remote\..*\.promisor$"],
                                    capture_output=True, text=True, timeout=30).stdout.splitlines()
            remote = next((key[len("remote."):-len(".promisor")] for key, _, value in
                           (line.partition(" ") for line in listed) if value == "true"), "")
        if not remote:
            return
        oids = missing_regular_blob_oids(root, rels)
        if not oids:
            return
        probe = subprocess.run(["git", "-C", root, *MISSING_ARGS], input="".join(f"{o}\n" for o in sorted(oids)),
                               capture_output=True, text=True, env=env, timeout=60)
        if probe.returncode:
            return
        present = {line.split()[0] for line in probe.stdout.splitlines() if line and not line.startswith("?")}
        missing = sorted(oids - present)
        if not missing:
            return
        subprocess.run(["git", "-C", root, "-c", "fetch.negotiationAlgorithm=noop", "-c", "maintenance.auto=false",
                        "-c", "gc.auto=0", "fetch", remote, "--no-tags", "--no-write-fetch-head",
                        "--recurse-submodules=no", "--filter=blob:none", "--stdin"],
                       input="".join(f"{o}\n" for o in missing), capture_output=True, text=True, env=env,
                       timeout=PREFETCH_SECONDS)
    except (OSError, subprocess.SubprocessError):
        return


def missing_regular_blob_oids(root, rels):
    """Select the wave's missing regular files without scanning the whole index."""
    staged = staged_blobs(root)
    oids = set()
    for rel in rels:
        entry = staged.get(rel)
        if entry is None:
            continue
        mode, oid = entry
        if mode in ("100644", "100755") and not os.path.isfile(os.path.join(root, rel)):
            oids.add(oid)
    return oids


def staged_blobs(root):
    """{path: (mode, blob id)} of ROOT's index, read once per ROOT."""
    if root not in _STAGED:
        out = {}
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            listed = subprocess.run(["git", "-C", root, "ls-files", "-s", "-z"], capture_output=True, timeout=60)
            for entry in listed.stdout.split(b"\0"):
                meta, _, path = entry.partition(b"\t")
                fields = meta.split()
                if len(fields) == 3:
                    out[os.fsdecode(path)] = (fields[0].decode(), fields[1].decode())
        _STAGED[root] = out
    return _STAGED[root]


def index_blob(root, rel):
    """REL's blob in ROOT's index, through one `git cat-file --batch` per ROOT, or None. One process for every read:
    a `git cat-file blob :PATH` each opened the repository again (its ~1,000 promisor packs listed per process), and a
    sparse blob-less checkout read webviews/ that way, file by file, for 40+ min (2026-12-06). 300 files: 11.3 s one
    process each, 0.1 s through one --batch. A dead or confused reader falls back to the old one-shot read for that
    file."""
    proc = _BATCH.get(root)
    if proc is None or proc.poll() is not None:
        try:
            proc = subprocess.Popen(["git", "-C", root, "cat-file", "--batch"], stdin=subprocess.PIPE,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        except OSError:
            proc = None
        _BATCH[root] = proc
    if proc is not None and "\n" not in rel:
        try:
            proc.stdin.write(f":{rel}\n".encode())
            proc.stdin.flush()
            header = proc.stdout.readline().split()
            if len(header) == 2 and header[1] == b"missing":
                return None
            if len(header) == 3:
                body = proc.stdout.read(int(header[2]) + 1)
                if len(body) == int(header[2]) + 1:
                    return body[:-1] if header[1] == b"blob" else None
        except (OSError, ValueError):
            pass
        _BATCH[root] = None  # out of step: never read another answer from it
        try:
            proc.kill()
        except OSError:
            pass
    blob = subprocess.run(["git", "-C", root, "cat-file", "blob", f":{rel}"], capture_output=True)
    return blob.stdout if blob.returncode == 0 else None


def git_files(root, pathspecs):
    if not pathspecs:
        return []
    listed = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *pathspecs],
        check=True, capture_output=True).stdout.split(b"\0")
    return sorted({os.fsdecode(p) for p in listed if p})


SPEC_PATH = re.compile(r"""\.{1,2}/[^"'`)\s]+""")
# SPECIFIER's lead-ins, each without the \s* that separates it from the path. The \b ones need a non-word character
# (or the start) before them.
LEADS = (("from", True), ("import", True), ("@import", False), ("@source", False), ("url(", True))


def lead_before(text, end, floor):
    """True when TEXT[:END] ends in one of SPECIFIER's lead-ins and its \\s* (and optional quote) starting at or
    after FLOOR, the end of the previous match, as finditer would find it."""
    if end > floor and text[end - 1] in "\"'`":
        end -= 1
    while end > floor and text[end - 1].isspace():
        end -= 1
    if end > floor and text[end - 1] == "(":
        # import\s*\( : the paren, any space, then the word.
        word_end = end - 1
        while word_end > floor and text[word_end - 1].isspace():
            word_end -= 1
        if bounded_word_ends(text, word_end, "import", floor):
            return True
        # new\s+URL\( : URL right before the paren, at least one space, then new.
        start = end - 1 - len("URL")
        if start > floor and text.startswith("URL", start) and text[start - 1].isspace():
            new_end = start - 1
            while new_end > floor and text[new_end - 1].isspace():
                new_end -= 1
            if bounded_word_ends(text, new_end, "new", floor):
                return True
    for word, bounded in LEADS:
        if bounded:
            if bounded_word_ends(text, end, word, floor):
                return True
        elif end - len(word) >= floor and text.startswith(word, end - len(word)):
            return True
    return False


def bounded_word_ends(text, end, word, floor):
    """\\bWORD ends at END, starting at or after FLOOR (the \\b looks at the character before, as re's does)."""
    start = end - len(word)
    return start >= floor and text.startswith(word, start) and not (start and is_word(text[start - 1]))


def is_word(char):
    return char.isalnum() or char == "_"


def relative_specifiers(text):
    """SPECIFIER.finditer(TEXT)'s group 1, found from each "./" back to its lead-in rather than by trying every lead-in
    at every character: the regex took 9.5 s on webviews/ (33 MB, direct.ts alone 1 MB) on Python 3.9, most of a
    `cmux app try`'s plan (team-dev-build-swap's retry: plan 3.5 s of a 5 s budget). Same matches, in order, with
    finditer's no-overlap rule (tests/test_web_bundle_key_specifiers.py holds it to the regex)."""
    floor = 0
    at = text.find("./")
    while at != -1:
        start = at - 1 if at and text[at - 1] == "." else at
        path = SPEC_PATH.match(text, start)
        if path and lead_before(text, start, floor):
            yield path.group(0)
            floor = path.end()
            at = text.find("./", floor)
        else:
            at = text.find("./", at + 1)


def specifiers(text):
    yield from relative_specifiers(text)
    for m in GLOB_CALL.finditer(text):
        for g in GLOB_STRING.finditer(m.group(1)):
            yield g.group(1)


def _extract_external_specifiers(rel, text):
    out = []
    rel_dir = os.path.dirname(rel)
    for spec in specifiers(text):
        if spec.startswith("!"):
            continue
        cleaned = VITE_QUERY.sub("", spec.split("#", 1)[0])
        target = os.path.normpath(os.path.join(rel_dir, cleaned))
        if target.startswith("..") or target == "webviews" or target.startswith("webviews/"):
            continue
        out.append([cleaned, target])
    return out


def imported_inputs(root):
    """Pathspecs outside webviews/ that a bundled webviews source imports, followed
    through the imported files themselves."""
    DIGESTS.bind(root)
    abs_root = os.path.abspath(root)
    found = set()
    spec_seen = set()
    queue = [rel for rel in git_files(root, ["webviews"])
             if rel.endswith(SCANNED_SUFFIXES) and not UNSCANNED.search(rel)]
    seen = set(queue)
    while queue:
        rel = queue[-1]
        full = os.path.join(abs_root, rel)
        try:
            st = os.lstat(full)
        except OSError:
            st = None
        if st is None and rel not in _PREFETCHED.get(root, ()):
            prefetch_blobs(root, queue)  # this wave's skipped files in one fetch, before any is read
        queue.pop()
        if st is not None and stat.S_ISREG(st.st_mode):
            spec_seen.add(full)
            ext_specs = DIGESTS.external_specifiers(rel, full, st=st, abs_key=full)
        else:
            text = read_source(root, rel)
            if text is None:
                continue
            ext_specs = _extract_external_specifiers(rel, text)
        for spec, target in ext_specs:
            if "${" in target:
                unresolved(f"{rel} imports {spec}, a template the key cannot resolve; "
                           "import a literal path or add the directory to INPUTS")
                continue
            if any(c in target for c in "*?[{"):
                globs = [":(glob)" + g for g in expand_braces(target)]
                if not git_files(root, globs):
                    unresolved(f"{rel} imports {spec}, which matches no file")
                found.update(globs)
                continue
            path = resolve(root, target)
            if path is None:
                unresolved(f"{rel} imports {spec}, which resolves to no file ({target})")
                path = target
            found.add(path)
            if path not in seen and path.endswith(SCANNED_SUFFIXES) \
                    and (path in tracked(root)[0] or os.path.isfile(os.path.join(root, path))):
                seen.add(path)
                queue.append(path)
    DIGESTS.mark_specifiers_walked(spec_seen)
    return sorted(found)


# The generators the bundle build runs: the webviews scripts webviews/package.json's postinstall and build and
# build-web-bundles.sh start, and the modules they import. One that reads outside webviews/ declares what in a
# `// web-bundle-inputs: PATHSPEC ...` line (`none` for none), and those pathspecs join the source key, so the publish
# job's sparse checkout carries them (it adds every --inputs path) and a change to one moves the key. cmux#79065's
# gen-github-refs-wasm.mjs built cmux-tui crate cmux-github-refs in postinstall without it in the key: the sparse
# checkout left the crate out and every publish run from 2026-12-10 06:47Z failed with ENOENT. undeclared_generators
# finds a generator that climbs out of webviews/ with no such line (tests/test_web_bundle_generator_inputs.py).
BUILD_RUNNERS = ("webviews/package.json", "scripts/cmux-next/build-web-bundles.sh")
RUNNER_SCRIPTS = ("postinstall", "build")
GENERATOR_RUN = re.compile(r"(?:^|[\s;&|(])(?:bun|node)\s+(scripts/[\w./-]+\.(?:mjs|js|ts))\b", re.M)
DECLARED_INPUTS = re.compile(r"^\s*//\s*web-bundle-inputs:[ \t]*(.*)$", re.M)
PARENT_LITERAL = re.compile(r"""["'`]((?:\.\./)*\.\.)/?["'`]""")


def build_generators(root):
    """{module: its text} for every webviews module the bundle build runs (BUILD_RUNNERS), with the modules it
    imports (relative specifiers inside webviews/), as the index or the disk holds them."""
    queue = []
    for runner in BUILD_RUNNERS:
        text = read_source(root, runner) or ""
        if runner.endswith(".json"):
            try:
                scripts = json.loads(text).get("scripts") or {}
            except ValueError:
                scripts = {}
            text = "\n".join(str(scripts.get(name) or "") for name in RUNNER_SCRIPTS)
        queue += ["webviews/" + m.group(1) for m in GENERATOR_RUN.finditer(text)]
    found = {}
    while queue:
        rel = queue.pop()
        if rel in found:
            continue
        text = read_source(root, rel)
        if text is None:
            continue
        found[rel] = text
        for spec in specifiers(text):
            target = os.path.normpath(os.path.join(os.path.dirname(rel), spec.split("?", 1)[0]))
            if target.startswith("webviews/"):
                path = resolve(root, target)
                if path and path.endswith(SCANNED_SUFFIXES) and path not in found:
                    queue.append(path)
    return found


def declared_inputs(text):
    """The pathspecs a generator's `web-bundle-inputs:` lines name, or None when it has no such line."""
    lines = DECLARED_INPUTS.findall(text)
    if not lines:
        return None
    return [p for line in lines for p in line.split() if p != "none"]


def generator_inputs(root):
    """The pathspecs the bundle build's generators declare they read outside webviews/ (build_generators)."""
    found = []
    for text in build_generators(root).values():
        for p in declared_inputs(text) or []:
            if p not in found:
                found.append(p)
    return found


def climbs_out(rel, text):
    """Whether REL's TEXT names enough `..` segments to reach above webviews/ (counted over all its `..` literals:
    `join(here, "..")` then `join(webviews, "..", "cmux-tui")` climbs one past the folder it started in)."""
    depth = rel.count("/") - 1  # folders below webviews/
    return sum(m.group(1).count("..") for m in PARENT_LITERAL.finditer(text)) > depth


def undeclared_generators(root):
    """The generators the bundle build runs that climb out of webviews/ (climbs_out) and declare nothing they read
    there, so the source key and the publish job's sparse checkout may lack an input."""
    return sorted(rel for rel, text in build_generators(root).items()
                  if declared_inputs(text) is None and climbs_out(rel, text))


def source_inputs(root):
    inputs = INPUTS + [p for p in generator_inputs(root) if p not in INPUTS]
    return inputs + [p for p in imported_inputs(root) if p not in inputs]


def gen_strings_catalogs(root):
    """The string catalogs outside webviews/ that gen-strings.mjs reads (`file:` entries, with its
    `const NAME = "..."` prefixes substituted), or None when it is unreadable, names none, or names
    one through a template it cannot resolve."""
    try:
        with open(os.path.join(root, GEN_STRINGS), encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return None
    return gen_strings_catalogs_in(text)


def gen_strings_catalogs_in(text):
    """gen_strings_catalogs over gen-strings.mjs's TEXT (hot-apply.py reads it from a commit, not a checkout)."""
    consts = dict(GEN_STRINGS_CONST.findall(text))
    found = set()
    # A single dynamic catalog alongside literal entries must keep the full glob.
    entries = list(GEN_STRINGS_FILE.finditer(text))
    if len(entries) != len(re.findall(r"\bfile\s*:", text)):
        return None
    for m in entries:
        path = re.sub(r"\$\{(\w+)\}", lambda g: consts.get(g.group(1), g.group(0)), m.group(1))
        if "${" in path:
            return None
        if not (path == "webviews" or path.startswith("webviews/")):
            found.add(path)
    return sorted(found) or None


def routed_inputs(root):
    """Pathspecs whose change runs the web CI checks (scripts/ci/detect_ci_change_areas.py's web
    area and scripts/ci/web_subareas.py's react-apps subarea): the checkout inputs, with the
    catalog glob narrowed to the catalogs gen-strings.mjs reads, so a string edit in a Swift
    catalog no web page shows does not wake the web checks. Unresolvable catalogs keep the glob."""
    inputs = source_inputs(root)
    catalogs = gen_strings_catalogs(root)
    if catalogs is None:
        return inputs
    return [p for p in inputs if p != CATALOG_GLOB] + catalogs


# A repository path a webviews file (a test included) names as a quoted literal: a test that reads a Swift source, a
# fixture or a schema by its path, or an fs read relative to the file. Not a bundle input (the source key leaves it
# out), but its change can turn such a test red: #64614 deleted a Swift file heldMessage.test.tsx read by path, no
# web check ran, and the test sat red on feat-cmux-next. One segment per `[...]+` keeps the match linear.
NAMED_PATH = re.compile(
    r"""["'`]((?:\.{1,2}/)*[\w@+-][\w@+.-]*(?:/[\w@+.-]+)+\.(?:swift|rs|json|xcstrings|toml|ya?ml|md|py|sh|txt|css|"""
    r"""plist|strings|html|js|mjs|ts|tsx))["'`]""")
NAMED_PATH_SUFFIXES = SCANNED_SUFFIXES + (".json",)


def named_paths(rel, text, tops):
    """The paths outside webviews/ that webviews file REL's TEXT names (NAMED_PATH), as repository paths: a literal
    starting with ./ or ../ against REL's folder, any other against the root; kept when its first segment is one of
    TOPS (the root's entries), so a path need not exist (a test still naming a deleted file is the red to catch)."""
    found = set()
    for m in NAMED_PATH.finditer(text):
        spec = m.group(1)
        # `webviews/src/../../README.md` is a path rule's sample, not a read: a reader climbs at the start only. Taken
        # as README.md, it ran every web check on each README change (from #87573 on).
        if "/../" in re.sub(r"^(?:\.{1,2}/)+", "", spec):
            continue
        target = os.path.normpath(os.path.join(os.path.dirname(rel), spec) if spec.startswith(".") else spec)
        if target.startswith("..") or target.startswith("webviews/") or target.split("/", 1)[0] not in tops:
            continue
        found.add(target)
    return found


def repo_tops(root):
    """The root's entries, tracked (a sparse checkout has no folder for most) or on disk, less webviews/."""
    listed = subprocess.run(["git", "-C", root, "ls-tree", "--name-only", "-z", "HEAD"], capture_output=True)
    tracked = {os.fsdecode(p) for p in listed.stdout.split(b"\0") if p} if listed.returncode == 0 else set()
    return (tracked | set(os.listdir(root))) - {"webviews", ".git", "node_modules"}


def read_inputs(root):
    """{path: the webviews files naming it} for every path outside webviews/ a webviews file names (named_paths)."""
    tops = repo_tops(root)
    out = {}
    for rel in git_files(root, ["webviews"]):
        if not rel.endswith(NAMED_PATH_SUFFIXES):
            continue
        try:
            with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        for target in named_paths(rel, text, tops):
            out.setdefault(target, set()).add(rel)
    return out


def possible_tip(data):
    # gen-feature-tips.mjs lowercases the trimmed key before comparing it to "tip".
    # Keep any occurrence, even in prose, so malformed tips still reach validation.
    return b"tip" in data.lower()


def tip_inputs(root, base, head):
    """Keep both sides of deletions and renames. Missing history keeps the broad route."""
    if not base or not head:
        return None
    directory = "release-notes/next/highlights"
    blobs = {}
    for rev in (base, head):
        tree = subprocess.run(
            ["git", "ls-tree", "-z", "--end-of-options", rev, "--", directory + "/"],
            cwd=root, capture_output=True,
        )
        if tree.returncode or not tree.stdout:
            return None
        for entry in tree.stdout.rstrip(b"\0").split(b"\0"):
            info, path = entry.split(b"\t", 1)
            if not path.endswith(b".md"):
                continue
            mode, kind, oid = info.split()
            if kind != b"blob" or not mode.startswith(b"100"):
                return None
            blobs.setdefault(oid, set()).add(os.fsdecode(path))
    result = subprocess.run(
        ["git", "cat-file", "--batch"], cwd=root, capture_output=True,
        input=b"".join(oid + b"\n" for oid in blobs),
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1"},
    )
    if result.returncode:
        return None
    tips = set()
    pos = 0
    for oid, paths in blobs.items():
        end = result.stdout.find(b"\n", pos)
        header = result.stdout[pos:end].split()
        if len(header) != 3 or header[:2] != [oid, b"blob"]:
            return None
        pos = end + 1 + int(header[2])
        if result.stdout[pos:pos + 1] != b"\n":
            return None
        if possible_tip(result.stdout[end + 1:pos]):
            tips.update(paths)
        pos += 1
    return sorted(tips)


def checked_inputs(root):
    """Pathspecs whose change runs the web checks that test webviews (the web area, react-apps-check): routed_inputs
    and the paths a webviews file reads by name (read_inputs). Not compile_preflight's bundle check: a test-only read
    rebuilds no bundle."""
    inputs = routed_inputs(root)
    base = os.environ.get("CMUX_WEB_DIFF_BASE")
    if base and HIGHLIGHT_GLOB in inputs:
        tips = tip_inputs(root, base, "HEAD")
        if tips is not None:
            inputs = [p for p in inputs if p != HIGHLIGHT_GLOB] + tips
    return inputs + sorted(read_inputs(root))


def _glob_regex(pattern):
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out += "(?:.*/)?"; i += 3
        elif pattern.startswith("**", i):
            out += ".*"; i += 2
        elif pattern[i] == "*":
            out += "[^/]*"; i += 1
        elif pattern[i] == "?":
            out += "[^/]"; i += 1
        else:
            out += re.escape(pattern[i]); i += 1
    return re.compile(out + r"\Z")


def pathspec_matcher(pathspecs):
    """A predicate for repository paths matching any of `pathspecs` (a file, a directory and
    everything under it, or a `:(glob)` pattern), as git ls-files reads them."""
    exact, globs = [], []
    for spec in pathspecs:
        if spec.startswith(":(glob)"):
            globs.append(_glob_regex(spec[len(":(glob)"):]))
        else:
            exact.append(spec.rstrip("/"))
    prefixes = tuple(p + "/" for p in exact)
    exact = frozenset(exact)
    return lambda path: path in exact or path.startswith(prefixes) or any(g.match(path) for g in globs)


def _read_digest(path):
    with open(path, "rb") as f:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(f, "sha256").hexdigest()
        h = hashlib.sha256()
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
        return h.hexdigest()


class DigestCache:
    """File digests remembered by stat, as git's index remembers them: (device, inode, size, mtime, ctime) unchanged
    means the bytes are unchanged, so the file is not read again. Every write moves ctime, which nothing can set
    back. A file changed within RACY_NS of its stat is not remembered (git's racy-clean rule: a write in the same
    timestamp tick would look unchanged). The key is the same with or without the cache; CMUX_WEB_BUNDLE_KEY_CACHE=0
    turns it off, CMUX_WEB_BUNDLE_KEY_CACHE=DIR moves it. 2026-12-13: the dev loop's startup reload spent 3.5 s here
    (the Xcode "Verify web bundles" phase re-hashes ~22,000 files reload.sh had hashed moments before);
    file_digest's reads were 2.6 s of a 4.4 s --verify-stamp."""

    RACY_NS = 2_000_000_000
    VERSION = 1

    @staticmethod
    def _specifiers_code_key():
        path = globals().get("__file__")
        if not path:
            return None
        try:
            return _read_digest(path)
        except OSError:
            return None

    def __init__(self):
        self.path = None
        self.entries = {}
        self.specifiers = {}
        self.walked_specifiers = None
        self.specifiers_key = self._specifiers_code_key()
        self.dirty = False
        where = os.environ.get("CMUX_WEB_BUNDLE_KEY_CACHE", "")
        if where == "0":
            return
        if not where:
            base = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), "Library", "Caches")
            where = os.path.join(base, "cmux-next-web-bundle-key")
        self.dir = where
        self.root = None

    def bind(self, root):
        if not getattr(self, "dir", None) or self.root is not None:
            return
        self.root = os.path.realpath(root)
        name = hashlib.sha256(os.fsencode(self.root)).hexdigest()[:24]
        self.path = os.path.join(self.dir, f"{name}.json")
        with contextlib.suppress(OSError, ValueError):
            with open(self.path) as f:
                data = json.load(f)
            if data.get("version") == self.VERSION and data.get("root") == self.root:
                self.entries = data.get("files", {})
                loaded_specs = data.get("specifiers")
                if (self.specifiers_key is not None
                        and data.get("specifiers_key") == self.specifiers_key
                        and isinstance(loaded_specs, dict)):
                    self.specifiers = loaded_specs

    def mark_specifiers_walked(self, seen):
        self.walked_specifiers = set(seen)

    def digest(self, path, st=None, abs_key=None):
        if self.path is None:
            return _read_digest(path)
        if st is None:
            st = os.stat(path)
        sig = [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]
        key = abs_key if abs_key is not None else os.path.abspath(path)
        hit = self.entries.get(key)
        if hit and hit[0] == sig:
            return hit[1]
        digest = _read_digest(path)
        settled = time.time_ns() - self.RACY_NS
        if st.st_mtime_ns < settled and st.st_ctime_ns < settled:
            self.entries[key] = [sig, digest]
            self.dirty = True
        elif hit:
            del self.entries[key]
            self.dirty = True
        return digest

    def external_specifiers(self, rel, path, st=None, abs_key=None):
        if self.path is None:
            with open(path, encoding="utf-8", errors="replace") as f:
                return _extract_external_specifiers(rel, f.read())
        if st is None:
            st = os.lstat(path)
        sig = [st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns]
        key = abs_key if abs_key is not None else os.path.abspath(path)
        hit = self.specifiers.get(key)
        if hit and hit[0] == sig:
            return hit[1]
        with open(path, encoding="utf-8", errors="replace") as f:
            ext = _extract_external_specifiers(rel, f.read())
        settled = time.time_ns() - self.RACY_NS
        if st.st_mtime_ns < settled and st.st_ctime_ns < settled:
            self.specifiers[key] = [sig, ext]
            self.dirty = True
        elif hit:
            del self.specifiers[key]
            self.dirty = True
        return ext

    def save(self, seen=None):
        if self.path is None or not self.dirty:
            return
        files = self.entries if seen is None else {k: v for k, v in self.entries.items() if k in seen}
        if self.walked_specifiers is None:
            specs = self.specifiers
        else:
            specs = {k: v for k, v in self.specifiers.items() if k in self.walked_specifiers}
        payload = {"version": self.VERSION, "root": self.root, "files": files}
        if self.specifiers_key is not None:
            payload["specifiers_key"] = self.specifiers_key
            payload["specifiers"] = specs
        with contextlib.suppress(OSError):
            os.makedirs(self.dir, exist_ok=True)
            self.prune()
            tmp = f"{self.path}.{os.getpid()}.tmp"
            with open(tmp, "w") as f:
                json.dump(payload, f, separators=(",", ":"))
            os.replace(tmp, self.path)
            self.dirty = False


    PRUNE_AGE_S = 14 * 86400

    def prune(self):
        """Drop other checkouts' caches (one file each, ~6 MB) untouched for PRUNE_AGE_S: a removed checkout's file
        goes by itself."""
        cutoff = time.time() - self.PRUNE_AGE_S
        with contextlib.suppress(OSError):
            for entry in os.scandir(self.dir):
                with contextlib.suppress(OSError):
                    if entry.name.endswith((".json", ".tmp")) and entry.stat().st_mtime < cutoff:
                        os.unlink(entry.path)


DIGESTS = DigestCache()


def file_digest(path, st=None, abs_key=None):
    return DIGESTS.digest(path, st, abs_key=abs_key)


def declared_bun_version(root):
    # scripts/webviews_bun_version.py is the one reader of the pin (the pre-commit hook and
    # check-webviews-bun-version.sh use it too); it sits one folder up, here and in the
    # installed hook copy. No pin it accepts stops the key: a guessed version would key
    # bundles to a toolchain nobody declared.
    import importlib.util

    reader_path = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "webviews_bun_version.py")
    spec = importlib.util.spec_from_file_location("webviews_bun_version", reader_path)
    reader = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(reader)
    try:
        return reader.bun_version(os.path.join(root, "webviews/package.json"))
    except ValueError as error:
        sys.exit(f"web-bundle-key: {error}")


# The Node every tree from before .node-version existed was keyed and built with (the old
# CMUX_WEB_NODE_VERSION default). A tree without the file keeps the key it always had; it is
# history, not a pin: a tree that has .node-version is keyed on that file only.
PRE_NODE_VERSION_FILE_NODE = "24.22.1"


def declared_node_version(root):
    # .node-version at ROOT is the one Node pin (every setup-node step reads it with
    # node-version-file). A tree from before that file (a web bisect candidate, a fixture repo)
    # keys as it did then.
    try:
        with open(os.path.join(root, ".node-version"), encoding="utf-8") as handle:
            value = handle.read().strip()
    except FileNotFoundError:
        return PRE_NODE_VERSION_FILE_NODE
    if not value:
        sys.exit(f"web-bundle-key: {os.path.join(root, '.node-version')} is empty; it must hold one Node version")
    return value

def toolchain_identity(root):
    # The pins are webviews/package.json devEngines (bun) and .node-version (node).
    # CMUX_WEB_BUN_VERSION / CMUX_WEB_NODE_VERSION, when set, are used without reading the pins.
    bun = normalize_toolchain_version(os.environ.get("CMUX_WEB_BUN_VERSION") or declared_bun_version(root))
    node = normalize_toolchain_version(os.environ.get("CMUX_WEB_NODE_VERSION") or declared_node_version(root))
    return f"bun={bun}\nnode={node}\n"


def normalize_toolchain_version(value):
    """Normalize runtime version output for stable manifest comparisons."""
    return value.strip().removeprefix("v")


def manifest_matches_toolchain(manifest, bun, node):
    return all(
        normalize_toolchain_version(manifest.get(name, "")) == normalize_toolchain_version(expected)
        for name, expected in (("bun", bun), ("node", node))
    )


def source_key(root, *, seen_out=None, save=True):
    h = hashlib.sha256()
    h.update(b"web-bundle-toolchain\0" + toolchain_identity(root).encode())
    DIGESTS.bind(root)
    abs_root = os.path.abspath(root)
    seen = set()
    highlight = pathspec_matcher([HIGHLIGHT_GLOB])
    for rel in git_files(root, routed_inputs(root)):
        if NON_BUNDLE_SOURCE.search(rel):
            continue
        path = os.path.join(abs_root, rel)
        # A tracked file deleted in the worktree is listed but absent.
        try:
            st = os.lstat(path)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode):
            if highlight(rel):
                with open(path, "rb") as f:
                    if not possible_tip(f.read()):
                        continue
            seen.add(path)
            h.update(os.fsencode(rel) + b"\0" + file_digest(path, st, abs_key=path).encode() + b"\n")
    if seen_out is not None:
        seen_out.update(seen)
    if save:
        # Standalone --source preserves any cached output digests instead of pruning them.
        DIGESTS.save()
    return h.hexdigest()


def bun_version():
    try:
        return subprocess.run(["bun", "--version"], capture_output=True, text=True).stdout.strip() or "none"
    except FileNotFoundError:
        return "none"


def output_digest(root, *, seen_out=None, save=True):
    h = hashlib.sha256()
    DIGESTS.bind(root)
    abs_root = os.path.abspath(root)
    seen = set()
    for top in OUTPUTS:
        base = os.path.join(abs_root, top)
        if os.path.isfile(base):
            file_pairs = [(os.path.relpath(base, abs_root), base)]
        elif os.path.isdir(base):
            file_pairs = []
            init_rel = os.path.relpath(base, abs_root)
            init_prefix = "" if init_rel == "." else f"{init_rel}{os.sep}"
            stack = [(base, init_prefix)]
            while stack:
                cur, rel_prefix = stack.pop()
                subdirs = []
                names = []
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            ename = entry.name
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    subdirs.append((ename, entry.path))
                                elif ename not in IGNORED_NAMES:
                                    names.append((ename, entry.path))
                            except OSError:
                                pass
                except OSError:
                    continue
                if names:
                    names.sort(key=lambda pair: pair[0])
                    for ename, epath in names:
                        file_pairs.append((f"{rel_prefix}{ename}", epath))
                if subdirs:
                    subdirs.sort(key=lambda pair: pair[0], reverse=True)
                    for ename, epath in subdirs:
                        stack.append((epath, f"{rel_prefix}{ename}{os.sep}"))
        else:
            h.update(f"missing {top}\n".encode())
            continue
        if not file_pairs:
            h.update(f"empty {top}\n".encode())
        for rel, path in file_pairs:
            seen.add(path)
            h.update(f"{rel}\0{file_digest(path, abs_key=path)}\n".encode())
    if seen_out is not None:
        seen_out.update(seen)
    if save:
        DIGESTS.save()
    return h.hexdigest()


def main(argv):
    if len(argv) < 2 or len(argv) > 3:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    root, mode = argv[1], (argv[2] if len(argv) == 3 else "--stamp")
    if mode == "--source":
        print(source_key(root))
    elif mode == "--inputs":
        print("\n".join(source_inputs(root)))
        DIGESTS.save()
    elif mode == "--routed":
        print("\n".join(routed_inputs(root)))
        DIGESTS.save()
    elif mode == "--checked":
        print("\n".join(checked_inputs(root)))
        DIGESTS.save()
    elif mode == "--outputs":
        print(output_digest(root))
    elif mode == "--stamp":
        seen = set()
        src = source_key(root, seen_out=seen, save=False)
        out = output_digest(root, seen_out=seen, save=False)
        DIGESTS.save(seen)
        print(f"{src} {out} bun-{bun_version()}")
    elif mode == "--verify-stamp":
        seen = set()
        src = source_key(root, seen_out=seen, save=False)
        out = output_digest(root, seen_out=seen, save=False)
        DIGESTS.save(seen)
        print(f"{src} {out}")
    else:
        print(f"unknown mode {mode}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
