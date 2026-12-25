#!/usr/bin/env python3
"""Switching away and back makes no fetch (plans/cmux-next/shared-projections.md).

A tab's agent page stays alive and hidden while another tab or workspace shows, so a switch is
`visibilitychange` (and the window's `focus` as the page takes focus again). A view that reads its
data again on either, or that reads it again each time it mounts, makes every switch or remount
reload: rows empty and refill, entrances replay. Views read a shared projection instead and ask
their source only when it pushed a change. In the agent page (every .ts/.tsx file under
webviews/src/agent-session/acpmux, galleries and tests excluded) this refuses:

  listener  a `visibilitychange` or `pageshow` listener, or a `focus` listener on the window or
            document (`window`, `document`, `globalThis`, `doc`, `view`, `defaultView`), in a file
            and for an event that `ALLOWED_LISTENERS` does not list with its reason. An element's
            own `focus` listener is not a switch.
  mount     a `useEffect` / `useLayoutEffect` whose dependencies are `[]`, or only stable read
            functions (`callNative`, `fetchPage`, `load...`, `reload`, `refresh...`), whose body
            reads data (`callNative(`, `.request(`, `fetch(`, `fetchPage(`, a `load...(` call) or
            that is itself a named read (`useEffect(loadRows, [])`), unless the line above it carries
            `// mount-read: <reason>` or `ALLOWED_MOUNT_READS` lists the file.

Comments and string contents are masked before matching, so a comment that names a pattern does
not trip it. Exits 1 with one line per hit, 0 when clean.

  python3 scripts/cmux-next/check-switch-fetches.py [--root DIR] [--self-test]
"""
from __future__ import annotations

import argparse
import multiprocessing
import os
import re
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
ACPMUX = "webviews/src/agent-session/acpmux"

# (file, event): why this file listens. Each is a review decision; the exit plan is in
# shared-projections.md section 6.
ALLOWED_LISTENERS = {
    (f"{ACPMUX}/autoRetry.ts", "visibilitychange"): "asks again, as the page shows, only a read that is "
    "failing now (its retry was held while hidden); a switch away and back with nothing failing reads "
    "nothing (Leo, 2026-11-22: \"vacuous decisions like that should be just done\")",
    (f"{ACPMUX}/composer/attachmentIntakeModel.ts", "visibilitychange"): "wakes the failing upload "
    "chips' retry loops (autoRetry.ts) as the page shows; no failing chip, no read",
    (f"{ACPMUX}/subagents/retryState.ts", "visibilitychange"): "wakes a subagent retry that was "
    "answered busy (`retry.busy`, untilNotBusy) as the page shows; it lives only while that ask waits",
    (f"{ACPMUX}/hiddenRebuild.ts", "visibilitychange"): "starts or stops the hidden-rebuild timer as the "
    "page hides or shows; a page shown again reads nothing (goal chats-flat-at-any-length)",
    (f"{ACPMUX}/launchSettle.ts", "visibilitychange"): "ends the launch settle watch when the page hides "
    "(no report: a hidden page draws no frames); it reads nothing",
    (f"{ACPMUX}/session-list/receiver.ts", "visibilitychange"): "one document-level signal paces the shared session-list driver; it posts shown state without rereading a view",
    (f"{ACPMUX}/conversation/GitHubConnectCard.tsx", "visibilitychange"): "only while a Connect "
    "GitHub card waits on GitHub's page: coming back sends the chat's Continue once; reads no data",
    (f"{ACPMUX}/conversation/GitHubConnectCard.tsx", "focus"): "the Connect GitHub card's return, "
    "as above",
    (f"{ACPMUX}/conversation/GitHubConnectCard.tsx", "blur"): "the Connect GitHub card's leave, "
    "as above",
    (f"{ACPMUX}/direct.ts", "visibilitychange"): "tells acpmux the chat is shown or hidden "
    "(`_acpmux/view`) so a turn ending while hidden stays unread; a state write, not a read",
    (f"{ACPMUX}/App.tsx", "visibilitychange"): "harness health re-reads only after a Log In ran "
    "in a terminal (`healthStale`)",
    (f"{ACPMUX}/App.tsx", "focus"): "harness health, as above",
    (f"{ACPMUX}/composer/useEmojiCompletion.tsx", "focus"): "the `:` emoji list shows again when the "
    "window gets the keyboard back with the prompt still focused (`document.activeElement`); it reads nothing",
    (f"{ACPMUX}/newtab/NewTabClock.tsx", "visibilitychange"): "the New Tab clock re-reads only `Date.now()` when shown again, so the time is not a minute stale after a hide; no server or projection read",
    (f"{ACPMUX}/focusVisibleMark.ts", "focus"): "re-checks whether focus-visible is inside the "
    "composer or dock as the window regains focus (`data-focused`); it reads the DOM's focus, no data",
    (f"{ACPMUX}/chatSnapshot/live.ts", "visibilitychange"): "writes the chat's drawn copy for the "
    "next launch as the page hides (`chat.snapshot.put`, a write, not a read)",
    (f"{ACPMUX}/snapshotCache.ts", "visibilitychange"): "writes the reload copy as the page hides "
    "(sessionStorage, a write, not a read)",
    (f"{ACPMUX}/conversation/SinceDivider.tsx", "focus"): "the New line's dwell clock: whether a reader "
    "is at the pane (window focus) while the line is on screen; reads no data (#49657)",
    (f"{ACPMUX}/conversation/SinceDivider.tsx", "visibilitychange"): "the New line's dwell clock, as "
    "above (the page shows); reads no data",
    (f"{ACPMUX}/VirtualTranscript.tsx", "visibilitychange"): "forgets the rows still entering when "
    "the page hides, so they don't replay on return; reads no data",
    (f"{ACPMUX}/list/useListArrivals.ts", "visibilitychange"): "forgets the rows still entering when "
    "the page hides, so they don't replay on return, as VirtualTranscript.tsx does; reads no data",
    (f"{ACPMUX}/list/useListFolds.ts", "visibilitychange"): "settles a fold in flight and removes its "
    "copies as the page hides, so none stays frozen over the rows; reads no data",
    (f"{ACPMUX}/list/TanStackTranscript.tsx", "visibilitychange"): "re-runs deferred cold-open scroll "
    "positioning and re-pins bottom when a following tab shows again; reads no data",
    (f"{ACPMUX}/transcript/useHiddenRelease.ts", "visibilitychange"): "lets a hidden page's rows go and "
    "draws them again when it shows, for both lists; reads no data",
    (f"{ACPMUX}/transcript/useHiddenRelease.ts", "pageshow"): "restores rows released while hidden if a "
    "page returns without a fresh visibilitychange; reads no data",
    (f"{ACPMUX}/transcript/useHiddenRelease.ts", "focus"): "restores rows released while hidden when the "
    "window gains focus while drawn; reads no data",
    (f"{ACPMUX}/conversation/sendTuck.ts", "visibilitychange"): "ends a send's tuck animation and "
    "removes its copies as the page hides; reads no data",
    (f"{ACPMUX}/conversation/turnEndFold.ts", "visibilitychange"): "settles a turn-end fold in flight as "
    "the page hides, so its copies never stay frozen over the final reply (#71704); only while a fold "
    "runs (removed when it ends); reads no data",
    (f"{ACPMUX}/conversation/shimmerCadence.ts", "visibilitychange"): "pauses and restarts decorative "
    "shimmer timers as the page hides or shows; reads no data",
    (f"{ACPMUX}/chatPerfCapture.ts", "visibilitychange"): "`cmux app chat perf` notes when the "
    "page hid during a capture, only while one runs (removed after); reads no data",
    (f"{ACPMUX}/composerFocus.ts", "focus"): "focus claim when the window is focused (the composer "
    "focus lane); reads no data",
    (f"{ACPMUX}/newtab/NewTabScreen.tsx", "focus"): "the field takes the keyboard back when the "
    "page is focused with nothing in it focused (#22456), as composerFocus.ts does; reads no data",
    (f"{ACPMUX}/newtab/inputReady.ts", "focus"): "a New Tab field's readiness after Cmd-T waits "
    "for the page's first focus, so the keys the app replays then are not lost; once per opening, "
    "removed when it fires; reads no data",
    (f"{ACPMUX}/session-info/stepAside.ts", "visibilitychange"): "Session Info comes back when "
    "the tab an Outputs row opened over the chat closes (the page shows again); reads no data",
    (f"{ACPMUX}/threadMinimap/scrollMotion.ts", "visibilitychange"): "cancels the wheel's own "
    "motion when the page hides; reads no data",
    (f"{ACPMUX}/threadMinimap/ThreadMinimap.tsx", "visibilitychange"): "clears the occluded "
    "rail's one-shot leave grace when the page hides; reads no data",
    (f"{ACPMUX}/newtab/chatStore.ts", "visibilitychange"): "writes the chat list this page "
    "holds back from its throttled store write when the page hides; a write, reads no data",
    (f"{ACPMUX}/newtab/listMotion.ts", "visibilitychange"): "cancels the list's own motion when "
    "the page hides; reads no data",
    (f"{ACPMUX}/newtab/ExtensionWidgets.tsx", "visibilitychange"): "stops the placed app widgets' "
    "client while the page is hidden and starts it again when shown (#40270), so a hidden New Tab "
    "runs no app code; off-screen work dropped, not a re-read of the page's data",
    (f"{ACPMUX}/subagents/traySeen.ts", "visibilitychange"): "pauses the composer hat's linger "
    "clock while the page is hidden (trayLinger.ts); reads no data",
    (f"{ACPMUX}/subagents/traySeen.ts", "focus"): "pauses the composer hat's linger clock while "
    "the window is not focused, resumes it on focus; reads no data",
    (f"{ACPMUX}/avatars/AnimatedAvatar.tsx", "visibilitychange"): "stops the avatar's own CSS "
    "frame animation while the page hides; reads no data",
    (f"{ACPMUX}/subagents/SubagentGroup.tsx", "visibilitychange"): "`useNow` rests the running "
    "tray's and cards' one-second clock while the page hides and catches it up on show; reads no "
    "data",
    (f"{ACPMUX}/pageKey.ts", "focus"): "marks the page key or not for the caret; reads no data",
    (f"{ACPMUX}/finish/useFinishMoments.ts", "visibilitychange"): "drops a long turn's finish sound "
    "still waiting for its summary as the page hides, since the Agent Finished notification sounds "
    "for it; reads no data",
    (f"{ACPMUX}/flickerLog.ts", "visibilitychange"): "the flicker log records the page's visibility "
    "as a diagnostic event and resets or re-arms its own frame watch; reads no data",
    (f"{ACPMUX}/Composer.tsx", "visibilitychange"): "flushes a new chat's waiting unsent draft to the host "
    "when the page hides (unsentDraftThrottle.ts); a write, reads no data",
    (f"{ACPMUX}/MarkdownField.tsx", "focus"): "puts back the prompt's selection, which WebKit moves "
    "to the start while the web view is away (#22798); reads no data",
    (f"{ACPMUX}/pageKey.ts", "visibilitychange"): "the same, on hide and show",
    (f"{ACPMUX}/composer/keptAttachments.ts", "visibilitychange"): "sends a resting write of the "
    "chat's unsent attachments before the page can go away (#23139); a write, not a read",
    (f"{ACPMUX}/chips/ReplyMedia.tsx", "visibilitychange"): "stops a muted hover preview when the "
    "agent page hides; it only cancels local media and reads no data",
    (f"{ACPMUX}/harnesses/HarnessesScreen.tsx", "focus"): "follow-up: re-reads harness health on "
    "every focus to catch a Sign In run in a terminal; should re-read only once one ran, as App.tsx "
    "`healthStale` does",
    (f"{ACPMUX}/cloudStartOpened.ts", "visibilitychange"): "pauses and re-arms an opened cloud start's "
    "show timer as the page hides or shows (`watchCloudChatShow`), so a hidden tab is never timed; reads no data",
    (f"{ACPMUX}/cloudV2SetupWatch.ts", "focus"): "only while a cloud setup card waits for a connection "
    "(`watchCloudV2Setup`, ended when one serves the family or the card goes): coming back reads "
    "`cloud.setup.state` once, as GitHubConnectCard.tsx does",
    (f"{ACPMUX}/cloudV2SetupWatch.ts", "visibilitychange"): "the cloud setup card's wait, as above",
    (f"{ACPMUX}/newtab/PostOnboardingAgents.tsx", "focus"): "follow-up: re-reads every installed "
    "agent's health on each focus to catch a sign-in run in another terminal; should re-read only once "
    "one ran, as App.tsx `healthStale` does (same debt as HarnessesScreen.tsx)",
}

# path: why its mount read stays for now. Each names the change that removes it.
ALLOWED_MOUNT_READS = {
    f"{ACPMUX}/newtab/AllChatsList.tsx": "All chats reads its first page on mount; #22115 "
    "(settledCache.ts) draws the last first page and reads only for a pushed change",
}

LISTENER = re.compile(
    r"(?:([\w$]+)\s*\??\.\s*)?addEventListener\s*\??\.?\(\s*[\"'](visibilitychange|focus|pageshow)[\"']"
)
PAGE_RECEIVERS = {"window", "document", "globalThis", "doc", "view", "defaultView", "self"}
EFFECT = re.compile(r"\buse(?:Layout)?Effect\(")
READ = re.compile(
    r"\bcallNative\s*[<(]|\.request\s*[<(]|(?<![\w.])fetch\s*\(|\bfetchPage\s*\(|(?<!\.)\bload(?:[A-Z]\w*)?\s*\("
)
STABLE_DEP = re.compile(r"^(?:callNative|fetchPage|load(?:[A-Z]\w*)?|reload|refresh(?:[A-Z]\w*)?)$")
NAMED_READ = re.compile(r"^\s*(?:load[A-Z]\w*|load|fetch[A-Z]\w*|fetchPage|refresh[A-Z]\w*|reload)\s*,")
PUSH = re.compile(r"\bsubscribe\w*\s*\(|\.subscribe\s*\(|\baddEventListener\s*\(")
MARK = "mount-read:"


def view_files(root: str) -> list[str]:
    base_dir = os.path.join(root, ACPMUX)
    if not os.path.isdir(base_dir):
        return []
    sep = os.sep
    root_prefix = root.rstrip(sep) + sep
    prefix_len = len(root_prefix)
    files: list[str] = []
    stack = [base_dir]
    while stack:
        directory = stack.pop()
        try:
            with os.scandir(directory) as it:
                entries = list(it)
        except OSError:
            continue
        for entry in entries:
            try:
                is_dir = entry.is_dir(follow_symlinks=True)
            except OSError:
                continue
            if is_dir:
                try:
                    is_link = entry.is_symlink()
                except OSError:
                    continue
                if not is_link:
                    stack.append(entry.path)
                continue
            name = entry.name
            if not name.endswith((".ts", ".tsx")) or ".gallery." in name or ".test." in name:
                continue
            full = entry.path
            rel = full[prefix_len:] if full.startswith(root_prefix) else os.path.relpath(full, root)
            files.append(rel)
    files.sort()
    return files


_MASK_NEXT = re.compile(r"""//|/\*|["'`]""")
_NON_NL = re.compile(r"[^\n]+")
_STR_STOP = {
    '"': re.compile(r'[\\"\n]'),
    "'": re.compile(r"[\\'\n]"),
    "`": re.compile(r"[\\`}]|\$\{"),
}
_BRACKET = re.compile(r"[(\[{)\]}]")


def _blank_span(chunk: str) -> str:
    if "\n" not in chunk:
        return " " * len(chunk)
    return _NON_NL.sub(lambda m: " " * len(m.group(0)), chunk)


def mask(text: str) -> str:
    """`text` with comments and string or template contents blanked to spaces (quotes and newlines
    kept), so offsets and line numbers stay and nothing inside them matches or unbalances parens."""
    out: list[str] = []
    index = 0
    last = 0
    length = len(text)

    while index < length:
        m = _MASK_NEXT.search(text, index)
        if m is None:
            break
        pos = m.start()
        tok = m.group(0)
        if tok == "//":
            end = text.find("\n", pos + 2)
            end = length if end < 0 else end
            if pos > last:
                out.append(text[last:pos])
            out.append(" " * (end - pos))
            last = index = end
        elif tok == "/*":
            end = text.find("*/", pos + 2)
            end = length if end < 0 else end + 2
            if pos > last:
                out.append(text[last:pos])
            out.append(_blank_span(text[pos:end]))
            last = index = end
        else:
            quote = tok
            stop = _STR_STOP[quote]
            at = pos + 1
            depth = 0
            while at < length:
                sm = stop.search(text, at)
                if sm is None:
                    at = length
                    break
                hit = sm.group(0)
                if hit == "\\":
                    at = sm.start() + 2
                    continue
                if quote == "`":
                    if hit == "${":
                        depth += 1
                        at = sm.end()
                        continue
                    if hit == "}":
                        if depth:
                            depth -= 1
                        at = sm.end()
                        continue
                    if not depth:
                        at = sm.start()
                        break
                    at = sm.end()
                    continue
                at = sm.start()
                break
            out.append(text[last : pos + 1])
            end_blank = min(at, length)
            if end_blank > pos + 1:
                out.append(_blank_span(text[pos + 1 : end_blank]))
            if at < length:
                out.append(text[at])
                last = index = at + 1
            else:
                last = index = length
    if last == 0:
        return text
    if last < length:
        out.append(text[last:])
    return "".join(out)


def call_end(code: str, start: int) -> int:
    """Index just past the `)` closing the call whose `(` is at `start`, in masked `code`."""
    depth = 0
    for m in _BRACKET.finditer(code, start):
        if m.group(0) in "([{":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return m.end()
    return len(code)


def deps_of(call: str) -> list[str] | None:
    """The effect's dependency list (masked call text), or None when it has none."""
    inner = call[call.index("(") + 1 : -1].rstrip().rstrip(",").rstrip()
    inner = re.sub(r"\s+as\s+const$", "", inner)
    if not inner.endswith("]"):
        return None
    depth = 0
    for index in range(len(inner) - 1, -1, -1):
        char = inner[index]
        if char == "]":
            depth += 1
        elif char == "[":
            depth -= 1
            if depth == 0:
                before = inner[:index].rstrip()
                if not before.endswith(","):
                    return None
                body = inner[index + 1 : -1].strip()
                return [part.strip() for part in body.split(",") if part.strip()] if body else []
    return None


_EFFECT_READ_NEEDLES = ("callNative", ".request", "fetch", "load", "refresh", "reload")
_EFFECT_READ_BYTES = tuple(s.encode("ascii") for s in _EFFECT_READ_NEEDLES)


def check_text(path: str, text: str) -> list[str]:
    has_listener = "addEventListener" in text and (
        "visibilitychange" in text or "focus" in text or "pageshow" in text
    )
    has_effect = ("useEffect(" in text or "useLayoutEffect(" in text) and any(
        needle in text for needle in _EFFECT_READ_NEEDLES
    )
    if not has_listener and not has_effect:
        return []
    listener_matches = list(LISTENER.finditer(text)) if has_listener else []
    if not listener_matches and not has_effect:
        return []
    hits: list[str] = []
    code = mask(text)
    for match in listener_matches:
        # A match that starts in a comment (masked to spaces) is prose, not code.
        if code[match.start() : match.start() + 1].isspace() and not text[match.start()].isspace():
            continue
        if "addEventListener" not in code[match.start() : match.end()]:
            continue
        receiver, event = match.group(1), match.group(2)
        if event == "focus" and receiver is not None and receiver not in PAGE_RECEIVERS:
            continue
        if (path, event) in ALLOWED_LISTENERS:
            continue
        line = text.count("\n", 0, match.start()) + 1
        hits.append(
            f"{path}:{line}: `{event}` listener in the agent page: a switch away and back must not "
            "re-read (shared-projections.md); read the shared projection, or add the file and event "
            "to ALLOWED_LISTENERS in scripts/cmux-next/check-switch-fetches.py with its reason"
        )
    if has_effect:
        lines: list[str] | None = None
        for match in EFFECT.finditer(code):
            open_paren = match.end() - 1
            call = code[match.start() : call_end(code, open_paren)]
            deps = deps_of(call)
            if deps is None or not all(STABLE_DEP.match(dep) for dep in deps):
                continue
            if not (READ.search(call) or NAMED_READ.match(call[call.index("(") + 1 :])) or path in ALLOWED_MOUNT_READS:
                continue
            # An effect that subscribes and reads when its source pushes is the pattern, not a mount read.
            if PUSH.search(call):
                continue
            if lines is None:
                lines = text.splitlines()
            line = code.count("\n", 0, match.start()) + 1
            above = lines[line - 2] if line >= 2 else ""
            if MARK in above or MARK in lines[line - 1]:
                continue
            hits.append(
                f"{path}:{line}: an effect that reads data on every mount: a remount must draw the shared "
                "projection and read only for a pushed change (shared-projections.md); or mark it "
                f"`// {MARK} <reason>` on the line above"
            )
    return hits


_EFFECT_READ_BYTES_RE = re.compile(b"|".join(re.escape(n) for n in _EFFECT_READ_BYTES))
_LISTENER_EVENT_BYTES_RE = re.compile(rb"visibilitychange|focus|pageshow")
_POOL_ROOT = ""


def _scan_chunk(paths: list[str]) -> list[str]:
    root = _POOL_ROOT
    join = os.path.join
    effect_re = _EFFECT_READ_BYTES_RE
    listener_re = _LISTENER_EVENT_BYTES_RE
    hits: list[str] = []
    for path in paths:
        with open(join(root, path), "rb") as handle:
            raw = handle.read()
        has_effect = (b"useEffect(" in raw or b"useLayoutEffect(" in raw) and effect_re.search(raw) is not None
        has_listener = b"addEventListener" in raw and listener_re.search(raw) is not None
        if not has_effect and not has_listener:
            continue
        text = raw.decode("utf-8")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        hits.extend(check_text(path, text))
    return hits


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def check(root: str) -> list[str]:
    global _POOL_ROOT
    paths = view_files(root)
    workers = min(_usable_cpus(), 8)
    _POOL_ROOT = root
    try:
        if (
            len(paths) >= 128
            and workers >= 2
            and sys.platform != "win32"
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_chunk", None) is _scan_chunk
        ):
            chunk_size = max(32, (len(paths) + workers * 4 - 1) // (workers * 4))
            chunks = [paths[i:i + chunk_size] for i in range(0, len(paths), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
            except (OSError, ValueError):
                return _scan_chunk(paths)
            try:
                batches = pool.map(_scan_chunk, chunks)
                pool.close()
                pool.join()
            except BaseException:
                pool.terminate()
                pool.join()
                raise
            return [hit for batch in batches for hit in batch]
        return _scan_chunk(paths)
    finally:
        _POOL_ROOT = ""


def self_test() -> None:
    view = f"{ACPMUX}/newtab/Fake.tsx"
    assert check_text(view, 'window.addEventListener("focus", reread);'), "an unlisted focus listener"
    assert check_text(view, "document.addEventListener('visibilitychange', x, { passive: true });")
    assert not check_text(view, 'input.addEventListener("focus", onFocus);'), "an element's focus"
    assert not check_text(f"{ACPMUX}/direct.ts", 'document.addEventListener("visibilitychange", x);')
    assert not check_text(view, '/// unlike window.addEventListener("focus", ...)\nconst a = 1;'), "doc comment"
    mount = "useEffect(() => {\n  void callNative('chats.page');\n}, []);"
    assert check_text(view, mount), "a mount read"
    assert check_text(view, "useEffect(() => {\n  fetchPage('', undefined);\n}, [fetchPage]);"), "stable deps"
    assert check_text(view, "useEffect(loadRows, []);"), "a named read"
    assert check_text(view, "useEffect(() => {\n  void callNative<T>('x');\n}, [/* once */]);"), "commented deps"
    assert not check_text(view, "// mount-read: the spare's model is wired only now\n" + mount)
    assert not check_text(view, "useEffect(() => {\n  void callNative('x', { id });\n}, [id]);"), "keyed read"
    assert not check_text(view, "useEffect(() => {\n  if (!isLoading) void callNative('x');\n}, [isLoading]);")
    assert not check_text(view, "useEffect(() => {\n  void callNative('x');\n});"), "no deps list"
    assert not check_text(
        view, "useEffect(\n  () =>\n    subscribeDeviceChats(() => fetchPage('', undefined)),\n  [fetchPage],\n);"
    ), "a read on each push"
    assert not check_text(view, "useEffect(() => {\n  const f = () => 1; // load(\n}, []);"), "comment"
    assert not check_text(view, "useEffect(() => {\n  setLabel('load(');\n}, []);"), "string"
    assert not check_text(view, "useEffect(() => {\n  audio.load();\n}, []);"), "a media element's load"
    assert not check_text(view, "// never write useEffect(() => load(), []) here\nconst a = 1;"), "prose"
    assert not check_text(view, "useEffect(() => {\n  const s = `a ${f(')')} b`;\n}, []);"), "template"
    print("check-switch-fetches self-test: ok")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=REPO)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    hits = check(os.path.abspath(args.root))
    for hit in hits:
        print(hit)
    if hits:
        print(f"check-switch-fetches: {len(hits)} hit(s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
