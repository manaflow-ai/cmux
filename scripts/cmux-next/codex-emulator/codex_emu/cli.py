"""`codex-emulator` (also run as `codex`): Codex's command line, with no model behind it.

  codex-emulator app-server          Codex's app-server JSON-RPC (acpmux bridges it as a real Codex)
  codex-emulator acp                 ACP straight from the emulator (the translator's updates)
  codex-emulator [PROMPT]            the terminal Codex (TUI); hooks and title as Codex fires them
  codex-emulator exec [--json] PROMPT  one turn, printed, then exit
  codex-emulator mcp get NAME --json / login status / logout / --version

Scenario knobs (flags here, or the env in brackets, set the defaults a prompt can override):
  --scenario NAME [CODEX_EMU_SCENARIO]   what a prompt that names no scenario runs (chat)
  --duration S [CODEX_EMU_DURATION]  --rate R rounds/min [CODEX_EMU_RATE]  --round S [CODEX_EMU_ROUND]
  --size N [CODEX_EMU_SIZE]  --tools N [CODEX_EMU_TOOLS]  --subagents N [CODEX_EMU_SUBAGENTS]
  --depth N [CODEX_EMU_DEPTH]  --fanout N  --asks N [CODEX_EMU_ASKS]  --chunk N  --delay MS
  --seed S [CODEX_EMU_SEED]  --speed X [CODEX_EMU_SPEED]  --subagent-style native|legacy (acp)
Terminal runs:
  --turns N (0: forever)  --idle S between turns  --exit after the last  --approve-after S
"""
from __future__ import annotations

import os
import sys

from . import scenarios
from .core import Loop
from .turns import VERSION

KNOBS = ["duration", "rate", "round", "size", "tools", "subagents", "depth", "fanout", "asks", "chunk", "delay",
         "count", "steps", "files", "sections", "patches", "fail", "step", "resets", "kind"]
# Codex's own options that take a value, as its CLI reads them.
VALUED = {"-c", "--config", "-m", "--model", "-p", "--profile", "-C", "--cd", "-a", "--ask-for-approval", "-s",
          "--sandbox", "--enable", "--disable", "-i", "--image", "--add-dir", "--local-provider", "--color",
          "--output-last-message", "--output-schema", "--remote", "--remote-auth-token-env"}
EMU_VALUED = {"--scenario", "--seed", "--speed", "--turns", "--idle", "--approve-after", "--subagent-style",
              "--prompt"} | {"--" + k.replace("_", "-") for k in KNOBS}
EMU_FLAGS = {"--exit", "--plain"}
SUBCOMMANDS = {"app-server", "acp", "exec", "e", "mcp", "login", "logout", "resume", "fork", "help", "review",
               "agents", "completion", "version"}


def parse(argv):
    info = {"overrides": [], "enable": [], "disable": [], "approval": None, "model": None, "cwd": None,
            "json": False}
    emu = {}
    words = []
    sub = None
    i = 0
    while i < len(argv):
        a = argv[i]
        value = None
        if "=" in a and a.startswith("--") and a.split("=", 1)[0] in (VALUED | EMU_VALUED):
            a, value = a.split("=", 1)
        elif a.startswith("-c") and len(a) > 2 and not a.startswith("--"):
            a, value = "-c", a[2:]
        if a == "--":
            words += argv[i + 1:]
            break
        if a in VALUED or a in EMU_VALUED:
            if value is None:
                i += 1
                value = argv[i] if i < len(argv) else ""
            if a in ("-c", "--config"):
                info["overrides"].append(value)
            elif a == "--enable":
                info["enable"].append(value)
            elif a == "--disable":
                info["disable"].append(value)
            elif a in ("-m", "--model"):
                info["model"] = value
            elif a in ("-a", "--ask-for-approval"):
                info["approval"] = value
            elif a in ("-C", "--cd"):
                info["cwd"] = value
            elif a in EMU_VALUED:
                emu[a[2:].replace("-", "_")] = value
        elif a in EMU_FLAGS:
            emu[a[2:]] = True
        elif a in ("--dangerously-bypass-approvals-and-sandbox", "--yolo"):
            info["approval"] = "never"
        elif a == "--full-auto":
            info["approval"] = info["approval"] or "on-request"
        elif a == "--json":
            info["json"] = True
        elif a in ("-V", "--version"):
            sub = sub or "version"
        elif a in ("-h", "--help"):
            sub = sub or "help"
        elif a.startswith("-"):
            pass  # another Codex flag: no effect here
        elif sub is None and not words and a in SUBCOMMANDS:
            sub = a
        else:
            words.append(a)
        i += 1
    return sub, info, emu, words


def env_defaults(emu):
    d = {}
    for k in ["scenario"] + KNOBS:
        v = os.environ.get("CODEX_EMU_" + k.upper())
        if v not in (None, ""):
            d[k] = v
    for k in ["scenario"] + KNOBS:
        if emu.get(k) not in (None, ""):
            d[k] = emu[k]
    return d


def options(info, emu):
    return {"seed": emu.get("seed") or os.environ.get("CODEX_EMU_SEED") or "codex-emulator",
            "speed": emu.get("speed") or os.environ.get("CODEX_EMU_SPEED") or 1.0,
            "model": info.get("model") or os.environ.get("CODEX_EMU_MODEL"),
            "defaults": env_defaults(emu),
            "subagents_style": emu.get("subagent_style"),
            "cwd": info.get("cwd"),
            "approve_after": emu.get("approve_after") or os.environ.get("CODEX_EMU_APPROVE_AFTER")}


def main(argv):
    sub, info, emu, words = parse(argv)
    if sub == "version":
        print("codex-cli %s" % VERSION)
        return 0
    if sub == "help":
        print(__doc__.strip())
        print()
        print(scenarios.help_text())
        return 0
    if sub == "mcp":
        if words[:1] == ["get"]:
            name = words[1] if len(words) > 1 else ""
            sys.stderr.write("Error: No MCP server named '%s' found.\n" % name)
            return 1
        print("No MCP servers configured yet. Try `codex mcp add my-tool -- my-command`.")
        return 0
    if sub == "login":
        print("Logged in using ChatGPT")
        return 0
    if sub == "logout":
        print("Logged out (the emulator keeps no credentials)")
        return 0
    if sub == "completion":
        return 0
    opts = options(info, emu)
    from . import hooks
    opts["config"] = hooks.apply_overrides({}, info["overrides"])
    loop = Loop()
    if sub == "app-server":
        from .appserver import AppServer
        AppServer(loop, opts)
        loop.run()
        return 0
    if sub == "acp":
        from .acp import Acp
        Acp(loop, opts)
        loop.run()
        return 0
    return terminal(loop, sub, info, emu, words, opts)


def scripted_prompt(emu, words):
    """The first prompt of a run: the words given, else the scenario and the knobs given here."""
    if words:
        return " ".join(words)
    if emu.get("prompt"):
        return emu["prompt"]
    if not emu.get("scenario"):
        return None
    knobs = " ".join("%s=%s" % (k, emu[k]) for k in KNOBS if emu.get(k) not in (None, ""))
    return (emu["scenario"] + " " + knobs).strip()


def terminal(loop, sub, info, emu, words, opts):
    from .tui import Tui
    if sub in ("resume", "fork") and words and len(words[0]) == 36 and words[0].count("-") == 4:
        words = words[1:]  # the session id: the emulator starts a fresh thread under a resume start
    if sub in ("review",):
        words = ["tools: 4"] + words
    exec_mode = sub in ("exec", "e")
    prompt = scripted_prompt(emu, words)
    if exec_mode and not prompt and not os.isatty(0):
        prompt = sys.stdin.read().strip()
    turns = int(emu.get("turns") or (1 if prompt else 0))
    if prompt:
        opts["script"] = {"prompt": prompt, "turns": turns if turns > 0 else 10 ** 9,
                          "idle": float(emu.get("idle") or 5.0), "exit": bool(emu.get("exit")) or exec_mode}
    opts["interactive"] = not exec_mode
    opts["plain"] = exec_mode or bool(emu.get("plain"))
    opts["json"] = exec_mode and info.get("json")
    tui = Tui(loop, opts, info)
    if exec_mode and opts["json"]:
        tui.header = lambda: None
    tui.start(prompt, source="resume" if sub in ("resume", "fork") else "startup")
    try:
        loop.run()
    finally:
        tui.restore_tty()
    return tui.exit_code
