#!/usr/bin/env python3
"""Reject attachment cap names and literal size or count ceilings in upload code.

This is a source guard, not data-flow analysis. Named protocol/chunk boundaries remain
valid; inline numeric ceilings on file/batch sizes must not hide admission limits,
and neither may a ceiling on how many files a send or batch takes.
"""

from __future__ import annotations

import argparse
import ast
import bisect
import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

# Protocol frames/ranges, filename validation and terminal ACK buffers do not reject an
# original: transfer loops split files at these boundaries. Never exempt a file/total cap.
TRANSPORT_BOUNDS = {"MAX_CHUNK_BYTES", "MAX_RANGE_BYTES", "MAX_FRAME_BYTES", "MAX_MESSAGE_BYTES", "MAX_NAME_BYTES", "MAX_PENDING_INPUT_ACK_BYTES", "maximumUploadStageChunk", "maximumChunkBytes", "maximumFrameBytes", "maximumRangeBytes"}
# Scope exceptions name an exact path AND symbol, never a directory or a wildcard.
# Derived/protocol budgets stay. Legacy original-file limits are explicitly deferred
# to the streaming follow-up split from #26409; they are not permission for new caps.
# An exemption names only a cap its file still declares (tests/test_attachment_caps_guard.py),
# so a removed cap cannot come back unreviewed.
RETAINED_BOUNDS = {
    "Packages/macOS/CmuxNext/Sources/CmuxNextFloating/Avatars/AvatarUploads.swift": {
        "maximumBytes": "Custom avatar image format budget; not a chat attachment.",
        "maximumGIFBytes": "Custom avatar GIF budget; not a chat attachment.",
    },
    "cmux-tui/crates/cmux-usage-share/src/upload.rs": {
        "MAX_BODY_BYTES": "Body bound of one usage-record batch posted to cmux-platform (mirrors its USAGE_MAX_BODY_BYTES; added by #50339); not an attachment.",
    },
    "cmux-tui/crates/cmux-browser-import/src/upload.rs": {
        "MAX_UPLOAD_BYTES": "Daemon memory bound for one browser-import read of a protected folder; not an attachment.",
        "MAX_TOTAL_BYTES": "Daemon memory bound for every browser-import upload held at once; not an attachment.",
    },
    "cmux-tui/crates/cmux-usage-share/src/upload.rs": {
        "MAX_BODY_BYTES": "Usage-record batch split (cmux-platform's USAGE_MAX_BODY_BYTES); the uploader sends more batches, not an attachment.",
    },
    "cmux-tui/crates/cmux-conversation/src/attachments.rs": {
        "MAX_POSTER_BYTES": "Derived video-poster representation budget, not original admission.",
        "MAX_PREVIEW_IMAGE_BYTES": "Derived image-preview representation budget, not original admission.",
        "max_bytes": "DerivedVariant representation budget only; original upload is uncapped.",
    },
    "webviews/src/agent-session/acpmux/attachments.ts": {
        "MAX_IMAGE_BYTES": "Model image representation budget; larger previews are downsampled.",
        "MAX_DOCUMENT_BYTES": "Inline protocol-frame budget; larger originals use file links.",
        "MAX_TEXT_BYTES": "Inline prompt-text budget; larger originals use file links.",
        "MAX_AUDIO_BYTES": "Inline audio protocol-frame budget; not staged file admission.",
    },
    "webviews/src/pages/home-channels/attachmentService.ts": {
        "maxBytes": "Preview encoding budget; original upload is uncapped.",
        "MAX_UNSIZED_DECODE_BYTES": "Shared optional image-preview decode budget; original upload is uncapped.",
    },
    "Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/Attachments/AttachmentPolicy.swift": {
        "streamMaxBytes": "Worker transport threshold; larger originals use presigned upload.",
        "posterMaxBytes": "Derived video-poster representation budget.",
        "previewMaxBytes": "Derived image-preview representation budget.",
    },
    "Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/Attachments/AttachmentMedia.swift": {
        "previewMaxBytes": "Derived image-preview representation budget.",
        "maximumSize": "Derived video-poster pixel dimensions, not original bytes.",
    },
    "backend/packages/home-core/src/conversation/attachments.ts": {
        "maxBytes": "Derived image representation budget; original upload is uncapped.",
    },
    "cmux-tui/crates/cmux-tui/src/link/access_cli/uploads.rs": {
        "MAX_FILES": "Open: the Cloud upload CLI takes 64 files a call; removed with its size cap (#27016).",
    },
    "cmux-tui/crates/cmux-tui-core/src/conversation_attachments.rs": {
        "MAX_UPLOADS": "Uploads open at once (concurrency); more wait their turn, none is refused for count.",
    },
    "cmux-tui/crates/cmux-tui-core/src/conversation_attachment_cloud.rs": {
        "MAX_UPLOADS": "The same concurrency bound, imported.",
    },
    "cmux-tui/crates/cmux-tui-core/src/state/workspace_checklist_store.rs": {
        "MAX_ITEM_ATTACHMENTS": "A workspace checklist item's links, not chat or Home attachments.",
    },
}
FORBIDDEN = re.compile(r"\b(?:MAX_[A-Z0-9_]*(?:BYTES|SIZE)|maximum\w*(?:File|Bytes|Stage)\w*)\b")
HOME_FORBIDDEN = re.compile(r"\b(?:MAX_[A-Z0-9_]*(?:BYTES|SIZE)|maximum\w*(?:File|Bytes|Stage)\w*|max\w*(?:File|Bytes|Size))\b")
FORBIDDEN_COUNT = re.compile(r"\b(?:MAX_[A-Z0-9_]*(?:ATTACHMENTS?|FILES|UPLOADS)|max(?:imum)?(?:[A-Z]\w*)?(?:Attachments?|Files|Uploads)(?:Count)?)\b")
FORBIDDEN_COUNT_ANYWHERE = re.compile(r"\b(?:MAX_[A-Z0-9_]*(?:ATTACHMENTS|UPLOADS)|max(?:imum)?(?:[A-Z]\w*)?(?:Attachments|Uploads)(?:Count)?)\b")
COUNTED = {"files", "attachments", "attachment", "uploads", "upload", "batch", "manifest", "list", "items", "entries"}
ROUTE_MARK = "cap-allow: route"
EXCLUDED = {".git", ".build", "node_modules", "dist", "fixtures", "generated", "tests", "test", "__tests__", "vendor", "target", "build", "third_party"}
SOURCE_SUFFIXES = {".swift", ".rs", ".ts", ".tsx", ".js", ".mjs"}
# chat.upload is decoded here despite the filename lacking upload/attachment.
EXTRA_SOURCES = {"AgentPaneRequest+Decoding.swift"}
# Original-file admission also lives in files without attachment/upload in their names.
ADMISSION_PATHS = {
    "cmux-tui/crates/cmux-tui/src/cli/chief/backend.rs",
    "Native/OptChat/optchat-chief/src/brain/media.rs",
    "Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/Attachments/AttachmentMedia.swift",
    "Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/Attachments/AttachmentPolicy.swift",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneRequest+Decoding.swift",
    "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AgentChatUploads.swift",
    "Packages/macOS/CmuxNext/Sources/CmuxNextHome/NativeTranscript/HomeComposerCheck.swift",
    "backend/apps/api/src/home-attachment-gc.ts",
    "backend/apps/api/src/home-attachment-quota.ts",
    "backend/apps/api/src/home-attachments.ts",
    "backend/packages/home-core/src/conversation/attachments.ts",
    "cmux-tui/crates/cmux-conversation/src/attachments.rs",
    "webviews/src/agent-session/acpmux/attachments.ts",
    "webviews/src/pages/home-channels/attachmentService.ts",
}
TOKEN = re.compile(r"//[^\n]*|/\*[\s\S]*?\*/|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|[\w$]+|<=|>=|==|!=|=>|<<|>>|&&|\|\||[^\s]")
COMPARISONS = {"<", "<=", ">", ">="}
STOPS = COMPARISONS | {"==", "!=", "&&", "||", "=", ";", ",", ":", "?", "if", "guard", "else", "return", "let", "const", "var"}


def code_tokens(source: str) -> list[re.Match[str]]:
    # Keep positions for diagnostics while ignoring comments and strings.
    return [m for m in TOKEN.finditer(source) if not m[0].startswith(('//', '/*', '"', "'", '`'))]


def operand(tokens: list[re.Match[str]], index: int, direction: int) -> list[str]:
    """Read one operand, retaining balanced calls and Swift reduce closures."""
    pairs = {"(": ")", "[": "]", "{": "}"}
    if direction < 0:
        pairs = {closing: opening for opening, closing in pairs.items()}
    stack: list[str] = []
    result: list[str] = []
    while 0 <= index < len(tokens):
        token = tokens[index][0]
        if not stack and (token in STOPS or token in pairs.values()):
            break
        # A forward brace begins the conditional body, not a numeric operand.
        if not stack and direction > 0 and token == "{":
            break
        if token in pairs:
            stack.append(pairs[token])
        elif stack and token == stack[-1]:
            stack.pop()
        result.append(token)
        index += direction
    return result if direction > 0 else result[::-1]


def literal_value(tokens: list[str]) -> int | None:
    """Evaluate only bounded integer arithmetic, never source calls or identifiers."""
    expression = " ".join(tokens)
    if not expression or len(expression) > 200 or not re.fullmatch(r"[0-9_\s()+*<>-]+", expression):
        return None

    def value(node: ast.AST) -> int:
        if isinstance(node, ast.Constant) and type(node.value) is int:
            result = node.value
        elif isinstance(node, ast.BinOp):
            left, right = value(node.left), value(node.right)
            if isinstance(node.op, ast.Mult):
                result = left * right
            elif isinstance(node.op, ast.Add):
                result = left + right
            elif isinstance(node.op, ast.Sub):
                result = left - right
            elif isinstance(node.op, ast.LShift) and 0 <= right <= 63:
                result = left << right
            else:
                raise ValueError("unsupported arithmetic")
        else:
            raise ValueError("not an integer expression")
        if abs(result) > 2**64:
            raise ValueError("oversized arithmetic")
        return result

    try:
        return value(ast.parse(expression, mode="eval").body)
    except (SyntaxError, ValueError, RecursionError):
        return None


def file_size(tokens: list[str]) -> bool:
    words = re.sub(r"([a-z])([A-Z])", r"\1 \2", " ".join(tokens)).lower()
    words = set(re.findall(r"[a-z]+", words))
    # These sizes bound one transfer unit, not the original or batch. In particular,
    # a named MAX_CHUNK_BYTES comparison can choose streaming for a large file.
    return bool(words & {"size", "bytes", "count", "length", "len"}) and not words & {"chunk", "chunks", "frame", "range"}


def file_count(tokens: list[str], nouns: set[str]) -> bool:
    words = re.sub(r"([a-z])([A-Z])", r"\1 \2", " ".join(tokens)).lower()
    words = set(re.findall(r"[a-z]+", words))
    return bool(words & {"count", "length", "len"}) and bool(words & nouns) and not words & {"chunk", "chunks", "frame", "range", "text", "name", "bytes", "size", "key", "keys"}


def attachment_path(relative: Path) -> bool:
    return relative.as_posix() in ADMISSION_PATHS or relative.name in EXTRA_SOURCES or any("attachment" in part.lower() or "upload" in part.lower() for part in relative.parts)


_NL_RE = re.compile(r"\n")


def _walk_candidates(root_str: str) -> list[tuple[str, str, bool]]:
    candidates: list[tuple[str, str, bool]] = []
    prefix_len = len(root_str.rstrip(os.sep)) + 1
    sep = os.sep
    excluded = EXCLUDED
    suffixes = SOURCE_SUFFIXES
    admission = ADMISSION_PATHS
    extra = EXTRA_SOURCES
    stack = [root_str]
    while stack:
        folder = stack.pop()
        try:
            with os.scandir(folder) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        try:
                            is_link = entry.is_symlink()
                        except OSError:
                            continue
                        if not is_link and name[0] != "." and not name.endswith("Tests") and name.lower() not in excluded:
                            stack.append(entry.path)
                        continue
                    if os.path.splitext(name)[1] not in suffixes or ".test." in name or ".spec." in name:
                        continue
                    full = entry.path
                    rel_posix = full[prefix_len:] if sep == "/" else full[prefix_len:].replace(sep, "/")
                    low_rel = rel_posix.lower()
                    upload_code = (
                        rel_posix in admission
                        or name in extra
                        or "attachment" in low_rel
                        or "upload" in low_rel
                    )
                    candidates.append((full, rel_posix, upload_code))
        except OSError:
            continue
    return candidates


def files(root: Path, everywhere: bool = False) -> list[Path]:
    found = [
        Path(full)
        for full, _rel, upload_code in _walk_candidates(str(root))
        if everywhere or upload_code
    ]
    return sorted(found)


_COUNT_ANYWHERE_BYTES = (b"ATTACHMENTS", b"UPLOADS", b"Attachments", b"Uploads")
_COUNT_ANYWHERE_BYTES_RE = re.compile(rb"ATTACHMENTS|UPLOADS|Attachments|Uploads")


def _scan_batch(batch: list[tuple[str, str, bool]]) -> list[str]:
    result: list[str] = []
    count_bytes_re = _COUNT_ANYWHERE_BYTES_RE
    for full, rel_posix, upload_code in batch:
        try:
            with open(full, "rb") as handle:
                raw = handle.read()
        except FileNotFoundError:
            # A file the walk listed can go before it is read: the lint tree's other checks run alongside
            # (2026-11-28, cmux#63855: cmux-next-ios/verify/alignment/alignscan.swift raised and failed web lint).
            continue
        if not upload_code and count_bytes_re.search(raw) is None:
            continue
        try:
            source = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if not upload_code and not FORBIDDEN_COUNT_ANYWHERE.search(source):
            continue
        tokens = code_tokens(source)
        forbidden = HOME_FORBIDDEN if rel_posix in ADMISSION_PATHS else FORBIDDEN
        count_names = FORBIDDEN_COUNT if upload_code else FORBIDDEN_COUNT_ANYWHERE
        retained = RETAINED_BOUNDS.get(rel_posix, {})
        lines = source.split("\n")
        starts: list[int] | None = None
        for index, token in enumerate(tokens):
            finding = None
            tok_val = token[0]
            if upload_code and forbidden.fullmatch(tok_val) and tok_val not in TRANSPORT_BOUNDS:
                if tok_val not in retained:
                    finding = tok_val
            elif count_names.fullmatch(tok_val) and tok_val not in retained:
                finding = "count cap: " + tok_val
            elif upload_code and tok_val in COMPARISONS:
                left = operand(tokens, index - 1, -1)
                right = operand(tokens, index + 1, 1)
                for size, limit in ((left, right), (right, left)):
                    numeric = literal_value(limit)
                    if numeric is not None and numeric >= 1024 * 1024 and file_size(size):
                        finding = "literal size cap: " + " ".join(left + [tok_val] + right)
                        break
                    if numeric is not None and numeric >= 2 and file_count(size, COUNTED):
                        finding = "literal count cap: " + " ".join(left + [tok_val] + right)
                        break
            if finding:
                if starts is None:
                    starts = [0] + [m.end() for m in _NL_RE.finditer(source)]
                line_number = bisect.bisect_right(starts, token.start())
                if not any(ROUTE_MARK in lines[at] for at in (line_number - 1, line_number - 2) if 0 <= at < len(lines)):
                    result.append(f"{rel_posix}:{line_number}: {finding}")
    return result


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def violations(root: Path) -> list[str]:
    candidates = _walk_candidates(str(root))
    candidates.sort(key=lambda item: item[1].split("/"))
    workers = min(_usable_cpus(), 8)
    if (
        len(candidates) >= 256
        and workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_batch", None) is _scan_batch
    ):
        try:
            ctx = multiprocessing.get_context("fork")
        except ValueError:
            ctx = None
        if ctx is not None:
            chunk_size = max(64, (len(candidates) + workers * 4 - 1) // (workers * 4))
            chunks = [candidates[i:i + chunk_size] for i in range(0, len(candidates), chunk_size)]
            try:
                pool = ctx.Pool(processes=workers)
            except (OSError, ValueError):
                return _scan_batch(candidates)
            try:
                batches = pool.map(_scan_batch, chunks)
                pool.close()
                pool.join()
            except BaseException:
                pool.terminate()
                pool.join()
                raise
            return [finding for batch in batches for finding in batch]
    return _scan_batch(candidates)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("root", nargs="?", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--warn", action="store_true", help="emit warnings and exit zero")
    args = parser.parse_args()
    found = violations(args.root.resolve())
    if found and args.warn:
        for finding in found:
            path, line, message = finding.split(":", 2)
            print(f"::warning file={path},line={line},title=attachment cap::{message.strip()}")
        print(f"attachment cap guard: {len(found)} warning(s)")
        return 0
    if found:
        print("attachment caps are forbidden in attachment/upload paths:")
        print("\n".join(found))
        return 1
    print("attachment cap guard: clean")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
