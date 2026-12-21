#!/usr/bin/env python3
"""The webviews test files a pull request's change can affect, for the react-apps-check shards.

    webviews_affected.py --base REF [--head REF] [--repo DIR]

Prints the selected test files (relative to webviews/, one per line) for
CMUX_WEB_TEST_FILES, or nothing when every file must run, and why on stderr. A
feat-cmux-next push runs every file whatever this says (ci-web.yml passes it only on a
pull request), so a base never loses a suite.

The selection is focused_tests.py's webviews import graph with no cap, plus rules that keep
it from missing a test:
  - a changed test file runs itself; a deleted test selects nothing, and a deleted source
    selects the tests reaching any code file that still names it in an import specifier
    (everything when a non-code file names it);
  - a file under webviews/ selects every test that imports it, directly or through other
    modules (a template-literal import counts by its static path, an asset import by its path
    without the query: `./fixture.md?raw`);
  - a file anywhere that a webviews source names (its repo path, its path under webviews/,
    or a basename of 10 characters or more) selects the tests that reach that source; a
    name found in a resolution config (tsconfig, bunfig, package.json outside "scripts")
    selects everything, and one in any other non-code file (a fixture, a baseline) the tests
    that import that file (a file read of it is always-run already);
  - a test always runs when it, or any module it imports, does what no import graph follows:
    reads files (sync or async, a glob, Bun.file), imports a computed path or an alias, starts
    Vite or a browser, or spawns a process. Two reviewed loads that read nothing a test controls
    (RUNTIME_LOADS) are exempt at their pinned content. A prose "import (" inside a line-opening
    doc comment is not a dynamic import;
  - three kinds of browser test leave the always-run set through an edge the graph follows
    (CI_WEBVIEWS_GALLERY_EDGES=0 or CI_WEBVIEWS_NARROW_SELECTION=0 keeps them always-run):
    a gallery stage test (galleryFrame("<id>") on the gallery's Vite config) depends on the
    gallery files that define each entry id it spells; a sweep test (one call of a reviewed
    SWEEP_HELPERS helper with literal options) on every gallery entry file; a Vite page test
    (VITE_PAGES) on its config and every HTML page's module scripts under that root. Each also
    depends on the gallery's frame, config and pane stylesheet (GALLERY_ROOTS), and on the
    gallery zone: any webviews non-code file, any webviews file nothing imports, and the files
    outside webviews/ the gallery server reads (GALLERY_OUTSIDE, the fixture roots) select
    them all. The harness that loads them (GALLERY_HARNESS) and the sweep helpers are pinned
    by sha256; one edit turns the edges off until it is reviewed again (route_status names it, and the
    pick's step summary prints it). A test that reads,
    spawns, routes, opens another URL or computes an option stays always-run;
  - an input every test loads (EVERY_TEST: webviews/package.json, bun.lock, bunfig, tsconfig,
    the React Compiler config, the preload bunfig loads before every file and what it imports,
    the runner scripts, this file, ci-web.yml) selects everything. A vite config, a webviews
    script or a test helper outside the preload selects the tests that import it, and a file
    under webviews/ nothing imports or names only the always-run set: only Vite, a browser, a
    glob, a file read or a spawn can load those, and every test doing one is always-run.
    CI_WEBVIEWS_NARROW_SELECTION=0 runs everything for them again.
Docs (.md) no test imports and files no webviews source names select nothing.
"""
from __future__ import annotations

import argparse
import bisect
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import focused_tests as ft  # noqa: E402

WEB = "webviews/"
EVERYTHING = re.compile(
    r"^webviews/(package\.json|bun\.lock|bunfig\.toml|tsconfig[^/]*\.json|vite[^/]*\.(ts|mjs|js)|"
    r"reactCompiler\.mjs|scripts/|test/support/|test/setup|test/preload)"
    r"|^scripts/ci/(run-webviews-tests\.sh|webviews-tests-new-reds\.sh|webviews_test_[^/]*\.py|webviews_affected\.py"
    r"|focused_tests\.py)$|^\.github/workflows/ci-web\.yml$|^config/vite-plus/")
# The inputs of EVERYTHING that reach every test file, so select() runs every file for them. The rest of EVERYTHING
# (vite configs, webviews/scripts/, test/support/ outside the preload) reaches only the tests that import it or read
# it, which select() finds like a source's; webviews_pr_shards.py still picks every shard for them (EVERYTHING).
#   - package.json, bun.lock, bunfig.toml: the dependency and toolchain pins every file runs on;
#   - tsconfig*.json: Bun reads its paths and JSX settings for every file it transpiles;
#   - reactCompiler.mjs: the compiler transform the runner warms for the run (not proven narrower);
#   - test/setup*, test/preload* and the preload's imports (Selector.preload): loaded before every file;
#   - the runner, splitter, result parser and selection scripts, ci-web.yml (the jobs that run and pick the tests:
#     on the 158-diff replay all 37 of its edits touched those jobs), config/vite-plus/.
# A vite config feeds only what Vite builds or serves; every test that runs Vite, a browser, a build or reads a
# built bundle is in the always-run set already (UNTRACKED: vite, playwright, a spawn, a file read).
EVERY_TEST = re.compile(
    r"^webviews/(package\.json|bun\.lock|bunfig\.toml|tsconfig[^/]*\.json|reactCompiler\.mjs|test/setup|test/preload)"
    r"|^scripts/ci/(run-webviews-tests\.sh|webviews-tests-new-reds\.sh|webviews_test_[^/]*\.py|webviews_affected\.py"
    r"|focused_tests\.py)$|^\.github/workflows/ci-web\.yml$|^config/vite-plus/")
# The non-code webviews files that steer module resolution or the runner for every file: a name in them may be an
# import target (tsconfig paths, package.json imports/exports/workspaces, bunfig preload). A name in any other
# non-code file (a fixture, a baseline, a changelog dump) is data: only a module that reads files, globs or imports
# a computed path can turn it into a load, and every test reaching such a module is always-run.
RESOLUTION = re.compile(r"^webviews/(package\.json|bunfig\.toml|tsconfig[^/]*\.json)$")
# What a module does that the import graph cannot follow: read files, import a computed path or
# an alias, run Vite or a browser (which load the app themselves), or spawn a process. App code
# under src/ names things like readFile as data, so there it counts only by the import it needs.
JS_GAP = r"(?:\s|/\*[\s\S]*?\*/|//[^\n]*\n)*"
JS_COMMENT = r"(?:/\*[\s\S]*?\*/|//[^\n]*\n)"
UNTRACKED = re.compile(
    rf"(?:\bfrom{JS_GAP}|\bimport{JS_GAP}(?:\({JS_GAP})?|\brequire{JS_GAP}\({JS_GAP})[\"']"
    r"(?:(?:node:)?fs(?:/promises)?|vite|playwright|(?:node:)?child_process)[\"']"
    r"|Bun\.Glob|new Glob|import\.meta\.glob|globSync|Bun\.file\("
    # Look ahead BEFORE consuming spaces: otherwise regex backtracking treats the
    # space in import( './module' ) as a computed expression. An empty import()
    # example in prose is not an expression either.
    # The graph does not parse comments inside imports. Keep those unresolved,
    # including static relative imports, until its parser can follow them.
    r"|\bfrom\s*" + JS_COMMENT + JS_GAP + r"[\"']"
    r"|\bimport\s*" + JS_COMMENT + JS_GAP + r"(?=[({*\"'`])"
    # Plain require("./module") is already an edge. Only grammar the graph
    # cannot read (a gap before the paren, comments, or a computed path) taints it.
    r"|\brequire(?=\s|/)" + JS_GAP + r"\("
    r"|\brequire\((?!\s*[\"'])\s*(?=[\w$({\[/`])"
    # (?<![\w$.]): a name ending in "import" (githubRefsStore.ts's wasm `gr_import(ptr, len)`) or a method
    # `.import(` is no dynamic import.
    r"|(?<![\w$.])import" + JS_GAP + r"\((?!\s*[\"'`])\s*(?=[\w$({\[/])"
    r"|(?<![\w$.])import" + JS_GAP + r"\(" + JS_GAP + r"`[^`]*\$\{"
    r"|(from\s+|(?<![\w$.])import\(\s*)[\"']cmux:|Bun\.spawn")
UNTRACKED_OUTSIDE_SRC = re.compile(r"readFile|readdir|createServer\(|requireBrowserLane|spawnSync|execSync|execFile")
TEMPLATE_IMPORT = re.compile(r"import\(\s*`(\.{1,2}/[^`$?]+)")
# An asset imported with a query (`./fixture.md?raw`, `./clip.webp?url`): an edge to the asset itself.
QUERY_IMPORT = re.compile(r"""(?:from\s+|import\(\s*)["'](\.{1,2}/[^"'?]+)\?[\w&=-]+["']""")
_DEFAULT_UNTRACKED = UNTRACKED
_DEFAULT_UNTRACKED_OUTSIDE_SRC = UNTRACKED_OUTSIDE_SRC

# Possessive JS_GAP + literal-leading prefilters for the default UNTRACKED pattern.
# Every branch matches the exact same strings as UNTRACKED (verified on the full webviews corpus),
# while letting CPython's regex engine use C Boyer-Moore prefix search instead of testing 10
# unanchored alternations at every byte.
_JS_GAP_FAST = r"(?:\s++|/\*[\s\S]*?\*/|//[^\n]*\n)*+" if sys.version_info >= (3, 11) else JS_GAP
_WS_PLUS = r"\s++" if sys.version_info >= (3, 11) else r"\s+"
_WS_STAR = r"\s*+" if sys.version_info >= (3, 11) else r"\s*"

_PRE_MOD_QUOTE = re.compile(r"""["'](?:(?:node:)?fs(?:/promises)?|vite|playwright|(?:node:)?child_process)["']""")
_B_MOD_SPEC = re.compile(
    rf"(?:\bfrom{_JS_GAP_FAST}|\bimport{_JS_GAP_FAST}(?:\({_JS_GAP_FAST})?|\brequire{_JS_GAP_FAST}\({_JS_GAP_FAST})[\"']"
    r"(?:(?:node:)?fs(?:/promises)?|vite|playwright|(?:node:)?child_process)[\"']")
_B_LITERALS = re.compile(r"Bun\.Glob|new Glob|import\.meta\.glob|globSync|Bun\.file\(|Bun\.spawn")
_B_CMUX = re.compile(rf"(?:from{_WS_PLUS}|(?<![\w$.])import\({_WS_STAR})[\"']cmux:")
_PRE_REQUIRE = re.compile(rf"require{_JS_GAP_FAST}\(")
_B_REQUIRE = re.compile(
    rf"\brequire(?=\s|/){_JS_GAP_FAST}\("
    r"|\brequire\((?!\s*[\"'])\s*(?=[\w$({\[/`])")
_PRE_DYN_IMPORT = re.compile(rf"import{_JS_GAP_FAST}\(")
_PRE_FROM_COMMENT = re.compile(rf"from{_WS_STAR}(?:/\*|//)")
_PRE_IMP_COMMENT = re.compile(rf"import{_WS_STAR}(?:/\*|//)")
_B_COMMENT_IMP = re.compile(
    rf"\bfrom{_WS_STAR}{JS_COMMENT}{_JS_GAP_FAST}[\"']"
    rf"|\bimport{_WS_STAR}{JS_COMMENT}{_JS_GAP_FAST}(?=[({{*\"'`])")

_DYN_ARG_START = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$({[/")
_IDENT_OR_DOT = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$.")
_WS_CHARS = frozenset(" \t\r\n\f\v")

# Content-addressed per-file scan cache: (sha256 -> [specs, u_narrow_app, u_narrow_nonapp, u_wide, u_outside_src]).
# All fields are pure functions of the file text. Disabled with CMUX_WEBVIEWS_AFFECTED_CACHE=0.
SCAN_CACHE_VERSION = "v1"
SCAN_CACHE_MAX_ENTRIES = 32_000
SCAN_CACHE = (
    Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    / "cmux-webviews-affected"
    / f"scan-{SCAN_CACHE_VERSION}.json"
)
_READ_WORKERS = 8


def _load_scan_cache() -> dict[str, list]:
    if os.environ.get("CMUX_WEBVIEWS_AFFECTED_CACHE") == "0":
        return {}
    try:
        raw = json.loads(SCAN_CACHE.read_text(encoding="utf-8"))
        if isinstance(raw, dict) and raw.get("v") == SCAN_CACHE_VERSION and isinstance(raw.get("entries"), dict):
            return raw["entries"]
    except (OSError, ValueError, TypeError):
        pass
    return {}


def _save_scan_cache(entries: dict[str, list]) -> None:
    if os.environ.get("CMUX_WEBVIEWS_AFFECTED_CACHE") == "0":
        return
    try:
        if len(entries) > SCAN_CACHE_MAX_ENTRIES:
            keys = list(entries.keys())[-SCAN_CACHE_MAX_ENTRIES:]
            entries = {k: entries[k] for k in keys}
        SCAN_CACHE.parent.mkdir(parents=True, exist_ok=True)
        partial = SCAN_CACHE.with_suffix(f".{os.getpid()}.tmp")
        partial.write_text(
            json.dumps({"v": SCAN_CACHE_VERSION, "entries": entries}, separators=(",", ":")),
            encoding="utf-8",
        )
        partial.replace(SCAN_CACHE)
    except OSError:
        pass


def _read_web_chunk(root_s: str, chunk: list[str], compute_sha: bool) -> list[tuple[str, str, str]]:
    out: list[tuple[str, str, str]] = []
    join = os.path.join
    sha256 = hashlib.sha256
    for f in chunk:
        with open(join(root_s, f), "rb") as fh:
            raw = fh.read()
        digest = sha256(raw).hexdigest() if compute_sha else ""
        if b"\r" in raw:
            text = raw.decode("utf-8", "replace").replace("\r\n", "\n").replace("\r", "\n")
        else:
            text = raw.decode("utf-8", "replace")
        out.append((f, text, digest))
    return out


def _extract_specs(text: str, is_code: bool) -> list[str]:
    if "./" not in text:
        return []
    specs = ft.SPECIFIER.findall(text) if is_code else []
    if "`" in text and "import" in text:
        specs = specs + TEMPLATE_IMPORT.findall(text)
    if "?" in text and ("from" in text or "import" in text):
        specs = specs + QUERY_IMPORT.findall(text)
    return specs


PRELOAD = WEB + "test/preload.ts"
NAME_MIN = 10
# Undo: the repository variable CI_WEBVIEWS_NARROW_SELECTION=0 (ci-web.yml hands it to every job) turns off
# what 2026-11-22 added: RUNTIME_LOADS, a deleted source's namers (deleted_namers) and a read script's readers
# (webviews_pr_shards.read_beyond_imports). Each then runs what it ran before, or more.
NARROW = os.environ.get("CI_WEBVIEWS_NARROW_SELECTION", "1") != "0"
# Reviewed loads the import graph cannot follow that read nothing a test or its change controls. Pinned
# to the reviewed content: any edit puts the file back among the untracked modules, so every test that
# reaches it runs again until it is reviewed again. On 2026-11-22's tree these two made 835 of the 2,101
# always-run tests, and with frameOwners' table consumers 18 of the 42 red files a shard 1 job (137100131913)
# then retried alone.
#   - frameOwners.ts imports the built pane's own chunks/frame-sites.js, beside document.baseURI. Only
#     `bundle.mjs --frame-sites` writes one; a test with no such bundle beside its document gets null. The
#     one test that writes a table (agent-pane-frame-sites.test.ts) reads files, and a browser test that
#     loads a built page uses Playwright: both stay always-run on their own.
#   - domTeardown.ts requires the npm package `scheduler` from react-dom's folder: bun.lock, a build input,
#     decides what it loads. It is in the preload's imports too, so its own edit runs everything.
RUNTIME_LOADS = {
    WEB + "src/agent-session/acpmux/frameOwners.ts":
        "99c31528e5b7e676cb9aee8e069cd77f8cee5feb8af52119801287a48cd6c37e",
    WEB + "test/support/domTeardown.ts":
        "bc39e128441ba75445140da45a75078d5f2659612ca1be66c36cb6730e9b1ec5",
}
# An import specifier that ends in a module's name, with or without its extension or a query.
SPECIFIER = r"""["'`][^"'`\n]*/{}(?:\.[\w.]+)?(?:\?[^"'`\n]*)?["'`]"""

# Gallery stage tests: a browser test that serves the gallery with vite.config.gallery-dev.ts and opens only
# `galleryFrame(id)` stages. galleryFrame puts the file defining `id` in the URL (`entryPath`), and the frame then
# loads that file alone (src/gallery/registry.ts), so what the page runs is the import closure of the frame, the
# Vite config and that entry file: real edges, not "always". Such a test leaves the always-run set; it runs for a
# change in any of those closures, a webviews file outside every test's import graph (a stylesheet's @import, a
# fixture, a script the harness spawns), or a file outside webviews/ the harness reads (GALLERY_OUTSIDE).
# Off with CI_WEBVIEWS_GALLERY_EDGES=0 (or CI_WEBVIEWS_NARROW_SELECTION=0): they are always-run again.
GALLERY_EDGES = NARROW and os.environ.get("CI_WEBVIEWS_GALLERY_EDGES", "1") != "0"
GALLERY_CONFIG = WEB + "vite.config.gallery-dev.ts"
# What every stage loads besides its entry: the Vite config (and its plugins), the frame's script (frame.html's
# only module) and the pane stylesheet galleryHost builds by running bundle.mjs over the pane's dev entry.
GALLERY_ROOTS = (GALLERY_CONFIG, WEB + "src/gallery/frame/main.ts", WEB + "scripts/agent-pane/bundle.mjs",
                 WEB + "src/agent-session/acpmux/dev.tsx")
# Files outside webviews/ the gallery server reads (galleryHost.ts, goldenLooks.ts, firstPartyPreviews.ts, plugins'
# fs.allow): themes, the Swift design tunables and web theme, the pane build script, the fixture index and the
# schemas it serves, first-party previews, example looks. The fixture index's roots are added at run time.
# examples/, not examples/looks/ alone: goldenLooks.ts's discoverLooks (CMUX_GOLDEN_EVERY_LOOK=1) walks every setup
# folder and themes/*.json under examples/ (2026-12-15 review).
GALLERY_OUTSIDE = re.compile(r"^(Resources/|Packages/macOS/CmuxNext/Sources/CmuxNextDesign/|schemas/|examples/"
                             r"|first-party-apps/[^/]+/preview/|scripts/cmux-next/build-agent-pane-web\.sh$)")
# The reviewed harness: every module in GALLERY_ROOTS' closures, galleryFrame.ts's and requireBrowserLane.ts's that
# reads files, spawns or imports what no graph follows. Their reads are the zone above (webviews/ non-graph files,
# GALLERY_OUTSIDE, the gallery files themselves), or home-folder and dev-only routes the gallery config leaves out.
# Pinned like RUNTIME_LOADS: an edit to one puts every gallery stage test back in the always-run set (the edit
# selects them all anyway) until the pin is renewed (a reviewer recomputes its sha256).
GALLERY_HARNESS = {
    "webviews/dev-server/agentGitHost.ts": "33a6bae12270443476a0a86432534b9593801edc59c3913131906acba020a449",
    "webviews/dev-server/diffHost.ts": "04fa1052aa2bb63296dbc89e82a31c2bd3590f04238be054a3b64f8c75a94bca",
    "webviews/dev-server/diffLanguages.ts": "6c6dd22dc1f9005954b4a43a5bfce3e44f9b480f01bcf35477ab3525496fc6ec",
    "webviews/dev-server/editorHost.ts": "775ebfb6949361f9783d5b9a66c2bc6ca3c3951a448cfb7e087cbe15cf1c1e39",
    "webviews/dev-server/firstPartyPreviews.ts": "a03b66effef3f17a9a6266ceaf7f447fe08c5e3d99366c0ff34d3cd8dd8b60f5",
    "webviews/dev-server/galleryHost.ts": "76c2f1a4d2628a31c29490ba256f20ac457f10e460f59c5d881092f0edad9778",
    "webviews/dev-server/galleryLive.ts": "130f2358b4e065859ee7ee19dbeb972569ea892a3f5b0b84b04a065ce0e58f18",
    "webviews/dev-server/goldenLooks.ts": "cdd18cba08fc067145e6255ac8cddf3d15cd5de1658a99fd704a4900ac42865b",
    "webviews/dev-server/markdownHost.ts": "0f089dd4131797750e5f12d6e7db4a82361c9c6403eff6afc43a88135c58f9e1",
    "webviews/dev-server/perfLint.ts": "62dce7b6e024b42d4d61d9f95c2af97c6a51ee90193dc43f7516117eb55f9334",
    "webviews/dev-server/plugins.ts": "b0a1c69fb06ecda697afd461c1fd832184e495a6910952243a2603ad539dbf65",
    "webviews/dev-server/viewerEmptyHost.ts": "00d07085fc72ae42a23409117789a397b23e18fd51fa7884dc7c520f07b5a772",
    "webviews/reactCompiler.mjs": "62280df97fd477cd94bdae1d259d12335d7a9141e6e476a320abeb8b914d112e",
    "webviews/scripts/agent-pane/artifactRuntimePlugin.mjs": "5dcaa3c9f59db0efd461ac65f010ddec81ce0cf59174a7dae9c1477bf3be490d",
    "webviews/scripts/agent-pane/frameSites.mjs": "b5def726639c45a07a1fa8216fe2eb276d946c4f09fba4b1d5a638fb90e70b0d",
    "webviews/scripts/agent-pane/jsonParsePlugin.mjs": "42cfa8b6f0fb61a98a49ccbb3644c20e7ca7fc75964578d19a0033ade435086e",
    "webviews/scripts/agent-pane/katexStylePlugin.mjs": "ac55c5b747f9baa4db25e2a23d4407d336c390499f7f93bdff7c2e453540f9c2",
    "webviews/scripts/agent-pane/reactCompilerPlugin.mjs": "7534e372f8829375769913fc84f68121f24cabba1a490a1105f1a61458674a1a",
    "webviews/scripts/agent-pane/tailwindCompile.mjs": "6a78ccc7e85c6c923c353687765af998adafc94dd5482b0d5b32e8f1c9342d08",
    "webviews/scripts/pages/gen-design-scale.mjs": "51d0bde7bee22792c8c5f3150ba96a135a865a60700735de2d3c52dc19605f5c",
    "webviews/scripts/bundle-metafile.mjs": "831962bec2e77c7b0fd92c3a058e4513d3c995b0e6d82981ce8c52389cda4840",
    "webviews/scripts/gallery/entries.ts": "a7ea7d019c485de493fc343e7466c694fee866f9f34147a83fe2b93d5cbcc95c",
    "webviews/scripts/packed-shiki-data.mjs": "064d7ca377084e62d12be842a7933a432477b92ea64cf8dc3423a97161b9c9d0",
    "webviews/src/diff-viewer/importHunks.ts": "734e4b333f6d11f9c6cfbe52b890712ddb5a8527aa763fbe01d13a72066cee44",
    "webviews/src/gallery/entryStore.ts": "c04482199aa91b40359f5b88c25d4c1e7e23cfecc26e8c1530aade0ff8777842",
    "webviews/src/gallery/frame/liveErrors.ts": "77aa8acc2c3d19242d94060cea81932a266a1d0ea1f847e5d9230666a7cdbb47",
    "webviews/src/gallery/registry.ts": "d271a4d80a5f2ae592db403d4743170303da9969b132e63547743209384c7d6e",
    "webviews/src/pages/editor/main.tsx": "16d06893a07e72f1126d921a2ff859529beb633411c38958f5fcbd93b66433ca",
    "webviews/src/pages/editor/view.ts": "6a96f8417dd59e9914cfb7ce2c07db2ad35fe137f06f12541ddf4b8b60113a3b",
    "webviews/test/support/galleryFrame.ts": "5465b1e75cfe8b888c092a46ee813114519487e3b39b75d5848f0a41d32dae39",
    "webviews/test/support/requireBrowserLane.ts": "8196048b132d85e4dcb72e8478e21c538c2cb9b0d22b19dba544d4e4fb94fa20",
    "webviews/test/support/systemChrome.ts": "0507f6cb924086aa87d15a541c3bec4387e0ecddf70544e6d2505e3d56b9961b",
    "webviews/vite.config.acpmux-pane.mjs": "a45b0ee7dab741321f5c2bdb3ad9a64a416f9bf94b5c7b0791809ed1765f9ef4",
    "webviews/vite.config.settings-page.mjs": "8769fda05d90d1778c3311e4a6643cfa12739884e630f61179f6f098bdc9915b",
    "webviews/scripts/agent-pane/paneLocales.mjs": "9cc8c34c48d1da374160cf266a19134cd32f67c593e0a803753fa6d356202093",
    "webviews/scripts/pages/split-strings.mjs": "8fef007f1a374f29237c9aa7d4ddd5ad71767ae3934c37cd6bc3e8412b47de8e",
    # GALLERY_ROOTS' closure modules the graph cannot follow: bundle.mjs reads only its own outputs (outfile and
    # its chunks/); frameOwners.ts's dynamic import is chunks/frame-sites.js beside the document (none in the gallery);
    # customizeLooks.ts's import.meta.glob reads examples/looks/*/cmux-setup.json (GALLERY_OUTSIDE).
    "webviews/scripts/agent-pane/bundle.mjs": "4a6831c3817eb8b3a9698d0dc726e3c74a677aa8ee93c16efe363847e38ba088",
    "webviews/src/agent-session/acpmux/frameOwners.ts": "99c31528e5b7e676cb9aee8e069cd77f8cee5feb8af52119801287a48cd6c37e",
    "webviews/src/pages/settings/customizeLooks.ts": "a363b52647f381cb53ced55783fddd32e0e82716bdcdaaae2f0926efaeed2cfa",
    # Reviewed 2026-12-15 (plugins.ts's dev-server plugins, bundle.mjs's esbuild plugins): each reads only what the
    # served page already loads or the bundle writes, never a path a test's change picks.
    #   - deferDirRescan.ts defers chokidar's folder re-reads after a save; reads nothing itself.
    #   - fastSaveWatch.ts: one recursive fs.watch of the root, stat of the saved file, re-emitted as Vite's event.
    #   - hotSwapTiming.ts: the saved file's mtime and a timing log it appends under the dev state folder.
    #   - tailwindOnNewClasses.ts: reads stylesheets (webviews non-code files: the gallery zone) and their @imports.
    #   - classicScript.mjs: reads the bundle's own outputs and the modules esbuild loads (args.path), writes outputs.
    #   - packedShikiPlugin.mjs: reads the module esbuild loads (args.path), as packed-shiki-data.mjs's Vite half.
    "webviews/dev-server/deferDirRescan.ts": "dc546dd67d8b52806ac2d690026b77811219a611b80b401a35d4f917d0029baa",
    "webviews/dev-server/fastSaveWatch.ts": "c29ad4e192139e94bb77128743bd93b4e31a9baef227c53d3ea605719d43e696",
    "webviews/dev-server/hotSwapTiming.ts": "081888035356b9609f43484b572001e4dd0ec8f7ac82983fe0f5fdc962c20b2a",
    "webviews/dev-server/tailwindOnNewClasses.ts": "5904f82bba10fbd55f2678aa4d5a9836801d75f26806eb2f88b94e70560e4bac",
    "webviews/scripts/agent-pane/classicScript.mjs": "7b9e8d741bbe68d8092c7902bd0ea803d05071a670d5080cc648ef3070666996",
    "webviews/scripts/agent-pane/packedShikiPlugin.mjs": "d7a2144b0652d1e067415671cb609063bedb7f688832f55d17b790e60a7cb15e",
}
# galleryFrame.ts's own test for the file that defines an entry id (galleryEntryPath).
GALLERY_ID_LINE = re.compile(r'^\s*id:\s*"([^"\n]+)",?\s*$', re.M)
GALLERY_FILE = re.compile(r"\.gallery\.tsx?$")
# What a stage test's own text may do beyond the import graph: launch a browser, start the gallery's Vite server,
# write (never read) files. Anything else (a read, a spawn, another page, a script or file handed to the page)
# keeps it always-run.
STAGE_FS_IMPORT = re.compile(r"""\bimport\s*(\{[^}]*\})?\s*(?:from\s*)?["'](?:node:)?fs(?:/promises)?["']""")
STAGE_FS_WRITES = {"writeFile", "writeFileSync", "mkdir", "mkdirSync", "mkdtemp", "mkdtempSync", "rm", "rmSync"}
_STAGE_REFUSED = (
    r"\b(?:addScriptTag|addStyleTag|addInitScript)\(\s*\{[^}]*\bpath\s*:|\.route\(|\brouteFromHAR\b|\bsetInputFiles\b"
    # A page or module URL no edge covers: a file URL, a source path, a Vite internal.
    r"|file:/|[\"'`/]src/|/@(?:fs|id|vite)/"
    r"|readFile|readdir|existsSync|statSync|Bun\.file|\bspawn|(?<![.\w])exec(?:Sync|File)?\("
    # An entry id built at run time: `agent-pane.${x}` or "agent-pane." + x.
    r"|[\"'`][a-z0-9-]+\.(?:\$\{|[\"']\s*\+)")
# A Vite page test may open any page its server has (all are edges); a gallery stage test only galleryFrame() stages,
# so it also may not name an HTML page or build a bare server root URL (the shell: every gallery file).
PAGE_REFUSED = re.compile(_STAGE_REFUSED)
STAGE_REFUSED = re.compile(r"\.html\b|(?:127\.0\.0\.1|localhost):\$\{[\w.()!]+\}/?[\"'`](?!\s*\+\s*galleryFrame\()|"
                           + _STAGE_REFUSED)
# Vite page tests: a browser test that starts Vite with one of these reviewed configs and drives its pages. The
# edge is the config's closure plus every HTML page under the config's root and its module scripts' closures: an
# over-approximation of what the test opens. (vite.config.ts serves every page under webviews/,
# among them modules that glob fixtures: not here yet.)
VITE_PAGES = {
    WEB + "vite.config.acpmux-pane.mjs": WEB + "src/agent-session/acpmux",
    WEB + "vite.config.settings-page.mjs": WEB + "src/pages/settings",
}
HTML_SCRIPT = re.compile(r"""<script\b([^>]*)>([\s\S]*?)</script>""", re.I)
# Static imports: the graph's edges, so their specifiers (a ../src/ path) are no page URL.
# Sweep helpers: each opens every gallery entry (split into parts at run time), so a test that only calls one with
# literal options depends on every entry file, the gallery harness and the files the helper reads: baselines under
# webviews/, in the gallery zone. Reviewed and pinned like the harness.
SWEEP_HELPERS = {
    WEB + "test/support/controlContrastScan.ts": "7c5586b29d354347f14f0ae35b4d28d4d3b0b53362121b087453ddac53ecce79",
    WEB + "test/support/accentGlassScan.ts": "7dfafa128407921195974f42bee32a240e5e168ef1ae289fd575114c2e8cdfa5",
    WEB + "test/support/stageBrowser.ts": "6cb7b5ec94e3360ba6412da77989118ac64efbd27703caa39acbb5b0b0842a9b",
}
# A sweep test's text without comments and static imports: one call with literal options, nothing else.
_SWEEP_CALL = r"""[\w$]+\(\s*\{\s*(?:[\w$]+\s*:\s*(?:"[^"\\\n]*"|\d+)\s*,?\s*)*\}\s*\)"""
SWEEP_TEXT = re.compile(rf"""\s*await\s+(?:{_SWEEP_CALL}|requireBrowserLane\(\s*"[^"\\\n]*"\s*,\s*\(\)\s*=>\s*{_SWEEP_CALL}\s*\))\s*;?\s*""")

STATIC_IMPORT = re.compile(r"""^\s*(?:import|export)\b[^;]*?\bfrom\s*["'][^"']+["'];?|^\s*import\s*["'][^"']+["'];?""", re.M)
STAGE_ALLOWED = re.compile(r"playwright|[\"']vite[\"']|requireBrowserLane|createServer\(|(?:node:)?fs(?:/promises)?[\"']")
STRING_LITERAL = re.compile(r"""["']([a-z0-9][a-z0-9.-]*)["']""")
JS_COMMENTS = re.compile(r"/\*[\s\S]*?\*/|(?<![:\"'`\\])//[^\n]*")


# The pins a cmux tree carries itself (renewed in the same pull request that edits a pinned file, so feat-cmux-next
# never holds a stale one: `webviews_affected.py --pins check` refuses the pull request otherwise). Without the file
# the pins above count. Its values are loader signatures, "sig:<sha256>" of a file's loader lines (LOADER: what reads,
# spawns, imports a computed path or names a path); an edit elsewhere in the file keeps the pin.
PINS_FILE = WEB + "route-pins.json"
PIN_KINDS = ("harness", "sweep", "runtime")
LOADER = re.compile(r"""["'`][^"'`\n]*/[^"'`\n]*["'`]|\bpath\.\w+\(|process\.env|homedir|import\.meta|__dirname"""
                    r"|fileURLToPath")


def loader_lines(text: str) -> list[str]:
    """The lines of a module that decide what it loads beyond its static imports: a match of UNTRACKED,
    UNTRACKED_OUTSIDE_SRC or LOADER (a quoted path, path.* calls, the environment, the home folder), comments and
    static import lines left out; and every UNTRACKED match whole (one can span lines)."""
    body = JS_COMMENTS.sub("", text)
    out = []
    for line in body.splitlines():
        s = line.strip()
        if s and not STATIC_IMPORT.fullmatch(s) and (UNTRACKED.search(s) or UNTRACKED_OUTSIDE_SRC.search(s)
                                                       or LOADER.search(s)):
            out.append(s)
    return out + sorted(m.group(0) for m in UNTRACKED.finditer(body))


def signature(text: str) -> str:
    return "sig:" + hashlib.sha256("\n".join(loader_lines(text)).encode()).hexdigest()


def pin_matches(root: Path, f: str, digest: str) -> bool:
    try:
        data = (root / f).read_bytes()
    except OSError:
        return False
    if digest.startswith("sig:"):
        return signature(data.decode("utf-8", errors="replace")) == digest
    return hashlib.sha256(data).hexdigest() == digest


def tree_pins(root: Path) -> tuple[dict[str, str], dict[str, str], dict[str, str], str]:
    """(harness, sweep, runtime pins, where from): the tree's PINS_FILE when it reads, else the pins above."""
    try:
        doc = json.loads((root / PINS_FILE).read_text(encoding="utf-8"))
        kinds = [doc[k] for k in PIN_KINDS]
        if all(isinstance(k, dict) and all(isinstance(v, str) for v in k.values()) for k in kinds):
            return (*kinds, PINS_FILE)
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return dict(GALLERY_HARNESS), dict(SWEEP_HELPERS), dict(RUNTIME_LOADS), "webviews_affected.py"


def stale_tree_pins(root: Path) -> list[str]:
    """The tree's PINS_FILE pins whose file is gone or not as reviewed: no import graph, so a guard runs it on every
    pull request in about a second."""
    harness, sweep, runtime, _ = tree_pins(root)
    return [f"stale pin ({kind}): {f}, now {signature_of(root, f)}" for kind, pins in zip(PIN_KINDS, (harness, sweep, runtime))
            for f, digest in sorted(pins.items()) if not pin_matches(root, f, digest)]


def signature_of(root: Path, f: str) -> str:
    try:
        return signature((root / f).read_text(encoding="utf-8", errors="replace"))
    except OSError:
        return "gone (drop its pin)"


def pins_problems(sel: "Selector") -> list[str]:
    """What keeps the route edges from being whole at this tree: stale pins, and modules the import graph cannot
    follow in the gallery roots' imports that no pin covers."""
    out = [f"stale pin ({kind}): {f}" for kind, pins in zip(PIN_KINDS, (sel.harness_pins, sel.sweep_pins,
                                                                        sel.runtime_pins)) for f in sel.stale(pins)]
    out += [f"unpinned module the graph cannot follow in the gallery roots' imports: {f}" for f in sel.unpinned_roots()]
    return out


def renew_pins(root: Path) -> tuple[dict, list[str]]:
    """The tree's pins at its current loader signatures, plus the unpinned root modules (to review), minus gone files;
    and the files whose pin changed."""
    sel = Selector(root)
    kinds = {"harness": dict(sel.harness_pins), "sweep": dict(sel.sweep_pins), "runtime": dict(sel.runtime_pins)}
    for f in sel.unpinned_roots():
        kinds["harness"][f] = ""
    changed: list[str] = []
    for pins in kinds.values():
        for f in sorted(pins):
            if not (root / f).is_file():
                del pins[f]
                changed.append(f)
                continue
            new = signature((root / f).read_text(encoding="utf-8", errors="replace"))
            if pins[f] != new:
                pins[f] = new
                changed.append(f)
    doc = {"about": "webviews_affected.py route pins: loader signatures of the gallery harness, sweep helpers and "
                    "runtime loads. Renew with `python3 scripts/ci/webviews_affected.py --pins renew` after reading "
                    "the loader lines it prints: each may read only the gallery zone (webviews/ non-code files, "
                    "GALLERY_OUTSIDE).",
           **{k: dict(sorted(v.items())) for k, v in kinds.items()}}
    return doc, sorted(set(changed))


_MISSING = object()


class Selector:
    def __init__(self, root: Path):
        self.root = root
        self._closures: dict[str, set[str]] = {}
        self._reaching_cache: dict[str, set[str]] = {}
        self._corpus_index: tuple[bytes, list[int], list[str]] | None = None
        self._select_corpus_index: tuple[bytes, list[int], list[str]] | None = None

        use_default_patterns = (
            UNTRACKED is _DEFAULT_UNTRACKED and UNTRACKED_OUTSIDE_SRC is _DEFAULT_UNTRACKED_OUTSIDE_SRC
        )
        use_cache = use_default_patterns and os.environ.get("CMUX_WEBVIEWS_AFFECTED_CACHE") != "0"

        files = [f for f in ft.tracked(root, WEB) if "/node_modules/" not in f]
        known = set(files)
        importers: dict[str, set[str]] = {}
        tests: set[str] = set()
        target_files: list[str] = []
        for f in files:
            if f.endswith(ft.EXTENSIONS):
                if ft.WEB_TEST.search(f):
                    tests.add(f)
                target_files.append(f)
            elif f.endswith(".json"):
                target_files.append(f)

        root_s = str(root)
        self.text: dict[str, str] = {}
        digests: dict[str, str] = {}
        if len(target_files) > 64:
            chunks = [target_files[i::_READ_WORKERS] for i in range(_READ_WORKERS)]
            with ThreadPoolExecutor(max_workers=_READ_WORKERS) as pool:
                for part in pool.map(lambda c: _read_web_chunk(root_s, c, use_cache), chunks):
                    for f, text, digest in part:
                        self.text[f] = text
                        if digest:
                            digests[f] = digest
        else:
            for f, text, digest in _read_web_chunk(root_s, target_files, use_cache):
                self.text[f] = text
                if digest:
                    digests[f] = digest

        graph = ft.WebTests.__new__(ft.WebTests)
        graph.root = root
        graph.known = known
        graph.importers = importers
        graph.tests = tests
        self.graph = graph

        resolve_cache: dict[tuple[str, str], str | None] = {}
        exts = ft.EXTENSIONS

        def resolve_cached(source: str, spec: str) -> str | None:
            d = os.path.dirname(source)
            k = (d, spec)
            got = resolve_cache.get(k, _MISSING)
            if got is not _MISSING:
                return got  # type: ignore[return-value]
            base = os.path.normpath(os.path.join(d, spec))
            found: str | None = None
            if base in known:
                found = base
            else:
                for e in exts:
                    cand = base + e
                    if cand in known:
                        found = cand
                        break
                if found is None:
                    prefix = base + "/index"
                    for e in exts:
                        cand = prefix + e
                        if cand in known:
                            found = cand
                            break
            resolve_cache[k] = found
            return found

        disk_entries = _load_scan_cache() if use_cache else {}
        cache_dirty = False
        untracked: set[str] = set()
        src_prefix = WEB + "src/"

        for source, text in self.text.items():
            is_code = source.endswith(exts)
            app = source.startswith(src_prefix)
            need_outside = (not app) or (source in tests)
            digest = digests.get(source, "")
            ckey = (digest + ("c" if is_code else "j")) if digest else ""
            entry = disk_entries.get(ckey) if ckey else None
            valid_entry = (
                isinstance(entry, list)
                and len(entry) == 5
                and isinstance(entry[0], list)
            )
            if valid_entry:
                specs = entry[0]
            else:
                specs = _extract_specs(text, is_code)
                if ckey:
                    entry = [specs, None, None, None, None]
                    disk_entries[ckey] = entry
                    cache_dirty = True

            for spec in specs:
                target = resolve_cached(source, spec)
                if target:
                    importers.setdefault(target, set()).add(source)

            if use_default_patterns:
                slot = (1 if app else 2) if NARROW else 3
                u_val = entry[slot] if entry is not None else None
                if u_val is None:
                    u_val = 1 if _default_untracked_outside_doc(text, app) else 0
                    if entry is not None:
                        entry[slot] = u_val
                        cache_dirty = True
                is_untracked = bool(u_val)
                if not is_untracked and need_outside:
                    o_val = entry[4] if entry is not None else None
                    if o_val is None:
                        o_val = 1 if UNTRACKED_OUTSIDE_SRC.search(text) else 0
                        if entry is not None:
                            entry[4] = o_val
                            cache_dirty = True
                    is_untracked = bool(o_val)
            else:
                is_untracked = bool(
                    outside_doc(UNTRACKED, text, app)
                    or (need_outside and UNTRACKED_OUTSIDE_SRC.search(text))
                )
            if is_untracked:
                untracked.add(source)

        if cache_dirty:
            _save_scan_cache(disk_entries)

        self.imports: dict[str, set[str]] = {}
        for target, srcs in importers.items():
            for source in srcs:
                self.imports.setdefault(source, set()).add(target)

        self.harness_pins, self.sweep_pins, self.runtime_pins, self.pins_from = tree_pins(root)
        reviewed = {f for f, digest in self.runtime_pins.items() if NARROW and f in self.text
                    and pin_matches(root, f, digest)}
        self._untracked = untracked
        bad = untracked - reviewed
        # Reverse BFS from `bad` along `importers` finds the exact set of tests whose forward closure intersects `bad`,
        # in one linear graph traversal instead of one forward BFS per test file.
        reached_bad: set[str] = set(bad)
        stack = list(bad)
        while stack:
            cur = stack.pop()
            for imp in importers.get(cur, ()):
                if imp not in reached_bad:
                    reached_bad.add(imp)
                    stack.append(imp)
        self.always = reached_bad & tests
        self.preload = self.closure(PRELOAD)
        # Why a route edge layer is off or partly off (route_status): a stale pin or a module the graph cannot follow
        # turned it off, and its tests stay always-run (on a pull request: only the post-merge batch runs them).
        self.route_off: list[str] = [] if GALLERY_EDGES else [
            "off by CI_WEBVIEWS_GALLERY_EDGES=0 or CI_WEBVIEWS_NARROW_SELECTION=0"]
        self.route_notes: list[str] = []  # what to tidy that turns nothing off
        self._route_hits: set[str] = set()  # the files a sweep or page layer turned off for
        self.gallery: dict[str, set[str]] = self.gallery_stages(bad) if GALLERY_EDGES else {}
        self.always -= set(self.gallery)
        for test, entries in self.gallery.items():
            for target in (*GALLERY_ROOTS, *entries):
                self.imports.setdefault(test, set()).add(target)
                importers.setdefault(target, set()).add(test)
        if self.gallery:
            self._closures.clear()
            self._reaching_cache.clear()
        self.css_texts: dict[str, str] | None = None
        self.gallery_outside = [root.rstrip("/") + "/" for root in self.fixture_roots()]

    def pinned(self, pins: dict[str, str]) -> bool:
        return not self.stale(pins)

    def stale(self, pins: dict[str, str]) -> list[str]:
        """The pinned files that are not as reviewed (a content pin: any edit; a sig: pin: a loader line edited), or
        gone."""
        return sorted(f for f, digest in pins.items() if f not in self.text or not pin_matches(self.root, f, digest))

    def unpinned_roots(self) -> list[str]:
        """Modules the graph cannot follow in GALLERY_ROOTS' imports that no harness pin covers."""
        base = set().union(*(self.closure(r) for r in GALLERY_ROOTS))
        return sorted((base & self._untracked) - set(self.harness_pins))

    def route_status(self) -> str:
        """One line on the route edges (gallery stage, sweep and Vite page tests): how many tests they map, and why
        any layer is off. A stale pin or a module the graph cannot follow turns a layer off without a red; this line
        is where that shows (the pick's step summary)."""
        state = f"{len(self.gallery)} browser tests mapped to the pages they load"
        notes = "".join(f"; note: {n}" for n in self.route_notes)
        if not self.route_off:
            return f"on: {state}{notes}"
        return f"{'off' if not self.gallery else 'partly off'} ({state}): " + "; ".join(self.route_off) + notes

    def _off(self, layer: str, why: str, files: list[str]) -> None:
        shown = ", ".join(f.removeprefix(WEB) for f in files[:8]) + (f" and {len(files) - 8} more" if len(files) > 8 else "")
        self.route_off.append(f"{layer} off: {why}: {shown}")

    def fixture_roots(self) -> list[str]:
        try:
            roots = json.loads((self.root / "schemas/gallery/fixtures.json").read_text(encoding="utf-8")).get("roots")
        except (OSError, ValueError, AttributeError):
            return [""]  # unreadable: every path outside webviews/ is in the zone
        return [r for r in roots if isinstance(r, str)] if isinstance(roots, list) else [""]

    def gallery_stages(self, untracked: set[str]) -> dict[str, set[str]]:
        """The always-run tests proven to be gallery stage tests, each with the entry files it opens."""
        # A stale pin (edited since review) is no longer reviewed: it counts as a module the graph cannot follow, so
        # only the tests that reach it stay always-run. Every stage test reaches GALLERY_ROOTS' closure, so a stale
        # or unfollowed module there still turns every route edge off.
        stale = set(self.stale(self.harness_pins))
        harness = set(self.harness_pins) - stale
        bad = (untracked - harness) | stale
        base = set().union(*(self.closure(r) for r in GALLERY_ROOTS))
        base_stale = sorted(base & stale)
        dynamic = sorted((base & untracked) - harness - stale)
        if base_stale:
            self._off("every route edge", f"{len(base_stale)} GALLERY_HARNESS pins in the gallery roots' imports are "
                      "stale (edited since review; re-review and renew the sha256)", base_stale)
        if dynamic:
            self._off("every route edge", f"{len(dynamic)} modules the import graph cannot follow (a file read, a "
                      "spawn, a computed import) are in the gallery roots' imports and not in GALLERY_HARNESS", dynamic)
        if base_stale or dynamic:
            return {}
        degraded: dict[str, set[str]] = {}  # stale pin: the always-run tests it keeps out of the route edges
        # Entry id to the gallery files with galleryEntryPath's `id: "<id>"` line (more than one: it throws).
        ids: dict[str, set[str]] = {}
        for f, text in self.text.items():
            if f.startswith(WEB + "src/") and GALLERY_FILE.search(f):
                for entry in GALLERY_ID_LINE.findall(text):
                    ids.setdefault(entry, set()).add(f)
        out: dict[str, set[str]] = {}
        pages: dict[str, set[str] | None] = {}
        sweep: set[str] | None = None
        for test in sorted(self.always):
            hit = self.closure(test) & stale
            for f in hit:
                degraded.setdefault(f, set()).add(test)
            if hit:
                continue
            helpers = (self.closure(test) & untracked) - harness - {test}
            if any(f.startswith(WEB + "src/") for f in helpers):
                continue
            if helpers and helpers <= set(self.sweep_pins):
                if sweep is None:
                    sweep = self.sweep_edges(ids, bad - set(self.sweep_pins))
                body = STATIC_IMPORT.sub("", JS_COMMENTS.sub("", self.text[test]))
                configs = set(re.findall(r"vite\.config[\w.-]*", body))
                if sweep and SWEEP_TEXT.fullmatch(body) and configs <= {GALLERY_CONFIG.removeprefix(WEB)}:
                    out[test] = sweep
                continue
            text = self.stage_text(test)
            if text is None or "galleryFrame(" not in text:
                named = set(re.findall(r"vite\.config[\w.-]*", JS_COMMENTS.sub("", self.text[test])))
                config = WEB + next(iter(named)) if len(named) == 1 else ""
                if config not in VITE_PAGES or "createServer(" not in self.text[test]:
                    continue
                if self.stage_text(test, config) is None or any(self.stage_text(f, config) is None for f in helpers):
                    continue
                if config not in pages:
                    pages[config] = self.page_edges(config, bad)
                if pages[config] is not None:
                    out[test] = pages[config]
                continue
            if any(self.stage_text(f) is None for f in helpers):
                continue
            # Every entry id the test or its own helpers (outside src/) spell: an over-approximation of what it opens.
            literals = set(STRING_LITERAL.findall(text))
            for f in self.closure(test) - {test} - harness - base:
                if not f.startswith(WEB + "src/") and f in self.text:
                    literals |= set(STRING_LITERAL.findall(JS_COMMENTS.sub("", self.text[f])))
            found = [ids[lit] for lit in literals if lit in ids]
            if not found or any(len(files) > 1 for files in found):
                continue
            entries = set().union(*found)
            reach = set().union(*(self.closure(e) for e in entries))
            for f in reach & stale:
                degraded.setdefault(f, set()).add(test)
            if not reach & bad:
                out[test] = entries
        idle = sorted(stale - set(degraded) - self._route_hits)
        if idle:
            self.route_notes.append(f"{len(idle)} stale GALLERY_HARNESS pins no mapped test reaches (renew or drop "
                                    "them): " + ", ".join(f.removeprefix(WEB) for f in idle[:8]))
        if degraded:
            files = sorted(degraded, key=lambda f: (-len(degraded[f]), f))
            self._off(f"{len(set().union(*degraded.values()))} tests (the rest stay mapped)",
                      f"{len(files)} stale GALLERY_HARNESS pins they reach", [f"{f} ({len(degraded[f])})" for f in files])
        return out

    def sweep_edges(self, ids: dict[str, set[str]], untracked: set[str]) -> set[str]:
        """Every gallery entry file and the sweep helpers, or nothing when the helpers' pins or an entry's reach fail."""
        stale = self.stale(self.sweep_pins)
        if stale:
            self._off("sweep tests", f"{len(stale)} SWEEP_HELPERS pins are stale", stale)
            return set()
        entries = set().union(*ids.values())
        dynamic = sorted(set().union(*(self.closure(e) & untracked for e in entries)))
        if dynamic:
            self._route_hits |= set(dynamic)
            self._off("sweep tests", "gallery entries reach stale pins or modules the import graph cannot follow", dynamic)
            return set()
        return entries | set(self.sweep_pins)

    def page_edges(self, config: str, untracked: set[str]) -> set[str] | None:
        """The config and every HTML page's module scripts under its root, or None when one cannot be followed."""
        root = VITE_PAGES[config]
        out = {config}
        for page in sorted(f for f in self.graph.known if f.endswith(".html") and f.startswith(root + "/")
                           and "/node_modules/" not in f):
            html = (self.root / page).read_text(encoding="utf-8", errors="replace")
            for attrs, body in HTML_SCRIPT.findall(html):
                src = re.search(r"""\bsrc\s*=\s*["']([^"']+)["']""", attrs)
                if not src:
                    if "type" in attrs and "module" in attrs and re.search(r"\bimport\b", body):
                        self._off(f"{config.removeprefix(WEB)} page tests", "an inline module script's imports", [page])
                        return None  # an inline module's imports: not followed
                    continue
                spec = src.group(1).split("?")[0]
                if re.match(r"\w+:|//", spec):
                    continue  # another origin: not a file
                target = (os.path.normpath(root + spec) if spec.startswith("/")
                          else os.path.normpath(os.path.join(os.path.dirname(page), spec)))
                if target not in self.graph.known:
                    self._off(f"{config.removeprefix(WEB)} page tests", "a page script that is not a known file", [page])
                    return None
                out.add(target)
        reach = set().union(*(self.closure(f) for f in out))
        if reach & untracked:
            self._route_hits |= reach & untracked
            self._off(f"{config.removeprefix(WEB)} page tests", "its pages reach stale pins or modules the import graph "
                      "cannot follow", sorted(reach & untracked))
            return None
        return out

    def stage_text(self, f: str, config: str = GALLERY_CONFIG) -> str | None:
        """A stage test's or its helper's text without comments and static imports, or None when it does what no
        edge covers: reads files, spawns, imports a computed path, serves another Vite config or opens a page other
        than a gallery stage. Launching a browser, starting the gallery's Vite server and writing files are fine."""
        text = STATIC_IMPORT.sub("", JS_COMMENTS.sub("", self.text[f]))
        gallery = config == GALLERY_CONFIG
        if (STAGE_REFUSED if gallery else PAGE_REFUSED).search(text):
            return None
        if gallery and any(not self.frame_url(arg, text) for arg in call_args(text, "goto")):
            return None
        if "createServer" in text and set(re.findall(r"vite\.config[\w.-]*", text)) != {config.removeprefix(WEB)}:
            return None
        raw = JS_COMMENTS.sub("", self.text[f])
        for m in STAGE_FS_IMPORT.finditer(raw):
            names = {n.split(" as ")[0].strip() for n in (m.group(1) or "").strip("{}").split(",") if n.strip()}
            if not m.group(1) or not names <= STAGE_FS_WRITES:
                return None
        for m in [*UNTRACKED.finditer(raw), *UNTRACKED_OUTSIDE_SRC.finditer(raw)]:
            if not STAGE_ALLOWED.search(m.group(0)) and not re.fullmatch(r"import\s*\(\s*", m.group(0)):
                return None
        if re.search(r"\bimport\s*\(\s*(?![\"']vite[\"'])", text):
            return None  # a dynamic import other than Vite's own
        return text

    @staticmethod
    def frame_url(arg: str, text: str) -> bool:
        """Whether a page.goto argument opens a gallery stage: a galleryFrame() URL, a name holding one, or a call
        of a function the test defines around galleryFrame(). STAGE_REFUSED has already turned away every other
        way the test could spell a URL."""
        arg = arg.strip()
        if "galleryFrame(" in arg or arg.startswith(('"about:blank"', "'about:blank'")):
            return True
        if re.fullmatch(r"[\w$.]+(\s*,[\s\S]*)?", arg):
            return True
        call = re.match(r"([\w$]+)\(", arg)
        if not call:
            return False
        name = re.escape(call.group(1))
        definition = re.search(rf"(?:function\s+{name}\s*\(|\b{name}\s*=\s*(?:async\s*)?\()", text)
        return bool(definition) and "galleryFrame(" in text[definition.end():definition.end() + 600]

    def in_gallery_zone(self, f: str) -> bool:
        """Whether a changed path can reach a gallery stage other than through the import graph."""
        if not self.gallery:
            return False
        if f.startswith(WEB):
            if f.endswith(".css") and self.css_imported(f):
                return False  # only its importers load it: the graph's edge, as for any test
            return not f.endswith(ft.EXTENSIONS) or not f.startswith(WEB + "src/") and not self.reaching(f)
        return bool(GALLERY_OUTSIDE.search(f)) or any(f.startswith(r) for r in self.gallery_outside)

    def css_imported(self, f: str) -> bool:
        """Whether a stylesheet reaches a page only through the modules that import it: a module imports it and no
        other webviews stylesheet or HTML page names it (an @import, a <link>)."""
        if not self.graph.importers.get(f):
            return False
        if self.css_texts is None:
            self.css_texts = {g: (self.root / g).read_text(encoding="utf-8", errors="replace")
                              for g in self.graph.known if g.endswith((".css", ".html")) and "/node_modules/" not in g}
        name = Path(f).name
        return not any(name in text for g, text in self.css_texts.items() if g != f)

    def closure(self, path: str) -> set[str]:
        """`path` and every module it imports, transitively."""
        cached = self._closures.get(path)
        if cached is not None:
            return cached
        seen, frontier = {path}, {path}
        while frontier:
            nxt: set[str] = set()
            for f in frontier:
                for i in self.imports.get(f, ()):
                    if i not in seen:
                        seen.add(i)
                        nxt.add(i)
            frontier = nxt
        self._closures[path] = seen
        return seen

    def reaching(self, path: str) -> set[str]:
        cached = self._reaching_cache.get(path)
        if cached is not None:
            return cached
        if type(self.graph) is ft.WebTests:
            importers = self.graph.importers
            tests = self.graph.tests
            seen = {path}
            stack = [path]
            found: set[str] = set()
            while stack:
                cur = stack.pop()
                if cur in tests:
                    found.add(cur)
                for imp in importers.get(cur, ()):
                    if imp not in seen:
                        seen.add(imp)
                        stack.append(imp)
            self._reaching_cache[path] = found
            return found
        found = {t for _, t in self.graph.for_file(path)}
        self._reaching_cache[path] = found
        return found

    def _build_corpus_index(self, seed_tests: set[str]) -> tuple[bytes, list[int], list[str]]:
        # Only non-code files (which may steer module resolution) and code files reachable from
        # `seed_tests` can ever change the result; unreachable code files have empty `reaching()`.
        reached = set(seed_tests)
        stack = list(seed_tests)
        imports = self.imports
        while stack:
            cur = stack.pop()
            for dep in imports.get(cur, ()):
                if dep not in reached:
                    reached.add(dep)
                    stack.append(dep)
        exts = ft.EXTENSIONS
        sources: list[str] = []
        parts: list[bytes] = []
        offsets: list[int] = [0]
        pos = 0
        for source, text in self.text.items():
            if source.endswith(exts) and source not in reached:
                continue
            raw = text.encode("utf-8")
            sources.append(source)
            parts.append(raw)
            pos += len(raw) + 1
            offsets.append(pos)
        return (b"\0".join(parts), offsets, sources)

    def _named_by_in_index(self, path: str, index: tuple[bytes, list[int], list[str]]) -> set[str] | None:
        name = Path(path).name
        rel = path.removeprefix(WEB)
        keys = [path, rel] + ([name] if len(name) >= NAME_MIN else [])
        needle = name if len(name) >= NAME_MIN else rel
        out: set[str] = set()
        if needle and "\0" not in needle and all(needle in k for k in keys):
            blob, offsets, sources = index
            needle_b = needle.encode("utf-8")
            pos = blob.find(needle_b)
            while pos != -1:
                idx = bisect.bisect_right(offsets, pos) - 1
                source = sources[idx]
                if source != path:
                    if not source.endswith(ft.EXTENSIONS) and self.resolves(source, self.text[source], keys):
                        return None
                    out |= self.reaching(source)
                pos = blob.find(needle_b, offsets[idx + 1])
            return out
        for source, text in self.text.items():
            if source == path or not any(k in text for k in keys):
                continue
            if not source.endswith(ft.EXTENSIONS) and self.resolves(source, text, keys):
                return None
            out |= self.reaching(source)
        return out

    def named_by(self, path: str) -> set[str] | None:
        if self._corpus_index is None:
            self._corpus_index = self._build_corpus_index(self.graph.tests)
        return self._named_by_in_index(path, self._corpus_index)

    @staticmethod
    def resolves(source: str, text: str, keys: list[str]) -> bool:
        """Whether a non-code file naming one of KEYS may resolve it as a module (RESOLUTION; package.json outside
        its "scripts", which only shell commands run: a test running one spawns a process and is always-run)."""
        if not NARROW:
            return True
        if not RESOLUTION.search(source):
            return False
        if source.endswith("package.json"):
            try:
                data = json.loads(text)
            except ValueError:
                return True
            if isinstance(data, dict):
                data.pop("scripts", None)
            text = json.dumps(data)
        return any(k in text for k in keys)

    def deleted_reach(self, path: str) -> set[str] | None:
        """The tests a deleted source can still affect, or None when only every file is safe."""
        namers = self.deleted_namers(path)
        return None if namers is None else set().union(set(), *(self.reaching(f) for f in namers))

    def deleted_namers(self, path: str) -> set[str] | None:
        """The code files that still name a deleted source in an import, or None when only every file is safe.

        A module that imported it and still does is broken (the type check in shard 1 fails on it), and one
        whose import the change edited is itself in the diff: either way some file still names it in an
        import. So the tests reaching any code file whose text holds an import specifier ending in its name
        (its folder's name for an index file), the same as a name found in source. A glob, a computed import
        or a file read loads it unnamed: those tests are already always-run. A non-code file naming it, or a
        name under 4 characters, runs everything.
        """
        p = Path(path)
        name = p.parent.name if p.stem == "index" else p.stem
        if not NARROW or len(name) < 4:
            return None
        pattern = re.compile(SPECIFIER.format(re.escape(name)))
        out: set[str] = set()
        for source, text in self.text.items():
            if name in text and pattern.search(text):
                if not source.endswith(ft.EXTENSIONS):
                    return None
                out.add(source)
        return out

    def select(self, files: list[str]) -> tuple[set[str] | None, str]:
        """(test files under the repo root, or None for every file; the reason for None)."""
        out: set[str] = set()
        for f in files:
            if (EVERY_TEST if NARROW else EVERYTHING).search(f) or f in self.preload:
                return None, f"{f} is a build or runner input"
            if self.in_gallery_zone(f):
                out |= set(self.gallery)
            if f.startswith(WEB):
                if f in self.graph.tests:
                    out.add(f)
                    continue
                if not (self.root / f).exists() and ft.WEB_TEST.search(f):
                    continue
                if not (self.root / f).exists() and f.endswith(ft.EXTENSIONS):
                    hit = self.deleted_reach(f)
                    if hit is None:
                        return None, f"{f} was deleted, and a non-code file or a short name may load it"
                    out |= hit
                    continue
                hit = self.reaching(f)
                if hit:
                    out |= hit
                    continue
                if f.endswith(ft.EXTENSIONS) and f.startswith(WEB + "src/") or f in self.graph.importers:
                    continue  # source, or an asset a module imports, that no test reaches
            if f.endswith(".md"):
                continue  # a doc no test imports; a name in prose (README.md, AGENTS.md) is no read
            if NARROW or not f.startswith(WEB) or f.endswith(ft.EXTENSIONS):
                if self._select_corpus_index is None:
                    self._select_corpus_index = self._build_corpus_index(self.graph.tests - self.always)
                named = self._named_by_in_index(f, self._select_corpus_index)
            else:
                named = self.named_by(f)
            if named is None:
                return None, f"{f} is named by a webviews resolution config ({RESOLUTION.pattern})"
            if f.startswith(WEB) and not named and not f.endswith(ft.EXTENSIONS) and not NARROW:
                # A webviews file nothing imports or names loads only through Vite or a page (a browser), a glob, a
                # directory read or a spawn: every test doing those is always-run (UNTRACKED).
                return None, f"no rule maps {f}"
            out |= named
        return out | self.always, ""


# A doc or line comment that opens a line: prose such as "the last import (ImportStepModel)" or "inflated on import
# (CMUX-570)" is not a dynamic import. A match that starts inside one is skipped; one that starts in code
# (`from /* note */ "x"`) still counts.
DOC_COMMENT = re.compile(r"^[ \t]*/\*\*[\s\S]*?\*/", re.M)
LINE_COMMENT = re.compile(r"^[ \t]*//[^\n]*", re.M)


def _make_ignorer(text: str, app: bool):
    doc_starts: list[int] | None = None
    doc_ends: list[int] | None = None
    has_line = "//" in text
    has_doc = "/**" in text
    n = len(text)

    def is_ignored(pos: int) -> bool:
        nonlocal doc_starts, doc_ends
        if has_line:
            i = text.rfind("\n", 0, pos) + 1
            while i < pos and text[i] in " \t":
                i += 1
            if i + 1 < n and text[i] == "/" and text[i + 1] == "/":
                return True
        if has_doc:
            if doc_starts is None:
                doc_starts = []
                doc_ends = []
                for dm in DOC_COMMENT.finditer(text):
                    doc_starts.append(dm.start())
                    doc_ends.append(dm.end())
            if doc_starts:
                idx = bisect.bisect_right(doc_starts, pos) - 1
                if idx >= 0 and pos < doc_ends[idx]:
                    return True
        if app and in_template_text(text, pos):
            return True
        return False

    return is_ignored


def _pattern_outside_doc(pattern: re.Pattern[str], text: str, app: bool = False, ignorer=None) -> bool:
    if not NARROW:
        return bool(pattern.search(text))
    m0 = pattern.search(text)
    if m0 is None:
        return False
    if ignorer is None:
        ignorer = _make_ignorer(text, app)
    if not ignorer(m0.start()):
        return True
    for m in pattern.finditer(text, m0.end()):
        if not ignorer(m.start()):
            return True
    return False


def _has_dyn_import_outside_doc(text: str, app: bool, ignorer) -> bool:
    n = len(text)
    for m in _PRE_DYN_IMPORT.finditer(text):
        pos = m.start()
        if pos > 0:
            ch = text[pos - 1]
            if ch in _IDENT_OR_DOT or ch.isalnum():
                continue
        j = m.end()
        k = j
        while k < n and text[k] in _WS_CHARS:
            k += 1
        matched = False
        if k < n:
            c = text[k]
            if c not in "\"'`" and (c in _DYN_ARG_START or c.isalnum()):
                matched = True
            else:
                g = j
                while g < n:
                    if text[g] in _WS_CHARS:
                        g += 1
                    elif text.startswith("/*", g):
                        end = text.find("*/", g + 2)
                        if end == -1:
                            break
                        g = end + 2
                    elif text.startswith("//", g):
                        end = text.find("\n", g + 2)
                        if end == -1:
                            break
                        g = end + 1
                    else:
                        break
                if g < n and text[g] == "`":
                    close = text.find("`", g + 1)
                    interp = text.find("${", g + 1)
                    if interp != -1 and (close == -1 or interp < close):
                        matched = True
        if matched:
            if not NARROW:
                return True
            if ignorer is None:
                ignorer = _make_ignorer(text, app)
            if not ignorer(pos):
                return True
    return False


def _default_untracked_outside_doc(text: str, app: bool = False) -> bool:
    ignorer = None
    # 1. Quoted fs/vite/playwright/child_process (covers ~96% of real untracked hits -> short-circuits first)
    if (
        '"fs"' in text or "'fs'" in text or ":fs" in text or "fs/promises" in text
        or "vite" in text or "playwright" in text or "child_process" in text
    ):
        if _PRE_MOD_QUOTE.search(text) is not None and _pattern_outside_doc(_B_MOD_SPEC, text, app):
            return True
    # 2. Pure literals
    if ("Bun." in text or "Glob" in text or "glob" in text) and _pattern_outside_doc(_B_LITERALS, text, app):
        return True
    # 3. cmux: specifier
    if "cmux:" in text and _pattern_outside_doc(_B_CMUX, text, app):
        return True
    # 4. require(...)
    if "require" in text and "(" in text and _PRE_REQUIRE.search(text) is not None:
        if _pattern_outside_doc(_B_REQUIRE, text, app):
            return True
    # 5. Dynamic import(...)
    if "import" in text and "(" in text and _has_dyn_import_outside_doc(text, app, ignorer):
        return True
    # 6. Comment immediately after `from` or `import`
    if "/*" in text or "//" in text:
        if ("from" in text and _PRE_FROM_COMMENT.search(text) is not None) or (
            "import" in text and _PRE_IMP_COMMENT.search(text) is not None
        ):
            if _pattern_outside_doc(_B_COMMENT_IMP, text, app):
                return True
    return False


def outside_doc(pattern: re.Pattern[str], text: str, app: bool = False) -> bool:
    """Whether pattern matches text somewhere other than inside a line-opening doc or line comment (always, unless
    narrow). In app code (APP: a file under webviews/src/) a match inside a template literal's text on its line is
    data too: harnessRows.ts builds a shell command whose `node -e "... require(process.argv[1]) ..."` no module
    runs."""
    if pattern is _DEFAULT_UNTRACKED:
        return _default_untracked_outside_doc(text, app)
    return _pattern_outside_doc(pattern, text, app)


def in_template_text(text: str, at: int) -> bool:
    """Whether AT lies in a template literal's text that opened earlier on the same line: an odd count of backticks
    before it on the line, and no `${` since the last one (an interpolation is code). A template that spans lines
    reads as code (more is always-run, never less)."""
    line = text[text.rfind("\n", 0, at) + 1:at]
    ticks = len(re.findall(r"(?<!\\)`", line))
    return ticks % 2 == 1 and "${" not in line[line.rfind("`"):]


def call_args(text: str, name: str) -> list[str]:
    """The argument text of every `name(...)` call (balanced parentheses)."""
    out = []
    for m in re.finditer(rf"\b{name}\(", text):
        depth, i = 1, m.end()
        while i < len(text) and depth:
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            i += 1
        out.append(text[m.end():i - 1])
    return out


def changed(root: Path, base: str, head: str) -> list[str]:
    out = subprocess.run(["git", "-C", str(root), "diff", "--no-renames", "--name-only", base, head],
                         capture_output=True, text=True, check=True).stdout
    return [line for line in out.splitlines() if line]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--pins", choices=("check", "renew"),
                    help=f"check: exit 1 when a route pin in {PINS_FILE} is stale or a root module is unpinned; "
                         "renew: rewrite it at the current loader signatures and print the loader lines to review")
    args = ap.parse_args(argv)
    if args.pins:
        return pins_main(args.repo, args.pins)
    if not args.base:
        ap.error("--base is required without --pins")
    try:
        files = changed(args.repo, args.base, args.head)
    except subprocess.CalledProcessError as err:
        print(f"webviews affected: cannot diff {args.base}..{args.head} ({err.stderr.strip()}); every file runs",
              file=sys.stderr)
        return 0
    selector = Selector(args.repo)
    print(f"webviews affected: route edges {selector.route_status()}", file=sys.stderr)
    selected, why = selector.select(files)
    if not selected:
        print(f"webviews affected: every file runs: {why}", file=sys.stderr)
        return 0
    print(f"webviews affected: {len(selected)} of {len(selector.graph.tests)} test files for {len(files)} changed paths", file=sys.stderr)
    for f in sorted(selected):
        print(f.removeprefix(WEB))
    return 0


def pins_main(root: Path, mode: str) -> int:
    if mode == "renew":
        doc, changed = renew_pins(root)
        (root / PINS_FILE).write_text(json.dumps(doc, indent=1) + "\n", encoding="utf-8")
        print(f"webviews affected: {PINS_FILE}: {len(changed)} pins renewed", file=sys.stderr)
        for f in changed:
            if (root / f).is_file():
                lines = loader_lines((root / f).read_text(encoding="utf-8", errors="replace"))
                print(f"--- {f}: its loader lines (each may read only the gallery zone):", file=sys.stderr)
                for line in lines:
                    print(f"    {line[:160]}", file=sys.stderr)
        return 0
    sel = Selector(root)
    if sel.pins_from != PINS_FILE:
        print(f"webviews affected: {PINS_FILE} is missing or unreadable: run "
              "`python3 scripts/ci/webviews_affected.py --pins renew` and commit it", file=sys.stderr)
        return 1
    problems = pins_problems(sel)
    if not problems:
        print(f"webviews affected: route pins whole ({sel.route_status()})", file=sys.stderr)
        return 0
    print("::error title=webviews route pins::This change leaves a route pin stale, so the browser tests mapped to "
          "the pages they load would run only after merge. Read the loader lines of each file below, then run "
          f"`python3 scripts/ci/webviews_affected.py --pins renew` and commit {PINS_FILE}.", file=sys.stderr)
    for p in problems:
        print(f"webviews affected: {p}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
