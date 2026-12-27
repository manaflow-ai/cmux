#!/usr/bin/env python3
"""Every cookie and storage class a sign-in uses, against a local HTTPS server, with made-up values.

    python3 -I classes.py --harness before=/tmp/x/before/harness --harness after=/tmp/x/after/harness

Each class signs a page in one way; the page's server says whether the phone's web view is signed in. The harness
runs the phone's shipped SiteDataHandOff.swift. Loopback only (`*.eval.localhost`), a throwaway certificate.
"""
import argparse, base64, http.server, json, os, ssl, subprocess, sys, tempfile, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from export_model import export

SITE = "eval.localhost"
HOST = "app." + SITE
DAY = 86_400_000
NOW = int(time.time() * 1000)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        pairs = [p.strip().partition("=") for p in (self.headers.get("Cookie") or "").split(";") if p.strip()]
        first = {}
        for name, _, value in pairs:
            first.setdefault(name, value)
        self.send_response(200)
        path = self.path.split("?")[0]
        if path == "/whoami":
            # A name sent twice is ambiguous: which one a server reads is up to its parser.
            twice = {name: "sent twice" for name in first if sum(p[0] == name for p in pairs) > 1}
            body, kind = json.dumps({**first, **twice}).encode(), "application/json"
        else:
            body, kind = b"<!doctype html><title>eval</title><p>page", "text/html"
            # A signed-out visit leaves what real sites leave: an anonymous session of the page's own host.
            if path == "/shadow" and "sid" not in first:
                self.send_header("Set-Cookie", "sid=anonymous; Path=/; Secure; HttpOnly")
            if path == "/stale-storage":
                body += b"<script>if(!localStorage.getItem('token'))localStorage.setItem('token','anonymous')</script>"
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128

    def handle_error(self, *_):
        """WebKit drops spare connections; that is not a result."""


def cookie(name, value="good", domain=HOST, path="/", days=30, secure=True, http_only=True, **more):
    out = {"name": name, "value": value, "domain": domain, "path": path, "secure": secure, "http_only": http_only, **more}
    if days is not None:
        out["expires_ms"] = NOW + days * DAY
    return out


def cookies_say(**want):
    return f"const got=await (await fetch('/whoami')).json();const want={json.dumps(want)};return {{in:Object.entries(want).every(([k,v])=>v===null?!(k in got):got[k]===v),got:Object.keys(got)}}"


def storage_says(area, key="token", want="good"):
    return f"return {{in:{area}.getItem({json.dumps(key)})==={json.dumps(want)}}}"


big = [["cache", "x" * (3 * 1024 * 1024)], ["token", "good"]]
many = [[f"k{i}", "v"] for i in range(1500)] + [["token", "good"]]
# name, export arguments, probe, the phone visited signed out first, can it ever pass
CLASSES = [
    ("HttpOnly + Secure", dict(cookies=[cookie("sid")]), cookies_say(sid="good"), False),
    ("SameSite Strict, Lax, None and unset", dict(cookies=[cookie("s", same_site="strict"), cookie("l", same_site="lax"), cookie("n", same_site="none"), cookie("u")]),
     cookies_say(s="good", l="good", n="good", u="good"), False),
    ("Domain cookie seen on a subdomain", dict(cookies=[cookie("sid", domain="." + SITE)]), cookies_say(sid="good"), False),
    ("Host-only cookie stays on its host", dict(cookies=[cookie("sid", domain=SITE), cookie("own")]), cookies_say(sid=None, own="good"), False),
    ("__Host- and __Secure- prefixes", dict(cookies=[cookie("__Host-sid"), cookie("__Secure-sid", domain="." + SITE)]),
     cookies_say(**{"__Host-sid": "good", "__Secure-sid": "good"}), False),
    ("Session cookie; expired one left out", dict(cookies=[cookie("sid", days=None), cookie("old", days=-1)]), cookies_say(sid="good", old=None), False),
    ("Path-scoped cookie", dict(cookies=[cookie("sid", path="/whoami"), cookie("other", path="/elsewhere")]), cookies_say(sid="good", other=None), False),
    ("Partitioned (CHIPS), the page's own partition", dict(cookies=[cookie("sid", partition=SITE)]), cookies_say(sid="good"), False),
    ("Partitioned, another site's partition beside the real one", dict(cookies=[cookie("sid"), cookie("sid", "embedded", partition="other.example")]), cookies_say(sid="good"), False),
    ("Phone visited signed out: its anonymous cookie", dict(cookies=[cookie("sid", domain="." + SITE)]), cookies_say(sid="good"), True, "/shadow"),
    ("localStorage token", dict(cookies=[], local=[["token", "good"]]), storage_says("localStorage"), False),
    ("Phone visited signed out: its old localStorage token", dict(cookies=[], local=[["token", "good"]]), storage_says("localStorage"), True, "/stale-storage"),
    ("sessionStorage token", dict(cookies=[], session=[["token", "good"]]), storage_says("sessionStorage"), False),
    ("3 MiB of page cache beside the token", dict(cookies=[cookie("sid")], local=big),
     "const got=await (await fetch('/whoami')).json();return {in:got.sid==='good'&&localStorage.getItem('token')==='good'}", False),
    ("1,500 storage items beside the token", dict(cookies=[cookie("sid")], local=many),
     "const got=await (await fetch('/whoami')).json();return {in:got.sid==='good'&&localStorage.getItem('token')==='good'}", False),
    ("Mac page still loading or moved on (redirect, router)", dict(cookies=[cookie("sid")], page_moved=True), cookies_say(sid="good"), False),
]


def serve(folder):
    key, cert = os.path.join(folder, "k.pem"), os.path.join(folder, "c.pem")
    subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "1",
                    "-subj", f"/CN={HOST}", "-addext", f"subjectAltName=DNS:{HOST}"], check=True, capture_output=True)
    server = Server(("127.0.0.1", 0), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def run(version, harness, port):
    jobs, results = [], {}
    for name, given, probe, preload, *path in CLASSES:
        url = f"https://{HOST}:{port}{path[0] if path else '/'}"
        frame, why = export(version, site=SITE, url=url, origin=f"https://{HOST}:{port}", **given)
        if frame is None:
            results[name] = (False, why)
            continue
        jobs.append({"id": name, "url": url, "frame": base64.b64encode(frame).decode(), "probe": probe, "preload": preload, "settle": 0.4})
    out = subprocess.run([harness], input="\n".join(map(json.dumps, jobs)), capture_output=True, text=True, timeout=60)
    for line in out.stdout.splitlines():
        row = json.loads(line)
        if row.get("loadError") or row.get("probeError"):
            results[row["id"]] = (None, "harness: " + (row.get("loadError") or row["probeError"]))
            continue
        ok = bool((row.get("probe") or {}).get("in"))
        results[row["id"]] = (ok, "" if ok else row.get("error") or f"signed out; server saw {(row.get('probe') or {}).get('got')}, store refused {row.get('refused')}")
    return {name: results.get(name, (False, "no result")) for name, *_ in CLASSES}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--harness", action="append", required=True, metavar="VERSION=PATH")
    parser.add_argument("--json")
    options = parser.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        server = serve(folder)
        table = {}
        for pair in options.harness:
            label, _, path = pair.partition("=")
            table[label] = run("before" if label == "before" else "after", path, server.server_address[1])
        server.shutdown()
    for name, *_ in CLASSES:
        print(f"{name:58}", "  ".join(f"{label}: {('PASS' if rows[name][0] else 'ERROR ' if rows[name][0] is None else 'FAIL ') + rows[name][1]}" for label, rows in table.items()))
    if options.json:
        with open(options.json, "w") as file:
            json.dump(table, file, indent=1)
    return 0 if all(ok for label, rows in table.items() if label != "before" for ok, _ in rows.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
