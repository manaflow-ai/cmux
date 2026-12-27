#!/usr/bin/env python3
"""Does a signed-in session survive the hand-off? The engineering sites in sites.json, with the sessions this Mac has.

    python3 -I live.py --profile ID --cookies-db PATH --pane PANE --harness before=PATH --harness after=PATH [--json OUT]

Run it in a cmux terminal: it opens each page in a background tab of the named browser profile, reads the tab as the
hand-off does, closes the tab and loads the page in the phone's half (harness.swift). It signs in nowhere: a site
with no session on this Mac is reported as that. Cookie and storage values stay in this process and the harness's
stdin; `say` refuses to print or save anything that contains one.

Scenarios: `at once` is a page the phone opens as the Mac lists it, `settled` one the Mac finished loading, `revisit`
a settled one on a phone that opened the site signed out before. `control` loads the page with nothing handed over.
"""
import argparse, base64, json, os, re, sqlite3, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from export_model import export

CLI = os.environ.get("CMUX_TUI_CLI", "cmux")
HERE = os.path.dirname(os.path.abspath(__file__))
SECRETS, LOCK = set(), threading.Lock()
SAME_SITE = {0: "none", 1: "lax", 2: "strict"}
STORAGE = ("JSON.stringify((()=>{const all=s=>{try{return Object.keys(s).map(k=>[k,s.getItem(k)])}catch{return []}};"
           "return {url:location.href,origin:location.origin,local:all(localStorage),session:all(sessionStorage)}})())")


def say(text):
    with LOCK:
        if any(secret in text for secret in SECRETS):
            raise SystemExit("refused: the output would contain a cookie or storage value")
    return text


def cli(*args, timeout=30):
    try:
        return json.loads(subprocess.run([CLI, "--json", "browser", *args], capture_output=True, text=True, timeout=timeout).stdout)
    except (subprocess.TimeoutExpired, ValueError):
        return {}


def find(value, key):
    if isinstance(value, dict):
        if key in value:
            return value[key]
        value = list(value.values())
    if isinstance(value, list):
        for item in value:
            found = find(item, key)
            if found is not None:
                return found
    return None


def answer(tab, body):
    """The CLI's eval does not wait for a promise: start it, then read what it left."""
    cli(tab, "eval", "globalThis.__eval=null;(async()=>{try{globalThis.__eval=JSON.stringify(await(async()=>{" + body + "})())}catch(e){globalThis.__eval='{}'}})();1")
    for _ in range(10):
        value = find(cli(tab, "eval", "globalThis.__eval"), "value")
        if isinstance(value, str):
            return json.loads(value)
        time.sleep(0.3)
    return {}


def flags(path):
    """What the CLI's cookies leave out: SameSite and the partition. No value column is read."""
    rows = {}
    with sqlite3.connect(f"file:{path}?mode=ro&immutable=1", uri=True) as db:
        for name, host, where, same_site, top in db.execute("SELECT name, host_key, path, samesite, top_frame_site_key FROM cookies"):
            rows.setdefault((name, host, where), []).append((SAME_SITE.get(same_site), re.sub(r"^https?://", "", top)))
    return rows


def cookies(tab, site, known):
    out, seen = [], {}
    for c in find(cli(tab, "cookies", "get"), "cookies") or []:
        host = c["domain"].strip(".").lower()
        if host != site and not host.endswith("." + site):
            continue
        place = (c["name"], c["domain"], c["path"])
        rows = known.get(place) or [(None, "")]
        same_site, top = rows[min(seen.setdefault(place, 0), len(rows) - 1)]
        seen[place] += 1
        cookie = {"name": c["name"], "value": c["value"], "domain": c["domain"], "path": c["path"], "secure": c["secure"], "http_only": c["httpOnly"]}
        if c.get("expires") and not c.get("session_only"):
            cookie["expires_ms"] = int(c["expires"] * 1000)
        if same_site:
            cookie["same_site"] = same_site
        if top:
            cookie["partition"] = top
        out.append(cookie)
        if len(c["value"]) >= 12:
            with LOCK:
                SECRETS.add(c["value"])
    return out


def read(site, prelude, options, known):
    url = site["url"]
    domain = ".".join(url.split("/")[2].split(".")[-2:])
    tab = find(cli("profile", "open", url, "--profile", options.profile, "--pane", options.pane, "--background", "true"), "tab_id")
    if not tab:
        return {"error": "the tab did not open"}
    try:
        # The phone asks once the Mac has listed the tab.
        first = find(cli(tab, "eval", "JSON.stringify([location.href,document.readyState])"), "value")
        first = json.loads(first) if isinstance(first, str) else ["", "loading"]
        early = cookies(tab, domain, known)
        cli(tab, "wait", "--load-state", "complete", "--timeout-ms", "9000")
        time.sleep(options.settle)
        mac = answer(tab, prelude + site["signed_in"] + "return out")
        stored = find(cli(tab, "eval", STORAGE), "value")
        stored = json.loads(stored) if isinstance(stored, str) else {"url": url, "origin": "", "local": [], "session": []}
        with LOCK:
            SECRETS.update(v for area in ("local", "session") for _, v in stored[area] if v and len(v) >= 24)
        return {"domain": domain, "mac": mac, "early": early, "moving": first[1] != "complete" or first[0].rstrip("/") != url.rstrip("/"),
                "late": cookies(tab, domain, known), "stored": stored}
    finally:
        cli(tab, "close")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True)
    parser.add_argument("--cookies-db", required=True)
    parser.add_argument("--pane", required=True)
    parser.add_argument("--harness", action="append", required=True, metavar="VERSION=PATH")
    parser.add_argument("--only", default="")
    parser.add_argument("--settle", type=float, default=4)
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--json")
    options = parser.parse_args()
    spec = json.load(open(os.path.join(HERE, "sites.json")))
    only = {name.strip().lower() for name in options.only.split(",") if name.strip()}
    sites = [s for s in spec["sites"] if not only or s["name"].lower() in only]
    known = flags(options.cookies_db)
    with ThreadPoolExecutor(options.workers) as pool:
        got = dict(zip([s["name"] for s in sites], pool.map(lambda s: read(s, spec["prelude"], options, known), sites)))
    table = {}
    versions = [pair.partition("=")[::2] for pair in options.harness]
    batches = {label: [] for label, _ in versions}
    for site in sites:
        name, tab = site["name"], got[site["name"]]
        row = table[name] = {"mac": "error" if "error" in tab else "signed in" if tab["mac"].get("in") else "no session", "moving": tab.get("moving")}
        if row["mac"] != "signed in":
            continue
        stored = tab["stored"]
        row.update(cookies=len(tab["late"]), partitioned=sum("partition" in c for c in tab["late"]), localItems=len(stored["local"]), sessionItems=len(stored["session"]))
        for label, _ in versions:
            row[label] = {}
            job = {"url": site["url"], "probe": spec["prelude"] + site["signed_in"] + "return out", "settle": 7}
            whole = dict(site=tab["domain"], url=stored["url"], origin=stored["origin"], local=stored["local"], session=stored["session"])
            runs = {"at once": (dict(whole, cookies=tab["early"], page_moved=tab["moving"]), False),
                    "settled": (dict(whole, cookies=tab["late"]), False), "revisit": (dict(whole, cookies=tab["late"]), True)}
            for scenario, (given, preload) in runs.items():
                frame, why = export("before" if label == "before" else "after", **given)
                if frame is None:
                    row[label][scenario] = {"ok": False, "why": why}
                else:
                    batches[label].append({**job, "id": f"{name}\t{scenario}", "frame": base64.b64encode(frame).decode(), "preload": preload})
        batches[versions[0][0]].append({**job, "id": f"{name}\tcontrol"})

    def phone(pair):
        label, path = pair
        return label, subprocess.run([path], input="\n".join(map(json.dumps, batches[label])), capture_output=True, text=True, timeout=90).stdout

    with ThreadPoolExecutor(len(versions)) as pool:
        for label, out in pool.map(phone, versions):
            for line in out.splitlines():
                result = json.loads(line)
                name, scenario = result["id"].split("\t")
                page = result.get("probe") or {}
                verdict = {"ok": bool(page.get("in")), "page": page, "refused": result.get("refused", [])}
                for key in ("error", "loadError", "probeError"):
                    if key in result:
                        verdict["why"] = result[key]
                if scenario == "control":
                    table[name]["control"] = verdict
                    if verdict["ok"]:  # the check cannot tell signed in from signed out here
                        table[name]["mac"] = "no session"
                else:
                    table[name][label][scenario] = verdict
    for name, row in table.items():
        line = f"{name:18} mac: {row['mac']:10}"
        if row["mac"] == "signed in":
            line += f" control: {'IN?!' if row['control']['ok'] else 'out'}"
            for label, _ in versions:
                line += f"  {label}: " + ", ".join(f"{k} {'PASS' if v['ok'] else 'FAIL'}" for k, v in sorted(row[label].items()))
        print(say(line))
    if options.json:
        with open(options.json, "w") as file:
            file.write(say(json.dumps(table, indent=1)))


if __name__ == "__main__":
    main()
