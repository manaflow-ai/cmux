#!/usr/bin/env python3
"""Set the Codex emulator up in one tagged cmux app, then start N chats and N terminals on it.

  stress.py setup --bundle-id com.cmuxterm.app.debug.<tag>     register + `acpmux harness reload`
  stress.py remove --bundle-id ...                               take the harness out again
  stress.py chats N --bundle-id ... [--prompt "busy duration=1800"] [--run]
  stress.py terminals N --bundle-id ... [--scenario busy --duration 1800] [--run]
  stress.py terminal-line [--scenario busy --duration 1800]      the line to type in one terminal

`setup` writes one entry into that build's own acpmux home (`~/.acpmux/builds/<bundle id>/
config.json`, `harnesses`) and asks its daemon to read it again. It refuses any home that is not a
tagged dev build's (NIGHTLY's `~/.acpmux`, stable, BETA), and never writes the person's
`~/.config/cmux-next/harnesses` or `~/.codex`: the emulator's CODEX_HOME is its own folder.

`chats` and `terminals` print the commands; `--run` runs them with the tag's own `cmux`.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import plistlib
import re
import shlex
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
EMULATOR = os.path.join(HERE, "codex-emulator")
BIN = os.path.join(HERE, "bin")
TAG_PREFIX = "com.cmuxterm.app.debug."
# Variables that point a cmux CLI at the session it runs in: the tag's own CLI drops them.
SESSION_ENV = ["CMUX_BUNDLE_ID", "CMUX_TAG", "CMUX_SOCKET_PATH", "CMUX_TUI_SOCKET", "CMUX_CHIEF_HOME"]


class Refused(Exception):
    pass


# One path component: a tag is letters, digits, dots and dashes, never `..` or a slash.
TAG_BUNDLE_RE = re.compile(r"^com\.cmuxterm\.app\.debug\.[A-Za-z0-9][A-Za-z0-9.-]*$")


def check_bundle(bundle_id):
    if not TAG_BUNDLE_RE.match(bundle_id or "") or ".." in bundle_id:
        raise Refused("%s is not a tagged dev build (%s<tag>): the emulator goes only into a tag's own home"
                      % (bundle_id, TAG_PREFIX))


def under(path, root):
    """Whether `path` is `root` or inside it, both resolved."""
    path, root = os.path.realpath(path), os.path.realpath(root)
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def acpmux_home(bundle_id, home=None):
    """The build's own acpmux home; `home` (tests) must still be a tag home or a scratch folder."""
    if home:
        return os.path.realpath(home)
    return os.path.join(os.path.expanduser("~/.acpmux/builds"), bundle_id)


def guard_home(home):
    real = os.path.realpath(home)
    forbidden = [os.path.realpath(os.path.expanduser(p)) for p in
                 ("~/.acpmux", "~/.config/cmux-next", "~/.config/cmux-next/harnesses", "~/.codex")]
    if real in forbidden or under(real, os.path.expanduser("~/.codex")):
        raise Refused("%s is a shared home; the emulator is registered only in a tag's own acpmux home" % home)
    if not os.path.isdir(real):
        raise Refused("%s does not exist: open the tagged app once so it makes its acpmux home" % home)


def fnv1a64(text):
    h = 0xCBF29CE484222325
    for b in text.encode("utf-8"):
        h = ((h ^ b) * 0x100000001B3) & ((1 << 64) - 1)
    return h


def socket_for(home):
    """The daemon socket of an acpmux home, as acpmux and the app derive it (no ACPMUX_SOCKET)."""
    preferred = os.path.join(home, "acpmux.sock")
    if len(preferred.encode("utf-8")) < 96:
        return preferred
    return "/tmp/acpmux-%d/%016x.sock" % (os.getuid(), fnv1a64(home))


def emulator_codex_home(bundle_id, base=None):
    if bundle_id != "default":
        check_bundle(bundle_id)
    path = os.path.join(base or os.path.expanduser("~/.cmux/codex-emulator"), bundle_id, "codex-home")
    if under(path, os.path.expanduser("~/.codex")):
        raise Refused("the emulator never uses ~/.codex or a folder in it")
    return path


def find_app(bundle_id):
    """The .app of `bundle_id`: a DerivedData build or an installed copy, by its Info.plist."""
    tag = bundle_id[len(TAG_PREFIX):].replace(".", "-")
    patterns = [os.path.expanduser("~/Library/Developer/Xcode/DerivedData/*/Build/Products/*/cmux DEV %s.app" % tag),
                os.path.expanduser("~/Library/Developer/Xcode/DerivedData/*/Build/Products/*/*.app"),
                "/Applications/cmux DEV %s.app" % tag]
    seen = set()
    for pattern in patterns:
        for app in sorted(glob.glob(pattern)):
            if app in seen:
                continue
            seen.add(app)
            try:
                with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
                    if plistlib.load(f).get("CFBundleIdentifier") == bundle_id:
                        return app
            except (OSError, ValueError, plistlib.InvalidFileException):
                continue
    return None


def tool(args, name):
    explicit = getattr(args, name, None)
    if explicit:
        return explicit
    app = args.app or find_app(args.bundle_id)
    if not app:
        raise Refused("no app for %s: pass --app 'PATH/cmux DEV <tag>.app' or --%s" % (args.bundle_id, name))
    return os.path.join(app, "Contents", "Resources", "bin", name)


def harness_entry(args, codex_home):
    wire = getattr(args, "wire", "app-server") or "app-server"
    env = {"CODEX_HOME": codex_home}
    for key in ("CODEX_EMU_SCENARIO", "CODEX_EMU_SEED", "CODEX_EMU_SPEED", "CODEX_EMU_SUBAGENT_STYLE"):
        if os.environ.get(key):
            env[key] = os.environ[key]
    return {"argv": [EMULATOR, wire], "env": env,
            "description": "Codex emulator (%s): Codex's wire with no model and no credits, for stress tests" % wire}


def write_json(path, doc):
    tmp = "%s.codex-emu-%d.tmp" % (path, os.getpid())
    with open(tmp, "w") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    try:
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
    except OSError:
        os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def daemon_env(home):
    env = {k: v for k, v in os.environ.items() if k not in SESSION_ENV}
    env.update(ACPMUX_HOME=home, ACPMUX_SOCKET=socket_for(home))
    return env


def reload(args, home):
    if args.no_reload:
        return "skipped (--no-reload)"
    acpmux = tool(args, "acpmux")
    r = subprocess.run([acpmux, "--json", "harness", "reload"], env=daemon_env(home), capture_output=True, text=True,
                       timeout=60)
    out = (r.stdout or "").strip().splitlines()
    try:
        return "daemon reloaded" if json.loads(out[-1]).get("daemonReloaded") else "no daemon running (it reads it at start)"
    except (ValueError, IndexError):
        return "reload exited %d: %s" % (r.returncode, (r.stderr or r.stdout).strip()[:300])


def cmd_setup(args):
    check_bundle(args.bundle_id)
    home = acpmux_home(args.bundle_id, args.acpmux_home)
    guard_home(home)
    codex_home = emulator_codex_home(args.bundle_id, args.emulator_home)
    os.makedirs(codex_home, exist_ok=True)
    path = os.path.join(home, "config.json")
    try:
        with open(path) as f:
            doc = json.load(f)
    except FileNotFoundError:
        doc = {}
    if not isinstance(doc, dict):
        raise Refused("%s is not a JSON object; not touching it" % path)
    if os.path.exists(path):
        backup = "%s.before-codex-emu" % path
        if not os.path.exists(backup):
            with open(path) as src, open(backup, "w") as dst:
                dst.write(src.read())
            os.chmod(backup, 0o600)
    harnesses = doc.setdefault("harnesses", {})
    harnesses[args.name] = harness_entry(args, codex_home)
    write_json(path, doc)
    print("registered %s in %s" % (args.name, path))
    print("  argv: %s" % " ".join(shlex.quote(a) for a in harnesses[args.name]["argv"]))
    print("  CODEX_HOME: %s" % codex_home)
    print("  %s" % reload(args, home))
    print()
    print("next:")
    print("  %s chats 100 --bundle-id %s --prompt 'busy duration=1800' --run" % (sys.argv[0], args.bundle_id))
    print("  %s terminals 20 --bundle-id %s --scenario busy --duration 1800 --run" % (sys.argv[0], args.bundle_id))
    return 0


def cmd_remove(args):
    check_bundle(args.bundle_id)
    home = acpmux_home(args.bundle_id, args.acpmux_home)
    guard_home(home)
    path = os.path.join(home, "config.json")
    with open(path) as f:
        doc = json.load(f)
    if (doc.get("harnesses") or {}).pop(args.name, None) is None:
        print("%s is not registered in %s" % (args.name, path))
        return 0
    write_json(path, doc)
    print("removed %s from %s; %s" % (args.name, path, reload(args, home)))
    return 0


def terminal_line(args, codex_home):
    """What a person types in a cmux terminal: cmux's `codex` shim stays first on PATH, so the
    shim's wrapper hands the emulator cmux's hooks exactly as it hands them to a real Codex."""
    flags = []
    for key in ("scenario", "duration", "rate", "round", "subagents", "asks", "seed", "speed", "turns", "idle"):
        v = getattr(args, key, None)
        if v not in (None, ""):
            flags += ["--" + key, str(v)]
    if getattr(args, "approve_after", None) is not None:
        flags += ["--approve-after", str(args.approve_after)]
    # BIN is quoted on its own between the two double-quoted parts, so any checkout path is safe.
    return ('export CODEX_HOME=%s; export PATH="${CMUX_TUI_AGENT_SHIMS:+$CMUX_TUI_AGENT_SHIMS:}"%s":$PATH"; codex %s'
            % (shlex.quote(codex_home), shlex.quote(BIN), " ".join(shlex.quote(f) for f in flags))).rstrip()


def cli_env():
    return {k: v for k, v in os.environ.items() if k not in SESSION_ENV}


def run_all(commands, run, every):
    for argv in commands:
        print(" ".join(shlex.quote(a) for a in argv))
        if run:
            r = subprocess.run(argv, env=cli_env(), capture_output=True, text=True, timeout=120)
            if r.returncode:
                print("  exit %d: %s" % (r.returncode, (r.stderr or r.stdout).strip()[:300]))
            time.sleep(every)
    return 0


def cmd_chats(args):
    check_bundle(args.bundle_id)
    cmux = tool(args, "cmux") if args.run or args.app or args.cmux else "cmux"
    commands = []
    for k in range(1, args.count + 1):
        name = "%s-%02d" % (args.prefix, k)
        prompt = "%s seed=%s" % (args.prompt, name)
        commands.append([cmux, "agents", "chat", "new", "--harness", args.name, "--name", name] + args.extra
                        + ["--", prompt])
    return run_all(commands, args.run, args.every)


def cmd_terminals(args):
    check_bundle(args.bundle_id)
    codex_home = emulator_codex_home(args.bundle_id, args.emulator_home)
    os.makedirs(codex_home, exist_ok=True)
    cmux = tool(args, "cmux") if args.run or args.app or args.cmux else "cmux"
    commands = []
    for k in range(1, args.count + 1):
        name = "%s-%02d" % (args.prefix, k)
        args.seed = name
        commands.append([cmux, "workspace", "create", "--name", name, "--shell", terminal_line(args, codex_home)])
    return run_all(commands, args.run, args.every)


def cmd_terminal_line(args):
    codex_home = emulator_codex_home(args.bundle_id or "default", args.emulator_home)
    os.makedirs(codex_home, exist_ok=True)
    print(terminal_line(args, codex_home))
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    def common(sp, bundle_required=True):
        sp.add_argument("--bundle-id", required=bundle_required, help="the tagged app's bundle id")
        sp.add_argument("--name", default="codex-emu", help="the harness name (default codex-emu)")
        sp.add_argument("--app", help="the tagged .app (found by bundle id when left out)")
        sp.add_argument("--acpmux", help="its acpmux (default: the app's own)")
        sp.add_argument("--cmux", help="its cmux CLI (default: the app's own)")
        sp.add_argument("--acpmux-home", help=argparse.SUPPRESS)  # tests: a scratch home
        sp.add_argument("--emulator-home", help="where the emulator's CODEX_HOME folders go (~/.cmux/codex-emulator)")

    def scenario(sp):
        for key in ("scenario", "duration", "rate", "round", "subagents", "asks", "speed", "turns", "idle"):
            sp.add_argument("--" + key)
        sp.add_argument("--approve-after", type=float)

    s = sub.add_parser("setup", help="register the emulator in the tag's acpmux home and reload")
    common(s)
    s.add_argument("--wire", choices=["app-server", "acp"], default="app-server")
    s.add_argument("--no-reload", action="store_true")
    s.set_defaults(fn=cmd_setup)
    r = sub.add_parser("remove", help="take the harness out of the tag's acpmux home")
    common(r)
    r.add_argument("--no-reload", action="store_true")
    r.set_defaults(fn=cmd_remove)
    c = sub.add_parser("chats", help="N agent chats on the emulator (`cmux agents chat new` with a first prompt)")
    c.add_argument("count", type=int)
    common(c)
    c.add_argument("--prompt", default="busy duration=1800")
    c.add_argument("--prefix", default="emu-chat")
    c.add_argument("--every", type=float, default=0.2, help="seconds between starts")
    c.add_argument("--run", action="store_true", help="run them (default: print)")
    c.add_argument("extra", nargs="*", help="more `agents chat new` options, after --")
    c.set_defaults(fn=cmd_chats)
    t = sub.add_parser("terminals", help="N workspaces whose terminal runs the emulator as `codex`")
    t.add_argument("count", type=int)
    common(t)
    scenario(t)
    t.add_argument("--prefix", default="emu-term")
    t.add_argument("--every", type=float, default=0.3)
    t.add_argument("--run", action="store_true")
    t.set_defaults(fn=cmd_terminals, seed=None)
    line = sub.add_parser("terminal-line", help="the line to type in one cmux terminal")
    common(line, bundle_required=False)
    scenario(line)
    line.add_argument("--seed")
    line.set_defaults(fn=cmd_terminal_line)
    args = p.parse_args(argv)
    try:
        return args.fn(args)
    except Refused as e:
        sys.stderr.write("stress.py: %s\n" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main())
