// The web client's own routes (cmuxterm-hq docs/rfd/0083-cmux-web-client.md, Deeplinks): the page's
// path, read the way cmux-tui/crates/cmux-web-route (route.rs) reads it. That crate is the grammar;
// this is the page's copy of its path forms only, held to it by the shared vectors
// (schemas/deeplinks/web-routes.json, test/web-host-route.test.ts), until the web client's wasm
// (cmux-remote-web) carries the crate itself.
//
// - `/m/<machine>/agent/<harness>/<session>[?message=<id>]`
// - `/m/<machine>/ws/<ws_ id>`
// - `/deeplink/agent?harness=&session=[&host=&machine=&message=]`
//
// A route is an address and never runs anything: of a query only `message` is read.

export type WebMachine = { id: string } | { name: string };

export type WebRoute =
  | { kind: "agent"; machine?: WebMachine; harness: string; session: string; message?: string }
  | { kind: "workspace"; machine?: WebMachine; workspace: string };

/// RouteError::code in route.rs.
export type WebRouteError = "not-a-route" | "machine" | "harness" | "session" | "workspace" | "link";

export type WebRouteResult = { ok: true; route: WebRoute } | { ok: false; error: WebRouteError };

const HARNESS = /^[a-z0-9-]{1,64}$/;
const SESSION = /^(?!\.+$)[A-Za-z0-9._:-]{1,256}$/;
const NAME = /^(?!\.+$)[A-Za-z0-9._-]{1,64}$/;
const MESSAGE = /^(?!\.+$)[A-Za-z0-9._-]{1,200}$/;
const MACHINE_ID = /^machine_[0-9a-f]{32}$/;
const WORKSPACE = /^ws_[0-9a-f]{32}$/;
const MAX_ADDRESS = 2048;

/// Percent-decoding that refuses a bad escape or bytes that are not UTF-8, as route.rs's.
function decode(value: string): string | undefined {
  if (value.indexOf("%") === -1) return value;
  try {
    return decodeURIComponent(value);
  } catch {
    return undefined;
  }
}

/// `key=value` pairs of a query, each decoded; `&amp;` read as `&` (a link copied from HTML).
function decodeSlice(source: string, start: number, end: number): string | undefined {
  const slice = source.slice(start, end);
  return decode(slice);
}

function keyMatches(query: string, start: number, end: number, target: string): boolean {
  const pct = query.indexOf("%", start);
  if (pct === -1 || pct >= end) {
    return end - start === target.length && query.startsWith(target, start);
  }
  return decodeSlice(query, start, end) === target;
}

function nextQueryPos(query: string, amp: number): number {
  return query.startsWith("amp;", amp + 1) ? amp + 5 : amp + 1;
}

/// The one value of `key`, when the query carries it once and `pattern` takes it.
function single(query: string, key: string, pattern: RegExp): string | undefined {
  const len = query.length;
  if (len === 0) return undefined;
  let count = 0;
  let valStart = 0;
  let valEnd = 0;
  let pos = 0;
  while (pos < len) {
    const amp = query.indexOf("&", pos);
    const end = amp < 0 ? len : amp;
    if (end > pos) {
      const eq = query.indexOf("=", pos);
      const hasEq = eq >= 0 && eq < end;
      const keyEnd = hasEq ? eq : end;
      if (keyMatches(query, pos, keyEnd, key)) {
        count += 1;
        if (count > 1) return undefined;
        valStart = hasEq ? eq + 1 : end;
        valEnd = end;
      }
    }
    if (amp < 0) break;
    pos = nextQueryPos(query, amp);
  }
  if (count !== 1) return undefined;
  const value = valStart === valEnd ? "" : decodeSlice(query, valStart, valEnd);
  return value !== undefined && pattern.test(value) ? value : undefined;
}

function machineSegment(raw: string): WebMachine | undefined {
  const value = decode(raw);
  if (value === undefined) return undefined;
  if (value.startsWith("machine_")) return MACHINE_ID.test(value) ? { id: value } : undefined;
  return NAME.test(value) ? { name: value } : undefined;
}

/// The agent link page's query (schemas/deeplinks/agent-link.json): harness and session once
/// each, the machine id over the host, and the message.
function agentLink(query: string): WebRouteResult {
  const len = query.length;
  let harnessCount = 0;
  let harnessStart = 0;
  let harnessEnd = 0;
  let sessionCount = 0;
  let sessionStart = 0;
  let sessionEnd = 0;
  let machineCount = 0;
  let machineStart = 0;
  let machineEnd = 0;
  let hostCount = 0;
  let hostStart = 0;
  let hostEnd = 0;
  let messageCount = 0;
  let messageStart = 0;
  let messageEnd = 0;
  let pos = 0;
  while (pos < len) {
    const amp = query.indexOf("&", pos);
    const end = amp < 0 ? len : amp;
    if (end > pos) {
      const eq = query.indexOf("=", pos);
      const hasEq = eq >= 0 && eq < end;
      const keyEnd = hasEq ? eq : end;
      const valStart = hasEq ? eq + 1 : end;
      const pct = query.indexOf("%", pos);
      let key: string | undefined;
      if (pct === -1 || pct >= keyEnd) {
        const kLen = keyEnd - pos;
        if (kLen === 7) {
          if (query.startsWith("harness", pos)) key = "harness";
          else if (query.startsWith("session", pos)) key = "session";
          else if (query.startsWith("machine", pos)) key = "machine";
          else if (query.startsWith("message", pos)) key = "message";
        } else if (kLen === 4 && query.startsWith("host", pos)) {
          key = "host";
        }
      } else {
        key = decodeSlice(query, pos, keyEnd);
      }
      if (key === "harness") {
        harnessCount += 1;
        harnessStart = valStart;
        harnessEnd = end;
      } else if (key === "session") {
        sessionCount += 1;
        sessionStart = valStart;
        sessionEnd = end;
      } else if (key === "machine") {
        machineCount += 1;
        machineStart = valStart;
        machineEnd = end;
      } else if (key === "host") {
        hostCount += 1;
        hostStart = valStart;
        hostEnd = end;
      } else if (key === "message") {
        messageCount += 1;
        messageStart = valStart;
        messageEnd = end;
      }
    }
    if (amp < 0) break;
    pos = nextQueryPos(query, amp);
  }
  if (harnessCount !== 1 || sessionCount !== 1) return { ok: false, error: "link" };
  const harness = harnessStart === harnessEnd ? "" : decodeSlice(query, harnessStart, harnessEnd);
  if (!harness || !HARNESS.test(harness)) return { ok: false, error: "link" };
  const session = sessionStart === sessionEnd ? "" : decodeSlice(query, sessionStart, sessionEnd);
  if (!session || !SESSION.test(session)) return { ok: false, error: "link" };
  let id: string | undefined;
  if (machineCount === 1) {
    const rawId = machineStart === machineEnd ? "" : decodeSlice(query, machineStart, machineEnd);
    if (rawId !== undefined && MACHINE_ID.test(rawId)) id = rawId;
  }
  let host: string | undefined;
  if (!id && hostCount === 1) {
    const rawHost = hostStart === hostEnd ? "" : decodeSlice(query, hostStart, hostEnd);
    if (rawHost !== undefined && NAME.test(rawHost)) host = rawHost;
  }
  let message: string | undefined;
  if (messageCount === 1) {
    const rawMessage = messageStart === messageEnd ? "" : decodeSlice(query, messageStart, messageEnd);
    if (rawMessage !== undefined && MESSAGE.test(rawMessage)) message = rawMessage;
  }
  const route: WebRoute = { kind: "agent", harness, session };
  if (id) route.machine = { id };
  else if (host) route.machine = { name: host };
  if (message) route.message = message;
  return { ok: true, route };
}

/// The route a web client path names (`location.pathname + location.search`, any fragment ignored).
export function parseWebRoute(address: string): WebRouteResult {
  const text = address.trim();
  if (text.charCodeAt(0) !== 47 || text.length > MAX_ADDRESS || /\s/.test(text)) {
    return { ok: false, error: "not-a-route" };
  }
  const hash = text.indexOf("#");
  const beforeFragment = hash < 0 ? text : text.slice(0, hash);
  const at = beforeFragment.indexOf("?");
  let path = at < 0 ? beforeFragment : beforeFragment.slice(0, at);
  const query = at < 0 ? "" : beforeFragment.slice(at + 1);
  if (path.length > 1 && path.charCodeAt(path.length - 1) === 47) path = path.slice(0, -1);
  if (path === "/deeplink/agent") return agentLink(query);
  if (path.length < 3 || path.charCodeAt(1) !== 109 || path.charCodeAt(2) !== 47) {
    return { ok: false, error: "not-a-route" };
  }
  const s2 = path.indexOf("/", 3);
  const machine = machineSegment(s2 < 0 ? path.slice(3) : path.slice(3, s2));
  if (!machine) return { ok: false, error: "machine" };
  if (s2 < 0) return { ok: false, error: "not-a-route" };
  const s3 = path.indexOf("/", s2 + 1);
  if (s3 < 0) return { ok: false, error: "not-a-route" };
  const kindLen = s3 - s2 - 1;
  if (kindLen === 5 && path.startsWith("agent", s2 + 1)) {
    const s4 = path.indexOf("/", s3 + 1);
    if (s4 < 0 || path.indexOf("/", s4 + 1) !== -1) return { ok: false, error: "not-a-route" };
    const harness = decodeSlice(path, s3 + 1, s4);
    if (harness === undefined || !HARNESS.test(harness)) return { ok: false, error: "harness" };
    const session = decodeSlice(path, s4 + 1, path.length);
    if (session === undefined || !SESSION.test(session)) return { ok: false, error: "session" };
    const message = single(query, "message", MESSAGE);
    const route: WebRoute = { kind: "agent", machine, harness, session };
    if (message) route.message = message;
    return { ok: true, route };
  }
  if (kindLen === 2 && path.charCodeAt(s2 + 1) === 119 && path.charCodeAt(s2 + 2) === 115) {
    if (path.indexOf("/", s3 + 1) !== -1) return { ok: false, error: "not-a-route" };
    const workspace = decodeSlice(path, s3 + 1, path.length);
    if (workspace === undefined || !WORKSPACE.test(workspace)) return { ok: false, error: "workspace" };
    return { ok: true, route: { kind: "workspace", machine, workspace } };
  }
  return { ok: false, error: "not-a-route" };
}

/// The route's canonical path, as Route::path in route.rs.
export function webRoutePath(route: WebRoute): string | undefined {
  const segment = route.machine && ("id" in route.machine ? route.machine.id : route.machine.name);
  if (route.kind === "workspace") return segment ? `/m/${segment}/ws/${route.workspace}` : undefined;
  if (segment)
    return `/m/${segment}/agent/${route.harness}/${route.session}${route.message ? `?message=${route.message}` : ""}`;
  return `/deeplink/agent?harness=${route.harness}&session=${route.session}${route.message ? `&message=${route.message}` : ""}`;
}
