#!/usr/bin/env python3
"""The UI font of cmux NEXT is the macOS system font, everywhere, with no bundled face before it.

Lawrence (2026-11-07): "default fonts on cmux for everything should be macos default, not inter, this applies to
everything, including markdown viewer, chat trajectory etc". The stack is pinned in
schemas/type-scale/ui-font-pin.json. This check fails when:

  stack     the font stack in schemas/type-scale/type-scale.json is not the pinned one
  css       `--font-ui` in the generated CSS (webviews/src/pages/shared/desktop.css) is not the pinned stack, or a
            step's `--text-<step>--letter-spacing` is not 0em (SF Pro carries its own size-specific tracking)
  bundle    the app bundles an Inter font file again (CmuxNextDesign/Resources)
  inter     a default font stack in the webviews or the OptChat inspector names Inter. The chat's opt-in Inter
            choice (chatUiFont.ts, chatFonts/) and the font study gallery may
  pin       schemas/type-scale/ui-font-pin.json changed (with --base) and no commit of the range that touches it
            carries a `Font-order: <the user's words>` trailer (a `Leo-order:` one, from before, also counts)

    python3 scripts/cmux-next/check-ui-font.py                  # the working tree
    python3 scripts/cmux-next/check-ui-font.py --rev HEAD       # a commit, read from git
    python3 scripts/cmux-next/check-ui-font.py --rev HEAD --base origin/feat-cmux-next
    python3 scripts/cmux-next/check-ui-font.py --repo DIR ...
    python3 scripts/cmux-next/check-ui-font.py --inputs         # the files and folders it reads, one per line

CMUX_NEXT_CHECKS_SKIP_REASON does not skip it (prepush-gate.py); only a Font-order trailer changes the pin.
"""
from __future__ import annotations

import argparse
import json
import multiprocessing
import os
import re
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

TYPE_SCALE = "schemas/type-scale/type-scale.json"
PIN = "schemas/type-scale/ui-font-pin.json"
CSS = "webviews/src/pages/shared/desktop.css"
DESIGN_RESOURCES = "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Resources/"
# Where a default font stack may live: the webviews' sources and the OptChat inspector's page.
STACK_ROOTS = ("webviews/src/", "Native/OptChat/")
STACK_SUFFIXES = (".css", ".ts", ".tsx", ".mjs", ".html")
# The chat's opt-in Inter choice and the galleries that compare faces name Inter on purpose.
INTER_ALLOWED = re.compile(r"(^|/)(chatUiFont\.ts|chatFonts/|fontStudy/)|\.gallery\.")
BEGIN = "/* type-scale:begin."
END = "/* type-scale:end */"
INTER_FAMILY = re.compile(r"""(["'])Inter\1|(?<![\w"'.-])Inter(?=\s*[,;)])""")
FONT_FILE = re.compile(r"(^|/)Inter[^/]*\.(ttf|otf|woff2?)$", re.I)
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
HTML_COMMENT = re.compile(r"<!--.*?-->", re.S)
LINE_COMMENT = re.compile(r"(?<![:\"'])//.*$", re.M)
FONT_ORDER = re.compile(r"^(Font|Leo)-order:\s*\S", re.M)
# Every file and folder this check reads. prepush-gate.py asks for them (--inputs) and skips the check on a push
# that changes none of them, so Tree stops the check on any read outside them: a new read must be added here.
INPUTS = (TYPE_SCALE, PIN, CSS, DESIGN_RESOURCES, *STACK_ROOTS)


class Tree:
    """Files of the working tree (rev None) or of one commit."""

    def __init__(self, repo: Path, rev: str | None):
        self.repo, self.rev = repo, rev
        self.cache: dict[str, bytes | None] = {}
        # path -> blob id, from files()' listing: load() asks cat-file by id. Asked `<rev>:<path>`, git resolves each
        # path from the root tree again, about 4 ms a file on a Linux workstation's cmux mirror (2026-11-21).
        self.ids: dict[str, str] = {}

    def covered(self, path: str) -> None:
        """Stops the check when PATH is outside INPUTS (the gate would skip a push that changes only it)."""
        if not path.startswith(INPUTS):
            raise SystemExit(f"check-ui-font.py: reads {path}, which is not in INPUTS; add it to INPUTS")

    def read(self, path: str) -> bytes | None:
        self.covered(path)
        if self.rev is None:
            full = self.repo / path
            return full.read_bytes() if full.is_file() else None
        if path not in self.cache:
            self.load([path])
        return self.cache[path]

    def load(self, paths: list[str]) -> None:
        """Reads `paths` at the rev with one `git cat-file --batch` (missing ones read as None)."""
        for path in paths:
            self.covered(path)
        wanted = [p for p in paths if p not in self.cache]
        if not wanted or self.rev is None:
            return
        request = "".join(f"{self.ids.get(p) or f'{self.rev}:{p}'}\n" for p in wanted).encode()
        # The request goes through a file, never `input=` (git_batch.py): over a pipe, Python can
        # block writing it while git blocks writing a big blob back, and the push hangs for good.
        with tempfile.TemporaryFile() as stdin:
            stdin.write(request)
            stdin.seek(0)
            out = subprocess.run(["git", "-C", str(self.repo), "cat-file", "--batch"], stdin=stdin,
                                 capture_output=True, timeout=60).stdout
        cursor = 0
        for path in wanted:
            end = out.index(b"\n", cursor)
            header = out[cursor:end].split()
            cursor = end + 1
            if len(header) < 3 or header[1] != b"blob":
                self.cache[path] = None
                continue
            size = int(header[2])
            self.cache[path] = out[cursor:cursor + size]
            cursor += size + 1

    def text(self, path: str) -> str | None:
        data = self.read(path)
        return None if data is None else data.decode("utf-8", errors="replace")

    def files(self, prefix: str) -> list[str]:
        self.covered(prefix)
        if self.rev is None:
            found = []
            base = os.path.join(str(self.repo), prefix)
            if not os.path.isdir(base):
                return found
            pre_clean = prefix.rstrip("/")
            init_prefix = f"{pre_clean}/" if pre_clean and pre_clean != "." else ""
            stack = [(base, init_prefix)]
            while stack:
                cur, rel_prefix = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            name = entry.name
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    if name not in ("node_modules", "dist"):
                                        stack.append((entry.path, f"{rel_prefix}{name}/"))
                                    continue
                            except OSError:
                                continue
                            found.append(f"{rel_prefix}{name}")
                except OSError:
                    pass
            return sorted(found)
        out = subprocess.run(["git", "-C", str(self.repo), "ls-tree", "-r", "-z", self.rev, "--", prefix],
                             capture_output=True, timeout=60).stdout
        found = []
        for entry in out.split(b"\0"):
            meta, _, name = entry.partition(b"\t")
            fields = meta.split()
            path = name.decode()
            if len(fields) != 3 or not path or "/node_modules/" in path:
                continue
            found.append(path)
            if fields[1] == b"blob":
                self.ids[path] = fields[2].decode()
        return sorted(found)


_NON_NL_RE = re.compile(r"[^\n]")
_UI_FONT_REPO = ""


def blank(match: re.Match) -> str:
    """The match with every character but newlines blanked, so line numbers stay."""
    return _NON_NL_RE.sub(" ", match.group(0))


def _scan_inter_bytes(path: str, data: bytes) -> list[str]:
    if not data or b"Inter" not in data:
        return []
    text = data.decode("utf-8", errors="replace")
    if "/*" in text:
        text = BLOCK_COMMENT.sub(blank, text)
    if "<!--" in text:
        text = HTML_COMMENT.sub(blank, text)
    if not path.endswith(".css") and "//" in text:
        text = LINE_COMMENT.sub(blank, text)
    found: list[str] = []
    for number, line in enumerate(text.split("\n"), 1):
        if INTER_FAMILY.search(line):
            found.append(f"{path}:{number}: names Inter in a font stack; the UI font is var(--font-ui), "
                         "the system font")
    return found


def _scan_ui_font_chunk(paths: list[str]) -> list[str]:
    repo_str = _UI_FONT_REPO
    out: list[str] = []
    for path in paths:
        full = os.path.join(repo_str, path)
        try:
            with open(full, "rb") as handle:
                data = handle.read()
        except OSError:
            continue
        if b"Inter" not in data:
            continue
        out.extend(_scan_inter_bytes(path, data))
    return out


def check_tree(tree: Tree) -> list[str]:
    global _UI_FONT_REPO
    findings: list[str] = []
    stack_files = [p for root in STACK_ROOTS for p in tree.files(root)
                   if p.endswith(STACK_SUFFIXES) and not INTER_ALLOWED.search(p)]
    if tree.rev is not None:
        tree.load([PIN, TYPE_SCALE, CSS] + stack_files)
    else:
        for path in stack_files:
            tree.covered(path)
    pin_text, scale_text = tree.text(PIN), tree.text(TYPE_SCALE)
    if pin_text is None:
        return [f"{PIN}: missing (the pinned UI font)"]
    if scale_text is None:
        return [f"{TYPE_SCALE}: missing"]
    stack = json.loads(pin_text)["stack"]
    scale = json.loads(scale_text)

    found = scale.get("font", {}).get("stack")
    if found != stack:
        findings.append(f"{TYPE_SCALE}: the UI font stack is {found!r}; the pinned one is {stack!r}")

    css = tree.text(CSS) or ""
    block = css[css.find(BEGIN):css.find(END)] if BEGIN in css and END in css else ""
    font_ui = re.search(r"--font-ui:\s*([^;]+);", block)
    wanted = ", ".join(stack)
    if not font_ui or font_ui.group(1).strip() != wanted:
        findings.append(f"{CSS}: --font-ui is {font_ui.group(1).strip() if font_ui else None!r}; it must be {wanted!r}")
    for step in scale.get("steps", []):
        spacing = re.search(r"--text-%s--letter-spacing:\s*([^;]+);" % re.escape(step["name"]), block)
        value = spacing.group(1).strip() if spacing else None
        if value not in ("0em", "0", "normal"):
            findings.append(f"{CSS}: --text-{step['name']}--letter-spacing is {value}; the system font takes 0em")

    for path in tree.files(DESIGN_RESOURCES):
        if FONT_FILE.search(path):
            findings.append(f"{path}: the app bundles Inter again; the UI font is the system font")

    if tree.rev is None:
        workers = min(os.cpu_count() or 1, 8)
        _UI_FONT_REPO = str(tree.repo)
        try:
            if (
                len(stack_files) >= 256
                and workers >= 2
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_scan_ui_font_chunk", None) is _scan_ui_font_chunk
            ):
                chunk_size = max(64, (len(stack_files) + workers * 4 - 1) // (workers * 4))
                chunks = [stack_files[i:i + chunk_size] for i in range(0, len(stack_files), chunk_size)]
                try:
                    ctx = multiprocessing.get_context("fork")
                    with ctx.Pool(processes=workers) as pool:
                        parts = pool.map(_scan_ui_font_chunk, chunks)
                        pool.close()
                        pool.join()
                except (OSError, ValueError):
                    parts = [_scan_ui_font_chunk(stack_files)]
            else:
                parts = [_scan_ui_font_chunk(stack_files)]
            for part in parts:
                findings.extend(part)
        finally:
            _UI_FONT_REPO = ""
    else:
        for path in stack_files:
            data = tree.read(path)
            if data:
                findings.extend(_scan_inter_bytes(path, data))
    return findings


def check_pin(repo: Path, base: str, head: str) -> list[str]:
    if Tree(repo, base).read(PIN) == Tree(repo, head).read(PIN):
        return []
    log = subprocess.run(["git", "-C", str(repo), "log", "--format=%B%x00", f"{base}..{head}", "--", PIN],
                         capture_output=True, timeout=60)
    if log.returncode != 0:
        return [f"{PIN}: changed, and the commits of {base}..{head} could not be read "
                f"({log.stderr.decode(errors='replace').strip()}); fetch the range"]
    if any(FONT_ORDER.search(message) for message in log.stdout.decode(errors="replace").split("\0")):
        return []
    return [f"{PIN}: changed in {base[:12]}..{head[:12]} with no `Font-order: <the user's words>` trailer on a "
            "commit that touches it. Only the user's order changes the UI font."]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=None)
    parser.add_argument("--rev", help="check this commit (default: the working tree)")
    parser.add_argument("--base", help="also require a Font-order trailer when the pin changed since BASE")
    parser.add_argument("--inputs", action="store_true", help="print the files and folders it reads, and stop")
    args = parser.parse_args(argv)
    if args.inputs:
        print("\n".join(INPUTS))
        return 0
    repo = Path(args.repo).resolve() if args.repo else Path(__file__).resolve().parents[2]
    findings = check_tree(Tree(repo, args.rev))
    if args.base:
        findings += check_pin(repo, args.base, args.rev or "HEAD")
    for finding in findings:
        print(finding)
    if findings:
        print(f"ui font: {len(findings)} finding(s). The UI font is the macOS system font ({PIN}); change it only "
              "on the user's order.")
        return 1
    print("ui font: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
