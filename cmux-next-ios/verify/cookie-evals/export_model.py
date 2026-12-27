"""The Mac's half of a sign-in hand-off as the evals model it: MobileSiteDataExporter and site_data::package.

`before` is feat-cmux-next at c32360e38a00, `after` is this change. The code itself is tested where it lives
(MobileSiteDataExporterTests, site_data_tests.rs); test_export_model.py runs the same cases through this model.
"""
import json, time

CAP = 2 * 1024 * 1024
BUDGET = 1024 * 1024


def on_site(domain, site):
    host = domain.strip(".").lower()
    return host == site or host.endswith("." + site)


def size(item):
    return len(item[0].encode()) + len(item[1].encode())


def export(version, *, cookies, site, url, origin="", local=(), session=(), page_moved=False, now_ms=None):
    """(frame, None), or (None, why nothing goes). `cookies`: the frame's fields, plus `partition` (a site) if any."""
    now = now_ms or int(time.time() * 1000)
    local, session = list(local), list(session)
    if version == "before":
        if page_moved:
            return None, "the page was loading or had moved: everything refused"
        if len(local) > 1000 or sum(map(size, local)) > CAP:
            return None, "page storage over the cap: everything refused"
        session = []
    else:
        if page_moved:
            local, session = [], []
        left = BUDGET
        fitted = []
        for area in (session, local):
            kept = []
            for item in sorted(area, key=size):
                if size(item) > left:
                    break
                left -= size(item)
                kept.append(item)
            fitted.append(kept)
        session, local = fitted
    kept = []
    for cookie in cookies:
        cookie = dict(cookie)
        partition = cookie.pop("partition", None)
        if not on_site(cookie["domain"], site) or cookie.get("expires_ms", now + 1) <= now:
            continue
        if version == "after":
            if partition is not None and partition != site:
                continue
            same = [k for k in kept if all(k[0][f] == cookie[f] for f in ("name", "domain", "path"))]
            if same:
                if same[0][1] is not None and partition is None:
                    kept[kept.index(same[0])] = (cookie, partition)
                continue
        kept.append((cookie, partition))
    frame = {"v": 1, "site": site, "url": url, "handed_at_ms": now, "cookies": [c for c, _ in kept],
             "local_storage": [{"origin": origin, "items": local}] if local else []}
    if session:
        frame["session_storage"] = [{"origin": origin, "items": session}]
    data = json.dumps(frame, separators=(",", ":")).encode()
    if len(data) > CAP:
        if version == "before" or not kept:
            return None, "the hand-off's line over 2 MiB: everything refused"
        frame["local_storage"] = []
        frame.pop("session_storage", None)
        data = json.dumps(frame, separators=(",", ":")).encode()
    return data, None
