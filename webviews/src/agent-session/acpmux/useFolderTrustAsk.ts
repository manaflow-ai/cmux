import { useCallback, useEffect, useLayoutEffect, useState } from "react";
import {
  KEPT_TRUST_KEY,
  agentHomeTrust,
  readFolderTrust,
  folderOnly,
  readTrust,
  sessionTrust,
  type FolderTrust,
  type TrustLevel,
  type TrustRepo,
  type TrustSource,
} from "./folderTrust";
import type { StringKey } from "./i18n";
import { trustRefusal } from "./trustRefusal";
import { knownRefusalText, missingFolder } from "./transportErrors";

/// The chat's trust question: "ask" while the folder is unknown for the chat's agent, then the answer with its Undo, or "failed" if saving it failed. `repo`: repository holding the folder (the question offers to trust it whole); `via`: the folder the answer was made for, when not this one.
export type FolderTrustAsk = { cwd: string; repo?: TrustRepo; via?: string } & (
  | { state: "ask" | "remote" }
  /// `reason`: why the save failed, in the pane's words (absent unless the pane words it).
  /// `gone`: the folder does not exist where its answer is kept, so no answer can ever save: the
  /// card says only that, with no Trust to press again (Leo 2026-11-29, a card offering to trust
  /// `/home/cmux/.acpmux`, "this weird thing happened").
  | { state: "failed"; reason?: string; gone?: true }
  | { state: "decided"; level: Exclude<TrustLevel, "unknown"> }
);

/// The question again after a failed save. Shows "Couldn't save that. Try again."; a reason appears under it only when the pane words that reason itself. The host's own words go to the log.
export function failedAsk(cwd: string, error: unknown): FolderTrustAsk {
  const reason = knownRefusalText(error);
  if (!reason) console.warn("agent pane: saving the trust answer failed", error);
  const gone = missingFolder(error) !== undefined;
  return { cwd, state: "failed", ...(reason ? { reason } : {}), ...(gone ? { gone: true as const } : {}) };
}

/// Where the folder's answer lives: the trusted grant names it, and Undo forgets it there.
/// `recorded: false`: no answer of the person's holds it (an auto-trust rule, an agent's own level).
export type TrustScope = { cwd: string; via?: string; repo?: TrustRepo; recorded?: false };

/// The folder an answer for `ask` is recorded for: the repository when in one (covers every worktree), else the folder.
export function answerFolder(ask: { cwd: string; repo?: TrustRepo }, scope: "repo" | "folder"): string {
  return scope === "repo" && ask.repo ? ask.repo.root : ask.cwd;
}

const STALE_VISIT = "stale:";

/// A folder question, or its saving answer, holds only the chat it was asked in: same session id and, when named, same visit. Fresh chats share no session id, so the visit (`trustVisit` in App.tsx) separates them.
export function inThisVisit(
  held: false | undefined | { sessionId?: string; visit?: string },
  sessionId: string | undefined,
  visit: unknown,
): boolean {
  if (!held || held.sessionId !== sessionId) return false;
  // A stale render (trustVisit's symbol) or a request made from one (`visitOf` marks it) matches no chat.
  if (typeof visit === "symbol" || held.visit?.startsWith(STALE_VISIT)) return false;
  // An established chat is its own scope across visits (A → B → A keeps its question); only fresh chats are told apart by visit.
  if (sessionId !== undefined) return true;
  return held.visit === undefined || held.visit === visit;
}

/// The visit to record on a held question or retry. No client (gallery frame) records none. A stale render's symbol records a mark no visit matches, so it never shows in another chat.
export function visitOf(visit: unknown): { visit?: string } {
  if (typeof visit === "string") return { visit };
  if (typeof visit === "symbol") return { visit: `${STALE_VISIT}${crypto.randomUUID()}` };
  return {};
}

/// A held Trust retry's key: an established chat's session id, or for a fresh chat the visit it was refused in (none: unbound). A → B → A finds A's retry.
const retryKey = (chat: string | undefined, visit: unknown): string =>
  chat !== undefined ? `c${chat.length}:${chat}` : typeof visit === "string" ? `v${visit.length}:${visit}` : "-";

/// Why Send is off; empty means a trust read in flight. `shownAbove`: the question over the card already says it, so no card caption (Send's tooltip keeps it).
export type SendBlock = { reason?: StringKey; shownAbove?: boolean };

/// Each block is one frozen object, so renders hand the composer the same value: a new `{}` per render redrew the composer on every pane render during reads, and a reconnect reads every folder.
const READING: SendBlock = Object.freeze({});
const ANSWER_FIRST: SendBlock = Object.freeze({ reason: "trust.answerFirst", shownAbove: true });
const REMOTE: SendBlock = Object.freeze({ reason: "trust.remote" });
const NOT_TRUSTED: SendBlock = Object.freeze({ reason: "trust.notTrustedNoPrompts" });

/// The block handed to the composer (App.tsx): the trust question holds Send only for a remote chat and Start Agent (`holds`). A read in flight is no block, so a reconnect's reads leave the composer be.
export function composerTrustBlock(holds: boolean, blocked: SendBlock | undefined): SendBlock | undefined {
  if (!blocked?.reason) return undefined;
  return holds ? blocked : undefined;
}

/// Whether the folder's trust question draws above the composer. An open question waits for a
/// prompt: it draws once one is held for it or acpmux refused one, or while Send is off under it (a remote chat, Start
/// Agent), never on a new or idle chat before anything was sent (Lucas 2026-12-10). A failed save, a
/// remote question and a Don't trust answer always draw.
export function trustQuestionDrawn(
  ask: FolderTrustAsk | undefined,
  sent: { held: boolean; refused: boolean; sendOff: boolean },
): boolean {
  if (!ask) return false;
  if (ask.state === "decided") return ask.level === "untrusted";
  if (ask.state === "ask") return sent.held || sent.refused || sent.sendOff;
  return true;
}

/// Whether the page's trust question still waits for its folder's read, and who waits for that read to end. The host asks through `window.cmuxAcpmuxTrustRead`: a New Tab page that took another folder out of sight shows in its pane once the question is in place, so the composer does not move after it (CmuxNextAgentPane AgentPaneView+NewTabOwedFrame).
const pageRead = { reading: false, waiting: [] as (() => void)[] };

function notePageRead(reading: boolean): void {
  pageRead.reading = reading;
  if (reading) return;
  const waiting = pageRead.waiting;
  pageRead.waiting = [];
  for (const done of waiting) done();
}

/// Resolves once no read holds the page's trust question back: at once when none is on the way.
export function pageTrustRead(): Promise<void> {
  if (!pageRead.reading) return Promise.resolve();
  return new Promise((done) => {
    pageRead.waiting.push(done);
  });
}

declare global {
  interface Window {
    /// The host's wait for the folder's trust question (CmuxNextAgentPane AgentPaneView+NewTabOwedFrame).
    cmuxAcpmuxTrustRead?: () => Promise<void>;
  }
}
if (typeof window !== "undefined") window.cmuxAcpmuxTrustRead = pageTrustRead;

/// The last answer read per folder, kept for the next chat there (another tab, workspace, or pooled page): a switch draws known trust from its first render and the read only refreshes it (Leo 2026-10-19: the permission UI flickered on every switch while each read was in flight). acpmux still refuses a prompt the current trust disallows (`trust_gate.rs`), and that refusal rereads the folder.
const KNOWN_KEY = KEPT_TRUST_KEY;
const KNOWN_LIMIT = 200;
let known: Map<string, FolderTrust> | undefined;

function knownTrust(): Map<string, FolderTrust> {
  if (known) return known;
  known = new Map();
  try {
    known = keptTrustFrom(window.localStorage.getItem(KNOWN_KEY));
  } catch {
    // No storage (a private page, a test): this page's reads still count.
  }
  return known;
}

/// The kept answers as written (``keptTrustText``), each under the folder spelling the chat asked with (`key`): acpmux answers for the resolved path (trust.rs `normalize_cwd`: /var is /private/var, no trailing slash). Kept under `cwd` alone, a relaunch found nothing, drew no question until the read ~1 s later, and the chat jumped 91 px at the swap from the copy (relaunch-shift round 3; Leo, 2026-11-11: "this is so wack idk what happened after restarting the loading is so wack"). An older page's list has no `key`: `cwd` is it.
export function keptTrustFrom(text: string | null | undefined): Map<string, FolderTrust> {
  const kept = new Map<string, FolderTrust>();
  const saved = JSON.parse(text ?? "[]") as unknown;
  if (!Array.isArray(saved)) return kept;
  for (const value of saved) {
    const trust = readTrust(value);
    if (!trust) continue;
    const key = (value as { key?: unknown }).key;
    kept.set(typeof key === "string" && key ? key : trust.cwd, trust);
  }
  return kept;
}

/// The kept answers to write, each with its lookup spelling (``keptTrustFrom``). An older page reads the same shape by `cwd` and ignores `key`.
export function keptTrustText(kept: Map<string, FolderTrust>): string {
  return JSON.stringify([...kept].map(([key, trust]) => (key === trust.cwd ? trust : { ...trust, key })));
}

/// Test relaunch: the next read of kept answers comes from storage, as a new page's does.
export function relaunchKeptTrust(): void {
  known = undefined;
}

function writeKnownTrust(map: Map<string, FolderTrust>) {
  try {
    const raw = keptTrustText(map);
    if (window.localStorage.getItem(KNOWN_KEY) !== raw) window.localStorage.setItem(KNOWN_KEY, raw);
  } catch {}
}
function rememberTrust(cwd: string, trust: FolderTrust | undefined) {
  const map = knownTrust();
  map.delete(cwd);
  if (trust) map.set(cwd, trust);
  while (map.size > KNOWN_LIMIT) map.delete(map.keys().next().value!);
  writeKnownTrust(map);
}

/// The agent acpmux's gate reads for each chat's folder (`FolderTrust.family`, last read): a launcher like `claude-sr2` is Claude there. Kept per chat, not folder, so a switch back draws the chat's answer from its first render.
const GATE_FAMILY_LIMIT = 200;
const gateFamilies = new Map<string, string>();

function gateFamily(sessionId: string | undefined, family: string | undefined): string | undefined {
  return (sessionId !== undefined ? gateFamilies.get(sessionId) : undefined) ?? family;
}

function rememberGateFamily(sessionId: string, family: string) {
  gateFamilies.delete(sessionId);
  gateFamilies.set(sessionId, family);
  while (gateFamilies.size > GATE_FAMILY_LIMIT) gateFamilies.delete(gateFamilies.keys().next().value!);
}

/// Drops kept answers of folders under `folder` (its repository's answer changed), so their next chat reads again instead of drawing a stale answer.
function forgetUnder(folder: string) {
  const map = knownTrust();
  const inside = (cwd: string) => cwd === folder || cwd.startsWith(folder.endsWith("/") ? folder : `${folder}/`);
  for (const [cwd, trust] of map)
    if (inside(cwd) || trust.via === folder || trust.repo?.root === folder) map.delete(cwd);
  writeKnownTrust(map);
}

/// What acpmux's last trust refusal for a chat said: the folder (named, else the chat's own: `unnamed`) and the level its gate read.
type Refused = { cwd: string; level: TrustLevel; unnamed?: true };

/// What a folder's trust shows for a chat with `family`: the question, a decision, or trusted.
function shownTrust(trust: FolderTrust, cwd: string, family: string | undefined, canAnswer: boolean) {
  const level = sessionTrust(trust, family);
  const scope = {
    cwd,
    ...(trust.repo ? { repo: trust.repo } : {}),
    ...(trust.via ? { via: trust.via } : {}),
  };
  return {
    ask:
      level === "unknown"
        ? ({ ...scope, state: canAnswer ? "ask" : "remote" } as FolderTrustAsk)
        : level === "untrusted"
          ? ({ ...scope, state: "decided", level } as FolderTrustAsk)
          : undefined,
    trusted: level === "trusted",
    scope: { ...scope, ...(trust.decided === false || trust.auto ? { recorded: false } : {}) } as TrustScope,
  };
}

/// The question acpmux's last refusal (`said`) asks, when it outranks `read`: acpmux's gate is the authority, so a read showing no question (auto-trust rule) still shows the refusal's, and a refusal for another spelling asks about the folder acpmux named. Leo 2026-10-21: the pane said only "Not sent: trust.pending", with no Trust button to clear it.
function refusedShown(
  said: Refused | undefined,
  folder: string,
  read: ReturnType<typeof shownTrust> | undefined,
  repo: TrustRepo | undefined,
  family: string | undefined,
  canAnswer: boolean,
) {
  if (!said) return undefined;
  // A refusal that named no folder (older acpmux, a prewarm for another chat's folder) is taken as the chat's own, but a read saying trusted outranks it (cmux#66062: a trusted folder asked again).
  if (said.unnamed && read?.trusted) return undefined;
  // The read's question stands only when it matches the gate: pending for `trust.pending`, Don't trust's for `trust.untrusted`. A read saying "untrusted" while the gate says pending is stale and would hide the Trust button.
  const readAgrees = read?.ask !== undefined && (read.ask.state === "decided") === (said.level === "untrusted");
  if (readAgrees && said.cwd === folder) return undefined;
  const forced = shownTrust(
    { cwd: said.cwd, level: said.level, ...(said.cwd === folder && repo ? { repo } : {}) },
    said.cwd,
    family,
    canAnswer,
  );
  return { ...forced, trusted: false };
}

/// Whether the next launch's first frame draws `ask` for `cwd`: it seeds from the kept answer (`seed`, ``knownTrust`` or ``agentHomeTrust``) before any read, so an ask only this page holds (refusal, failed save, unkept read) is not drawn. The relaunch copy omits it (chatSnapshot/shared.ts SNAPSHOT_TRANSIENT_ATTRIBUTE); drawing it jumped the chat 91 px at the swap.
export function askDrawnAtLaunch(
  ask: FolderTrustAsk | undefined,
  cwd: string | undefined,
  seed: FolderTrust | undefined,
  family: string | undefined,
  canAnswer: boolean,
  forced: boolean,
): boolean {
  if (!ask) return true;
  if (forced || !seed || !cwd) return false;
  return sameAsk(shownTrust(seed, cwd, family, canAnswer).ask, ask);
}

/// Same scope drawn: a read matching what the pane shows draws nothing again.
function sameScope(left: TrustScope | undefined, right: TrustScope | undefined): boolean {
  return (
    left === right ||
    (left !== undefined &&
      right !== undefined &&
      left.cwd === right.cwd &&
      left.via === right.via &&
      left.recorded === right.recorded &&
      left.repo?.root === right.repo?.root &&
      left.repo?.worktree === right.repo?.worktree)
  );
}

/// The keys a chat's question is drawn under: another chat, folder, or authority draws its own.
const kp = (v: unknown) =>
  typeof v === "string"
    ? `s${v.length}:${v}`
    : typeof v === "number" || typeof v === "boolean"
      ? String(v)
      : v == null
        ? "-"
        : `j:${JSON.stringify(v)}`;
const chatKeyOf = (a: number, b?: string, c?: string, d?: string, e?: boolean, f?: boolean, g?: unknown) =>
  `${a}|${kp(b)}|${kp(c)}|${kp(d)}|${e ? 1 : 0}|${f ? 1 : 0}|${kp(g)}`;
const folderKeyOf = (a: number, b?: string, c?: boolean, d?: boolean) => `${a}|${kp(b)}|${c ? 1 : 0}|${d ? 1 : 0}`;

function sameAsk(left: FolderTrustAsk | undefined, right: FolderTrustAsk | undefined): boolean {
  return (
    left === right ||
    (left !== undefined &&
      right !== undefined &&
      left.cwd === right.cwd &&
      left.state === right.state &&
      left.via === right.via &&
      left.repo?.root === right.repo?.root &&
      left.repo?.worktree === right.repo?.worktree &&
      (left.state === "decided" ? left.level : undefined) === (right.state === "decided" ? right.level : undefined) &&
      (left.state === "failed" ? left.reason : undefined) === (right.state === "failed" ? right.reason : undefined))
  );
}

/// The trust question for the chat in `cwd`, asked once the folder is known (a new chat before its first prompt). No prompt goes while it is open or after Don't trust: `blocked` says why, and acpmux refuses too (`trust_gate.rs`). Another chat or folder asks again; Trust's answer goes on the next prompt (`prompts` grows), Don't trust's stays with its Undo.
///
/// A refusal for a folder the pane did not know (host-filled new chat) asks about the folder acpmux named (`refused`); Trust then resends the held prompt; Don't trust leaves it in the composer with the reason.
type HeldTrustRetry = {
  again: () => void;
  declined?: () => void;
  cwds: (string | undefined)[];
  family?: string;
  ready: boolean;
};

type TrustCurrent = {
  sessionId: string | undefined;
  cwd: string | undefined;
  canAnswer: boolean;
  local: boolean;
  authorityEpoch: number;
};

type TrustSwitchDecision =
  | { kind: "known"; ask: FolderTrustAsk | undefined; trusted: boolean; scope: TrustScope | undefined }
  | { kind: "ownRefusal"; ask: FolderTrustAsk | undefined }
  | { kind: "fromOther"; reading: boolean }
  | { kind: "clearTrustedDecided" }
  | {
      kind: "otherFolder";
      ask: FolderTrustAsk | undefined;
      trusted: boolean;
      scope: TrustScope | undefined;
      reading: boolean;
    };

function retryKeysOf(chat: string | undefined, visit: unknown): string[] {
  return chat === undefined && typeof visit === "string"
    ? [retryKey(chat, visit), retryKey(chat, undefined)]
    : [retryKey(chat, undefined)];
}

function createFolderTrustStore(
  initialAuthority: { value: unknown; canAnswer: boolean; local: boolean },
  initialCurrent: Omit<TrustCurrent, "authorityEpoch">,
  initialFamily: string | undefined,
) {
  let authorityState = { ...initialAuthority, epoch: 0 };
  let owner = { key: "", epoch: 0, initialized: false };
  let lastRead: { cwd: string; trust: FolderTrust } | undefined;
  const refusedTrust = new Map<string | undefined, Refused>();
  const resend = new Map<string, HeldTrustRetry>();
  const answers = new Map<string, number>();
  let askFromRefusal: { sessionId?: string } | undefined;
  let saving = false;
  let decidedAt: number | undefined;
  let undoTimer: ReturnType<typeof setTimeout> | undefined;
  let mounted = true;
  let current: TrustCurrent = { ...initialCurrent, authorityEpoch: 0 };
  let familyNow = initialFamily;

  return {
    advanceAuthority(value: unknown, canAnswer: boolean, local: boolean): number {
      if (authorityState.value !== value || authorityState.canAnswer !== canAnswer || authorityState.local !== local) {
        authorityState = { value, canAnswer, local, epoch: authorityState.epoch + 1 };
        lastRead = undefined;
        refusedTrust.clear();
        resend.clear();
        answers.clear();
        askFromRefusal = undefined;
        saving = false;
        decidedAt = undefined;
        clearTimeout(undoTimer);
      }
      return authorityState.epoch;
    },
    authorityEpochNow(): number {
      return authorityState.epoch;
    },
    advanceOwner(chatKey: string): number {
      if (!owner.initialized) {
        owner = { key: chatKey, epoch: 0, initialized: true };
      } else if (owner.key !== chatKey) {
        owner = { key: chatKey, epoch: owner.epoch + 1, initialized: true };
      }
      return owner.epoch;
    },
    ownerEpochNow(): number {
      return owner.epoch;
    },
    syncRender(nextCurrent: TrustCurrent, nextFamily: string | undefined) {
      current = nextCurrent;
      familyNow = nextFamily;
    },
    currentNow(): TrustCurrent {
      return current;
    },
    familyNow(): string | undefined {
      return familyNow;
    },
    setFamilyNow(next: string | undefined) {
      familyNow = next;
    },
    isMounted(): boolean {
      return mounted;
    },
    setMounted(value: boolean) {
      mounted = value;
    },
    isSaving(): boolean {
      return saving;
    },
    setSaving(value: boolean) {
      saving = value;
    },
    getDecidedAt(): number | undefined {
      return decidedAt;
    },
    setDecidedAt(value: number | undefined) {
      decidedAt = value;
    },
    clearUndoTimer() {
      clearTimeout(undoTimer);
    },
    scheduleUndoTimer(fn: () => void, ms: number) {
      clearTimeout(undoTimer);
      undoTimer = setTimeout(fn, ms);
    },
    getLastRead() {
      return lastRead;
    },
    setLastRead(value: { cwd: string; trust: FolderTrust } | undefined) {
      lastRead = value;
    },
    getRefused(sessionId: string | undefined): Refused | undefined {
      return refusedTrust.get(sessionId);
    },
    setRefused(sessionId: string | undefined, value: Refused) {
      refusedTrust.set(sessionId, value);
    },
    deleteRefused(sessionId: string | undefined) {
      refusedTrust.delete(sessionId);
    },
    getAskFromRefusal(): { sessionId?: string } | undefined {
      return askFromRefusal;
    },
    setAskFromRefusal(value: { sessionId?: string } | undefined) {
      askFromRefusal = value;
    },
    getAnswerCount(folder: string): number {
      return answers.get(folder) ?? 0;
    },
    bumpAnswerCount(folder: string) {
      answers.set(folder, (answers.get(folder) ?? 0) + 1);
    },
    heldRetry(chat: string | undefined, visit: unknown): { key: string; held: HeldTrustRetry } | undefined {
      for (const key of retryKeysOf(chat, visit)) {
        const held = resend.get(key);
        if (held) return { key, held };
      }
      return undefined;
    },
    setRetry(key: string, held: HeldTrustRetry) {
      resend.set(key, held);
    },
    deleteRetry(key: string) {
      resend.delete(key);
    },
    clearRetries(chat: string | undefined, visit: unknown) {
      for (const key of retryKeysOf(chat, visit)) resend.delete(key);
    },
    pruneForeignReadyRetries(chat: string | undefined, visit: unknown) {
      const mine = new Set(retryKeysOf(chat, visit));
      for (const [key, waiting] of resend) if (!mine.has(key) && waiting.ready) resend.delete(key);
    },
    reconcileSwitch(
      sameFolder: boolean,
      sessionId: string | undefined,
      cwd: string | undefined,
      familyGate: string | undefined,
      canAnswer: boolean,
      remembers: boolean,
      local: boolean,
    ): TrustSwitchDecision {
      const known = lastRead && sameFolder && lastRead.cwd === cwd ? lastRead.trust : undefined;
      if (sameFolder && known && cwd) {
        const read = shownTrust(known, cwd, familyGate, canAnswer);
        const forced = refusedShown(refusedTrust.get(sessionId), cwd, read, known.repo, familyGate, canAnswer);
        askFromRefusal = forced ? { sessionId } : undefined;
        const shown = forced ?? read;
        return { kind: "known", ask: shown.ask, trusted: shown.trusted, scope: shown.scope };
      }
      if (sameFolder) {
        const own = cwd
          ? refusedShown(refusedTrust.get(sessionId), cwd, undefined, undefined, familyGate, canAnswer)
          : undefined;
        const fromOther = askFromRefusal && askFromRefusal.sessionId !== sessionId;
        askFromRefusal = own ? { sessionId } : undefined;
        if (own) return { kind: "ownRefusal", ask: own.ask };
        if (fromOther) return { kind: "fromOther", reading: Boolean(cwd) };
        return { kind: "clearTrustedDecided" };
      }
      const trust = cwd && remembers ? knownTrust().get(cwd) : undefined;
      const seeded = trust ?? (cwd && local ? agentHomeTrust(cwd) : undefined);
      const shown =
        seeded && cwd
          ? shownTrust(seeded, cwd, familyGate, canAnswer)
          : { ask: undefined, trusted: false, scope: undefined };
      return {
        kind: "otherFolder",
        ask: shown.ask,
        trusted: shown.trusted,
        scope: shown.scope,
        reading: Boolean(cwd) && !seeded,
      };
    },
    readRefusalFlags(
      sessionId: string | undefined,
      _revision: number,
      _ask: FolderTrustAsk | undefined,
      _reading: boolean,
      _reads: number,
      _authorityEpoch: number,
    ) {
      return {
        hasRefused: refusedTrust.has(sessionId),
        fromAnyRefusal: askFromRefusal !== undefined,
        fromThisSession: askFromRefusal?.sessionId === sessionId,
      };
    },
  };
}

type FolderTrustStore = ReturnType<typeof createFolderTrustStore>;

async function runFolderTrustSave(params: {
  store: FolderTrustStore;
  source: TrustSource;
  level: TrustLevel;
  folder: string | undefined;
  ask: FolderTrustAsk | undefined;
  cwd: string | undefined;
  scope: TrustScope | undefined;
  sessionId: string | undefined;
  prompts: number;
  remembers: boolean;
  canAnswer: boolean;
  local: boolean;
  authorityEpoch: number;
  ownerEpoch: number;
  visitValue: unknown;
  bumpRevision: () => void;
  sameAuthority: () => boolean;
  sameVisit: () => boolean;
  setReading: (value: boolean) => void;
  setReads: (update: (count: number) => number) => void;
  setAsk: (value: FolderTrustAsk | undefined) => void;
  setTrusted: (value: boolean) => void;
  setScope: (update: TrustScope | undefined | ((was: TrustScope | undefined) => TrustScope | undefined)) => void;
  setJustTrusted: (value: boolean) => void;
}) {
  const {
    store,
    source,
    level,
    folder,
    ask,
    cwd,
    scope,
    sessionId,
    prompts,
    remembers,
    canAnswer,
    local,
    authorityEpoch,
    ownerEpoch,
    visitValue,
    bumpRevision,
    sameAuthority,
    sameVisit,
    setReading,
    setReads,
    setAsk,
    setTrusted,
    setScope,
    setJustTrusted,
  } = params;
  if ((!ask && !cwd) || store.isSaving() || !store.isMounted() || !sameAuthority() || !sameVisit()) return;
  bumpRevision();
  store.setSaving(true);
  const asked = { sessionId, cwd: ask?.cwd ?? cwd! };
  // The chat the answer was made in; the asked folder may be another spelling of its folder
  // (the one acpmux named in a refusal).
  const chatCwd = store.currentNow().cwd;
  const refusalBeforeSave = store.getRefused(sessionId);
  const repo = ask?.repo ?? (scope?.cwd === asked.cwd ? scope.repo : undefined);
  const recorded = folder ?? asked.cwd;
  const stillHere = () => {
    const now = store.currentNow();
    return (
      store.isMounted() &&
      sameAuthority() &&
      sameVisit() &&
      now.authorityEpoch === authorityEpoch &&
      store.ownerEpochNow() === ownerEpoch &&
      now.sessionId === asked.sessionId &&
      now.cwd === chatCwd
    );
  };
  try {
    await source.set(recorded, level);
    // Fence every effect (cache/refusal mutations, forced composer replay): the same UUID and
    // cwd can belong to another machine or newer connection.
    if (!store.isMounted() || !sameAuthority()) return;
    // A newer refusal for this chat, arriving mid-save, owns the question and its replay even
    // on the same render/visit; don't replace it with the older save's folder or callback.
    if (store.getRefused(asked.sessionId) !== refusalBeforeSave) return;
    if (store.getRefused(asked.sessionId) === refusalBeforeSave) store.deleteRefused(asked.sessionId);
    if (store.getAskFromRefusal()?.sessionId === asked.sessionId) store.setAskFromRefusal(undefined);
    // With an alternate-cwd refusal, `asked.cwd` is acpmux's folder and `chatCwd` the folder
    // whose read is in flight. Invalidate both generations so a late answer can't revive the
    // question after Trust.
    const answerFolders = [asked.cwd, recorded, chatCwd].filter((value): value is string => Boolean(value));
    for (const key of new Set(answerFolders)) {
      store.bumpAnswerCount(key);
    }
    // Undo leaves each agent's own level to answer: the next read says which.
    const where = { ...(repo ? { repo } : {}), ...(recorded !== asked.cwd ? { via: recorded } : {}) };
    const answer: FolderTrust | undefined =
      level === "unknown" ? undefined : { cwd: asked.cwd, level, decided: true, ...where };
    if (remembers) {
      // The repository's kept answer may be the one just changed: read again.
      if (recorded !== asked.cwd) forgetUnder(recorded);
      rememberTrust(asked.cwd, answer);
    }
    store.setLastRead(answer && { cwd: asked.cwd, trust: answer });
    if (!stillHere()) {
      // The user may have switched to another chat in the same folder mid-save, whose refresh
      // may have drawn the pre-answer question. Reconcile it, keeping that chat's own later
      // refusal. Never resend A in B.
      const now = store.currentNow();
      if (!store.isMounted() || !chatCwd || now.cwd !== chatCwd || now.canAnswer !== canAnswer || now.local !== local)
        return;
      // Equal paths on different peers are different folders. Only a local answer projects by
      // path; a remote chat asks its source again.
      if (!answer || !remembers) {
        setReading(Boolean(chatCwd));
        setReads((count) => count + 1);
        return;
      }
      const read = shownTrust({ ...answer, cwd: chatCwd }, chatCwd, store.familyNow(), canAnswer);
      const forced = refusedShown(
        store.getRefused(now.sessionId),
        chatCwd,
        read,
        answer.repo,
        store.familyNow(),
        canAnswer,
      );
      const shown = forced ?? read;
      store.setAskFromRefusal(forced ? { sessionId: now.sessionId } : undefined);
      setReading(false);
      setAsk(shown.ask);
      setTrusted(shown.trusted);
      setScope((was) => (sameScope(was, shown.scope) ? was : shown.scope));
      return;
    }
    store.setDecidedAt(level === "unknown" ? undefined : prompts);
    setTrusted(level === "trusted");
    setScope(level === "unknown" ? { cwd: asked.cwd, ...(repo ? { repo } : {}) } : { cwd: asked.cwd, ...where });
    store.clearUndoTimer();
    setJustTrusted(level === "trusted");
    if (level === "trusted") store.scheduleUndoTimer(() => setJustTrusted(false), 4000);
    setAsk(
      level === "unknown"
        ? { cwd: asked.cwd, ...(repo ? { repo } : {}), state: "ask" }
        : { cwd: asked.cwd, ...where, state: "decided", level },
    );
    // The refused prompt goes now the folder is trusted; another answer keeps it.
    const found = store.heldRetry(asked.sessionId, visitValue);
    if (level === "trusted") {
      if (found) found.held.ready = true;
    } else if (found) {
      store.deleteRetry(found.key);
      found.held.declined?.();
    }
  } catch (error) {
    if (stillHere()) setAsk(failedAsk(asked.cwd, error));
  } finally {
    if (sameAuthority()) store.setSaving(false);
  }
}

export function useFolderTrustAsk(
  source: TrustSource,
  chat: {
    sessionId?: string;
    cwd?: string;
    family?: string;
    prompts: number;
    authority?: unknown;
    visit?: unknown;
    /// Bumped to reread the folder with no other change (a New Tab page Cmd-T adopted with its screen kept: reads made while parked had no tab roots, SHORTCUT FRAMES F2).
    reread?: number;
    /// The chat's agent already works in its folder: a turn ran or runs (the summary's `turnCount`, a
    /// working turn, a prompt on screen). acpmux's gate lets such a chat's prompts through with
    /// no answer (`trust_gate.rs` `pending_passes`), so opening it only to read it never asks.
    runs?: boolean;
  },
  canAnswer = true,
  /// The chat's folder is on this computer: only then is its answer kept by path.
  local = true,
  /// Shared with Composer: no trust retry may bypass an unresolved folder choice or auth refusal.
  blockSend = false,
) {
  // A connection/host identity, stable while streaming. Equal paths on another machine are another trust scope, even if a migration keeps the chat id.
  const { sessionId, family, prompts, authority = source, visit = sessionId, reread = 0, runs = false } = chat;
  // A live getter also fences the gap between the client's route change and React's render.
  const authorityValue = typeof authority === "function" ? authority() : authority;
  const visitValue = typeof visit === "function" ? visit() : visit;
  const familyGate = gateFamily(sessionId, family);
  const [store] = useState(() =>
    createFolderTrustStore(
      { value: authorityValue, canAnswer, local },
      { sessionId, cwd: chat.cwd, canAnswer, local },
      familyGate,
    ),
  );
  const authorityEpoch = store.advanceAuthority(authorityValue, canAnswer, local);
  const sameAuthority = useCallback(
    () =>
      store.authorityEpochNow() === authorityEpoch &&
      (typeof authority === "function" ? authority() : authority) === authorityValue,
    [store, authority, authorityValue, authorityEpoch],
  );
  // A New Tab has no client generation on first render, and its client may select the session before paint: accept that one initial bind; every already-bound visit stays exact.
  const visitWasUnbound = visitValue === undefined;
  // Start with what the chat-change branch below would draw; setting it in the first render reran the pane's whole first render (render-phase update).
  const [first] = useState(() => {
    const folder = chat.cwd;
    const trust = folder && canAnswer && local ? knownTrust().get(folder) : undefined;
    const seeded = trust ?? (folder && local ? agentHomeTrust(folder) : undefined);
    const shown = seeded && folder ? shownTrust(seeded, folder, gateFamily(sessionId, family), canAnswer) : undefined;
    return {
      ask: shown?.ask,
      trusted: shown?.trusted ?? false,
      scope: shown?.scope,
      reading: Boolean(folder) && !seeded,
      shown: {
        chat: chatKeyOf(authorityEpoch, sessionId, folder, family, canAnswer, local, visitValue),
        folder: folderKeyOf(authorityEpoch, folder, canAnswer, local),
      },
    };
  });
  const [ask, setAsk] = useState<FolderTrustAsk | undefined>(first.ask);
  const [trusted, setTrusted] = useState(first.trusted);
  const [scope, setScope] = useState<TrustScope | undefined>(first.scope);
  const [justTrusted, setJustTrusted] = useState(false);
  const [revision, setRevision] = useState(0);
  const bumpRevision = useCallback(() => setRevision((value) => value + 1), []);
  const [reading, setReading] = useState(first.reading);
  // The host's wait follows the question the page has committed (`pageTrustRead`).
  useLayoutEffect(() => {
    notePageRead(reading);
    return () => notePageRead(false);
  }, [reading]);
  /// Bumped by `recheck` (acpmux refused a prompt the pane did not hold): reread the folder.
  const [reads, setReads] = useState(0);

  const [refusal, setRefusal] = useState<{ sessionId?: string; cwd?: string; authorityEpoch: number }>();
  const cwd =
    chat.cwd ??
    (refusal?.authorityEpoch === authorityEpoch && refusal.sessionId === sessionId ? refusal.cwd : undefined);

  // A chat that can't answer here (peer or remote) is another machine's folder, which can share a local path: its answer is never kept by path.
  const remembers = canAnswer && local;

  useLayoutEffect(() => {
    store.syncRender({ sessionId, cwd, canAnswer, local, authorityEpoch }, familyGate);
  }, [store, sessionId, cwd, canAnswer, local, authorityEpoch, familyGate]);

  // Another chat, folder or agent draws in this render, so no frame shows it unread. The same folder keeps its answer without rereading (Leo 2026-10-19); another agent takes its own level from it. Another folder draws from known trust, reading only if never read.
  const chatKey = chatKeyOf(authorityEpoch, sessionId, cwd, family, canAnswer, local, visitValue);
  const folderKey = folderKeyOf(authorityEpoch, cwd, canAnswer, local);
  const ownerEpoch = store.advanceOwner(chatKey);
  const sameVisit = useCallback(
    () =>
      store.ownerEpochNow() === ownerEpoch &&
      (visitWasUnbound || (typeof visit === "function" ? visit() : visit) === visitValue),
    [store, ownerEpoch, visit, visitValue, visitWasUnbound],
  );
  const [shownChat, setShownChat] = useState<{ chat: string; folder: string }>(first.shown);
  if (shownChat?.chat !== chatKey) {
    const sameFolder = shownChat?.folder === folderKey;
    setShownChat({ chat: chatKey, folder: folderKey });
    setJustTrusted(false);
    const decision = store.reconcileSwitch(sameFolder, sessionId, cwd, familyGate, canAnswer, remembers, local);
    if (decision.kind === "known") {
      setAsk(decision.ask);
      setTrusted(decision.trusted);
      setScope((was) => (sameScope(was, decision.scope) ? was : decision.scope));
    } else if (decision.kind === "ownRefusal") {
      setAsk(decision.ask);
      setTrusted(false);
    } else if (decision.kind === "fromOther") {
      setAsk(undefined);
      setReading(decision.reading);
      setReads((count) => count + 1);
    } else if (decision.kind === "clearTrustedDecided") {
      setAsk((was) => (was?.state === "decided" && was.level === "trusted" ? undefined : was));
    } else {
      setAsk(decision.ask);
      setTrusted(decision.trusted);
      setScope((was) => (sameScope(was, decision.scope) ? was : decision.scope));
      setReading(decision.reading);
    }
  }
  useEffect(() => {
    store.clearUndoTimer();
    store.setDecidedAt(undefined);
  }, [store, sessionId, cwd]);
  useEffect(() => {
    if (!cwd) return;
    let live = true;
    const answered = store.getAnswerCount(cwd);
    // The chat the read asks for (the client names the one on screen): `family` is that chat's.
    const askedFor = store.currentNow().sessionId;
    void readFolderTrust(source, cwd).then((read) => {
      if (!live || !sameAuthority()) return;
      setReading(false);
      // An answer saved since this read began is newer: it stands.
      if (store.getAnswerCount(cwd) !== answered) return;
      // An unreadable folder is not asked about (a known answer stays); acpmux still refuses its prompts, and that refusal draws the question for the folder it named.
      const chatNow = store.currentNow().sessionId;
      // The gate's agent for this chat; a read made for another chat names that one's.
      if (read?.family && chatNow !== undefined && chatNow === askedFor) {
        rememberGateFamily(chatNow, read.family);
        store.setFamilyNow(read.family);
      }
      const trust = read && (chatNow === askedFor ? read : folderOnly(read));
      if (!trust) {
        const shown = refusedShown(store.getRefused(chatNow), cwd, undefined, undefined, store.familyNow(), canAnswer);
        if (shown) {
          store.setAskFromRefusal({ sessionId: chatNow });
          setAsk((was) => (sameAsk(was, shown.ask) ? was : shown.ask));
          setTrusted(false);
        }
        return;
      }
      const fresh = shownTrust(trust, cwd, store.familyNow(), canAnswer);
      const forced = refusedShown(store.getRefused(chatNow), cwd, fresh, trust.repo, store.familyNow(), canAnswer);
      store.setAskFromRefusal(forced ? { sessionId: chatNow } : undefined);
      const shown = forced ?? fresh;
      if (!forced) {
        // The folder's answer, for any chat there: the chat's own agent stays with the chat.
        if (remembers) rememberTrust(cwd, folderOnly(trust));
        store.setLastRead({ cwd, trust: folderOnly(trust) });
      }
      setAsk((was) => (sameAsk(was, shown.ask) ? was : shown.ask));
      setTrusted(shown.trusted);
      setScope((was) => (sameScope(was, shown.scope) ? was : shown.scope));
    });
    return () => {
      live = false;
    };
  }, [store, source, cwd, reads, reread, canAnswer, remembers, sameAuthority]);

  useEffect(() => {
    const decided = store.getDecidedAt();
    if (ask?.state === "decided" && ask.level === "trusted" && decided !== undefined && prompts > decided)
      setAsk(undefined);
  }, [store, ask, prompts]);
  useEffect(() => {
    store.setMounted(true);
    return () => {
      store.setMounted(false);
      store.clearUndoTimer();
    };
  }, [store]);

  /// Records `level` for `folder` (the chat's folder, its repository, or for Undo the folder the answer was made for); the chat's folder takes it from there.
  const save = useCallback(
    (level: TrustLevel, folder?: string) =>
      runFolderTrustSave({
        store,
        source,
        level,
        folder,
        ask,
        cwd,
        scope,
        sessionId,
        prompts,
        remembers,
        canAnswer,
        local,
        authorityEpoch,
        ownerEpoch,
        visitValue,
        bumpRevision,
        sameAuthority,
        sameVisit,
        setReading,
        setReads,
        setAsk,
        setTrusted,
        setScope,
        setJustTrusted,
      }),
    [
      store,
      ask,
      cwd,
      scope,
      source,
      sessionId,
      prompts,
      remembers,
      canAnswer,
      local,
      authorityEpoch,
      ownerEpoch,
      bumpRevision,
      sameAuthority,
      sameVisit,
      visitValue,
      setReading,
      setReads,
      setAsk,
      setTrusted,
      setScope,
      setJustTrusted,
    ],
  );

  // Composer.send and failed-row retries share this gate. Retain the callback (prompt,
  // attachments, gesture) while the answer saves; never replay in another chat.
  useEffect(() => {
    // A retry Trust already released waits only on the folder choice: leaving its chat drops it.
    // One still awaiting Trust stays with its chat.
    // Fresh chats share no session id: the visit a retry was refused in tells them apart.
    store.pruneForeignReadyRetries(sessionId, visitValue);
    const found = store.heldRetry(sessionId, visitValue);
    if (!found) return;
    const { key, held } = found;
    if (!held.cwds.includes(cwd) || held.family !== family) {
      store.deleteRetry(key);
      return;
    }
    if (!held.ready || !trusted || blockSend || !cwd || !store.isMounted()) return;
    // The client may have selected another chat or connection while React still shows this
    // one: render-time values pass, live ones don't. Keep the callback; the next render drops it.
    if (!sameAuthority() || !sameVisit()) return;
    store.deleteRetry(key);
    try {
      held.again();
    } catch (error) {
      // A failed retry stays in its row/draft, keeping the question recoverable.
      setAsk(failedAsk(cwd, error));
    }
  }, [store, ask, trusted, blockSend, sessionId, cwd, family, sameAuthority, sameVisit, visitValue]);

  const refusalFlags = store.readRefusalFlags(sessionId, revision, ask, reading, reads, authorityEpoch);
  // A running chat's open question is the viewer's read, not the gate's: the gate passes its
  // prompts (`trust_gate.rs` `pending_passes`), and on another machine its folder is that
  // machine's. Leo, 2026-12-08, viewing a Codex lane on another machine that had run for 1 h 27 min: "and it
  // asks for trust". Only acpmux refusing this chat (`refused`) asks again.
  const quiet = runs && (ask?.state === "ask" || ask?.state === "remote") && !refusalFlags.hasRefused;
  const shownAsk = quiet ? undefined : ask;
  const blocked: SendBlock | undefined = reading
    ? READING
    : shownAsk?.state === "ask" || shownAsk?.state === "failed"
      ? ANSWER_FIRST
      : shownAsk?.state === "remote"
        ? REMOTE
        : shownAsk?.state === "decided" && shownAsk.level === "untrusted"
          ? NOT_TRUSTED
          : undefined;

  // The seed a relaunch's first render draws from (no read or refusal yet; the gate's
  // family map starts empty).
  const launchSeed = cwd
    ? ((remembers ? knownTrust().get(cwd) : undefined) ?? (local ? agentHomeTrust(cwd) : undefined))
    : undefined;
  const drawnAtLaunch = askDrawnAtLaunch(shownAsk, cwd, launchSeed, family, canAnswer, refusalFlags.fromAnyRefusal);

  return {
    ask: shownAsk,
    /// acpmux refused a prompt or start of this chat for its folder's trust: the open question
    /// draws now (``trustQuestionDrawn``), not before anything was sent.
    askedOnSend: refusalFlags.hasRefused || refusalFlags.fromThisSession,
    /// The next launch's first frame draws this ask too (``askDrawnAtLaunch``).
    drawnAtLaunch,
    revision,
    trusted,
    /// Where the folder's answer lives (its repository, a parent folder).
    scope,
    justTrusted,
    blocked,
    /// Explicit Retry shares Trust's automatic-retry hard stop: while blocked, failed rows and
    /// any held trust callback stay intact. A runnable manual send supersedes that callback, so
    /// the prompt isn't sent twice.
    retry: <T>(again: () => Promise<T>): Promise<T | undefined> => {
      if (blockSend) return Promise.resolve(undefined);
      store.clearRetries(sessionId, visitValue);
      return again();
    },
    /// Cancel leaves the draft or failed row in place for a later explicit send/retry.
    cancelResend: useCallback(() => {
      store.clearRetries(sessionId, visitValue);
    }, [store, sessionId, visitValue]),
    /// Trust only the chat's folder.
    trust: () => void save("trusted"),
    /// Trust the repository holding the folder: every worktree of it takes the answer.
    trustRepo: () => void save("trusted", ask ? answerFolder(ask, "repo") : undefined),
    /// Not now: recorded where Trust repo would be, so the next worktree does not ask again.
    distrust: () => void save("untrusted", ask ? answerFolder(ask, "repo") : undefined),
    /// Back to unknown: acpmux forgets its record where the answer was made (the repository, a
    /// parent folder, or the folder) and each agent's own level answers.
    undo: () => void save("unknown", ask?.via ?? (scope?.cwd === cwd ? scope?.via : undefined)),
    /// The pending peer's own session/new succeeded. Retire only this visit's refusal and
    /// refresh its answer from that peer; success never grants local trust by folder path.
    started: useCallback(() => {
      if (!store.isMounted() || !sameAuthority() || !sameVisit()) return;
      const refused = store.getRefused(sessionId);
      store.deleteRefused(sessionId);
      store.clearRetries(sessionId, visitValue);
      store.setAskFromRefusal(undefined);
      for (const folder of [refused?.cwd, cwd]) if (folder) store.bumpAnswerCount(folder);
      store.setLastRead(undefined);
      setAsk(undefined);
      setReading(Boolean(cwd));
      setReads((count) => count + 1);
    }, [store, sessionId, cwd, visitValue, sameAuthority, sameVisit, setAsk, setReading, setReads]),
    /// Takes a refusal from acpmux: for its folder trust it reads the folder it named again (the
    /// question shows), keeps `again` to send after Trust, and is true; any other refusal is false.
    refused: useCallback(
      (error: unknown, again?: () => void, declined?: () => void): boolean => {
        if (!store.isMounted() || !sameAuthority() || !sameVisit()) return false;

        const said = trustRefusal(error);
        if (!said) return false;
        bumpRevision();
        const named = said.cwd;
        if (named) setRefusal({ sessionId, cwd: named, authorityEpoch });
        const refusedFolder = named ?? cwd;
        if (refusedFolder)
          store.setRefused(sessionId, {
            cwd: refusedFolder,
            level: said.reason === "trust.untrusted" ? "untrusted" : "unknown",
            ...(named ? {} : { unnamed: true }),
          });
        else store.deleteRefused(sessionId);
        // acpmux says the folder is not trusted now: its record is stale, and Send waits for the read.
        for (const folder of [named, cwd]) if (typeof folder === "string" && folder) rememberTrust(folder, undefined);
        store.setLastRead(undefined);
        setTrusted(false);
        setReading(true);
        // A refusal without its own re-run (a prompt the client routed first) keeps the one set.
        if (again)
          store.setRetry(retryKey(sessionId, visitValue), {
            again,
            declined,
            cwds: [cwd, refusedFolder],
            family,
            ready: false,
          });
        else {
          const found = store.heldRetry(sessionId, visitValue);
          if (found) found.held.ready = false;
        }

        setReads((count) => count + 1);
        return true;
      },
      [
        store,
        sessionId,
        cwd,
        family,
        authorityEpoch,
        bumpRevision,
        sameAuthority,
        sameVisit,
        visitValue,
        setRefusal,
        setTrusted,
        setReading,
        setReads,
      ],
    ),
  };
}
