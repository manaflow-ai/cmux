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
import re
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


def candidate_files(root: Path) -> list[Path]:
    files: list[Path] = []
    for pattern in (".github/workflows/*.yml", ".github/workflows/*.yaml"):
        files.extend(root.glob(pattern))
    for pattern in ("action.yml", "action.yaml"):
        files.extend((root / ".github/actions").rglob(pattern))
    for directory in ("scripts/ci", ".github/scripts"):
        base = root / directory
        if base.is_dir():
            files.extend(p for p in base.rglob("*") if p.is_file() and p.suffix in {
                ".py", ".sh", ".bash", ".ts", ".js", ".mjs", ".cjs", ".yml", ".yaml", ""})
    this = Path(__file__).resolve()
    return sorted({p for p in files if p.resolve() != this and "/tests/" not in p.as_posix()
                   and not p.name.startswith("test_")})


def scan(root: Path) -> list[str]:
    findings: list[str] = []
    for path in candidate_files(root):
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if ALLOW_MARKER in line:
                continue
            stripped = line.lstrip()
            # A YAML or shell comment line only describes; it calls nothing.
            if stripped.startswith("#"):
                continue
            for rule, pattern in RULES:
                if pattern.search(line):
                    rel = path.relative_to(root).as_posix()
                    findings.append(f"{rel}:{number}: {rule}: {stripped[:160]}")
                    break
    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    findings = scan(args.root.resolve())
    if findings:
        print("CI/CD must never call a language model (no claude -p, codex exec, LLM actions, model keys or")
        print("model hosts). Use a local fake model server, or remove the step. Findings:")
        for finding in findings:
            print(f"  {finding}")
        return 1
    print("no language-model call in workflows, composite actions or CI scripts")
    return 0


if __name__ == "__main__":
    sys.exit(main())
