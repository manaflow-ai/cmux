// What a cmux link names (plans/cmux-next/links.json, CmuxNextActions `DeepLink.parse`): the parse a
// pasted link's chip draws from (chips/CmuxLinkChip.tsx). Leo, 2026-11-08, of a workspace link he
// pasted: "it should be able to render in the box that it is an actual chat that is there, like
// with the title and whatever, and, like, to be potentially hoverable as well, instead of just
// being, like, you know, here's the raw URL". The app parses the link again when it opens it
// (`link.open`); this only reads what to draw, so a link it does not read stays the plain link.
//
// Forms, in any build's scheme (`cmux`, `cmux-nightly`, `cmux-dev-<tag>`):
// - `<scheme>://workspace/ws_<32 hex>`, `pane/pane_<32 hex>`, `tab/tab_<32 hex>`, each with an
//   optional `?machine=machine_<32 hex>` (Copy Link to Workspace, Copy Link to Tab);
// - `<scheme>://session/<id>[#turn-<turn>]`, an acpmux chat and one of its turns;
// - `<scheme>://chief/<8 hex>/session/<id>`, a Chief subagent's chat;
// - `<scheme>://agent/<harness>/<session>?host=&name=&message=`, an outside agent's session
//   (schemas/deeplinks/agent-link.json);
// - `<scheme>://group/grp_<id>[/workspace/ws_<32 hex>]`, a cloud group;
// - `https://cmux.com[/<locale>]/deeplink/agent?harness=&session=&host=&name=` (the same agent
//   link's web page), `?host=&session=` (a session by its id alone) and `?id=aid-…` (an opaque
//   public link, which only acpmux reads).

export type CmuxLinkTarget =
  | { kind: "workspace" | "pane" | "tab"; id: string; machine?: string }
  | { kind: "session"; session: string; turn?: string }
  | { kind: "chief"; home: string; session: string }
  | {
      kind: "agent";
      /// Absent for a web link that names only the session (`?host=&session=`) or an opaque id.
      harness?: string;
      session?: string;
      /// The `?host=` and `?name=` display hints: never used to find the session.
      host?: string;
      name?: string;
      /// An opaque public link's `?id=aid-…`.
      opaque?: string;
      web: boolean;
    }
  | { kind: "group"; id: string; workspace?: string };

/// Longer than any link the app writes: a pasted wall of text is never parsed as one.
const MAX_LINK = 2048;
const MAX_CMUX_LINK_CACHE = 2048;
let cmuxLinkCurr = new Map<string, CmuxLinkTarget | undefined>();
let cmuxLinkPrev = new Map<string, CmuxLinkTarget | undefined>();

const UNICODE_WS_RE = /\s/;
const AMP_RE = /&amp;/g;

function hasWhitespace(s: string): boolean {
  const len = s.length;
  for (let i = 0; i < len; i += 1) {
    const c = s.charCodeAt(i);
    if (c <= 32) {
      if (c === 32 || (c >= 9 && c <= 13)) return true;
    } else if (c >= 128) {
      if (c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a) || UNICODE_WS_RE.test(s[i]!)) return true;
    }
  }
  return false;
}

/// `^cmux(?:-[a-z0-9-]+)?$`
function isCmuxScheme(s: string, end: number): boolean {
  if (
    end < 4 ||
    s.charCodeAt(0) !== 99 ||
    s.charCodeAt(1) !== 109 ||
    s.charCodeAt(2) !== 117 ||
    s.charCodeAt(3) !== 120
  )
    return false;
  if (end === 4) return true;
  if (s.charCodeAt(4) !== 45 || end === 5) return false;
  for (let i = 5; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 45) continue;
    return false;
  }
  return true;
}

function isLowerHexRange(s: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if ((c >= 48 && c <= 57) || (c >= 97 && c <= 102)) continue;
    return false;
  }
  return true;
}

function isLowerAlnumRange(s: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if ((c >= 48 && c <= 57) || (c >= 97 && c <= 122)) continue;
    return false;
  }
  return true;
}

function isResourceId(s: string, start: number, end: number, prefix: string): boolean {
  const pLen = prefix.length;
  return end - start === pLen + 32 && s.startsWith(prefix, start) && isLowerHexRange(s, start + pLen, end);
}

/// `^[A-Za-z0-9._-]{1,200}$`
function isToken(s: string, start: number, end: number): boolean {
  const len = end - start;
  if (len < 1 || len > 200) return false;
  for (let i = start; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if ((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 46 || c === 95 || c === 45) {
      continue;
    }
    return false;
  }
  return true;
}

/// `^[a-z0-9-]{1,64}$`
function isHarness(s: string, start: number, end: number): boolean {
  const len = end - start;
  if (len < 1 || len > 64) return false;
  for (let i = start; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 45) continue;
    return false;
  }
  return true;
}

/// `^(?!\.+$)[A-Za-z0-9._:-]{1,maxLen}$`
function isNonDotId(s: string, start: number, end: number, maxLen: number): boolean {
  const len = end - start;
  if (len < 1 || len > maxLen) return false;
  let allDots = true;
  for (let i = start; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if (c === 46) continue;
    if ((c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95 || c === 58 || c === 45) {
      allDots = false;
      continue;
    }
    return false;
  }
  return !allDots;
}

function isAgentSession(s: string, start: number, end: number): boolean {
  return isNonDotId(s, start, end, 256);
}

function isHint(s: string, start: number, end: number): boolean {
  return isNonDotId(s, start, end, 64);
}

/// `^grp_[a-z0-9]{20}$`
function isGroupId(s: string, start: number, end: number): boolean {
  return end - start === 24 && s.startsWith("grp_", start) && isLowerAlnumRange(s, start + 4, end);
}

/// `^aid-[0-9a-f]{20}$`
function isOpaqueId(s: string, start: number, end: number): boolean {
  return end - start === 24 && s.startsWith("aid-", start) && isLowerHexRange(s, start + 4, end);
}

/// `^(?:www\.)?cmux\.com(?:\/[a-z]{2}(?:-[A-Z]{2})?)?\/deeplink\/agent\/?$`
function isWebAgentPath(text: string, start: number, end: number): boolean {
  let i = start;
  if (text.startsWith("www.", i)) i += 4;
  if (!text.startsWith("cmux.com/", i)) return false;
  i += 9;
  if (
    i + 2 < end &&
    text.charCodeAt(i) >= 97 &&
    text.charCodeAt(i) <= 122 &&
    text.charCodeAt(i + 1) >= 97 &&
    text.charCodeAt(i + 1) <= 122
  ) {
    if (text.charCodeAt(i + 2) === 47) {
      i += 3;
    } else if (
      i + 5 < end &&
      text.charCodeAt(i + 2) === 45 &&
      text.charCodeAt(i + 3) >= 65 &&
      text.charCodeAt(i + 3) <= 90 &&
      text.charCodeAt(i + 4) >= 65 &&
      text.charCodeAt(i + 4) <= 90 &&
      text.charCodeAt(i + 5) === 47
    ) {
      i += 6;
    }
  }
  if (!text.startsWith("deeplink/agent", i)) return false;
  i += 14;
  return i === end || (i + 1 === end && text.charCodeAt(i) === 47);
}

type AgentQuery = {
  harness?: string;
  hasHarness: boolean;
  session?: string;
  opaque?: string;
  host?: string;
  name?: string;
};

function singleFromParams(
  query: URLSearchParams,
  name: string,
  check: (s: string, start: number, end: number) => boolean,
): string | undefined {
  const values = query.getAll(name);
  if (values.length !== 1) return undefined;
  const v = values[0]!;
  return check(v, 0, v.length) ? v : undefined;
}

/// Fast zero-`URLSearchParams` single-key extractor for `?machine=...`; falls back to
/// `URLSearchParams` only when `%` or `+` decoding is needed.
function parseMachineQuery(rawQuery: string): string | undefined {
  if (!rawQuery) return undefined;
  if (rawQuery.includes("%") || rawQuery.includes("+")) {
    const query = new URLSearchParams(rawQuery.includes("&amp;") ? rawQuery.replace(AMP_RE, "&") : rawQuery);
    return singleFromParams(query, "machine", (s, a, b) => isResourceId(s, a, b, "machine_"));
  }
  let count = 0;
  let value: string | undefined;
  const len = rawQuery.length;
  let pos = 0;
  while (pos <= len) {
    let amp = rawQuery.indexOf("&", pos);
    const segEnd = amp < 0 ? len : amp;
    if (segEnd > pos) {
      const eq = rawQuery.indexOf("=", pos);
      const keyEnd = eq >= 0 && eq < segEnd ? eq : segEnd;
      if (keyEnd - pos === 7 && rawQuery.startsWith("machine", pos)) {
        count += 1;
        if (count > 1) return undefined;
        if (eq >= 0 && eq < segEnd) {
          const vStart = eq + 1;
          if (isResourceId(rawQuery, vStart, segEnd, "machine_")) {
            value = rawQuery.slice(vStart, segEnd);
          }
        }
      }
    }
    if (amp < 0) break;
    pos = rawQuery.startsWith("amp;", amp + 1) ? amp + 5 : amp + 1;
  }
  return count === 1 ? value : undefined;
}

function parseAgentQuery(rawQuery: string): AgentQuery {
  if (!rawQuery) return { hasHarness: false };
  if (rawQuery.includes("%") || rawQuery.includes("+")) {
    const query = new URLSearchParams(rawQuery.includes("&amp;") ? rawQuery.replace(AMP_RE, "&") : rawQuery);
    return {
      harness: singleFromParams(query, "harness", isHarness),
      hasHarness: query.has("harness"),
      session: singleFromParams(query, "session", isAgentSession),
      opaque: singleFromParams(query, "id", isOpaqueId),
      host: singleFromParams(query, "host", isHint),
      name: singleFromParams(query, "name", isHint),
    };
  }
  let harnessCount = 0;
  let harness: string | undefined;
  let sessionCount = 0;
  let session: string | undefined;
  let idCount = 0;
  let opaque: string | undefined;
  let hostCount = 0;
  let host: string | undefined;
  let nameCount = 0;
  let name: string | undefined;

  const len = rawQuery.length;
  let pos = 0;
  while (pos <= len) {
    const amp = rawQuery.indexOf("&", pos);
    const segEnd = amp < 0 ? len : amp;
    if (segEnd > pos) {
      const eq = rawQuery.indexOf("=", pos);
      const keyEnd = eq >= 0 && eq < segEnd ? eq : segEnd;
      const keyLen = keyEnd - pos;
      const vStart = eq >= 0 && eq < segEnd ? eq + 1 : segEnd;
      if (keyLen === 4) {
        if (rawQuery.startsWith("host", pos)) {
          hostCount += 1;
          host = hostCount === 1 && isHint(rawQuery, vStart, segEnd) ? rawQuery.slice(vStart, segEnd) : undefined;
        } else if (rawQuery.startsWith("name", pos)) {
          nameCount += 1;
          name = nameCount === 1 && isHint(rawQuery, vStart, segEnd) ? rawQuery.slice(vStart, segEnd) : undefined;
        }
      } else if (keyLen === 7) {
        if (rawQuery.startsWith("harness", pos)) {
          harnessCount += 1;
          harness =
            harnessCount === 1 && isHarness(rawQuery, vStart, segEnd) ? rawQuery.slice(vStart, segEnd) : undefined;
        } else if (rawQuery.startsWith("session", pos)) {
          sessionCount += 1;
          session =
            sessionCount === 1 && isAgentSession(rawQuery, vStart, segEnd) ? rawQuery.slice(vStart, segEnd) : undefined;
        }
      } else if (keyLen === 2 && rawQuery.charCodeAt(pos) === 105 && rawQuery.charCodeAt(pos + 1) === 100) {
        idCount += 1;
        opaque = idCount === 1 && isOpaqueId(rawQuery, vStart, segEnd) ? rawQuery.slice(vStart, segEnd) : undefined;
      }
    }
    if (amp < 0) break;
    pos = rawQuery.startsWith("amp;", amp + 1) ? amp + 5 : amp + 1;
  }
  return {
    harness: harnessCount === 1 ? harness : undefined,
    hasHarness: harnessCount > 0,
    session: sessionCount === 1 ? session : undefined,
    opaque: idCount === 1 ? opaque : undefined,
    host: hostCount === 1 ? host : undefined,
    name: nameCount === 1 ? name : undefined,
  };
}

/// What `href` (a cmux app link or a cmux.com agent link) names, or undefined for any other text.
function parseCmuxLinkTarget(href: string): CmuxLinkTarget | undefined {
  const text = href.trim();
  if (!text || text.length > MAX_LINK || !text.includes("cmux")) return undefined;
  const schemeEnd = text.indexOf("://");
  if (schemeEnd <= 0 || hasWhitespace(text)) return undefined;
  const pathStart = schemeEnd + 3;
  const hashIdx = text.indexOf("#", pathStart);
  let qIdx = text.indexOf("?", pathStart);
  if (hashIdx >= 0 && qIdx > hashIdx) qIdx = -1;
  const pathEnd = qIdx >= 0 ? qIdx : hashIdx >= 0 ? hashIdx : text.length;
  const rawQuery = qIdx >= 0 ? text.slice(qIdx + 1, hashIdx >= 0 ? hashIdx : text.length) : "";

  if (schemeEnd === 5 && text.startsWith("https")) {
    if (!rawQuery || !isWebAgentPath(text, pathStart, pathEnd)) return undefined;
    const q = parseAgentQuery(rawQuery);
    if (q.harness && q.session) {
      return {
        kind: "agent",
        harness: q.harness,
        session: q.session,
        ...(q.host ? { host: q.host } : {}),
        ...(q.name ? { name: q.name } : {}),
        web: true,
      };
    }
    if (q.session && !q.hasHarness) {
      return {
        kind: "agent",
        session: q.session,
        ...(q.host ? { host: q.host } : {}),
        ...(q.name ? { name: q.name } : {}),
        web: true,
      };
    }
    if (q.opaque) {
      return {
        kind: "agent",
        opaque: q.opaque,
        ...(q.host ? { host: q.host } : {}),
        ...(q.name ? { name: q.name } : {}),
        web: true,
      };
    }
    return undefined;
  }

  if (!isCmuxScheme(text, schemeEnd)) return undefined;

  const s1 = text.indexOf("/", pathStart);
  if (s1 < 0 || s1 >= pathEnd) return undefined;
  const s2 = text.indexOf("/", s1 + 1);
  const seg1End = s2 >= 0 && s2 < pathEnd ? s2 : pathEnd;
  const kindLen = s1 - pathStart;

  // 2-segment forms: workspace/<id>, pane/<id>, tab/<id>, session/<id>, group/<id>
  if (seg1End === pathEnd) {
    const firstStart = s1 + 1;
    if (kindLen === 9 && text.startsWith("workspace", pathStart)) {
      if (hashIdx >= 0 || !isResourceId(text, firstStart, pathEnd, "ws_")) return undefined;
      const machine = rawQuery ? parseMachineQuery(rawQuery) : undefined;
      return machine
        ? { kind: "workspace", id: text.slice(firstStart, pathEnd), machine }
        : { kind: "workspace", id: text.slice(firstStart, pathEnd) };
    }
    if (kindLen === 4 && text.startsWith("pane", pathStart)) {
      if (hashIdx >= 0 || !isResourceId(text, firstStart, pathEnd, "pane_")) return undefined;
      const machine = rawQuery ? parseMachineQuery(rawQuery) : undefined;
      return machine
        ? { kind: "pane", id: text.slice(firstStart, pathEnd), machine }
        : { kind: "pane", id: text.slice(firstStart, pathEnd) };
    }
    if (kindLen === 3 && text.startsWith("tab", pathStart)) {
      if (hashIdx >= 0 || !isResourceId(text, firstStart, pathEnd, "tab_")) return undefined;
      const machine = rawQuery ? parseMachineQuery(rawQuery) : undefined;
      return machine
        ? { kind: "tab", id: text.slice(firstStart, pathEnd), machine }
        : { kind: "tab", id: text.slice(firstStart, pathEnd) };
    }
    if (kindLen === 7 && text.startsWith("session", pathStart)) {
      if (!isToken(text, firstStart, pathEnd)) return undefined;
      const session = text.slice(firstStart, pathEnd);
      if (hashIdx < 0) return { kind: "session", session };
      const fragStart = hashIdx + 1;
      if (!text.startsWith("turn-", fragStart)) return undefined;
      const turnStart = fragStart + 5;
      return isToken(text, turnStart, text.length)
        ? { kind: "session", session, turn: text.slice(turnStart) }
        : undefined;
    }
    if (kindLen === 5 && text.startsWith("group", pathStart)) {
      return isGroupId(text, firstStart, pathEnd) ? { kind: "group", id: text.slice(firstStart, pathEnd) } : undefined;
    }
    return undefined;
  }

  // 3-segment form: agent/<harness>/<session>
  const s3 = text.indexOf("/", s2 + 1);
  const seg2End = s3 >= 0 && s3 < pathEnd ? s3 : pathEnd;
  if (seg2End === pathEnd) {
    if (kindLen === 5 && text.startsWith("agent", pathStart) && hashIdx < 0) {
      if (!isHarness(text, s1 + 1, s2) || !isAgentSession(text, s2 + 1, pathEnd)) return undefined;
      const q = rawQuery ? parseAgentQuery(rawQuery) : undefined;
      return {
        kind: "agent",
        harness: text.slice(s1 + 1, s2),
        session: text.slice(s2 + 1, pathEnd),
        ...(q?.host ? { host: q.host } : {}),
        ...(q?.name ? { name: q.name } : {}),
        web: false,
      };
    }
    return undefined;
  }

  // 4-segment forms: chief/<8 hex>/session/<id>, group/<grp_id>/workspace/<ws_id>
  const s4 = text.indexOf("/", s3 + 1);
  if (s4 >= 0 && s4 < pathEnd) return undefined;
  if (
    kindLen === 5 &&
    text.startsWith("chief", pathStart) &&
    s3 - (s2 + 1) === 7 &&
    text.startsWith("session", s2 + 1) &&
    s2 - (s1 + 1) === 8 &&
    isLowerHexRange(text, s1 + 1, s2) &&
    isToken(text, s3 + 1, pathEnd)
  ) {
    return { kind: "chief", home: text.slice(s1 + 1, s2), session: text.slice(s3 + 1, pathEnd) };
  }
  if (
    kindLen === 5 &&
    text.startsWith("group", pathStart) &&
    s3 - (s2 + 1) === 9 &&
    text.startsWith("workspace", s2 + 1) &&
    isGroupId(text, s1 + 1, s2) &&
    isResourceId(text, s3 + 1, pathEnd, "ws_")
  ) {
    return { kind: "group", id: text.slice(s1 + 1, s2), workspace: text.slice(s3 + 1, pathEnd) };
  }
  return undefined;
}

/// What `href` (a cmux app link or a cmux.com agent link) names, or undefined for any other text.
export function cmuxLinkTarget(href: string): CmuxLinkTarget | undefined {
  if (href.length > MAX_LINK + 64) {
    const trimmed = href.trim();
    if (trimmed.length > MAX_LINK) return undefined;
    return parseCmuxLinkTarget(trimmed);
  }
  const hit = cmuxLinkCurr.get(href);
  if (hit !== undefined || cmuxLinkCurr.has(href)) return hit;
  const prevHit = cmuxLinkPrev.get(href);
  if (prevHit !== undefined || cmuxLinkPrev.has(href)) {
    if (cmuxLinkCurr.size >= MAX_CMUX_LINK_CACHE) {
      cmuxLinkPrev = cmuxLinkCurr;
      cmuxLinkCurr = new Map();
    }
    cmuxLinkCurr.set(href, prevHit);
    return prevHit;
  }
  const parsed = parseCmuxLinkTarget(href);
  if (cmuxLinkCurr.size >= MAX_CMUX_LINK_CACHE) {
    cmuxLinkPrev = cmuxLinkCurr;
    cmuxLinkCurr = new Map();
  }
  cmuxLinkCurr.set(href, parsed);
  return parsed;
}

/// Whether `target` names a chat (an acpmux session), as against a place in a window.
export function namesChat(
  target: CmuxLinkTarget,
): target is Extract<CmuxLinkTarget, { kind: "session" | "chief" | "agent" }> {
  return target.kind === "session" || target.kind === "chief" || target.kind === "agent";
}
