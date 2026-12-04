#!/usr/bin/env python3
"""cmux-api production Workers Logs for one UTC window, stored only in private HQ.

An agent asking why production refused something (prod 2026-11-11: `cmux auth token` refused the app's own
team as "not a member") reads the Worker's own diagnostic lines here instead of asking a person for a dashboard.

The run log is PUBLIC: stdout contains only row_count and a private HQ comment pointer. A run's rows are
comments on the UTC day's one store issue, filed closed, so runs mint no HQ issues and never fill its open list.
The private payload still uses default-deny projection:
- A Worker console line is printed only when its `msg` is, exactly, one of PUBLIC_MSGS: constant diagnostic
  ids the Worker itself writes. Any other msg is dropped and only counted. That drops every tenant-written line
  (automation `ctx.log`, automation tail logs and exceptions, which carry `source`/`run`/`automation`) and every
  serialized object, whatever it holds.
- Only typed fields of a printed line survive (PUBLIC_FIELDS): small ints, short lowercase tokens, and ids.
  Ids (team, user, an id-like token or path segment) print only as `h:` plus a sha256 prefix, for correlation.
- Per request: time, kind, outcome, method, status, and the path; a segment prints as is only when it is a fixed
  route word (ROUTE_SEGMENTS), every other segment prints hashed.
- Never a header, body, query string, free-text error, email, IP, token, or the event's own key names.
- Account scope is required and matches parsed team/account fields exactly before any counting or projection.
  Missing, malformed or conflicting identities are dropped. A URL or search term never proves ownership.
- Account and needles are read from the dispatch event file, never from the environment (step env is echoed in the log),
  and print hashed. They filter the public rows only (never raw event text), and the header says only whether
  any row was kept (`kept_any`), so a dispatcher can't use the run to probe for text.

  python3 -I cmux-api-prod-logs.py --from 2026-11-11T13:20:00Z --account team_x --minutes 30 [--needles "/auth/"] < token

stdin: one line, a Cloudflare API token that may read Workers observability. Never printed.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ACCOUNT = "0c1675e0def6de1ab3a50a4e17dc5656"
SERVICE = "cmux-api"
# cmux-api-staging is the same Worker in the same account (backend/apps/api/wrangler.jsonc env.staging). Staging
# 2026-11-29: the TeamDO step lines ("personal tenant read step slow/failed", cmux#67607) that name a staging create's
# "tenant read did not answer" (11:36Z, hq#41915) had no reader at all: this one read only the production Worker.
SERVICES = (SERVICE, "cmux-api-staging")
PAGES = 20
MAX_ROWS = 2000
HQ_REPO = "manaflow-ai/cmuxterm-hq"
PRIVATE_PART_CHARS = 50_000
STORE_TITLE = "Worker diagnostic rows"
STORE_COMMENTS = 2000  # rotate the day store well before GitHub's per-issue comment ceiling
NEEDLE_OK = re.compile(r"^[A-Za-z0-9_./ :-]{3,80}$")

# Exact msg ids, constant strings the cmux-api Worker writes in backend/apps/api/src. Add one only when it is a
# literal written by our code (never an interpolated or tenant string). Anything not here is never printed.
PUBLIC_MSGS = frozenset({
    "account index remove failed",
    "alarm time not finite",
    "approval answer ignored",
    "approval post failed",
    "attachment drop failed",
    "attachment multipart abort failed",
    "bedrock_body.view_mark_skipped",
    "billing.levels.meter_failed",
    "billing.team_mode.read",
    "billing.usage_sync",
    "billing.usage_sync.failed",
    "billing.usage_sync.refused",
    "billing.usage_sync.run_failed",
    "billing.usage_sync.skipped",
    "billing.usage_sync.truncated",
    "chief job not delivered",
    "chief job schedule not deleted",
    "chief jobs event not delivered",
    "chief.slack.automation_delivery_failed",
    "chief.slack.outbound_failed",
    "chief_brain.compact_call",
    "chief_brain.compactor_failed",
    "chief_brain.drain_failed",
    "chief_brain.memory_resume_failed",
    "chief_brain.paid_model_refused",
    "chief_brain.pi_pruned",
    "chief_brain.pi_report",
    "chief_brain.settle_timeout",
    "chief_brain.spawn_child_deleted",
    "chief_brain.spawn_child_failed",
    "chief_brain.spawn_report_refused",
    "chief_brain.spawn_report_retry",
    "chief_brain.spawn_start_failed",
    "chief_brain.steer_failed",
    "chief_brain.thinking_open_turn_mismatch",
    "chief_brain.thinking_stripped",
    "chief_brain.turn_failed",
    "chief_brain.turn_refused",
    "chief_brain.wake_dropped",
    "chief_brain.wake_failed",
    "chief_brain.wake_retry",
    "chief_cc.model_retry",
    "chief_cc.start_failed",
    "chief_cc.turn_ended_early",
    "chief_d.compact_call",
    "chief_d.compactor_failed",
    "chief_d.intent_failed",
    "chief_d.memory_imported",
    "chief_d.paid_model_refused",
    "chief_d.pi_report",
    "chief_d.post_refused",
    "chief_d.watch_failed",
    "chief_opencode.drain_failed",
    "chief_opencode.wake_failed",
    "chief_slack.delivery_failed",
    "chief_slack.delivery_unconfigured",
    "cloud grant carry failed",
    "cloud grant of a deleted team carried",
    "cloud.vm_plan.paid_read_failed",
    "cloud.vm_plan.read_failed",
    "connection system op refused",
    "conversation wake step failed",
    "credits.autoreload",
    "credits.autoreload_failed",
    "credits.billing_unavailable",
    "credits.checkout_failed",
    "credits.dogfood_entry_invalid",
    "credits.mirror",
    "credits.mirror_customer_conflict",
    "credits.mirror_failed",
    "credits.mirror_opening",
    "credits.return_not_granted",
    "credits.topup",
    "credits.webhook_live_refused",
    "deferred delivery dropped: too many waiting",
    "domain re-check failed",
    "egress count lost",
    "external op failed",
    "feed.push.failed",
    "feed.push.sent",
    "feed.push.skipped",
    "feed.sweep",
    "github disconnect token revoke failed",
    "github token revocation drain failed",
    "github token revoke: the ledger row does not open",
    "github.token.minted",
    "gmail fallback read failed",
    "gmail push pull failed",
    "gmail watch renewal failed",
    "gmail watch start failed",
    "gmail watch stop failed for good",
    "google pubsub: undecodable notification",
    "grant check",
    "hand.agent_outcome_dropped",
    "hand.sandbox_provider_unknown",
    "hand.sandbox_sweep",
    "hand.sandbox_sweep.failed",
    "handoffs.index_put_failed",
    "handoffs.route_failed",
    "home address link failed",
    "home invite send",
    "home.health.check_in_failed",
    "home.push.failed",
    "home.push.presence_failed",
    "host replica drop failed",
    "inference.budget.alert",
    "inference.cost_over_bound",
    "inference.free.attest_refused",
    "inference.free.granted",
    "inference.plan.read_failed",
    "inference.request",
    "inference.reservation.expired",
    "inference.settle_failed",
    "inference.workers_ai.error",
    "install certificate revocation refused",
    "lock notice to TeamDO failed",
    "member cleanup failed",
    "member_left ignored",
    "model_gateway.compactor_settle_failed",
    "model_gateway.dropped",
    "model_gateway.settle_failed",
    "model_gateway.upstream_refused",
    "outbox dead letters replayed",
    "outbox delivery failed",
    "outbox row dead-lettered",
    "outbox row skipped: no projection",
    "owner unreachable",
    "owner wake failed",
    "pair.machine_join.mint_failed",
    "pair.machine_join.refused",
    "pair.machine_revoke.failed",
    "personal tenant read step failed",
    "personal tenant read step slow",
    "personal vm api tenant not ready",
    "plan.checkout_failed",
    "platform.forward.failed",
    "platform.forward.unbound",
    "projection.read.probe_failed",
    "provider revocation failed",
    "provider revocation gave up",
    "provider revocation skipped: no INTEGRATIONS_KEK",
    "provider revocation skipped: the grant is still used by another connection",
    "revocation drain failed",
    "run policy pull failed",
    "run policy push to SchedulerDO failed",
    "scheduler step failed",
    "security mail dropped",
    "server install revocation failed",
    "server install revocation refused",
    "server machine revocation failed",
    "sign-in policy unreachable",
    "socket frame failed",
    "socket registry refused an owner",
    "ssh ca op failed",
    "sso gate unreachable",
    "sso sign-in audit refused",
    "sso sign-in failed at Stack",
    "stack member removal failed",
    "stack team sync abandoned",
    "stack webhook",
    "stack webhook lookup failed",
    "stop claim finish failed",
    "synced a stack team",
    "stack teams unreadable",
    "stack team sync failed",
    "stack team sync rejected; ended",
    "stack team still missing after re-checks; dropped",
    "team list membership unreachable",
    "system op refused",
    "team journal full",
    "team selection unreachable",
    "team ssh krl notice failed",
    "team vm bind pass failed",
    "team vm deleted",
    "team vm export stream failed",
    "team vm ledger name held by another VM",
    "team vm ledger name holds another id",
    "team vm prefix report",
    "team vm provider call failed",
    "team vm retire sync failed",
    "team vm retired pause failed",
    "team vm taint audit refused",
    "terminate refused",
    "text chief inbound",
    "text chief reply",
    "text chief route",
    "text chief send",
    "usage records refused",
    "user wake step failed",
})

INT = "int"
TOKEN = "token"
ID = "id"
# Typed fields a printed line may keep; everything else on the line is dropped.
PUBLIC_FIELDS = {"team": ID, "user": ID, "outcome": TOKEN, "code": TOKEN, "type": TOKEN, "step": TOKEN, "op": TOKEN,
                 "fails": INT, "attempts": INT, "status": INT, "ms": INT}
# Keys only tenant-written lines carry (automation-caps.ts log, automation-tail.ts): such a line is dropped whole.
TENANT_KEYS = ("source", "run", "automation", "attrs")
TOKEN_OK = re.compile(r"^[a-z][a-z0-9_.:-]{0,47}$")
ID_OK = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
# A token that is really an id: a known id prefix, or a run of 8+ digits/hex.
ID_LIKE = re.compile(r"^(?:team|user|usr|org|member|inv|run|vm|ws|tok|key|sess)_|[0-9a-f]{8,}|\d{6,}", re.I)
# Fixed route words: static segments of the path literals in backend/apps/api/src. A path segment prints as is
# only when it is one of these (or v1, v2, ...); any other segment, a request's own words included, prints hashed.
ROUTE_SEGMENTS = frozenset({
    "abandoned", "acpmux", "admin", "api", "attachments", "attest", "auth", "automation", "begin", "billing", "bind",
    "brain-impl", "by-key", "callback", "card", "carrier", "challenge", "chat", "checkout", "chief-cc", "chief-job",
    "chief-opencode", "chiefs", "claude-david", "clear", "client-config", "client-session", "cloud", "cmux.vcf",
    "commit", "complete", "completions", "content", "conv", "count_tokens", "credits", "customers", "defaults",
    "devices", "discover", "entries", "exec", "export", "fault", "files", "free", "github", "github-actions",
    "google", "grants", "hands", "harness-login-copy", "home", "hooks", "host", "identity", "inference",
    "integrations", "intent", "internal", "invite", "invites", "keyset", "levels", "machines", "meshes", "messages",
    "meter_events", "model-gateway", "models", "multipart", "mux", "network", "notes", "openapi.json", "ops",
    "outbox", "overlay-policy", "overlay-server-codes", "overlay-servers", "pair", "pair-codes", "payment_intents",
    "plan", "policy", "prefix-report", "presence-key", "preview", "pubsub", "read", "reconcile", "redeem",
    "registry", "replay", "retire", "sandboxes", "sendblue", "sessions", "signed", "socket", "sso", "stack", "start",
    "stat", "status", "stripe", "subscription_items", "subscriptions", "summary", "sync", "target", "team-mode",
    "team-vm", "ticket", "token", "topup", "trajectories", "upload", "upstash", "url", "v1", "vm-creations", "vms",
    "wait", "wire",
})
VERSION_SEGMENT = re.compile(r"^v\d{1,2}$")
METHODS = frozenset({"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"})


def tag(value):
    """A short sha256 prefix: the same id gives the same tag, so rows correlate without printing the id."""
    return "h:" + hashlib.sha256(str(value).encode()).hexdigest()[:12]


def typed(kind, v):
    if kind == INT:
        return v if isinstance(v, int) and not isinstance(v, bool) and 0 <= v < 1_000_000 else None
    if not isinstance(v, str):
        return None
    if kind == ID:
        return tag(v) if ID_OK.match(v) else None
    if not TOKEN_OK.match(v):
        return None
    return tag(v) if ID_LIKE.search(v) else v


def public_path(url):
    if not isinstance(url, str):
        return None
    m = re.match(r"^[a-z]+://[^/?#]+(/[^?#]*)", url)
    path = m.group(1) if m else url.split("?")[0].split("#")[0]
    if not path.startswith("/"):
        return None
    segs = path.split("/")[1:][:12]
    return "/" + "/".join(s if not s or s in ROUTE_SEGMENTS or VERSION_SEGMENT.match(s) else tag(s) for s in segs)


def dig(o, *path):
    for k in path:
        if not isinstance(o, dict):
            return None
        o = o.get(k)
    return o


def console_line(e):
    """The event's Worker JSON console line, if it has one."""
    for cand in (dig(e, "$metadata", "message"), dig(e, "message"), dig(e, "source")):
        j = cand
        if isinstance(cand, str):
            try:
                j = json.loads(cand)
            except ValueError:
                continue
        if isinstance(j, dict) and "msg" in j:
            return j
    return None


# A field whose value is a reply's outcome or reason (free text in principle) prints only as one of these fixed
# literals, or "reject" for a `reject:<code>`, else "other": "synced a stack team" logs reply.outcome or reply.reason
# (stack-team-heal.ts, from team-stack-sync.ts).
STACK_SYNC_OUTCOMES = frozenset({
    "duplicate", "queued", "stack_server_not_configured", "team_deleted", "team_delete_pending",
    "team_delete_unconfirmed",
    "team_missing_recheck", "team_missing_dropped", "vm_personal_tenant_ignored", "vm_personal_tenant_marked",
    "anonymous_team_ignored",
    "team_mirrored", "member_present", "member_absent", "member_anonymous", "member_anonymous_removed",
})
# PersonalTenantStep in backend/apps/api/src/team-vm-api-personal-solo.ts; camelCase, so TOKEN would drop it.
PERSONAL_TENANT_STEPS = frozenset({"stackUser", "mirrorState", "stackMembers"})
ENUM_FIELDS = {("synced a stack team", "outcome"): STACK_SYNC_OUTCOMES,
               ("personal tenant read step slow", "step"): PERSONAL_TENANT_STEPS,
               ("personal tenant read step failed", "step"): PERSONAL_TENANT_STEPS}


def enum_value(allowed, v):
    if isinstance(v, str) and v in allowed:
        return v
    if isinstance(v, str) and v.startswith("reject:"):
        return "reject"
    return "other"


def public_log(j):
    """(fields, why) for a console line: fields only for an allowlisted Worker msg, else None and the drop reason."""
    if any(k in j for k in TENANT_KEYS):
        return None, "tenant"
    msg = j.get("msg")
    if not isinstance(msg, str) or msg not in PUBLIC_MSGS:
        return None, "unlisted"
    out = {"msg": msg}
    for k, kind in PUBLIC_FIELDS.items():
        if k in j:
            allowed = ENUM_FIELDS.get((msg, k))
            v = enum_value(allowed, j[k]) if allowed is not None else typed(kind, j[k])
            if v is not None:
                out[k] = v
    if "error" in j:
        out["error"] = True
    return out, None


def line(e, counts=None):
    """One public row for an event. Only typed, allowlisted values; never raw event text."""
    counts = counts if counts is not None else {}
    ts = dig(e, "timestamp") or dig(e, "$metadata", "timestamp")
    ts = ts if isinstance(ts, (int, float)) and not isinstance(ts, bool) else 0
    when = datetime.datetime.fromtimestamp(ts / 1000, datetime.timezone.utc).strftime("%H:%M:%S.%f")[:-4] + "Z" if ts else "?"
    rec = {"_ts": ts, "t": when}
    for k, v in (("kind", dig(e, "$metadata", "type") or dig(e, "$workers", "eventType")),
                 ("outcome", dig(e, "$workers", "outcome")), ("entry", dig(e, "$workers", "entrypoint"))):
        v = typed(TOKEN, v)
        if v is not None:
            rec[k] = v
    ev = dig(e, "$workers", "event")
    req = dig(ev, "request")
    if isinstance(req, dict):
        if req.get("method") in METHODS:
            rec["method"] = req["method"]
        p = public_path(req.get("url"))
        if p:
            rec["path"] = p
    status = typed(INT, dig(ev, "response", "status"))
    if status is not None:
        rec["status"] = status
    j = console_line(e)
    if j is not None:
        log, why = public_log(j)
        if log is not None:
            rec["log"] = log
        else:
            counts[f"logs_dropped_{why}"] = counts.get(f"logs_dropped_{why}", 0) + 1
    return rec


def matches(row, needles):
    """A needle matches only what is published: the row's text, or the hash tag the row prints for an id."""
    text = json.dumps(row)
    return any(n in text or tag(n) in text for n in needles)


def unique_identity_fields(pairs):
    """Reject ambiguous JSON identities instead of silently using the last occurrence."""
    result = {}
    for key, value in pairs:
        if key in ("team", "account") and key in result:
            raise ValueError("duplicate identity")
        result[key] = value
    return result


def belongs_to_account(event, account):
    """Only parsed identity fields establish scope; all supplied identities must agree.

    Check each console source, including conflicting copies, before public_log can drop
    fields. A request path, free text, or a user id on a team log is not a team identity.
    """
    if not isinstance(account, str) or not ID_OK.fullmatch(account):
        return False
    identities = []
    for candidate in (event, dig(event, "$metadata", "message"),
                      dig(event, "message"), dig(event, "source")):
        if isinstance(candidate, str):
            try:
                candidate = json.loads(candidate, object_pairs_hook=unique_identity_fields)
            except ValueError:
                return False
        if isinstance(candidate, dict):
            identities.extend(candidate[key] for key in ("team", "account") if key in candidate)
    return bool(identities) and all(isinstance(value, str) and value == account for value in identities)


def publish(events, needles, account=None):
    """(header, rows) for the public log. Needles filter the public rows, never raw event text, so a dispatcher can't
    probe for tenant text; and the header says only whether any row was kept, not how many."""
    if not needles:
        raise ValueError("needles: at least one search term is required")
    events = [event for event in events if belongs_to_account(event, account)]
    counts = {}
    rows = [line(e, counts) for e in events]
    rows.sort(key=lambda r: r.pop("_ts", 0))
    if needles:
        rows = [r for r in rows if matches(r, needles)]
    head = {"needles": [tag(n) for n in needles], "events_in_window": len(events), "kept_any": bool(rows),
            "rows_cut": len(rows) > MAX_ROWS, **counts}
    return head, rows[:MAX_ROWS]


def query(token, frm, to, offset=None, service=SERVICE):
    body = {"queryId": f"cmux-api-prod-logs-{int(time.time())}", "timeframe": {"from": frm, "to": to}, "view": "events", "limit": 1000,
            "parameters": {"filters": [{"key": "$metadata.service", "operation": "eq", "type": "string", "value": service}]}}
    if offset:
        body["offset"] = offset
    req = urllib.request.Request(f"https://api.cloudflare.com/client/v4/accounts/{ACCOUNT}/workers/observability/telemetry/query",
                                 data=json.dumps(body).encode(), method="POST",
                                 headers={"authorization": f"Bearer {token}", "content-type": "application/json", "user-agent": "cmux-api-prod-logs/2"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        # The refusal body is not printed: only the status.
        sys.exit(f"telemetry query refused: HTTP {e.code}")


def event_input(path, key):
    try:
        with open(path) as f:
            v = dig(json.load(f), "inputs", key)
    except (OSError, ValueError):
        return ""
    return v if isinstance(v, str) else ""


def event_needles(path):
    return event_input(path, "needles")


def hq_request(token, method, suffix="", data=None):
    """Private destination only; never expose an HTTP response/error body in the public log."""
    request = urllib.request.Request(
        f"https://api.github.com/repos/{HQ_REPO}{suffix}",
        data=json.dumps(data).encode() if data is not None else None, method=method,
        headers={"authorization": f"Bearer {token}", "accept": "application/vnd.github+json",
                 "content-type": "application/json", "user-agent": "cmux-private-worker-logs"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        sys.exit(f"private log store refused: HTTP {error.code}{refusal_why(error.headers)}")
    except (OSError, ValueError):
        sys.exit("private log store unavailable or returned invalid JSON")


def refusal_why(headers):
    """Name a rate-limit refusal from GitHub's own quota headers (counts and times, never the body or token)."""
    get = (lambda k: (headers.get(k) or "").strip()) if headers is not None else (lambda k: "")
    remaining, resource, reset, retry = (get(k) for k in (
        "x-ratelimit-remaining", "x-ratelimit-resource", "x-ratelimit-reset", "retry-after"))
    parts = [f"{k}={v}" for k, v in (("remaining", remaining), ("resource", resource), ("reset", reset),
                                      ("retry_after", retry)) if v and len(v) <= 32 and v.replace("_", "").isalnum()]
    if not parts:
        return ""
    kind = "rate limited" if remaining == "0" or retry else "not rate limited"
    return f" ({kind}: {' '.join(parts)})"


def private_destination():
    """Verify the existing HQ-only token and private repository before querying Workers Logs."""
    token = os.environ.get("HQ_GH_TOKEN", "").strip()
    if not token:
        sys.exit("private log store credential unavailable; nothing queried")
    repo = hq_request(token, "GET")
    if not isinstance(repo, dict) or repo.get("private") is not True or repo.get("full_name") != HQ_REPO:
        sys.exit("private log store is not the expected private repository; nothing queried")
    return token


def hq_search(token, query):
    """GitHub issue search scoped to HQ (the store's day issue lookup); never exposes a response body."""
    request = urllib.request.Request(
        "https://api.github.com/search/issues?" + urllib.parse.urlencode({"q": query, "per_page": 30}),
        headers={"authorization": f"Bearer {token}", "accept": "application/vnd.github+json",
                 "user-agent": "cmux-private-worker-logs"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        sys.exit(f"private log store refused: HTTP {error.code}{refusal_why(error.headers)}")
    except (OSError, ValueError):
        sys.exit("private log store unavailable or returned invalid JSON")


def receipt_id(receipt, key):
    value = receipt.get(key) if isinstance(receipt, dict) else None
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else None


def day_store(token, day):
    """The day's store issue: every run that UTC day posts its parts as comments there.

    hq 2026-11-29: one issue per run was 58% of the day's new HQ issues (173 of 300 sampled), 524 open; cmux#68963
    filed them closed, which still minted an issue per run. Now a day is one issue, filed closed, rotated to
    "(2)", "(3)" past STORE_COMMENTS comments. A lookup that misses (search lag) makes a second issue for the
    day at worst, never a lost row.
    """
    base = f"{STORE_TITLE}: {day}"
    found = hq_search(token, f'repo:{HQ_REPO} is:issue in:title "{base}"')
    items = found.get("items") if isinstance(found, dict) else None
    best, taken = None, 0
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict) or receipt_id(item, "number") is None:
            continue
        title = str(item.get("title") or "")
        m = re.fullmatch(re.escape(base) + r"(?: \((\d+)\))?", title)
        if not m:
            continue
        seq = int(m.group(1) or 1)
        taken = max(taken, seq)
        if int(item.get("comments") or 0) < STORE_COMMENTS and (best is None or seq > best[0]):
            best = (seq, item["number"])
    if best is not None and best[0] == taken:
        return best[1]
    title = base if taken == 0 else f"{base} ({taken + 1})"
    created = hq_request(token, "POST", "/issues", {"title": title, "body": (
        "Private Worker diagnostic rows for one UTC day: each run's parts are comments here, and each run's "
        "public pointer names its first part. Filed closed so HQ's open list stays for work "
        "(scripts/cmux-next/cmux-api-prod-logs.py).")})
    number = receipt_id(created, "number")
    if number is None:
        sys.exit("private log store did not return an issue receipt")
    close_record(token, number)
    return number


def private_upload(token, header, rows):
    """Keep bounded JSON parts as comments on the day's private store issue; return a pointer to the run's first
    part only after every write succeeds."""
    lines = [json.dumps({"header": header}, separators=(",", ":"))]
    lines.extend(json.dumps(row, separators=(",", ":")) for row in rows)
    parts, current = [], ""
    for line in lines:
        if len(line) > PRIVATE_PART_CHARS:
            sys.exit("private log row exceeds storage limit")
        if len(current) + len(line) + 1 > PRIVATE_PART_CHARS:
            parts.append(current)
            current = ""
        current += line + "\n"
    if current:
        parts.append(current)
    run = os.environ.get("GITHUB_RUN_ID", "manual")
    run = run if re.fullmatch(r"[0-9]{1,20}", run) else "manual"
    number = day_store(token, datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d"))
    first = None
    for index, part in enumerate(parts):
        body = f"Private diagnostic rows: run {run}, part {index + 1}/{len(parts)}.\n\n```jsonl\n{part}```"
        comment = receipt_id(hq_request(token, "POST", f"/issues/{number}/comments", {"body": body}), "id")
        if comment is None:
            sys.exit("private log store did not return a comment receipt")
        first = first or comment
    return f"https://github.com/{HQ_REPO}/issues/{number}#issuecomment-{first}"


def close_record(token, number):
    """File the store closed: the pointer still reads it, but HQ's open issue list stays for work.
    A refused close still returns (it names only the HTTP status on stderr) rather than hide stored rows."""
    try:
        closed = hq_request(token, "PATCH", f"/issues/{number}", {"state": "closed", "state_reason": "completed"})
    except SystemExit as refused:
        print(f"private log record left open: {refused}", file=sys.stderr)
        return False
    if not isinstance(closed, dict) or closed.get("state") != "closed":
        print("private log record left open: no closed receipt", file=sys.stderr)
        return False
    return True


def main():
    if os.environ.get("GITHUB_EVENT_NAME") not in (None, "workflow_dispatch"):
        sys.exit("logs: only workflow_dispatch may query")
    ap = argparse.ArgumentParser()
    ap.add_argument("--from", dest="frm", required=False, help="UTC start, e.g. 2026-11-11T13:20:00Z")
    ap.add_argument("--minutes", type=int, default=30)
    ap.add_argument("--needles", default="")
    ap.add_argument("--needles-from-event", default="", help="read inputs.needles from this workflow event file")
    ap.add_argument("--account", default="", help="exact parsed team/account id; required")
    ap.add_argument("--service", default="", help="one of SERVICES (default cmux-api); or inputs.service")
    ap.add_argument("--private-json", default="", help="store a pre-filtered private JSON object through the existing HQ route")
    args = ap.parse_args()
    if args.private_json:
        private_token = private_destination()
        try:
            with open(args.private_json) as stream:
                payload = json.load(stream)
        except (OSError, ValueError):
            sys.exit("private rows: invalid JSON input")
        if not isinstance(payload, dict) or not isinstance(payload.get("header"), dict) or not isinstance(payload.get("rows"), list):
            sys.exit("private rows: expected {header: object, rows: array}")
        rows = [row for row in payload["rows"] if isinstance(row, dict)]
        if len(rows) != len(payload["rows"]):
            sys.exit("private rows: every row must be an object")
        header = dict(payload["header"])
        if "failures" in payload:
            failures = payload["failures"]
            if not isinstance(failures, list) or any(not isinstance(row, dict) for row in failures):
                sys.exit("private rows: failures must be an array of objects")
            header["failures"] = failures
        pointer = private_upload(private_token, header, rows)
        print(json.dumps({"row_count": len(rows), "pointer": pointer}))
        return 0
    if not args.frm:
        sys.exit("logs: --from is required")
    service = args.service or (event_input(args.needles_from_event, "service") if args.needles_from_event else "") or SERVICE
    if service not in SERVICES:
        sys.exit("service: one of " + ", ".join(SERVICES))
    account = args.account or (event_input(args.needles_from_event, "account") if args.needles_from_event else "")
    if not ID_OK.fullmatch(account):
        sys.exit("account: an exact team/account id is required")
    raw = args.needles or (event_needles(args.needles_from_event) if args.needles_from_event else "")
    needles = [n.strip() for n in raw.split(",") if n.strip()]
    if not needles:
        sys.exit("needles: at least one search term is required")
    if any(not NEEDLE_OK.match(n) for n in needles):
        sys.exit("needles: each 3-80 chars of letters, digits, _ . / : - and space")
    start = datetime.datetime.strptime(args.frm, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    minutes = max(1, min(60, args.minutes))
    frm = int(start.timestamp() * 1000)
    to = frm + minutes * 60_000
    private_token = private_destination()
    token = sys.stdin.readline().strip()
    events, offset, pages, complete = [], None, 0, False
    while pages < PAGES:
        got = dig(query(token, frm, to, offset, service), "result", "events", "events") or []
        events += got
        pages += 1
        if len(got) < 1000:
            complete = True
            break
        offset = dig(got[-1], "$metadata", "id")
        if not offset:
            complete = True
            break
    head, rows = publish(events, needles, account=account)
    pointer = private_upload(private_token, {
        "service": service, "account": tag(account), "window_utc": [args.frm, minutes],
        "truncated": not complete, **head}, rows)
    print(json.dumps({"row_count": len(rows), "pointer": pointer}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
