"""Scrub volatile non-build environment variables before exec'ing xcodebuild.

Xcode hands its entire process environment to SwiftPM, which keys its compiled
manifest cache (~/Library/Caches/org.swift.swiftpm/manifests/manifest.db, ~91
Package.swift files) on the full environment minus a short terminal denylist.
Volatile per-tool-call, per-session, per-pane, per-SSH, per-branch, and
reload-only variables (for example ANTIGRAVITY_SOURCE_METADATA, ACPMUX_SESSION_*,
CMUX_SURFACE_ID, SSH_CONNECTION, CMUX_BUILD_BRANCH) would otherwise bust
SwiftPM's manifest cache and trigger Xcode build-description re-planning on
every reload across sessions, tabs, SSH pushes, or warm-slot branches.

Only known volatile variables that are never read by Package.swift, xcodebuild,
or any Xcode Run Script phase are removed; all toolchain, Cargo, SwiftPM,
CMUX_NEXT_*, CMUX_TUI_*, CI, and proxy variables are preserved.
"""
from __future__ import annotations

import os
from typing import Mapping

VOLATILE_EXACT = frozenset({
    # Agent harnesses & per-call metadata
    "CLAUDECODE",
    "LC_CMUX_AGENT",
    # Ambient cmux terminal / pane / socket / tag context
    "CMUX_SURFACE_ID",
    "CMUX_TAB_ID",
    "CMUX_WORKSPACE_ID",
    "CMUX_PANEL_ID",
    "CMUX_SOCKET",
    "CMUX_SOCKET_PATH",
    "CMUX_SOCKET_PASSWORD",
    "CMUXD_UNIX_PATH",
    "CMUX_BROWSER_HOST_SOCKET",
    "CMUX_BUNDLED_CLI_PATH",
    "CMUX_BUNDLE_ID",
    "CMUX_DEBUG_LOG",
    "CMUX_TAG",
    "CMUX_EGRESS",
    "CMUX_NEXT_SETTINGS_BUILD_DEFAULTS",
    "CMUX_LOCAL_BUILD_GUARD_ACTIVE",
    # Terminal / SSH / shell depth noise
    "SSH_CONNECTION",
    "SSH_CLIENT",
    "SSH_TTY",
    "TERM_SESSION_ID",
    "ITERM_SESSION_ID",
    "ITERM_PROFILE",
    "TMUX",
    "TMUX_PANE",
    "WINDOWID",
    "STY",
    "SHLVL",
    "OLDPWD",
    "_",
    # Per-branch / reload-only / post-build vars consumed by reload.sh itself
    "CMUX_BUILD_BRANCH",
    "CMUX_LIVE_CODE_DERIVED_DATA",
    "CMUX_LIVE_CODE_DEV_RELINK",
    "CMUX_DERIVED_DATA",
    "CMUX_CI_STEP_ID",
    "CMUX_CI_STEP_KEY",
    "CMUX_XCODEBUILD_KEEP_ENV",
})

VOLATILE_PREFIXES = (
    "ANTIGRAVITY_",
    "AGY_",
    "ACPMUX_",
    "CLAUDE_",
    "CC_AGENT_",
    "CODEX_",
    "CURSOR_",
    "ANTHROPIC_",
    "OPENAI_",
    "GEMINI_",
    "CMUX_AGENT_",
    "CMUX_RELOAD_",
    "CMUX_XCODEBUILD_LOCK_",
    "CMUX_DEV_BACKEND_",
)


def is_volatile_xcodebuild_env(name: str) -> bool:
    return name in VOLATILE_EXACT or name.startswith(VOLATILE_PREFIXES)


def scrub_xcodebuild_env(env: Mapping[str, str] | None = None) -> dict[str, str]:
    """Return a copy of ENV with volatile non-build variables removed.

    Callers may opt specific variables out via space-separated names in
    CMUX_XCODEBUILD_KEEP_ENV (which is itself stripped from the returned env).
    """
    source = os.environ if env is None else env
    keep = frozenset(source.get("CMUX_XCODEBUILD_KEEP_ENV", "").split())
    return {
        k: v
        for k, v in source.items()
        if (k in keep and k != "CMUX_XCODEBUILD_KEEP_ENV") or not is_volatile_xcodebuild_env(k)
    }


if __name__ == "__main__":
    import sys

    argv = sys.argv[1:]
    if argv and argv[0] == "--":
        argv = argv[1:]
    if not argv:
        raise SystemExit("usage: xcodebuild_env.py -- <command> [args...]")
    os.execvpe(argv[0], argv, scrub_xcodebuild_env(os.environ))
