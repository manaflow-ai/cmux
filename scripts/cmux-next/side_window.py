#!/usr/bin/env python3
"""Window list and window shot for a side instance, through the app's own control socket.

`side-instance.sh windows NAME` and `side-instance.sh shot NAME --out F [--title T | --kind K | --id N]` run this.
Both use `debug.window_list` and `debug.window_snapshot`: the app draws its own window (webviews, sheets and
cards included) into a PNG, so no Screen Recording grant is needed and a parked copy is captured as it is. Computer
Use's full-screen capture listed only the main window and once returned a stale onboarding image (2026-12-16,
leased warm slot); this path does not depend on it."""
import argparse
import json
import socket
import sys


def rpc(path, method, params=None, timeout=40.0):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(path)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while b"\n" not in buf:
            chunk = conn.recv(1 << 20)
            if not chunk:
                break
            buf += chunk
    reply = json.loads(buf.split(b"\n", 1)[0])
    if reply.get("ok") is False or reply.get("error"):
        raise RuntimeError(f"{method}: {reply.get('error')}")
    return reply.get("result")


def windows(sock):
    return (rpc(sock, "debug.window_list") or {}).get("windows") or []


def pick(rows, title, kind, ident):
    rows = [w for w in rows if w.get("visible")]
    if ident is not None:
        rows = [w for w in rows if str(w.get("id")) == str(ident)]
    if kind:
        rows = [w for w in rows if w.get("kind") == kind]
    if title:
        rows = [w for w in rows if title.lower() in (w.get("title") or "").lower()]
    return rows


def choose(rows, title, kind, ident):
    """The windows a shot takes. A title is a hint, never a requirement: the side app's windows carry workspace
    titles, not its app name, and a parked copy's windows read hidden, so a strict title-and-visible match found
    nothing ("no visible window matches": first-pixel on two Macs, 2026-12-16). Order: the strict match; then the
    same without the title; then the same counting hidden windows; the main window first."""
    hits = pick(rows, title, kind, ident)
    if not hits and title:
        hits = pick(rows, None, kind, ident)
    if not hits:
        loose = [w for w in rows if (ident is None or str(w.get("id")) == str(ident)) and (not kind or w.get("kind") == kind)]
        hits = sorted(loose, key=lambda w: (w.get("kind") != "main", not w.get("key")))[:1]
    return hits


def main(argv):
    ap = argparse.ArgumentParser(prog="side_window.py")
    ap.add_argument("socket")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list").add_argument("--json", action="store_true")
    shot = sub.add_parser("shot")
    shot.add_argument("--out", required=True)
    shot.add_argument("--title")
    shot.add_argument("--kind")
    shot.add_argument("--id")
    shot.add_argument("--all", action="store_true", help="one PNG per matching window: OUT-<id>.png")
    args = ap.parse_args(argv)
    try:
        rows = windows(args.socket)
        if args.cmd == "list":
            if args.json:
                print(json.dumps(rows, indent=1))
                return 0
            for w in rows:
                f = w.get("frame") or {}
                print(f"{w.get('id'):>6}  {w.get('kind'):<14} {'visible' if w.get('visible') else 'hidden ':<7} "
                      f"{int(f.get('width', 0))}x{int(f.get('height', 0))}  {w.get('title')!r}")
            return 0
        hits = choose(rows, args.title, args.kind, args.id)
        if not args.title and not args.kind and not args.id:
            # No selector: the key window, else the first visible one.
            hits = [w for w in hits if w.get("key")][:1] or hits[:1]
        if not hits:
            print("no window matches; `side-instance.sh windows NAME` lists them", file=sys.stderr)
            return 1
        if not args.all:
            # A sheet, card or panel over a window outranks the window under it.
            hits.sort(key=lambda w: (w.get("kind") in ("sheet", "panel", "popover"), bool(w.get("key"))), reverse=True)
            hits = hits[:1]
        for w in hits:
            path = args.out if not args.all else args.out.rsplit(".png", 1)[0] + f"-{w['id']}.png"
            res = rpc(args.socket, "debug.window_snapshot", {"window": str(w["id"]), "path": path}) or {}
            if res.get("error"):
                print(f"debug.window_snapshot {w['id']}: {res['error']}", file=sys.stderr)
                return 1
            print(f"{path}  (window {w['id']} {w.get('kind')} {w.get('title')!r})")
        return 0
    except (OSError, ValueError, RuntimeError) as error:
        print(f"side_window: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
