// Child helper / subagent link resolution for chat Markdown.
//
// When a parent agent mentions one of its own running or finished helpers by full UUID or short
// prefix (e.g. `af37618c`), or writes an explicit `[label](conversation://<id>)` link, cmux-next
// resolves it to that helper inside the app instead of letting the bare-SHA matcher turn it into
// a GitHub commit link.
import { createContext, useContext, useMemo } from "react";
import type { AcpmuxSessionEntry } from "../sessionList";
import { sessionIndex } from "../sessionIndex";
import type { Subagent } from "../subagents/subagent";
import { SubsessionContext } from "../subagents/subsessions";
import { AgentNamesContext, AgentOpenContext, looksLikeId } from "./agentNames";

/// Minimum prefix length for bare helper id matching (matches GitHub short commit SHA length).
export const MIN_HELPER_PREFIX = 7;

export type HelperLinkKind = "subagent" | "subsession";

export type HelperLinkTarget = {
  /** Target id opened inside cmux (`Subagent.id` or `AcpmuxSessionEntry.sessionId`). */
  id: string;
  /** Whether clicking opens an inline subagent view or a child session. */
  kind: HelperLinkKind;
  /** Role or title shown in tooltip and accessible label. */
  label: string;
  /** Optional secondary detail (e.g. task description when distinct from `label`). */
  detail?: string;
  /** Harness name when known (used for the helper icon). */
  harness?: string;
  /** All known identifiers for this helper (id, agentId/conversationId, sessionId, agentSessionId, child, session). */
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

const HEX_ONLY_RE = /^[0-9a-f]+$/;
const UUID_OR_HEX_EXACT_RE = /^(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{7,40})$/i;
// Same surrounding boundaries as GitHub commit SHA matching (`githubReferences.ts` COMMIT):
// never inside a word, path, URL, `#` color, or explicit `owner/repo@sha` commit reference.
const HELPER_TOKEN_RE =
  /(?<![\w./#&:@-])(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|[0-9a-f]{7,40})(?![\w-])/gi;
const CONVERSATION_HREF_RE = /^conversation:\/\/([^\s/?#]+)\/?$/i;
const GENERIC_HELPER_LABEL_RE = /^(?:sub[ -]?agent|sub[ -]?session|helper|agent)$/iu;
const OPAQUE_HELPER_LABEL_RE = /(?:^|\/)(?:optchat-[0-9a-f]{8,}(?:-[0-9a-f]+)*|toolu_[0-9a-z]+)$/iu;

function targetIdentityKey(target: Pick<HelperLinkTarget, "kind" | "id">): string {
  return `${target.kind}:${target.id}`;
}

function matchesAnyHelperId(text: string, ids: readonly string[]): boolean {
  const query = text.trim().toLowerCase();
  if (!query) return false;
  const isHex = HEX_ONLY_RE.test(query);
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
  const unwrapped = trimmed.replace(/^`+([^`]+)`+$/, "$1").trim();
  const candidate = conversationHrefId(unwrapped) ?? unwrapped;
  return matchesAnyHelperId(candidate, [helper.id, ...helper.ids]);
}

/** Real human title for `helper` when known (never a raw/opaque id or generic "Subagent"/"Helper" fallback). */
export function helperDisplayTitle(helper: Pick<HelperLinkTarget, "id" | "ids" | "label">): string | undefined {
  return cleanLabel(helper.label, [helper.id, ...helper.ids]);
}

/** What `helper`'s chip shows and says: its title where the reply wrote only an id (`title`), else what was written, and a
 *  tooltip where that adds anything (the role or title, the task under it). */
export function helperChipWords(
  helper: HelperLinkTarget,
  written: string | undefined,
): { title?: string; tip?: string; under?: string } {
  const detail = helper.detail && helper.detail !== helper.label ? helper.detail : undefined;
  const named = helperDisplayTitle(helper);
  const title = written !== undefined && named !== undefined && isHelperIdText(written, helper) ? named : undefined;
  const words =
    title === undefined ? { tip: helper.label, under: detail } : { title, tip: helper.label, under: detail };
  return (title ?? written?.trim()) === helper.label ? { ...words, tip: detail, under: undefined } : words;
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
    const isHex = HEX_ONLY_RE.test(query);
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
  return JSON.stringify([
    fallbackHarness ?? "",
    agents.map((agent) => [
      agent.id,
      agent.agentId ?? "",
      (agent as { conversationId?: string }).conversationId ?? "",
      agent.child ?? "",
      agent.session ?? "",
      agent.name ?? "",
      agent.task ?? "",
      agent.harness ?? "",
    ]),
    childSessions.map((entry) => [
      entry.sessionId,
      entry.agentSessionId ?? "",
      entry.displayName ?? "",
      entry.displayTitle ?? "",
      entry.title ?? "",
      entry.name ?? "",
      entry.harness ?? "",
    ]),
  ]);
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
  const isHex = HEX_ONLY_RE.test(query);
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
  return CONVERSATION_HREF_RE.exec(href.trim())?.[1];
}

const escapeRegExp = (value: string) => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const nonHexPatterns = new WeakMap<HelperLinkIndex, RegExp | null>();

function nonHexIdPattern(helpers: HelperLinkIndex): RegExp | null {
  if (nonHexPatterns.has(helpers)) return nonHexPatterns.get(helpers)!;
  const literals = new Set<string>();
  for (const target of helpers.targets) {
    for (const id of target.ids) {
      const trimmed = id.trim();
      if (trimmed.length < MIN_HELPER_PREFIX) continue;
      if (UUID_OR_HEX_EXACT_RE.test(trimmed)) continue;
      // Only match ID-shaped non-hex tokens (contain a digit and no spaces) to avoid prose words.
      if (!/\d/.test(trimmed) || /[\s/:#?=@\\]/.test(trimmed)) continue;
      literals.add(trimmed);
    }
  }
  const sorted = [...literals].sort((a, b) => b.length - a.length);
  const pattern = sorted.length
    ? new RegExp(`(?<![\\w./#&:@-])(?:${sorted.map(escapeRegExp).join("|")})(?![\\w-])`, "gi")
    : null;
  nonHexPatterns.set(helpers, pattern);
  return pattern;
}

/** Finds all bare helper id tokens (UUIDs, 7-40 char hex prefixes, or exact ID-shaped helper ids) in prose. */
export function helperReferences(text: string, helpers: HelperLinkIndex): HelperReference[] {
  if (text.length < MIN_HELPER_PREFIX || helpers.targets.length === 0) return [];
  const found: HelperReference[] = [];

  for (const match of text.matchAll(HELPER_TOKEN_RE)) {
    const token = match[0];
    const helper = helpers.resolve(token);
    if (!helper) continue;
    found.push({ start: match.index!, end: match.index! + token.length, text: token, helper });
  }

  const extra = nonHexIdPattern(helpers);
  if (extra) {
    for (const match of text.matchAll(extra)) {
      const token = match[0];
      const helper = helpers.resolve(token);
      if (!helper) continue;
      found.push({ start: match.index!, end: match.index! + token.length, text: token, helper });
    }
  }

  if (found.length <= 1) return found;
  found.sort((a, b) => a.start - b.start || b.end - a.end);
  return found.filter((ref, index, all) => index === 0 || ref.start >= all[index - 1]!.end);
}

/** Resolves an inline code span (e.g. `` `af37618c` `` or a full UUID) when it uniquely names a helper. */
export function helperCodeTarget(code: string, helpers: HelperLinkIndex): HelperLinkTarget | undefined {
  if (!helpers.targets.length) return undefined;
  const trimmed = code.trim();
  if (!trimmed || trimmed.length < MIN_HELPER_PREFIX || /[\s/:#?=@\\]/.test(trimmed)) return undefined;
  if (UUID_OR_HEX_EXACT_RE.test(trimmed)) return helpers.resolve(trimmed);
  if (/\d/.test(trimmed)) return helpers.resolve(trimmed);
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
