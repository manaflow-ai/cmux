#!/usr/bin/env python3
"""The review receipt gh-merge-green requires before it merges a pull request into feat-cmux-next.

    review_receipt.py OWNER/REPO NUMBER SHA [--pr-file FILE]

A head merges only when an independent review passed that exact commit. next-autoland applies the same rule
(leo-workspace tools/next_autoland.py, e2a34f6): it paused 2026-10-21 after cmux#22899 merged before its re-review,
which then found cmux#22988. A receipt, for the exact head, is one of:

- an APPROVED review of that commit (CHANGES_REQUESTED on it is a BLOCK);
- the autoreview marker `<!-- autoreview verdict=SHIP|BLOCK sha=<sha> -->` anywhere in a comment or review body
  (the marker decides its comment);
- otherwise the body's first non-empty line, "Review (<reviewer>): SHIP|BLOCK|FIX|NOT SHIP|HOLD ...", whose
  reviewer is not "self" and which names the head: a SHIP by the full 40-character sha, e.g.
  "Review (subagent, correctness first): SHIP at 4b438e85a74f9c2d0e1f3a5b7c9d1e3f5a7b9c1d" (cmux#22762 merged at
  3a97b47e on a receipt naming 0b4c5bf3); a wait verdict by any 7-40 character prefix, since refusing more is safe.

Only people (author __typename User) with OWNER, MEMBER or COLLABORATOR association, or whose permission on the repo
is write, maintain or admin (WRITERS: the association alone misreads some admins as CONTRIBUTOR), count, and a bot that the
receipt readers' own trust module (app_writer.py at the pinned TRUST_MODULE, verified by _trust_module) trusts in this
repo; no module, or one that fails verification, people only. manaflow-ai/cmux is always people only. The
newest independent
verdict decides, not the newest SHIP: the newest verdict naming the head must be a SHIP, and no independent verdict
on any head of the pull request (a receipt line, the marker or a change request) may be a newer BLOCK, so a later
BLOCK beats an earlier SHIP wherever it sits. A first line that says it carries (CARRIED: the word in the reviewer
label, "Review (codex; carried): SHIP at <new head>", or "carried from"/"carried over" on the line) is a lane's claim
that an older head's SHIP carries across a base merge, not a verdict, and it is never a receipt, at any risk tier.
cmux#27189 landed 2026-10-29 on "Review (Astra; carried): SHIP at 127a023e" while the box review of its pre-merge head
had returned BLOCK; cmux#36322 (2026-11-05) landed on a SHIP at 71d93871 carried across a clean base merge to
8e3e59a4, and the review of 8e3e59a4 itself then came back BLOCK. A base merge can change what a patch does even with
no conflict, so only an independent SHIP naming the exact head counts. next-autoland (cmuxterm-hq#7261) and
land_ready / next_review (leo-workspace#3542) apply the same rule.

Before that, as next-autoland's review_state() judges it, the newest review-like word on any head must not say wait:
a change request, "Review (codex): BLOCK", "Verdict: BLOCK", a bare first line "BLOCK at <sha>", "NOT SHIP" or "Do
not merge", or a comment starting "Hold..." refuses even after a SHIP on the head; a carried SHIP is not a review
there either, so it never overtakes one or counts as a SHIP. When the 30-review or 40-comment window comes back full and reaches
back no further than the SHIP, something newer may be cut off, so that refuses too. Comments starting `<!--`
are tools' marked comments, not reviews. Nothing waives a refusal. A base merge (merge-main.sh, update-branch)
makes a new head, which needs its own receipt.

One GraphQL read. --pr-file reads a recorded response instead (tests). Prints `receipt=<who passed it>`.
Exit 0: receipt; 1: refused (the reason on stderr); 3: GitHub rate-limited the read.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Callable

TRUSTED = {"OWNER", "MEMBER", "COLLABORATOR"}
# authorAssociation is not who can write: teamleaderleo, an admin of manaflow-ai/cmux-infra, reads CONTRIBUTOR there, so
# the gate dropped his "Review (subagent, correctness first): SHIP at <head>" on cmux-infra#8716 (2026-12-15) and
# judged the PR by a trusted FIX on an older head: "no SHIP review receipt ... can merge while the newest review says
# wait". A User whose association is not TRUSTED counts when the repo's collaborator permission says they can write; an
# outside contributor reads read or none there and still never counts.
WRITERS = frozenset({"admin", "maintain", "write"})
LOGIN = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})")
# Permission reads per gate run: one per User outside TRUSTED who posted in the windows.
WRITER_LOOKUPS = 10
# "Review (subagent, correctness first): SHIP", "Self-review", ... One stricter than next-autoland: a first line
# "Verdict: BLOCK" counts too (autoland reads only lines that say "review"; review of cmux#23067).
REVIEW_LINE = re.compile(r"review|\bverdict\b", re.I)
HOLD_LINE = re.compile(r"^\W*hold(?:ing)?\b", re.I)  # "**Holding this PR. ...**"
# Only these exact first-line forms release a prior human hold. A retained automatic receipt on a line that starts
# with Hold remains a hold, rather than being mistaken for an automatic SHIP.
_LIFT = (r"(?:(?:is|was|has been)\s+(?:lifted|released|removed|cleared|withdrawn|over)|lifted|released|removed|"
         r"cleared|withdrawn)")
_LANDING = (r"(?:reviewed and\s+)?(?:landing|merging)(?:\s+now)?(?:\s+under the normal path)?"
            r"(?:\s*\(SHIP at [0-9a-f]{7,40}(?:,\s*compile \d+)?\))?")
HOLD_LIFTED = re.compile(
    r"^\W*hold\s+(?:"
    + _LIFT + r"[*_`]*\s*[.!]?"
    + r"|(?:" + _LIFT + r"|had no (?:stated )?reason)[*_`]*\s*[.!;,\u2014]\s*" + _LANDING + r"\s*[.!]?"
    + r")[*_`]*\s*$", re.I)


def hold_lifted(first: str) -> bool:
    """Whether a Hold first line explicitly releases a prior hold."""
    return bool(HOLD_LIFTED.match(first.strip()))


# A first line that is only a wait verdict, with or without a sha: "BLOCK at <sha>", "**BLOCK at <sha>**", "NOT SHIP",
# "Do not merge". It names no review, so REVIEW_LINE misses it; it still says wait (re-review of cmux#23067).
WAIT_LINE = re.compile(r"^\W*(?:BLOCK|NOT SHIP|HOLD|DO NOT MERGE)\b", re.I)
# The read's windows, next-autoland's: the newest 30 reviews and 40 comments.
REVIEWS_WINDOW, COMMENTS_WINDOW = 30, 40
# A review-like comment counts only with an explicit verdict in a label near its top (next_autoland.py).
LABELLED = r"(?:\breview[^:\n]{0,160}|\bverdict\W{0,4}):\W{0,8}"
SHIPS = re.compile(LABELLED + r"(?:ship|approved?|lgtm|merge|nothing blocking|no (?:defects|findings|blocking issues))\b",
                   re.I)
WAIT = re.compile(LABELLED + r"(?:block(?:ed|ing|s)?|fix|not ship|hold|changes needed)\b|still owed|do not merge|"
                  r"don't merge", re.I)
MARKER = re.compile(r"<!-- autoreview verdict=(SHIP|BLOCK) sha=([0-9a-f]{40}) -->")
# next-review receipts carry the time their automatic review began. This identifies those receipts without treating
# an ordinary human SHIP that happens to mention next-review as automatic.
AUTO_SINCE = re.compile(r"<!-- next-review since=(\S+) run=([0-9a-f]+) -->")
SHA_TOKEN = re.compile(r"\b[0-9a-f]{7,40}\b")
RECEIPT = re.compile(r"^\W*(?:independent\s+)?review\s*\(([^)\n]*)\)\s*:\W*(ship|block|fix|not ship|hold)(?![\w-])", re.I)
# A carried receipt: a lane's claim that an older head's SHIP carries to a new head, not a review (cmux#27189). It is
# written "Review (<reviewer>; carried): SHIP at <head>" (skills/cmux-review/SKILL.md): the word in the reviewer label.
# "carried from" or "carried over" anywhere on the first line is a carry claim too. Any other "carries" in the verdict's
# own text is not: cmux#27632's "Review (independent review subagent): SHIP at feae7301... the warning carries the
# whole finding" was read as carried and refused (2026-10-29). cmuxterm-hq next_autoland.CARRIED has the same rule (#5214).
CARRIED = re.compile(r"^\W*(?:independent\s+)?review\s*\([^)\n]*\bcarr(?:y|ies|ied|ying)\b[^)\n]*\)\s*:"
                     r"|\bcarried\s+(?:from|over)\b", re.I)
QUERY = ("query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){"
         "headRefOid labels(first:100){nodes{name}} "
         f"reviews(last:{REVIEWS_WINDOW})"
         "{nodes{state submittedAt body authorAssociation author{__typename login} commit{oid}}} "
         f"comments(last:{COMMENTS_WINDOW})"
         "{nodes{createdAt body authorAssociation author{__typename login}}}}}}")

Runner = Callable[[list[str]], tuple[int, str, str]]


class Refused(Exception):
    pass


class RateLimited(Refused):
    pass


def _load_rate_limit():
    spec = importlib.util.spec_from_file_location("_review_receipt_rate_limit", Path(__file__).with_name("gh_rate_limit.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Where router-review's own receipt readers keep their trust module (app_writer.py), which the gate imports rather
# than copies, so the two cannot drift: trusts_bots_in(repo) names the repos whose every receipt reader is the
# operator's, and is_trusted_bot(author) the App bots that post receipts there. cmux-infra pins that shape
# (tools/test_app_writer_gate_contract.py).
#
# The path is pinned in code, never read from the environment, and the module loads only when it passes
# _trust_problem: it resolves inside TRUST_ROOT; it, everything it can import beside it (_beside) and every directory
# from it up to TRUST_HOME are owned by this user (or root) and writable by no one else; and its two functions have the shape
# the gate calls. Anything else, or no module: people only (cmux#82100 review F1: the gate used to run app_writer.py
# from $CMUX_REVIEW_TRUST_DIR or the home directory with exec_module, so whoever could set that variable or write that
# directory could make it trust a bot).
TRUST_HOME = Path.home()
TRUST_ROOT = TRUST_HOME / ".local/share/ws-sync"
TRUST_MODULE = TRUST_ROOT / "deploy/tools/app_writer.py"
# Repos whose gate reads people only, whatever the module says: this gate's own repo (app_writer.trusts_bots_in names
# manaflow-ai/cmux as people-only too; a module that says otherwise is refused, not believed).
PEOPLE_ONLY = frozenset({"manaflow-ai/cmux"})
# The gate's calls: each function's first parameter by name; any further parameter must have a default.
TRUST_CONTRACT = {"trusts_bots_in": "repo", "is_trusted_bot": "author"}
_TRUST_MODULES: dict[str, tuple[object, str]] = {}


def _write_problem(path: Path) -> str:
    """Why someone other than this user could change PATH (its owner, or a group or other write bit), or ""."""
    import os  # noqa: PLC0415

    info = path.lstat()
    if info.st_uid not in (os.getuid(), 0):
        return f"{path} is owned by uid {info.st_uid}, not this user"
    if info.st_mode & 0o022:
        return f"{path} is writable by others (mode {info.st_mode & 0o777:o})"
    return ""


def _beside(real: Path) -> list[Path]:
    """What the module at REAL can import from its own directory: every .py, .pyc and .so beside it, every directory
    beside it, and everything importable inside each of those directories (cmux#82127 review F1)."""
    found = []
    for path in sorted(real.parent.iterdir()):
        if path == real:
            continue
        if path.is_dir() and not path.is_symlink():
            found.append(path)
            # Every directory: a regular package, __pycache__, or a namespace package (no __init__.py; #82188 F1).
            found += sorted(p for p in path.rglob("*") if p.is_dir() or p.is_symlink()
                            or p.suffix in (".py", ".pyc", ".so"))
        elif path.suffix in (".py", ".pyc", ".so") or path.is_symlink():
            found.append(path)
    return found


def _stdlib_path() -> list[str]:
    """sys.path's standard-library entries only: no current directory, no PYTHONPATH, no site-packages."""
    import sysconfig  # noqa: PLC0415

    roots = {Path(sysconfig.get_paths()[key]).resolve() for key in ("stdlib", "platstdlib")}
    kept = []
    for entry in sys.path:
        if not entry:
            continue
        path = Path(entry).resolve()
        if "site-packages" in path.parts or "dist-packages" in path.parts:
            continue
        if any(path == root or path.is_relative_to(root) for root in roots) or (
                path.suffix == ".zip" and path.parent.is_relative_to(Path(sys.base_prefix).resolve())):
            kept.append(entry)
    return kept


def _trust_problem(module_path: Path) -> tuple[str, Path | None]:
    """(why the module at MODULE_PATH must not load, or "", its resolved path)."""
    try:
        real = module_path.resolve(strict=True)
    except (OSError, RuntimeError):
        return f"no trust module at {module_path}", None
    root, home = TRUST_ROOT.resolve(), TRUST_HOME.resolve()
    if not real.is_relative_to(root) or not root.is_relative_to(home):
        return f"{module_path} resolves to {real}, outside {root}", real
    if not real.is_file():
        return f"{real} is not a file", real
    try:
        chain = [real, *[p for p in real.parents if p.is_relative_to(home)]]
        for path in chain + _beside(real):
            if why := _write_problem(path):
                return why, real
    except OSError as error:
        return f"cannot check {real}: {error}", real
    return "", real


def _contract_problem(module) -> str:
    """Why MODULE's two functions are not the shape the gate calls, or ""."""
    import inspect  # noqa: PLC0415

    for name, first in TRUST_CONTRACT.items():
        function = getattr(module, name, None)
        if not callable(function):
            return f"no {name}()"
        try:
            params = list(inspect.signature(function).parameters.values())
        except (TypeError, ValueError):
            return f"{name}() has no readable signature"
        if not params or params[0].name != first or params[0].kind not in (
                params[0].POSITIONAL_ONLY, params[0].POSITIONAL_OR_KEYWORD):
            return f"{name}() does not take {first} first"
        if any(p.default is p.empty and p.kind not in (p.VAR_POSITIONAL, p.VAR_KEYWORD) for p in params[1:]):
            return f"{name}() needs more than {first}"
    for repo in PEOPLE_ONLY:
        if module.trusts_bots_in(repo) is not False:
            return f"trusts_bots_in({repo!r}) is not False: {repo} is people-only"
    if module.is_trusted_bot({"__typename": "User", "login": "someone"}) is not False:
        return "is_trusted_bot() of a person is not False"
    return ""


def _trust_module():
    """The verified trust module (TRUST_MODULE, _trust_problem and _contract_problem), or None: a gate that cannot read
    the bot rule, or reads one it cannot verify, trusts people only. Says on stderr, once, which module it loaded."""
    key = str(TRUST_MODULE)
    if key not in _TRUST_MODULES:
        module, note = None, ""
        why, real = _trust_problem(TRUST_MODULE)
        if not why:
            try:
                import hashlib  # noqa: PLC0415

                import types  # noqa: PLC0415

                # One read: the bytes hashed are the bytes run (cmux#82127 review F2). Its imports resolve only from
                # its own checked directory and the standard library, never PYTHONPATH, the current directory or
                # site-packages (review F1); sys.path is put back after.
                data = real.read_bytes()
                digest = hashlib.sha256(data).hexdigest()[:12]
                code = compile(data, str(real), "exec", dont_inherit=True)
                module = types.ModuleType("_review_receipt_trust")
                module.__file__ = str(real)
                # While it runs: no bytecode written beside it, and it is in sys.modules as an import would put it
                # (#82188 F2); both put back after.
                saved, saved_bytecode = list(sys.path), sys.dont_write_bytecode
                sys.path[:] = [str(real.parent), *_stdlib_path()]
                sys.dont_write_bytecode = True
                sys.modules[module.__name__] = module
                try:
                    exec(code, module.__dict__)  # noqa: S102  the verified module, from the bytes just hashed
                finally:
                    sys.path[:] = saved
                    sys.dont_write_bytecode = saved_bytecode
                    sys.modules.pop(module.__name__, None)
                why = _contract_problem(module)
                note = f"bot trust: loaded {real} sha256={digest}"
            except Exception as error:  # noqa: BLE001  an unloadable module means no bot trust, never a crash or a pass
                why = f"{real} failed to load: {type(error).__name__}: {error}"
        if why:
            module, note = None, f"bot trust: none, people only ({why})"
        print(note, file=sys.stderr)
        _TRUST_MODULES[key] = (module, note)
    return _TRUST_MODULES[key][0]


def _receipt_bot(author, repo: str | None) -> bool:
    """Whether AUTHOR is a bot (__typename Bot) the trust module counts as a member's post in REPO: the rule
    router-review's receipt readers apply (their review_receipt.trusted). Never without a repo, never in PEOPLE_ONLY,
    and only on answers that are exactly True."""
    if not repo or repo.lower() in PEOPLE_ONLY or (author or {}).get("__typename") != "Bot":
        return False
    module = _trust_module()
    if module is None:
        return False
    try:
        return module.trusts_bots_in(repo) is True and module.is_trusted_bot(author) is True
    except Exception:  # noqa: BLE001
        return False


def trusted(item: dict, repo: str | None = None, writers=()) -> bool:
    """A member's post (a User with OWNER, MEMBER or COLLABORATOR association, or one of WRITERS: a User the repo's
    permission read says can write, see writers()), or a trusted bot's in REPO (_receipt_bot). Every check after this
    one is the same for both."""
    author = (item or {}).get("author") or {}
    return bool(item) and ((author.get("__typename") == "User"
                            and (item.get("authorAssociation") in TRUSTED or author.get("login") in writers))
                           or _receipt_bot(item.get("author"), repo))


def writers(pr: dict, repo: str, run: Runner) -> list[str]:
    """The Users outside TRUSTED who posted in the read and whose permission on REPO is in WRITERS (cmux-infra#8716).
    A read that fails or says read/none leaves them out, as before."""
    logins = sorted({login for key in ("reviews", "comments") for item in (pr.get(key) or {}).get("nodes") or []
                     if item and (item.get("author") or {}).get("__typename") == "User"
                     and item.get("authorAssociation") not in TRUSTED
                     and LOGIN.fullmatch(login := (item.get("author") or {}).get("login") or "")})
    found = []
    for login in logins[:WRITER_LOOKUPS]:
        status, out, _ = run(["api", f"repos/{repo}/collaborators/{login}/permission", "--jq", ".permission"])
        if status == 0 and out.strip() in WRITERS:
            found.append(login)
    return found


def review_verdict(body: str) -> str | None:
    """"reviewed", "blocked", or None for a comment with no verdict near its top."""
    marker = MARKER.search(body)
    if marker:
        return "reviewed" if marker.group(1) == "SHIP" else "blocked"
    top = body[:600]
    if WAIT.search(top):
        return "blocked"
    return "reviewed" if SHIPS.search(top) else None


def carried(first: str) -> bool:
    """The first line is a carried SHIP receipt: a lane's claim, not a review (CARRIED)."""
    line = RECEIPT.match(first)
    return bool(line and line.group(2).lower() == "ship" and CARRIED.search(first))


def review_state(pr: dict) -> tuple[str, str]:
    """(state, detail) from the newest review-like word by someone with write access, on any head: "reviewed",
    "blocked" (changes requested, a BLOCK verdict, a review still owed), "held" (a comment starting "Hold..."),
    or "none". A port of next_autoland.py's review_state(), with REVIEW_LINE also matching "Verdict:". A carried
    SHIP is not a review, so it never overtakes a hold or a BLOCK here."""
    # Keep the source body with each entry so an automatic next-review SHIP can be removed when an explicit human
    # hold is the latest non-automatic decision. The body is not part of the returned detail.
    found = []
    for item in (pr.get("reviews") or {}).get("nodes") or []:
        if not trusted(item, pr.get("repo"), pr.get("writers") or ()):
            continue
        login = item["author"].get("login")
        body, at = item.get("body") or "", item.get("submittedAt") or ""
        first = next((line for line in body.splitlines() if line.strip()), "")
        if item.get("state") == "APPROVED":
            found.append((at, "reviewed", f"approved by {login}", body, False))
        elif item.get("state") == "CHANGES_REQUESTED":
            found.append((at, "blocked", f"changes requested by {login}", body, False))
        elif carried(first):
            continue
        elif WAIT_LINE.search(first):
            found.append((at, "blocked", first.strip()[:80], body, False))
        elif REVIEW_LINE.search(first) and review_verdict(body):
            found.append((at, review_verdict(body), first.strip()[:80], body, False))
    for item in (pr.get("comments") or {}).get("nodes") or []:
        if not trusted(item, pr.get("repo"), pr.get("writers") or ()):
            continue
        body = (item.get("body") or "").strip()
        first = next((line for line in body.splitlines() if line.strip()), "")
        if body.startswith("<!--") or carried(first):
            continue  # a tool's marked comment (base-red-watch, previews) or a carried SHIP, not a person's review
        if HOLD_LINE.search(first):
            if not hold_lifted(first):
                found.append((item.get("createdAt") or "", "held", first.strip()[:80], body, True))
            continue
        if WAIT_LINE.search(first):
            found.append((item.get("createdAt") or "", "blocked", first.strip()[:80], body, True))
        elif REVIEW_LINE.search(first) and review_verdict(body):
            found.append((item.get("createdAt") or "", review_verdict(body), first.strip()[:80], body, True))

    # next-review's automatic receipt is intentionally a review for a normal PR, but it must not clear an explicit
    # human hold. A retained automatic marker on a first-line Hold is excluded here and remains an active hold.
    auto_candidates = [
        ((item.get("createdAt") or ""), body) for item in (pr.get("comments") or {}).get("nodes") or []
        if trusted(item, pr.get("repo"), pr.get("writers") or ())
        and AUTO_SINCE.search(body := (item.get("body") or "").strip())
        and not HOLD_LINE.search(next((line for line in body.splitlines() if line.strip()), ""))
        and review_verdict(body) == "reviewed"
    ]
    # The API has no authored-by-tool bit. For identical automatic-looking comments, retain only the earliest as the
    # automatic receipt; a later human comment quoting that receipt is a distinct decision and remains authoritative.
    automatic = {(min((at for at, candidate in auto_candidates if candidate == body), default=""), body)
                 for _, body in auto_candidates}
    # Only comments can be automatic receipts; a human review may quote the same body and must retain its own
    # decision and provenance.
    decisions = [entry for entry in found if not (entry[4] and (entry[0], entry[3]) in automatic)]
    if decisions:
        held_at, state, _, _, _ = max(decisions, key=lambda f: f[0])
        lifted = any(
            trusted(item, pr.get("repo"), pr.get("writers") or ())
            and (item.get("createdAt") or "") > held_at
            and hold_lifted(next((line for line in (item.get("body") or "").splitlines() if line.strip()), ""))
            for item in (pr.get("comments") or {}).get("nodes") or []
        )
        if state == "held" and not lifted:
            found = decisions
        elif state == "held":
            # The explicit lift clears the active hold entry before the prior receipt is reconsidered. A later Hold
            # would be the newest non-automatic decision and would make `lifted` false, so filtering all held entries
            # here cannot clear a newly placed hold.
            found = [entry for entry in found if entry[1] != "held"]
    if not found:
        return "none", ""
    _, state, detail, _, _ = max(found, key=lambda f: f[0])
    return state, detail


def names_head(line: str, head: str, full: bool = True) -> bool:
    """The line names the head near its top: by its full 40-character sha, or by a 7-40 character prefix when not
    full (a wait verdict)."""
    return any(token == head if full else head.startswith(token) for token in SHA_TOKEN.findall(line[:600].lower()))


def head_verdicts(pr: dict, head: str | None) -> list[tuple[str, str, str]]:
    """(at, "ship", "block" or "carried", detail) for every trusted verdict that names the head (None: every verdict,
    whatever head it names or none). A SHIP receipt line that says it carries (CARRIED) is "carried"."""
    found = []

    def body_verdict(item: dict, at: str, login: str) -> None:
        body = (item.get("body") or "").strip()
        marker = MARKER.search(body)
        if marker:  # the marker decides its comment, wherever it sits
            if head is None or marker.group(2) == head:
                found.append((at, "ship" if marker.group(1) == "SHIP" else "block", f"autoreview {marker.group(1)} by {login}"))
            return
        first = next((line for line in body.splitlines() if line.strip()), "")
        line = RECEIPT.match(first)
        if line and "self" not in line.group(1).lower() and (
                head is None or names_head(first, head, full=line.group(2).lower() == "ship")):
            kind = "block" if line.group(2).lower() != "ship" else "carried" if CARRIED.search(first) else "ship"
            found.append((at, kind, f"{login}: {first.strip()[:60]}"))

    for item in (pr.get("reviews") or {}).get("nodes") or []:
        if not trusted(item, pr.get("repo"), pr.get("writers") or ()):
            continue
        at, login = item.get("submittedAt") or "", item["author"].get("login") or ""
        if (head is None or ((item.get("commit") or {}).get("oid") or "") == head) \
                and item.get("state") in ("APPROVED", "CHANGES_REQUESTED"):
            found.append((at, "ship" if item["state"] == "APPROVED" else "block", f"{item['state'].lower()} by {login}"))
        body_verdict(item, at, login)
    for item in (pr.get("comments") or {}).get("nodes") or []:
        if trusted(item, pr.get("repo"), pr.get("writers") or ()):
            body_verdict(item, item.get("createdAt") or "", item["author"].get("login") or "")
    return found


def newest_independent(pr: dict) -> tuple[str, str, str] | None:
    """The newest independent verdict on the pull request, on any head (head_verdicts, carried receipts left out)."""
    found = [f for f in head_verdicts(pr, None) if f[1] != "carried"]
    return max(found, key=lambda f: f[0]) if found else None


def ship_receipt(pr: dict, head: str) -> tuple[str, str] | None:
    """(since, who) for the head's SHIP, else None. The newest independent verdict naming the exact head must be a
    SHIP that no independent BLOCK on any head is newer than. A carried SHIP is never a receipt (cmux#36322). `since`
    is when that SHIP was given, so window_cut_off checks nothing newer than it was cut off."""
    own = [f for f in head_verdicts(pr, head) if f[1] != "carried"]
    if not own:
        return None
    at, kind, detail = max(own, key=lambda f: f[0])
    blocks = [f for f in head_verdicts(pr, None) if f[1] == "block"]
    if kind != "ship" or any(block[0] > at for block in blocks):
        return None
    return at, detail


def receipt(pr: dict, head: str) -> str:
    """Who passed the head, or "" (ship_receipt)."""
    found = ship_receipt(pr, head)
    return found[1] if found else ""


def window_cut_off(pr: dict, since: str | None) -> str:
    """The list ("reviews" or "comments") that came back full and reaches back no further than `since`, so items
    newer than `since` may have been cut off from it; "" when both lists reach past it. With None, any full
    window is ambiguous."""
    for key, cap, stamp in (("reviews", REVIEWS_WINDOW, "submittedAt"), ("comments", COMMENTS_WINDOW, "createdAt")):
        nodes = [node for node in (pr.get(key) or {}).get("nodes") or [] if node]
        # A pending review has no timestamp; it says nothing about how far back the window reaches.
        stamps = [node[stamp] for node in nodes if node.get(stamp)]
        if len(nodes) >= cap and (since is None or min(stamps, default=since) >= since):
            return key
    return ""


def decide(pr: dict, head: str) -> tuple[str, str]:
    """(who passed the head, "") or ("", why it may not merge), in next-autoland's order."""
    state, detail = review_state(pr)
    if state in ("blocked", "held"):
        return "", f"no SHIP review receipt on {head} can merge while the newest review says wait: {detail}"
    found = ship_receipt(pr, head)
    if not found:
        latest = newest_independent(pr)
        newer = (f"; the newest independent verdict is a BLOCK ({latest[2]}), so no older SHIP stands"
                 if latest and latest[1] == "block" else "")
        carry = ("; a carried SHIP is not a review of this head, so it never counts"
                 if any(f[1] == "carried" for f in head_verdicts(pr, head)) else "")
        return "", f"no SHIP review receipt on {head}{newer}{carry}"
    cut = window_cut_off(pr, found[0])
    if cut:
        size = REVIEWS_WINDOW if cut == "reviews" else COMMENTS_WINDOW
        return "", (f"no SHIP review receipt on {head} can be confirmed: {cut} window full (the newest {size} reach "
                    "back only to the SHIP), so the gate can't confirm nothing newer says wait; post the receipt again")
    return found[1], ""


def _gh(args: list[str]) -> tuple[int, str, str]:
    try:
        out = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return 1, "", "reading the reviews took over 60s"
    return out.returncode, out.stdout, out.stderr


def read_pr(repo: str, number: str, run: Runner = _gh) -> dict:
    owner, _, name = repo.partition("/")
    status, out, err = run(["api", "graphql", "-f", f"query={QUERY}", "-f", f"owner={owner}", "-f", f"name={name}",
                            "-F", f"number={number}"])
    if status != 0:
        if _load_rate_limit().is_rate_limited(err):
            raise RateLimited(f"GitHub rate-limited the review read ({err.strip()[:200]})")
        raise Refused(f"cannot read the reviews of #{number} ({err.strip()[:200]})")
    return unwrap(json.loads(out))


def unwrap(payload: dict) -> dict:
    if payload.get("errors"):
        raise Refused(f"the review read returned errors: {json.dumps(payload['errors'])[:200]}")
    if "data" in payload:
        payload = ((payload.get("data") or {}).get("repository") or {}).get("pullRequest") or {}
    if not payload:
        raise Refused("the review read returned no pull request")
    return payload


# A review gates a merge only by saying wait. Leo, 2026-12-13: "stop ... needing reviews", "you can just click
# the ... merge button". A pull request GitHub had CLEAN was refused "cannot read the reviews of #N (reading the reviews took over 60s)"; "--override
# cannot waive the review receipt". Exit NO_RECEIPT (4) is a head with no SHIP receipt or reviews that could not be
# read: gh-merge-green notes it and merges on GitHub's own gate (branch protection, required checks). A review that
# says wait on this head (BLOCK, FIX, HOLD, a change request, newer than any SHIP) and a moved head still exit 1.
NO_RECEIPT = 4


class NoReceipt(Exception):
    """No SHIP receipt on the head, or the reviews could not be read: noted, never a refusal."""


def main(argv: list[str] | None = None, run: Runner = _gh) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("repo")
    parser.add_argument("number")
    parser.add_argument("sha")
    parser.add_argument("--pr-file", help="a recorded GraphQL response for the pull request (tests)")
    args = parser.parse_args(argv)
    try:
        if args.pr_file:
            pr = unwrap(json.loads(Path(args.pr_file).read_text()))
        else:
            try:
                pr = read_pr(args.repo, args.number, run)
            except (Refused, ValueError, OSError) as error:
                raise NoReceipt(f"{error}; GitHub's branch protection is the gate") from None
        pr = {**pr, "repo": args.repo}  # trusted() reads a bot's verdict by the repo (_receipt_bot)
        if not args.pr_file:  # a recorded response is judged as recorded: no live permission read
            pr["writers"] = writers(pr, args.repo, run)
        head = pr.get("headRefOid") or ""
        if head != args.sha:
            raise Refused(f"the head is {head or 'unknown'}, not {args.sha}; review and merge the current head")
        who, why = decide(pr, args.sha)
        if not who and review_state(pr)[0] not in ("blocked", "held") and not (
                (newest := newest_independent(pr)) and newest[1] == "block"):
            raise NoReceipt(f"{why}; no review says wait, so GitHub's branch protection is the gate")
        if not who:
            raise Refused(f"{why}: after an independent review of this head, comment "
                          f"'Review (subagent, correctness first): SHIP at {args.sha}'. A newer BLOCK, FIX, hold "
                          "or change request on any head wins over an older SHIP, and a base merge (merge-main.sh or "
                          "update-branch) makes a new head that needs its own receipt; a carried SHIP never counts")
    except RateLimited as error:
        print(f"no review receipt read (rate-limited: {error}); GitHub's branch protection is the gate", file=sys.stderr)
        return NO_RECEIPT
    except NoReceipt as error:
        print(error, file=sys.stderr)
        return NO_RECEIPT
    except (Refused, ValueError, OSError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f"receipt={who}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
