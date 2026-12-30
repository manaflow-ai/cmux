#!/usr/bin/env python3
"""Refuse any language-model call in CI/CD.

Lawrence, 2026-12-03: "no LLM ever gets called (including evals etc) in CI/CD
at ALL. for all our repos. do not stop until this is true and PRs are merged
etc, and it stays true in the future".

This check keeps that true. It reads every workflow, every composite action
and every script under scripts/ci and .github/scripts, and fails on anything
that reaches a model:

- an LLM action (claude-code-action, codex-action, ai-inference, Gemini CLI)
- an agent CLI run headless (claude -p, codex exec, gemini -p, cursor-agent,
  opencode run, droid exec, aider --message, amp -x, pi -p)
- a model credential secret (any secrets.NAME whose NAME names Anthropic,
  Claude, OpenAI, Codex auth, Gemini, OpenRouter, xAI, Groq, Mistral,
  DeepSeek, Fireworks, Together, Cohere, Perplexity or Bedrock)
- a model API host or base URL (api.anthropic.com, api.openai.com, Gemini,
  OpenRouter, xAI, GitHub Models, Bedrock runtime, ANTHROPIC_BASE_URL,
  OPENAI_BASE_URL) or our own model routers (the old account gateway :31415, the model pool
  gateway :4016, sr.cmux.com)

A test that needs an agent binary talks to a local fake model server (for
example tests/fixtures/model-stub) and never to a real model. When a line
is a fake-server use that this check cannot tell apart, end the line with
`no-llm-ok: REASON` (the reason says why no real model is reached).

    scripts/ci/check_no_llm_in_ci.py [--root DIR]

Exit 1 lists each offending file, line and rule.
"""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ALLOW_MARKER = "no-llm-ok:"

RULES: list[tuple[str, re.Pattern[str]]] = [
    (
        "LLM GitHub action",
        re.compile(
            r"uses:\s*['\"]?(?:anthropics/|openai/codex-action|actions/ai-inference|"
            r"google-github-actions/run-gemini-cli|github/ai-|coderabbitai/ai-pr-reviewer)",
            re.I,
        ),
    ),
    (
        "headless agent CLI",
        re.compile(
            r"(?:^|[\s;&|(`$\"'])(?:"
            r"claude\s+(?:[^\n|;&]*\s)?(?:-p|--print)\b|"
            r"codex\s+(?:[^\n|;&]*\s)?exec\b|"
            r"gemini\s+(?:[^\n|;&]*\s)?(?:-p|--prompt)\b|"
            r"cursor-agent\b|"
            r"opencode\s+run\b|"
            r"droid\s+exec\b|"
            r"aider\s+(?:[^\n|;&]*\s)?--message\b|"
            r"amp\s+(?:-x|--execute)\b|"
            r"pi\s+(?:-p|--print)\b"
            r")",
        ),
    ),
    (
        "model credential secret",
        re.compile(
            r"secrets\.[A-Z0-9_]*(?:ANTHROPIC|CLAUDE|OPENAI|CODEX_AUTH|GEMINI|GOOGLE_AI|OPENROUTER|"
            r"XAI_API|GROK|GROQ|MISTRAL|DEEPSEEK|FIREWORKS|TOGETHER_API|COHERE|PERPLEXITY|BEDROCK)[A-Z0-9_]*",
            re.I,
        ),
    ),
    (
        "model API host or router",
        re.compile(
            r"api\.anthropic\.com|api\.openai\.com|generativelanguage\.googleapis\.com|"
            r"openrouter\.ai|api\.x\.ai|models\.github\.ai|models\.inference\.ai\.azure\.com|"
            r"bedrock-runtime|\bANTHROPIC_BASE_URL\b|\bOPENAI_BASE_URL\b|"
            r":31415\b|:4016\b|\bsr\.cmux\.com\b",
            re.I,
        ),
    ),
]


_SCRIPT_SUFFIXES = frozenset((".py", ".sh", ".bash", ".ts", ".js", ".mjs", ".cjs", ".yml", ".yaml", ""))
# Lossless literal supersets per rule: each branch of RULES[i] requires at least one substring in its tuple.
_R1_NEEDLES_L = (
    "anthropics/", "openai/codex-action", "actions/ai-inference",
    "google-github-actions/run-gemini-cli", "github/ai-", "coderabbitai/ai-pr-reviewer",
)
_R2_CMD_NEEDLES = ("claude", "codex", "gemini", "cursor-agent", "opencode", "droid", "aider", "amp", "pi")
_R2_NEEDLES = ("-p", "--print", "exec", "--prompt", "cursor-agent", "opencode", "--message", "-x", "--execute")
_R3_PROVIDERS_L = (
    "anthropic", "claude", "openai", "codex_auth", "gemini", "google_ai",
    "openrouter", "xai_api", "grok", "groq", "mistral", "deepseek",
    "fireworks", "together_api", "cohere", "perplexity", "bedrock",
)
_R4_NEEDLES_L = (
    "api.anthropic.com", "api.openai.com", "generativelanguage.googleapis.com",
    "openrouter.ai", "api.x.ai", "models.github.ai", "models.inference.ai.azure.com",
    "bedrock-runtime", "anthropic_base_url", "openai_base_url",
    ":31415", ":4016", "sr.cmux.com",
)
# Exact mathematical superset of RULES[0..3] for ripgrep candidate prefiltering.
_RG_CI_REGEX = (
    r"(?:claude|codex|gemini|cursor-agent|opencode|droid|aider|amp|pi\s+(?:-p|--print))"
    r"|(?i:"
    + "|".join(re.escape(tok) for tok in (*_R1_NEEDLES_L, *_R3_PROVIDERS_L, *_R4_NEEDLES_L))
    + r")"
)


def candidate_files(root: Path) -> list[Path]:
    files: set[Path] = set()
    wf_dir = root / ".github/workflows"
    if wf_dir.is_dir():
        for entry in os.scandir(wf_dir):
            if entry.name.endswith((".yml", ".yaml")):
                files.add(Path(entry.path))
    actions_dir = root / ".github/actions"
    if actions_dir.is_dir():
        stack = [os.fspath(actions_dir)]
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name != "__pycache__":
                                    stack.append(entry.path)
                            elif name in ("action.yml", "action.yaml"):
                                files.add(Path(entry.path))
                        except OSError:
                            continue
            except OSError:
                continue
    for directory in ("scripts/ci", ".github/scripts"):
        base = root / directory
        if base.is_dir():
            stack = [os.fspath(base)]
            while stack:
                cur = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            name = entry.name
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    if name not in ("tests", "__pycache__"):
                                        stack.append(entry.path)
                                    continue
                                if name.startswith("test_"):
                                    continue
                                dot = name.rfind(".")
                                suffix = name[dot:] if dot > 0 else ""
                                if suffix not in _SCRIPT_SUFFIXES:
                                    continue
                                if entry.is_file():
                                    files.add(Path(entry.path))
                            except OSError:
                                continue
                except OSError:
                    continue
    this = Path(__file__).resolve()
    this_name = this.name
    return sorted(
        p for p in files
        if (p.name != this_name or p.resolve() != this)
        and "/tests/" not in p.as_posix()
        and not p.name.startswith("test_")
    )


def _rg_narrow_candidates(root: Path, candidates: list[Path]) -> list[Path]:
    if not candidates or shutil.which("rg") is None:
        return candidates
    dirs = [d for d in (".github/workflows", ".github/actions", "scripts/ci", ".github/scripts") if (root / d).is_dir()]
    if not dirs:
        return candidates
    cmd = [
        "rg", "--no-config", "--no-ignore", "--hidden", "-a", "-l", "-0",
        "-g", "!.git/**", "-g", "!**/tests/**", "-g", "!**/test_*", "-g", "!**/__pycache__/**",
        "-e", _RG_CI_REGEX, "--", *dirs,
    ]
    try:
        res = subprocess.run(
            cmd,
            cwd=str(root),
            capture_output=True,
            check=False,
            timeout=30,
            env=dict(os.environ, LC_ALL="C"),
        )
    except (OSError, subprocess.TimeoutExpired):
        return candidates
    if res.returncode not in (0, 1):
        return candidates
    matched: set[Path] = set()
    for raw_rel in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not raw_rel:
            continue
        rel = raw_rel[2:] if raw_rel.startswith("./") else raw_rel
        matched.add(root / rel)
    out: list[Path] = []
    for p in candidates:
        if p in matched or p.is_symlink():
            out.append(p)
    return out


def scan(root: Path) -> list[str]:
    findings: list[str] = []
    root_str = str(root).rstrip(os.sep) + os.sep
    prefix_len = len(root_str)
    r1_name, r1_pat = RULES[0]
    r2_name, r2_pat = RULES[1]
    r3_name, r3_pat = RULES[2]
    r4_name, r4_pat = RULES[3]
    for path in _rg_narrow_candidates(root, candidate_files(root)):
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        low = text.lower()
        check_r1 = "uses:" in low and any(n in low for n in _R1_NEEDLES_L)
        check_r2 = any(c in text for c in _R2_CMD_NEEDLES) and any(n in text for n in _R2_NEEDLES)
        check_r3 = "secrets." in low and any(p in low for p in _R3_PROVIDERS_L)
        check_r4 = any(n in low for n in _R4_NEEDLES_L)
        if not (check_r1 or check_r2 or check_r3 or check_r4):
            continue
        full_str = str(path)
        rel = full_str[prefix_len:] if full_str.startswith(root_str) else path.relative_to(root).as_posix()
        for number, line in enumerate(text.splitlines(), 1):
            if ALLOW_MARKER in line:
                continue
            stripped = line.lstrip()
            # A YAML or shell comment line only describes; it calls nothing.
            if stripped.startswith("#"):
                continue
            line_low = line.lower() if (check_r1 or check_r3 or check_r4) else ""
            matched_rule = None
            if check_r1 and "uses:" in line_low and r1_pat.search(line):
                matched_rule = r1_name
            elif check_r2 and any(n in line for n in _R2_NEEDLES) and r2_pat.search(line):
                matched_rule = r2_name
            elif check_r3 and "secrets." in line_low and r3_pat.search(line):
                matched_rule = r3_name
            elif check_r4 and any(n in line_low for n in _R4_NEEDLES_L) and r4_pat.search(line):
                matched_rule = r4_name
            if matched_rule is not None:
                findings.append(f"{rel}:{number}: {matched_rule}: {stripped[:160]}")
    return findings


def _load_prism_cache():
    script_dir = str(Path(__file__).resolve().parent)
    if script_dir not in sys.path:
        sys.path.insert(0, script_dir)
    try:
        import no_llm_in_ci_prism_cache  # noqa: E402
        return no_llm_in_ci_prism_cache
    except Exception:
        return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    root = args.root.resolve()

    prism = _load_prism_cache()
    prism_sock = ""
    prism_digest = None
    prism_meta = None
    if prism is not None and not prism.is_cache_disabled():
        try:
            prism_sock = prism.resolve_prismd_socket()
            if prism_sock:
                prism_digest, prism_meta = prism.compute_ac_key(
                    root=root,
                    script_path=Path(__file__).resolve(),
                )
                if prism_digest and prism_meta is not None and prism.ac_get_verdict(
                    prism_sock, prism_digest, prism_meta
                ):
                    print("no language-model call in workflows, composite actions or CI scripts")
                    return 0
        except Exception:
            prism_sock = ""
            prism_digest = None
            prism_meta = None

    findings = scan(root)
    if findings:
        print("CI/CD must never call a language model (no claude -p, codex exec, LLM actions, model keys or")
        print("model hosts). Use a local fake model server, or remove the step. Findings:")
        for finding in findings:
            print(f"  {finding}")
        return 1
    print("no language-model call in workflows, composite actions or CI scripts")
    if prism is not None and prism_sock and prism_digest and prism_meta is not None:
        try:
            prism.ac_put_verdict(prism_sock, prism_digest, prism_meta)
        except Exception:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
