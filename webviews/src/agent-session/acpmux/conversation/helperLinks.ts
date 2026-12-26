import { createContext, useContext, useMemo } from "react";
import type { AcpmuxSessionEntry } from "../sessionList";
import { sessionIndex } from "../sessionIndex";
import type { Subagent } from "../subagents/subagent";
import { SubsessionContext } from "../subagents/subsessions";
import { AgentNamesContext, AgentOpenContext, looksLikeId } from "./agentNames";

/** Minimum prefix length accepted when matching a bare hex/UUID helper id in prose or code. */
export const MIN_HELPER_PREFIX = 7;

export type HelperLinkKind = "subagent" | "subsession";

export type HelperLinkTarget = {
  /** Stable identifier for the target (subsession id or subagent view id). */
  id: string;
  /** Whether clicking opens a child subsession chat or an inline subagent view. */
  kind: HelperLinkKind;
  /** Human-readable display label (never a raw opaque id when a real name/title is known). */
  label: string;
  /** Optional secondary task/title shown in hover tooltips. */
  detail?: string;
  /** Harness badge name (e.g. "claude", "codex", "gemini", "antigravity"). */
  harness?: string;
  /** All known raw identifiers / UUIDs that refer to this helper (id, agentId, conversationId, child, session). */
  ids: readonly string[];
  /** Opens or focuses this helper inside cmux. */
  open(): void;
};

export type HelperLinkIndex = {
  readonly targets: readonly HelperLinkTarget[];
  /** Resolves a full id, UUID, or unique >=7-char prefix to its helper target. */
  resolve(token: string, opts?: { exactAnyLength?: boolean }): HelperLinkTarget | undefined;
  /** Resolves explicit `conversation://<id>` links (may fall back to listed sessions). */
  resolveConversation?(id: string): HelperLinkTarget | undefined;
};

export type HelperReference = {
  start: number;
  end: number;
  text: string;
  helper: HelperLinkTarget;
};

export const NO_HELPER_LINKS: HelperLinkIndex = {
  targets: [],
  resolve: () => undefined,
};

export const HelperLinksContext = createContext<HelperLinkIndex | null>(null);

type IndexedEntry = {
  raw: string;
  compact?: string;
  targetKey: string;
  target: HelperLinkTarget;
};

// ASCII lookup tables for zero-regex O(N) helper token scanning.
const H_WORD = 1; // [A-Za-z0-9_]
const H_LEFT_BLOCK = 2; // [\w./#&:@-]
const H_RIGHT_BLOCK = 4; // [\w-]
const H_FORBID_ID = 8; // [\s/:#?=@\\]

const HC = new Uint8Array(128);
const HEX_VAL = new Int8Array(128).fill(-1);
for (let c = 48; c <= 57; c += 1) {
  HC[c] |= H_WORD | H_LEFT_BLOCK | H_RIGHT_BLOCK;
  HEX_VAL[c] = c - 48;
}
for (let c = 65; c <= 90; c += 1) HC[c] |= H_WORD | H_LEFT_BLOCK | H_RIGHT_BLOCK;
for (let c = 97; c <= 122; c += 1) HC[c] |= H_WORD | H_LEFT_BLOCK | H_RIGHT_BLOCK;
for (let c = 65; c <= 70; c += 1) HEX_VAL[c] = c - 55;
for (let c = 97; c <= 102; c += 1) HEX_VAL[c] = c - 87;
HC[95] |= H_WORD | H_LEFT_BLOCK | H_RIGHT_BLOCK; // _
HC[45] |= H_LEFT_BLOCK | H_RIGHT_BLOCK; // -
HC[46] |= H_LEFT_BLOCK; // .
HC[47] |= H_LEFT_BLOCK | H_FORBID_ID; // /
HC[35] |= H_LEFT_BLOCK | H_FORBID_ID; // #
HC[38] |= H_LEFT_BLOCK; // &
HC[58] |= H_LEFT_BLOCK | H_FORBID_ID; // :
HC[64] |= H_LEFT_BLOCK | H_FORBID_ID; // @
for (const c of [9, 10, 11, 12, 13, 32, 63, 61, 92]) HC[c] |= H_FORBID_ID;

const GENERIC_HELPER_LABEL_RE = /^(?:sub[ -]?agent|sub[ -]?session|helper|agent)$/iu;
const OPAQUE_HELPER_LABEL_RE = /(?:^|\/)(?:optchat-[0-9a-f]{8,}(?:-[0-9a-f]+)*|toolu_[0-9a-z]+)$/iu;
const UNICODE_WS_RE = /\s/;

function isHexOnly(s: string): boolean {
  const len = s.length;
  if (len === 0) return false;
  for (let i = 0; i < len; i += 1) {
    const c = s.charCodeAt(i);
    if (c >= 128 || HEX_VAL[c]! < 0) return false;
  }
  return true;
}

function isUuidRange(s: string, start: number): boolean {
  if (start + 36 > s.length) return false;
  if (
    s.charCodeAt(start + 8) !== 45 ||
    s.charCodeAt(start + 13) !== 45 ||
    s.charCodeAt(start + 18) !== 45 ||
    s.charCodeAt(start + 23) !== 45
  ) {
    return false;
  }
  for (let i = 0; i < 36; i += 1) {
    if (i === 8 || i === 13 || i === 18 || i === 23) continue;
    const c = s.charCodeAt(start + i);
    if (c >= 128 || HEX_VAL[c]! < 0) return false;
  }
  return true;
}

function isUuidOrHexExact(s: string): boolean {
  const len = s.length;
  if (len === 36 && isUuidRange(s, 0)) return true;
  if (len < 7 || len > 40) return false;
  return isHexOnly(s);
}

function hasDigit(s: string): boolean {
  for (let i = 0; i < s.length; i += 1) {
    const c = s.charCodeAt(i);
    if (c >= 48 && c <= 57) return true;
  }
  return false;
}

function hasForbiddenIdChar(s: string): boolean {
  for (let i = 0; i < s.length; i += 1) {
    const c = s.charCodeAt(i);
    if (c < 128) {
      if ((HC[c]! & H_FORBID_ID) !== 0) return true;
    } else if (c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a) || UNICODE_WS_RE.test(s[i]!)) {
      return true;
    }
  }
  return false;
}

function targetIdentityKey(target: Pick<HelperLinkTarget, "kind" | "id">): string {
  return `${target.kind}:${target.id}`;
}

function matchesAnyHelperId(text: string, ids: readonly string[]): boolean {
  const query = text.trim().toLowerCase();
  if (!query) return false;
  const isHex = isHexOnly(query);
  for (const id of ids) {
    const raw = id.trim().toLowerCase();
    if (!raw) continue;
    if (raw === query) return true;
    if (query.length >= MIN_HELPER_PREFIX) {
      if (raw.startsWith(query)) return true;
      if (isHex && raw.includes("-") && raw.replaceAll("-", "").startsWith(query)) return true;
    }
  }
  return false;
}

function cleanLabel(value: string | undefined, ids?: readonly string[]): string | undefined {
  const text = value?.trim();
  if (!text || looksLikeId(text) || OPAQUE_HELPER_LABEL_RE.test(text) || GENERIC_HELPER_LABEL_RE.test(text)) {
    return undefined;
  }
  if (ids && matchesAnyHelperId(text, ids)) return undefined;
  return text;
}

/** Whether `text` is just one of `helper`'s raw ids, UUIDs, prefixes, or `conversation://<id>` hrefs. */
export function isHelperIdText(text: string, helper: Pick<HelperLinkTarget, "id" | "ids">): boolean {
  const trimmed = text.trim();
  if (!trimmed) return false;
  let unwrapped = trimmed;
  if (trimmed.charCodeAt(0) === 96 && trimmed.charCodeAt(trimmed.length - 1) === 96) {
    let l = 0;
    while (l < trimmed.length && trimmed.charCodeAt(l) === 96) l += 1;
    let r = trimmed.length;
    while (r > l && trimmed.charCodeAt(r - 1) === 96) r -= 1;
    if (l < r && trimmed.indexOf("`", l) >= r) {
      unwrapped = trimmed.slice(l, r).trim();
    }
  }
  const candidate = conversationHrefId(unwrapped) ?? unwrapped;
  return matchesAnyHelperId(candidate, [helper.id, ...helper.ids]);
}

/** Real human title for `helper` when known (never a raw/opaque id or generic "Subagent"/"Helper" fallback). */
export function helperDisplayTitle(helper: Pick<HelperLinkTarget, "id" | "ids" | "label">): string | undefined {
  return cleanLabel(helper.label, [helper.id, ...helper.ids]);
}

function uniqueIds(values: readonly (string | undefined)[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const value of values) {
    const trimmed = value?.trim();
    if (!trimmed) continue;
    const key = trimmed.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(trimmed);
  }
  return out;
}

/** Builds a fast exact + unique-prefix resolver over `targets`. */
export function createHelperLinkIndex(
  targets: readonly HelperLinkTarget[],
  extraConversationResolver?: (id: string) => HelperLinkTarget | undefined,
): HelperLinkIndex {
  if (targets.length === 0 && !extraConversationResolver) return NO_HELPER_LINKS;

  const exactMap = new Map<string, HelperLinkTarget | null>();
  const prefixBuckets = new Map<string, IndexedEntry[]>();
  const seenEntries = new Set<string>();

  const addBucket = (prefix: string, entry: IndexedEntry) => {
    let bucket = prefixBuckets.get(prefix);
    if (!bucket) {
      bucket = [];
      prefixBuckets.set(prefix, bucket);
    }
    bucket.push(entry);
  };

  for (const target of targets) {
    const targetKey = targetIdentityKey(target);
    for (const id of target.ids) {
      const raw = id.trim().toLowerCase();
      if (!raw) continue;
      const entryKey = `${targetKey}\0${raw}`;
      if (seenEntries.has(entryKey)) continue;
      seenEntries.add(entryKey);

      const existing = exactMap.get(raw);
      if (existing === undefined) exactMap.set(raw, target);
      else if (existing !== null && targetIdentityKey(existing) !== targetKey) exactMap.set(raw, null);

      const compact = raw.includes("-") ? raw.replaceAll("-", "") : undefined;
      const entry: IndexedEntry = { raw, compact, targetKey, target };
      const rawPrefix = raw.length >= MIN_HELPER_PREFIX ? raw.slice(0, MIN_HELPER_PREFIX) : undefined;
      if (rawPrefix !== undefined) addBucket(rawPrefix, entry);
      if (compact !== undefined && compact.length >= MIN_HELPER_PREFIX) {
        const compactPrefix = compact.slice(0, MIN_HELPER_PREFIX);
        if (compactPrefix !== rawPrefix) addBucket(compactPrefix, entry);
      }
    }
  }

  const resolve = (token: string, opts?: { exactAnyLength?: boolean }): HelperLinkTarget | undefined => {
    const query = token.trim().toLowerCase();
    if (!query) return undefined;

    if (exactMap.has(query)) {
      const exact = exactMap.get(query);
      if (!exact) return undefined;
      if (opts?.exactAnyLength || query.length >= MIN_HELPER_PREFIX) return exact;
    }

    if (query.length < MIN_HELPER_PREFIX) return undefined;
    const bucket = prefixBuckets.get(query.slice(0, MIN_HELPER_PREFIX));
    if (!bucket) return undefined;
    const isHex = isHexOnly(query);
    let matchedKey: string | undefined;
    let matchedTarget: HelperLinkTarget | undefined;
    for (let i = 0; i < bucket.length; i++) {
      const entry = bucket[i]!;
      if (entry.raw.startsWith(query) || (isHex && entry.compact !== undefined && entry.compact.startsWith(query))) {
        if (matchedKey === undefined) {
          matchedKey = entry.targetKey;
          matchedTarget = entry.target;
        } else if (matchedKey !== entry.targetKey) {
          return undefined;
        }
      }
    }
    return matchedTarget;
  };

  return {
    targets,
    resolve,
    resolveConversation: extraConversationResolver
      ? (id: string) => resolve(id, { exactAnyLength: true }) ?? extraConversationResolver(id)
      : (id: string) => resolve(id, { exactAnyLength: true }),
  };
}

/** All child and descendant sessions started or spawned by `chatId` (cycle-safe, via shared SessionIndex). */
export function descendantSessions(
  sessions: readonly AcpmuxSessionEntry[],
  chatId: string | undefined,
): AcpmuxSessionEntry[] {
  if (!chatId || sessions.length === 0) return [];
  const byParent = new Map<string, AcpmuxSessionEntry[]>();
  const addChild = (parent: string | undefined, entry: AcpmuxSessionEntry) => {
    if (!parent) return;
    let list = byParent.get(parent);
    if (!list) {
      list = [];
      byParent.set(parent, list);
    }
    list.push(entry);
  };
  for (const entry of sessionIndex(sessions).of("started")) {
    addChild(entry.startedBy, entry);
    if (entry.spawnedBy && entry.spawnedBy !== entry.startedBy) addChild(entry.spawnedBy, entry);
  }

  const out: AcpmuxSessionEntry[] = [];
  const seen = new Set<string>([chatId]);
  const queue: string[] = [chatId];
  for (let head = 0; head < queue.length; head++) {
    const children = byParent.get(queue[head]!);
    if (!children) continue;
    for (let i = 0; i < children.length; i++) {
      const child = children[i]!;
      if (seen.has(child.sessionId)) continue;
      seen.add(child.sessionId);
      out.push(child);
      queue.push(child.sessionId);
    }
  }
  return out;
}

function sessionLabelAndDetail(entry: AcpmuxSessionEntry): { label: string; detail?: string } {
  const ids = uniqueIds([entry.sessionId, entry.agentSessionId]);
  const primary =
    cleanLabel(entry.displayName, ids) ??
    cleanLabel(entry.displayTitle, ids) ??
    cleanLabel(entry.title, ids) ??
    cleanLabel(entry.name, ids) ??
    entry.sessionId;
  const secondary = cleanLabel(entry.displayTitle, ids) ?? cleanLabel(entry.title, ids);
  const detail = secondary && secondary !== primary && secondary !== entry.sessionId ? secondary : undefined;
  return { label: primary, ...(detail ? { detail } : {}) };
}

function subagentLabelAndDetail(
  agent: Subagent,
  mergedSession: AcpmuxSessionEntry | undefined,
  ids: readonly string[],
): { label: string; detail?: string } {
  const name = cleanLabel(agent.name, ids);
  const task = cleanLabel(agent.task, ids);
  if (name && task && name !== task) return { label: name, detail: task };
  const merged = mergedSession ? sessionLabelAndDetail(mergedSession) : undefined;
  const mergedTitle = merged ? cleanLabel(merged.label, ids) : undefined;
  const primary = name ?? task ?? mergedTitle ?? "Subagent";
  const detail = primary === mergedTitle ? merged?.detail : undefined;
  return { label: primary, ...(detail ? { detail } : {}) };
}

/** Structural cache key for `buildHelperLinks` (identity + label + harness only; ignores progress ticks). */
export function helperLinksKey(
  agents: readonly Subagent[],
  childSessions: readonly AcpmuxSessionEntry[],
  fallbackHarness?: string,
): string {
  if (agents.length === 0 && childSessions.length === 0) return "";
  let key = `${fallbackHarness ?? ""}\x1e${agents.length}`;
  for (let i = 0; i < agents.length; i += 1) {
    const a = agents[i]!;
    const conv = (a as { conversationId?: string }).conversationId ?? "";
    key += `\x1f${a.id}\0${a.agentId ?? ""}\0${conv}\0${a.child ?? ""}\0${a.session ?? ""}\0${a.name ?? ""}\0${a.task ?? ""}\0${a.harness ?? ""}`;
  }
  key += `\x1e${childSessions.length}`;
  for (let i = 0; i < childSessions.length; i += 1) {
    const e = childSessions[i]!;
    key += `\x1f${e.sessionId}\0${e.agentSessionId ?? ""}\0${e.displayName ?? ""}\0${e.displayTitle ?? ""}\0${e.title ?? ""}\0${e.name ?? ""}\0${e.harness ?? ""}`;
  }
  return key;
}

/** Builds a `HelperLinkIndex` from this chat's inline subagents and child subsessions. */
export function buildHelperLinks({
  agents,
  childSessions,
  openSubagent,
  openSession,
  fallbackHarness,
  resolveListedSession,
}: {
  agents: readonly Subagent[];
  childSessions: readonly AcpmuxSessionEntry[];
  openSubagent?: (id: string) => void;
  openSession?: (sessionId: string) => void;
  fallbackHarness?: string;
  /** Optional lookup across all listed sessions for explicit `conversation://<id>` links. */
  resolveListedSession?: (id: string) => AcpmuxSessionEntry | undefined;
}): HelperLinkIndex {
  const childById = new Map<string, AcpmuxSessionEntry>();
  for (const entry of childSessions) childById.set(entry.sessionId, entry);
  const mergedSessions = new Set<string>();
  const targets: HelperLinkTarget[] = [];

  for (const agent of agents) {
    const matchedSession =
      (agent.child ? childById.get(agent.child) : undefined) ??
      (agent.session ? childById.get(agent.session) : undefined);
    const open =
      matchedSession && openSession
        ? () => openSession(matchedSession.sessionId)
        : openSubagent
          ? () => openSubagent(agent.id)
          : undefined;
    if (!open) continue;
    if (matchedSession) mergedSessions.add(matchedSession.sessionId);

    const ids = uniqueIds([
      agent.id,
      agent.agentId,
      (agent as { conversationId?: string }).conversationId,
      agent.child,
      agent.session,
      matchedSession?.sessionId,
      matchedSession?.agentSessionId,
    ]);
    if (ids.length === 0) continue;

    const { label, detail } = subagentLabelAndDetail(agent, matchedSession, ids);
    targets.push({
      id: matchedSession && openSession ? matchedSession.sessionId : agent.id,
      kind: matchedSession && openSession ? "subsession" : "subagent",
      label,
      ...(detail ? { detail } : {}),
      harness: agent.harness ?? matchedSession?.harness ?? fallbackHarness,
      ids,
      open,
    });
  }

  if (openSession) {
    for (const entry of childSessions) {
      if (mergedSessions.has(entry.sessionId)) continue;
      const ids = uniqueIds([entry.sessionId, entry.agentSessionId]);
      if (ids.length === 0) continue;
      const { label, detail } = sessionLabelAndDetail(entry);
      targets.push({
        id: entry.sessionId,
        kind: "subsession",
        label,
        ...(detail ? { detail } : {}),
        ...(entry.harness ? { harness: entry.harness } : {}),
        ids,
        open: () => openSession(entry.sessionId),
      });
    }
  }

  const extraConversation =
    resolveListedSession && openSession
      ? (id: string): HelperLinkTarget | undefined => {
          const entry = resolveListedSession(id);
          if (!entry) return undefined;
          const { label, detail } = sessionLabelAndDetail(entry);
          return {
            id: entry.sessionId,
            kind: "subsession",
            label,
            ...(detail ? { detail } : {}),
            ...(entry.harness ? { harness: entry.harness } : {}),
            ids: uniqueIds([entry.sessionId, entry.agentSessionId]),
            open: () => openSession(entry.sessionId),
          };
        }
      : undefined;

  return createHelperLinkIndex(targets, extraConversation);
}

/** Looks up a session entry in `entries` matching `token` by exact `sessionId`/`agentSessionId` or unique >=7-char prefix. */
export function findSessionByConversationId(
  entries: Iterable<AcpmuxSessionEntry>,
  token: string,
): AcpmuxSessionEntry | undefined {
  const query = token.trim().toLowerCase();
  if (!query) return undefined;
  const isHex = isHexOnly(query);
  let exactMatch: AcpmuxSessionEntry | undefined;
  let exactAmbiguous = false;
  let prefixMatch: AcpmuxSessionEntry | undefined;
  let prefixAmbiguous = false;

  for (const entry of entries) {
    const candidates = [entry.sessionId, entry.agentSessionId];
    let hitExact = false;
    let hitPrefix = false;
    for (const candidate of candidates) {
      if (!candidate) continue;
      const raw = candidate.trim().toLowerCase();
      if (!raw) continue;
      if (raw === query) hitExact = true;
      else if (
        query.length >= MIN_HELPER_PREFIX &&
        (raw.startsWith(query) || (isHex && raw.includes("-") && raw.replaceAll("-", "").startsWith(query)))
      ) {
        hitPrefix = true;
      }
    }
    if (hitExact) {
      if (!exactMatch) exactMatch = entry;
      else if (exactMatch.sessionId !== entry.sessionId) exactAmbiguous = true;
    } else if (hitPrefix) {
      if (!prefixMatch) prefixMatch = entry;
      else if (prefixMatch.sessionId !== entry.sessionId) prefixAmbiguous = true;
    }
  }
  if (exactMatch) return exactAmbiguous ? undefined : exactMatch;
  return prefixAmbiguous ? undefined : prefixMatch;
}

/** Parses an explicit `conversation://<id>` link target and returns `<id>`, or undefined. */
export function conversationHrefId(href: string): string | undefined {
  const s = href.trim();
  const len = s.length;
  if (len <= 15) return undefined;
  // Case-insensitive `conversation://` check
  if (
    (s.charCodeAt(0) | 32) !== 99 ||
    (s.charCodeAt(1) | 32) !== 111 ||
    (s.charCodeAt(2) | 32) !== 110 ||
    (s.charCodeAt(3) | 32) !== 118 ||
    (s.charCodeAt(4) | 32) !== 101 ||
    (s.charCodeAt(5) | 32) !== 114 ||
    (s.charCodeAt(6) | 32) !== 115 ||
    (s.charCodeAt(7) | 32) !== 97 ||
    (s.charCodeAt(8) | 32) !== 116 ||
    (s.charCodeAt(9) | 32) !== 105 ||
    (s.charCodeAt(10) | 32) !== 111 ||
    (s.charCodeAt(11) | 32) !== 110 ||
    s.charCodeAt(12) !== 58 ||
    s.charCodeAt(13) !== 47 ||
    s.charCodeAt(14) !== 47
  ) {
    return undefined;
  }
  let end = len;
  if (s.charCodeAt(end - 1) === 47) end -= 1;
  if (end <= 15) return undefined;
  for (let i = 15; i < end; i += 1) {
    const c = s.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35 || c <= 32) return undefined;
    if (c >= 128 && UNICODE_WS_RE.test(s[i]!)) return undefined;
  }
  return s.slice(15, end);
}

type FastHelperScanner = {
  hasHex: boolean;
  startMask: Uint8Array; // 128 bytes: bit 1 = hex start char (case-insensitive), bit 2 = non-hex start char
  hexFirst2: Uint8Array; // 256 bytes: (h0 << 4) | h1 -> 1 if any target id starts with those 2 hex nibbles
  hexFirst4: Set<number>; // (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
  hasNonHex: boolean;
  nonHexHasUnicode: boolean;
  nonHexByFirst2: Map<number, string[]>; // (lower0 << 8) | lower1 -> sorted longest-first lowercase literals
  nonHexUnicodeLiterals: string[];
};

const fastScanners = new WeakMap<HelperLinkIndex, FastHelperScanner>();

function recordHexPrefix(s: string, hexFirst2: Uint8Array, hexFirst4: Set<number>): boolean {
  if (s.length < MIN_HELPER_PREFIX) return false;
  // Require first 7 chars to be hex (or 4 hex for prefix check) since HELPER_TOKEN_RE starts with >= 7 hex chars.
  for (let i = 0; i < MIN_HELPER_PREFIX; i += 1) {
    const c = s.charCodeAt(i);
    if (c >= 128 || HEX_VAL[c]! < 0) return false;
  }
  const h0 = HEX_VAL[s.charCodeAt(0)]!;
  const h1 = HEX_VAL[s.charCodeAt(1)]!;
  const h2 = HEX_VAL[s.charCodeAt(2)]!;
  const h3 = HEX_VAL[s.charCodeAt(3)]!;
  hexFirst2[(h0 << 4) | h1] = 1;
  hexFirst4.add((h0 << 12) | (h1 << 8) | (h2 << 4) | h3);
  return true;
}

function getFastScanner(helpers: HelperLinkIndex): FastHelperScanner {
  const cached = fastScanners.get(helpers);
  if (cached) return cached;

  let hasHex = false;
  const hexFirst2 = new Uint8Array(256);
  const hexFirst4 = new Set<number>();
  const nonHexSet = new Set<string>();

  for (let t = 0; t < helpers.targets.length; t += 1) {
    const ids = helpers.targets[t]!.ids;
    for (let j = 0; j < ids.length; j += 1) {
      const trimmed = ids[j]!.trim();
      if (trimmed.length < MIN_HELPER_PREFIX) continue;
      const lower = trimmed.toLowerCase();
      if (recordHexPrefix(lower, hexFirst2, hexFirst4)) hasHex = true;
      if (lower.includes("-")) {
        const compact = lower.replaceAll("-", "");
        if (recordHexPrefix(compact, hexFirst2, hexFirst4)) hasHex = true;
      }
      if (!isUuidOrHexExact(trimmed) && hasDigit(trimmed) && !hasForbiddenIdChar(trimmed)) {
        nonHexSet.add(lower);
      }
    }
  }

  const startMask = new Uint8Array(128);
  if (hasHex) {
    for (let h0 = 0; h0 < 16; h0 += 1) {
      let any = false;
      const base = h0 << 4;
      for (let h1 = 0; h1 < 16; h1 += 1) {
        if (hexFirst2[base | h1] !== 0) {
          any = true;
          break;
        }
      }
      if (any) {
        if (h0 < 10) {
          startMask[48 + h0] |= 1;
        } else {
          startMask[97 + (h0 - 10)] |= 1;
          startMask[65 + (h0 - 10)] |= 1;
        }
      }
    }
  }

  const nonHexByFirst2 = new Map<number, string[]>();
  const nonHexUnicodeLiterals: string[] = [];
  let nonHexHasUnicode = false;

  if (nonHexSet.size > 0) {
    const sorted = [...nonHexSet].sort((a, b) => b.length - a.length);
    for (let i = 0; i < sorted.length; i += 1) {
      const lit = sorted[i]!;
      const c0 = lit.charCodeAt(0);
      const c1 = lit.charCodeAt(1);
      if (c0 < 128 && c1 < 128) {
        startMask[c0] |= 2;
        if (c0 >= 97 && c0 <= 122) startMask[c0 - 32] |= 2;
        const k = (c0 << 8) | c1;
        let bucket = nonHexByFirst2.get(k);
        if (!bucket) {
          bucket = [];
          nonHexByFirst2.set(k, bucket);
        }
        bucket.push(lit);
      } else {
        nonHexHasUnicode = true;
        nonHexUnicodeLiterals.push(lit);
      }
    }
  }

  const scanner: FastHelperScanner = {
    hasHex,
    startMask,
    hexFirst2,
    hexFirst4,
    hasNonHex: nonHexSet.size > 0,
    nonHexHasUnicode,
    nonHexByFirst2,
    nonHexUnicodeLiterals,
  };
  fastScanners.set(helpers, scanner);
  return scanner;
}

function asciiLower(c: number): number {
  return c >= 65 && c <= 90 ? c | 32 : c;
}

function matchesLiteralAt(text: string, pos: number, lowerLit: string): boolean {
  const n = lowerLit.length;
  if (pos + n > text.length) return false;
  for (let i = 0; i < n; i += 1) {
    const tc = text.charCodeAt(pos + i);
    const lc = lowerLit.charCodeAt(i);
    if (tc === lc) continue;
    if (tc >= 65 && tc <= 90 && (tc | 32) === lc) continue;
    if (tc >= 128 && text[pos + i]!.toLowerCase() === lowerLit[i]) continue;
    return false;
  }
  return true;
}

function isHelperRightBoundary(text: string, pos: number): boolean {
  if (pos >= text.length) return true;
  const c = text.charCodeAt(pos);
  return c >= 128 || (HC[c]! & H_RIGHT_BLOCK) === 0;
}

/** Finds all bare helper id tokens (UUIDs, 7-40 char hex prefixes, or exact ID-shaped helper ids) in prose. */
export function helperReferences(text: string, helpers: HelperLinkIndex): HelperReference[] {
  const len = text.length;
  if (len < MIN_HELPER_PREFIX || helpers.targets.length === 0) return [];
  const scanner = getFastScanner(helpers);
  if (!scanner.hasHex && !scanner.hasNonHex) return [];

  const found: HelperReference[] = [];
  const { startMask, hexFirst2, hexFirst4, nonHexHasUnicode, nonHexByFirst2, nonHexUnicodeLiterals } = scanner;

  // Single-pass O(N) scan visiting only left-unblocked candidate starts (`(?<![\w./#&:@-])`).
  let i = 0;
  while (i <= len - MIN_HELPER_PREFIX) {
    const c0 = text.charCodeAt(i);
    let bestEnd = -1;
    let bestTarget: HelperLinkTarget | undefined;

    if (c0 < 128) {
      const mask = startMask[c0]!;
      if (mask !== 0) {
        // 1. Hex / UUID branch (`HELPER_TOKEN_RE`): check 2-nibble + 4-nibble filter before slicing/resolving.
        if ((mask & 1) !== 0) {
          const h0 = HEX_VAL[c0]!;
          const c1 = text.charCodeAt(i + 1);
          const h1 = c1 < 128 ? HEX_VAL[c1]! : -1;
          if (h1 >= 0 && hexFirst2[(h0 << 4) | h1] !== 0) {
            const c2 = text.charCodeAt(i + 2);
            const c3 = text.charCodeAt(i + 3);
            const h2 = c2 < 128 ? HEX_VAL[c2]! : -1;
            const h3 = c3 < 128 ? HEX_VAL[c3]! : -1;
            if (h2 >= 0 && h3 >= 0 && hexFirst4.has((h0 << 12) | (h1 << 8) | (h2 << 4) | h3)) {
              let hexEnd = -1;
              if (isUuidRange(text, i) && isHelperRightBoundary(text, i + 36)) {
                hexEnd = i + 36;
              } else {
                let end = i + 4;
                const cap = Math.min(len, i + 41);
                while (end < cap) {
                  const ch = text.charCodeAt(end);
                  if (ch < 128 && HEX_VAL[ch]! >= 0) end += 1;
                  else break;
                }
                const runLen = end - i;
                if (runLen >= MIN_HELPER_PREFIX && runLen <= 40 && isHelperRightBoundary(text, end)) {
                  hexEnd = end;
                }
              }
              if (hexEnd > 0) {
                const target = helpers.resolve(text.slice(i, hexEnd));
                if (target) {
                  bestEnd = hexEnd;
                  bestTarget = target;
                }
              }
            }
          }
        }

        // 2. Non-hex literal branch (pre-bucketed longest-first).
        if ((mask & 2) !== 0) {
          const c1 = text.charCodeAt(i + 1);
          if (c1 < 128) {
            const bucket = nonHexByFirst2.get((asciiLower(c0) << 8) | asciiLower(c1));
            if (bucket) {
              for (let b = 0; b < bucket.length; b += 1) {
                const lit = bucket[b]!;
                const end = i + lit.length;
                if (end <= bestEnd) break;
                if (isHelperRightBoundary(text, end) && matchesLiteralAt(text, i, lit)) {
                  const target = helpers.resolve(text.slice(i, end));
                  if (target) {
                    bestEnd = end;
                    bestTarget = target;
                    break;
                  }
                }
              }
            }
          }
        }
      }
    } else if (nonHexHasUnicode) {
      for (let b = 0; b < nonHexUnicodeLiterals.length; b += 1) {
        const lit = nonHexUnicodeLiterals[b]!;
        const end = i + lit.length;
        if (end <= bestEnd) break;
        if (isHelperRightBoundary(text, end) && matchesLiteralAt(text, i, lit)) {
          const target = helpers.resolve(text.slice(i, end));
          if (target) {
            bestEnd = end;
            bestTarget = target;
            break;
          }
        }
      }
    }

    if (bestTarget && bestEnd > i) {
      found.push({ start: i, end: bestEnd, text: text.slice(i, bestEnd), helper: bestTarget });
      i = bestEnd;
      // Advance past any trailing left-blocked chars before testing the next candidate start.
      if (i > 0 && i < len) {
        const lastCh = text.charCodeAt(i - 1);
        if (lastCh < 128 && (HC[lastCh]! & H_LEFT_BLOCK) !== 0) {
          while (i < len) {
            const ch = text.charCodeAt(i);
            if (ch < 128 && (HC[ch]! & H_LEFT_BLOCK) !== 0) i += 1;
            else break;
          }
          i += 1;
        }
      }
      continue;
    }

    // No match at `i`: if `c0` is left-blocked (`[\w./#&:@-]`), skip the entire contiguous
    // left-blocked run plus the single char immediately following it (which is preceded by a
    // left-blocked char and therefore cannot satisfy `(?<![\w./#&:@-])`).
    if (c0 < 128 && (HC[c0]! & H_LEFT_BLOCK) !== 0) {
      i += 1;
      while (i < len) {
        const ch = text.charCodeAt(i);
        if (ch < 128 && (HC[ch]! & H_LEFT_BLOCK) !== 0) i += 1;
        else break;
      }
      i += 1;
    } else {
      i += 1;
    }
  }

  return found;
}

/** Resolves an inline code span (e.g. `` `af37618c` `` or a full UUID) when it uniquely names a helper. */
export function helperCodeTarget(code: string, helpers: HelperLinkIndex): HelperLinkTarget | undefined {
  if (!helpers.targets.length) return undefined;
  const trimmed = code.trim();
  if (!trimmed || trimmed.length < MIN_HELPER_PREFIX || hasForbiddenIdChar(trimmed)) return undefined;
  if (isUuidOrHexExact(trimmed)) return helpers.resolve(trimmed);
  if (hasDigit(trimmed)) return helpers.resolve(trimmed);
  return undefined;
}

/** Reads this chat's `HelperLinkIndex` from `HelperLinksContext`, falling back to `AgentOpenContext` and `SubsessionContext` when rendered standalone. */
export function useHelperLinks(): HelperLinkIndex {
  const explicit = useContext(HelperLinksContext);
  const agentOpen = useContext(AgentOpenContext);
  const agentNames = useContext(AgentNamesContext);
  const subsessions = useContext(SubsessionContext);

  return useMemo(() => {
    if (explicit !== null) return explicit;
    if (!agentOpen && !subsessions) return NO_HELPER_LINKS;

    const targets: HelperLinkTarget[] = [];
    if (agentOpen) {
      for (const [agentId, viewId] of agentOpen.views) {
        const label = agentNames.get(agentId) ?? "Subagent";
        targets.push({
          id: viewId,
          kind: "subagent",
          label,
          ids: uniqueIds([viewId, agentId]),
          open: () => agentOpen.open(viewId),
        });
      }
    }
    if (subsessions) {
      for (const entry of subsessions.store.senderEntries().values()) {
        const ids = uniqueIds([entry.sessionId, entry.agentSessionId]);
        if (ids.length === 0) continue;
        const { label, detail } = sessionLabelAndDetail(entry);
        targets.push({
          id: entry.sessionId,
          kind: "subsession",
          label,
          ...(detail ? { detail } : {}),
          ...(entry.harness ? { harness: entry.harness } : {}),
          ids,
          open: () => subsessions.open(entry.sessionId),
        });
      }
    }
    return createHelperLinkIndex(targets);
  }, [explicit, agentOpen, agentNames, subsessions]);
}
