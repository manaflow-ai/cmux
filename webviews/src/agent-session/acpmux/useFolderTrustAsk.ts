import { useCallback, useEffect, useRef, useState } from "react";
import {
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
import { knownRefusalText } from "./transportErrors";

import { useState as __reactUseState, useCallback as __reactUseCallback, useSyncExternalStore as __reactUseSyncExternalStore, useRef as __reactUseRef } from "react";
import type * as React from "react";

// TRACE-HACK
const __tw = window as unknown as { __paneTrace?: unknown[] };
function useStateL<T>(site: string, init?: T | (() => T)): [T, React.Dispatch<React.SetStateAction<T>>] {
  const [v, set] = __reactUseState(init as T);
  const vRef = __reactUseRef(v);
  vRef.current = v;
  const traced = __reactUseCallback((next: React.SetStateAction<T>) => {
    (__tw.__paneTrace ??= []).push({ k: "set", site, t: Math.round(performance.now()), d: typeof next === "function" ? "fn" : Object.is(next, vRef.current) ? "same" : "diff" });
    if (typeof next === "function") { const f = next as (p: T) => T; set(((prev: T) => { const r = f(prev); if (!Object.is(r, prev)) (__tw.__paneTrace ??= []).push({ k: "fnchg", site, t: Math.round(performance.now()) }); return r; }) as React.SetStateAction<T>); }
    else set(next);
  }, [set]);
  return [v, traced];
}
function useSyncExternalStoreL<T>(site: string, sub: (cb: () => void) => () => void, get: () => T, server?: () => T): T {
  const v = __reactUseSyncExternalStore(sub, get, server);
  const last = __reactUseRef<T>(v);
  if (last.current !== v) { (__tw.__paneTrace ??= []).push({ k: "store", site, t: Math.round(performance.now()) }); last.current = v; }
  return v;
}

/// The chat's trust question: "ask" while the folder reads as unknown for the chat's agent, then
/// the user's answer with its Undo, or "failed" when saving it didn't. `repo`: the repository
/// holding the folder (the question offers to trust it whole); `via`: the folder the answer was
/// made for when not this one (the repository, or a parent folder).
export type FolderTrustAsk = { cwd: string; repo?: TrustRepo; via?: string } & (
  | { state: "ask" | "remote" }
  /// `reason`: why the save failed, in the pane's words (absent unless the pane words it).
  | { state: "failed"; reason?: string }
  | { state: "decided"; level: Exclude<TrustLevel, "unknown"> }
);

/// The question again after a save of its answer failed with `error`. "Couldn't save that. Try
/// again." says what to do; a reason shows under it only when the pane words that reason itself
/// (a refusal that can never pass reads as one). The host's own words go to the log.
export function failedAsk(cwd: string, error: unknown): FolderTrustAsk {
  const reason = knownRefusalText(error);
  if (!reason) console.warn("agent pane: saving the trust answer failed", error);
  return { cwd, state: "failed", ...(reason ? { reason } : {}) };
}

/// Where the folder's answer lives, read or answered last: the trusted grant names it, and Undo
/// forgets the answer there.
/// `recorded: false`: no answer of the person's holds it (an auto-trust rule, an agent's own level).
export type TrustScope = { cwd: string; via?: string; repo?: TrustRepo; recorded?: false };

/// The folder an answer for `ask` is recorded for: the repository when the folder is in one (one
/// answer covers every worktree of it), else the folder.
export function answerFolder(ask: { cwd: string; repo?: TrustRepo }, scope: "repo" | "folder"): string {
  return scope === "repo" && ask.repo ? ask.repo.root : ask.cwd;
}

/// What `visitOf` records for a request made from a stale render: no visit ever matches it.
const STALE_VISIT = "stale:";

/// A folder question, or its answer saving (Use was clicked), holds only the chat it was asked in:
/// the same session id and, when the client named one, the same visit. Two fresh chats share no
/// session id, so the visit (`trustVisit` in App.tsx) tells them apart.
export function inThisVisit(
  held: false | undefined | { sessionId?: string; visit?: string },
  sessionId: string | undefined,
  visit: unknown,
): boolean {
  if (!held || held.sessionId !== sessionId) return false;
  // A stale render (the client already moved on: trustVisit's symbol) matches no chat, and neither
  // does a request made from one (`visitOf` marks it).
  if (typeof visit === "symbol" || held.visit?.startsWith(STALE_VISIT)) return false;
  // An established chat is its own scope across visits (A → B → A keeps its question); only fresh
  // chats, which share no session id, are told apart by the visit.
  if (sessionId !== undefined) return true;
  return held.visit === undefined || held.visit === visit;
}

/// The visit to record on a held folder question or retry. No client (a gallery frame) records none,
/// and the session id alone scopes it. A stale render's sentinel (a symbol: the client has already
/// moved on) records a mark no visit ever matches, so what it started never shows in another chat.
export function visitOf(visit: unknown): { visit?: string } {
  if (typeof visit === "string") return { visit };
  if (typeof visit === "symbol") return { visit: `${STALE_VISIT}${crypto.randomUUID()}` };
  return {};
}

/// A held Trust retry's key: an established chat's session id, or for a fresh chat (no id) the client
/// visit it was refused in (none: unbound). A → B → A finds A's retry again.
function retryKey(chat: string | undefined, visit: unknown): string {
  return JSON.stringify(chat !== undefined ? [chat] : [null, typeof visit === "string" ? visit : null]);
}

/// Why Send is off; an empty block only reports a trust read in flight. `shownAbove`: the
/// question over the card already says it, so the card draws no caption (Send's tooltip keeps it).
export type SendBlock = { reason?: StringKey; shownAbove?: boolean };

/// Each block once, so a render of the pane hands the composer the same object while the block
/// holds: a new `{}` per render drew the composer again on every pane render while a read ran, and a
/// reconnect reads every folder again.
const READING: SendBlock = Object.freeze({});
const ANSWER_FIRST: SendBlock = Object.freeze({ reason: "trust.answerFirst", shownAbove: true });
const REMOTE: SendBlock = Object.freeze({ reason: "trust.remote" });
const NOT_TRUSTED: SendBlock = Object.freeze({ reason: "trust.notTrustedNoPrompts" });

/// The block the composer is handed (App.tsx): the trust question holds Send only for a remote chat and
/// Start Agent (`holds`); otherwise no block. A read in flight holds nothing and the composer draws
/// nothing for it, so it is no block either: a reconnect's reads leave the composer be.
export function composerTrustBlock(holds: boolean, blocked: SendBlock | undefined): SendBlock | undefined {
  if (!blocked?.reason) return undefined;
  return holds ? blocked : undefined;
}

/// The last answer read for each folder, kept for the next chat there (another tab, workspace, or
/// a new page from the pool): a switch draws the folder's known trust from its first render, and
/// the read that follows only refreshes it (Leo 2026-10-19: the permission UI flickered on every
/// switch while each read was in flight). acpmux still refuses a prompt the folder's current
/// trust does not allow (`trust_gate.rs`), and that refusal reads the folder again.
const KNOWN_KEY = "cmux.agentPane.folderTrust.v1";
const KNOWN_LIMIT = 200;
let known: Map<string, FolderTrust> | undefined;

function knownTrust(): Map<string, FolderTrust> {
  if (known) return known;
  known = new Map();
  try {
    const saved = JSON.parse(window.localStorage.getItem(KNOWN_KEY) ?? "[]") as unknown;
    if (Array.isArray(saved))
      for (const value of saved) {
        const trust = readTrust(value);
        if (trust) known.set(trust.cwd, trust);
      }
  } catch {
    // No storage (a private page, a test): this page's reads still count.
  }
  return known;
}

function rememberTrust(cwd: string, trust: FolderTrust | undefined) {
  const map = knownTrust();
  map.delete(cwd);
  if (trust) map.set(cwd, trust);
  while (map.size > KNOWN_LIMIT) map.delete(map.keys().next().value!);
  try {
    window.localStorage.setItem(KNOWN_KEY, JSON.stringify([...map.values()]));
  } catch {
    // Kept for this page only.
  }
}

/// The agent acpmux's gate reads each chat's folder for (`FolderTrust.family`, its last read): a
/// launcher such as `claude-sr2` is Claude there. Kept per chat, never per folder, so a switch back
/// draws the chat's answer from its first render, as the gate reads it.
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

/// Drops the kept answers of the folders under `folder` (its repository's answer just changed):
/// their next chat reads them again instead of drawing a stale answer first.
function forgetUnder(folder: string) {
  const map = knownTrust();
  const inside = (cwd: string) => cwd === folder || cwd.startsWith(folder.endsWith("/") ? folder : `${folder}/`);
  for (const [cwd, trust] of map)
    if (inside(cwd) || trust.via === folder || trust.repo?.root === folder) map.delete(cwd);
  try {
    window.localStorage.setItem(KNOWN_KEY, JSON.stringify([...map.values()]));
  } catch {
    // Kept for this page only.
  }
}

/// What acpmux's last trust refusal for a chat said: the folder (the one it named, else the chat's
/// own: `unnamed`) and the level its gate read there.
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

/// The question acpmux's last refusal for a chat (`said`) asks, when it outranks `read` (the
/// folder's trust as read, if any): acpmux's gate is the authority, so a read that shows no
/// question (an auto-trust rule) still shows the refusal's, and one for another spelling of the
/// folder asks about the folder acpmux named, which is the one its gate checks. Leo 2026-10-21: the
/// pane said only "Not sent: trust.pending", with no Trust button to clear it.
function refusedShown(
  said: Refused | undefined,
  folder: string,
  read: ReturnType<typeof shownTrust> | undefined,
  repo: TrustRepo | undefined,
  family: string | undefined,
  canAnswer: boolean,
) {
  if (!said) return undefined;
  // A refusal that named no folder (an older acpmux, a prewarm that checked another chat's
  // folder) is taken for the chat's own, but a read of that folder that says trusted outranks it:
  // the refusal was not about this folder (cmux#66062: a trusted folder asked again).
  if (said.unnamed && read?.trusted) return undefined;
  // The read's own question stands only when it asks what acpmux's gate asks: a pending question
  // for `trust.pending`, Don't trust's for `trust.untrusted`. A read that says the folder was
  // answered "untrusted" while the gate says pending is stale, and would hide the Trust button.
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

/// Whether the next launch's first frame draws `ask` for `cwd`: that frame seeds the question from
/// the folder's kept answer (`seed`, ``knownTrust`` or ``agentHomeTrust``) before any read, so an ask
/// only this page's memory holds (a refusal's, a failed save's, one read but not kept) is not drawn
/// there. The relaunch copy leaves such an ask out (chatSnapshot/shared.ts SNAPSHOT_TRANSIENT_ATTRIBUTE):
/// it drew one the live page dropped, and the chat jumped 91 px at the swap.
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

/// The same scope drawn: a read that answers what the pane shows draws nothing again.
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

/// The keys a chat's question is drawn under: another chat or folder, or the same one under
/// another authority, draws its own.
function chatKeyOf(
  ...parts: [number, string | undefined, string | undefined, string | undefined, boolean, boolean, unknown]
): string {
  return JSON.stringify(parts);
}
function folderKeyOf(...parts: [number, string | undefined, boolean, boolean]): string {
  return JSON.stringify(parts);
}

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

/// The trust question for the chat in `cwd`, asked as soon as the folder is known (a new chat
/// before its first prompt). No prompt goes while it is open or after Don't trust: `blocked`
/// says why, and acpmux refuses the prompt too (`trust_gate.rs`). Another chat or folder asks
/// again; Trust's answer goes once the user sends their next prompt (`prompts` grows), and
/// Don't trust's stays with its Undo.
///
/// A refusal for a folder the pane did not know (a new chat whose folder the host filled in)
/// asks about the folder acpmux named (`refused`), and Trust then sends the held prompt again
/// (one gesture); Don't trust leaves it in the composer with the reason.
export function useFolderTrustAsk(
  source: TrustSource,
  chat: {
    sessionId?: string;
    cwd?: string;
    family?: string;
    prompts: number;
    authority?: unknown;
    visit?: unknown;
    /// Bumped to read the folder again with no other change (a New Tab page Cmd-T adopted with its screen kept:
    /// the reads it made while parked had no tab's roots, SHORTCUT FRAMES F2).
    reread?: number;
  },
  canAnswer = true,
  /// The chat's folder is on this computer: only then is its answer kept by path for the next chat.
  local = true,
  /// Shared with Composer: no trust retry may bypass an unresolved folder choice or auth refusal.
  blockSend = false,
) {
  // A connection/host identity, stable while streaming. Equal paths on another machine are not
  // the same trust scope, even when a migration preserves the chat id.
  const { sessionId, family, prompts, authority = source, visit = sessionId, reread = 0 } = chat;
  // A live getter also fences the interval between the client's route change and React's render.
  const authorityValue = typeof authority === "function" ? authority() : authority;
  const visitValue = typeof visit === "function" ? visit() : visit;
  const authorityState = useRef({ value: authorityValue, canAnswer, local, epoch: 0 });
  const priorAuthority = authorityState.current;
  if (
    priorAuthority.value !== authorityValue ||
    priorAuthority.canAnswer !== canAnswer ||
    priorAuthority.local !== local
  )
    authorityState.current = { value: authorityValue, canAnswer, local, epoch: priorAuthority.epoch + 1 };
  const authorityEpoch = authorityState.current.epoch;
  const sameAuthority = useCallback(
    () =>
      authorityState.current.epoch === authorityEpoch &&
      (typeof authority === "function" ? authority() : authority) === authorityValue,
    [authority, authorityValue, authorityEpoch],
  );
  // A New Tab has no client generation on its first render. Its first client may select the
  // created session before React paints; accept that one initial bind, while every already-bound
  // visit remains exact so an old chat cannot cross a later selection.
  const visitWasUnbound = visitValue === undefined;
  // The first render starts with what the chat-change branch below would draw for it: setting that
  // in the first render ran the pane's whole first render again (a render-phase update).
  const [first] = useStateL("T340", () => {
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
  const [ask, setAsk] = useStateL<FolderTrustAsk | undefined>("T356", first.ask);
  const [trusted, setTrusted] = useStateL("T357", first.trusted);
  const [scope, setScope] = useStateL<TrustScope | undefined>("T358", first.scope);
  const [justTrusted, setJustTrusted] = useStateL("T359", false);
  const [revision, setRevision] = useStateL("T360", 0);
  const bumpRevision = useCallback(() => setRevision((value) => value + 1), []);
  const undoTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const [reading, setReading] = useStateL("T363", first.reading);
  /// Bumped by `recheck` (acpmux refused a prompt the pane did not hold): read the folder again.
  const [reads, setReads] = useStateL("T365", 0);
  /// The folder acpmux named in a trust refusal for this chat, and the prompt to send after Trust.

  const [refusal, setRefusal] = useStateL<{ sessionId?: string; cwd?: string; authorityEpoch: number }>("T368", );
  /// Each chat's refused prompt, sent again after Trust there: another chat's refusal keeps its own.
  /// Each is kept until Trust has saved and no folder choice or auth refusal holds the chat.
  /// Keyed by chat and visit (`retryKey`): fresh chats share no session id, so each keeps its own.
  const resend = useRef(
    new Map<
      string,
      { again: () => void; declined?: () => void; cwds: (string | undefined)[]; family?: string; ready: boolean }
    >(),
  );
  /// The keys a chat's held retry may sit under: its visit's, then the unbound one (a New Tab's first
  /// render has no client visit yet, and its retry stays its own once the visit binds).
  const retryKeys = (chat: string | undefined, visit: unknown) =>
    chat === undefined && typeof visit === "string"
      ? [retryKey(chat, visit), retryKey(chat, undefined)]
      : [retryKey(chat, undefined)];
  const heldRetry = (chat: string | undefined, visit: unknown) => {
    for (const key of retryKeys(chat, visit)) {
      const held = resend.current.get(key);
      if (held) return { key, held };
    }
    return undefined;
  };
  /// What acpmux's last trust refusal said of each chat's folder, until an answer there: the
  /// question draws from it when the folder's read gets no answer in time (a peer's folder, read
  /// over the peer link) or disagrees with acpmux's gate. Kept per chat, so a chat switch keeps it.
  const refusedTrust = useRef(new Map<string | undefined, Refused>());
  /// The chat whose refusal drew the question on screen, if one did: another chat in the folder
  /// does not take it (its own refusal or read answers there).
  const askFromRefusal = useRef<{ sessionId?: string } | undefined>(undefined);
  const cwd =
    chat.cwd ??
    (refusal?.authorityEpoch === authorityEpoch && refusal.sessionId === sessionId ? refusal.cwd : undefined);

  // The chat a reply belongs to; a late reply for another one is dropped.
  const current = useRef({ sessionId, cwd, canAnswer, local, authorityEpoch });
  current.current = { sessionId, cwd, canAnswer, local, authorityEpoch };
  const decidedAt = useRef<number | undefined>(undefined);
  // One answer at a time: a second click while the first saves is ignored.
  const saving = useRef(false);
  // Trust may finish after the pane unmounts (for example, while switching panes). Do not resend
  // the refused prompt or write state after that lifecycle boundary.
  const mounted = useRef(true);
  /// Answers saved per folder: a read of that folder that started before one is older than the
  /// answer and is dropped. An answer for another folder leaves the read standing.
  const answers = useRef(new Map<string, number>());
  // A chat that can't answer here (a peer's or remote one) is another machine's folder: no record.
  // A remote or peer folder can share a local path: its answer is never kept by path.
  const remembers = canAnswer && local;

  /// The folder's trust as last read or answered here, for another chat or agent in the same folder.
  const lastRead = useRef<{ cwd: string; trust: FolderTrust } | undefined>(undefined);
  /// The family a read applies (the read is the folder's; each agent's level comes from it).
  const familyNow = useRef(family);
  familyNow.current = gateFamily(sessionId, family);
  const keptAuthority = useRef(authorityEpoch);
  if (keptAuthority.current !== authorityEpoch) {
    keptAuthority.current = authorityEpoch;
    lastRead.current = undefined;
    refusedTrust.current.clear();
    resend.current.clear();
    answers.current.clear();
    askFromRefusal.current = undefined;
    saving.current = false;
    decidedAt.current = undefined;
    clearTimeout(undoTimer.current);
  }

  // Another chat, folder or agent: drawn in this render, so no frame shows it unread. The same
  // folder keeps its answer and is not read again (Leo 2026-10-19); another agent there takes its
  // own level from that answer. Another folder draws from its known trust, reading only when the
  // pane never read it.
  const chatKey = chatKeyOf(authorityEpoch, sessionId, cwd, family, canAnswer, local, visitValue);
  const folderKey = folderKeyOf(authorityEpoch, cwd, canAnswer, local);
  const owner = useRef({ key: chatKey, epoch: 0 });
  { const w = window as unknown as { __paneTrace?: unknown[]; __lastKey?: string }; if (w.__lastKey !== chatKey + "|" + folderKey) { w.__lastKey = chatKey + "|" + folderKey; (w.__paneTrace ??= []).push({ k: "KEY", t: Math.round(performance.now()), chat: chatKey, folder: folderKey, auth: String(authorityValue) }); } }
  if (owner.current.key !== chatKey) owner.current = { key: chatKey, epoch: owner.current.epoch + 1 };
  const ownerEpoch = owner.current.epoch;
  const sameVisit = useCallback(
    () =>
      owner.current.epoch === ownerEpoch &&
      (visitWasUnbound || (typeof visit === "function" ? visit() : visit) === visitValue),
    [ownerEpoch, visit, visitValue, visitWasUnbound],
  );
  const [shownChat, setShownChat] = useStateL<{ chat: string; folder: string }>("T451", first.shown);
  if (shownChat?.chat !== chatKey) {
    const sameFolder = shownChat?.folder === folderKey;
    setShownChat({ chat: chatKey, folder: folderKey });
    setJustTrusted(false);
    const last = lastRead.current;
    const known = last && sameFolder && last.cwd === cwd ? last.trust : undefined;
    if (sameFolder && known && cwd) {
      // The folder's answer, unless acpmux refused this chat since: then its question.
      const read = shownTrust(known, cwd, familyNow.current, canAnswer);
      const forced = refusedShown(
        refusedTrust.current.get(sessionId),
        cwd,
        read,
        known.repo,
        familyNow.current,
        canAnswer,
      );
      askFromRefusal.current = forced ? { sessionId } : undefined;
      const shown = forced ?? read;
      setAsk(shown.ask);
      setTrusted(shown.trusted);
      setScope((was) => (sameScope(was, shown.scope) ? was : shown.scope));
    } else if (sameFolder) {
      const own = cwd
        ? refusedShown(refusedTrust.current.get(sessionId), cwd, undefined, undefined, familyNow.current, canAnswer)
        : undefined;
      const fromOther = askFromRefusal.current && askFromRefusal.current.sessionId !== sessionId;
      askFromRefusal.current = own ? { sessionId } : undefined;
      if (own) {
        setAsk(own.ask);
        setTrusted(false);
      } else if (fromOther) {
        // Another chat's refusal drew the question: this one reads the folder for its own.
        setAsk(undefined);
        setReading(Boolean(cwd));
        setReads((count) => count + 1);
      } else {
        // The answer belongs to the last chat: another one starts with the folder's question or none.
        setAsk((was) => (was?.state === "decided" && was.level === "trusted" ? undefined : was));
      }
    } else {
      // The persisted path cache belongs to this page's initial local authority. Once its route
      // changes, read the new authority instead of projecting a previous host's answer by path.
      // A no-project chat's agent-home folder on this computer has a known answer: drawn now, read after.
      const trust = cwd && remembers ? knownTrust().get(cwd) : undefined;
      const seeded = trust ?? (cwd && local ? agentHomeTrust(cwd) : undefined);
      const shown =
        seeded && cwd
          ? shownTrust(seeded, cwd, familyNow.current, canAnswer)
          : { ask: undefined, trusted: false, scope: undefined };
      setAsk(shown.ask);
      setTrusted(shown.trusted);
      setScope((was) => (sameScope(was, shown.scope) ? was : shown.scope));
      setReading(Boolean(cwd) && !seeded);
    }
  }
  useEffect(() => {
    clearTimeout(undoTimer.current);
    decidedAt.current = undefined;
  }, [sessionId, cwd]);
  useEffect(() => {
    if (!cwd) return;
    let live = true;
    const answered = answers.current.get(cwd) ?? 0;
    // The chat the read asks for (the client names the one on screen): its `family` is that chat's.
    const askedFor = current.current.sessionId;
    void readFolderTrust(source, cwd).then((read) => {
      if (!live || !sameAuthority()) return;
      setReading(false);
      // An answer saved since this read began is newer than it: the answer stands.
      if ((answers.current.get(cwd) ?? 0) !== answered) return;
      // A folder the pane can't read is not asked about (a known answer stays); acpmux still
      // refuses its prompts, and once it has, its refusal draws the question (for the folder it
      // named, which can be another spelling of the chat's).
      const chatNow = current.current.sessionId;
      // The agent the gate reads for this chat; a read made for another chat names that one's.
      if (read?.family && chatNow !== undefined && chatNow === askedFor) {
        rememberGateFamily(chatNow, read.family);
        familyNow.current = read.family;
      }
      const trust = read && (chatNow === askedFor ? read : folderOnly(read));
      if (!trust) {
        const shown = refusedShown(
          refusedTrust.current.get(chatNow),
          cwd,
          undefined,
          undefined,
          familyNow.current,
          canAnswer,
        );
        if (shown) {
          askFromRefusal.current = { sessionId: chatNow };
          setAsk((was) => (sameAsk(was, shown.ask) ? was : shown.ask));
          setTrusted(false);
        }
        return;
      }
      const fresh = shownTrust(trust, cwd, familyNow.current, canAnswer);
      const forced = refusedShown(
        refusedTrust.current.get(chatNow),
        cwd,
        fresh,
        trust.repo,
        familyNow.current,
        canAnswer,
      );
      askFromRefusal.current = forced ? { sessionId: chatNow } : undefined;
      const shown = forced ?? fresh;
      if (!forced) {
        // The folder's answer, for any chat there: the chat's own agent stays with the chat.
        if (remembers) rememberTrust(cwd, folderOnly(trust));
        lastRead.current = { cwd, trust: folderOnly(trust) };
      }
      setAsk((was) => (sameAsk(was, shown.ask) ? was : shown.ask));
      setTrusted(shown.trusted);
      setScope((was) => (sameScope(was, shown.scope) ? was : shown.scope));
    });
    return () => {
      live = false;
    };
  }, [source, cwd, reads, reread, canAnswer, remembers, sameAuthority]);

  useEffect(() => {
    if (
      ask?.state === "decided" &&
      ask.level === "trusted" &&
      decidedAt.current !== undefined &&
      prompts > decidedAt.current
    )
      setAsk(undefined);
  }, [ask, prompts]);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      clearTimeout(undoTimer.current);
    };
  }, []);

  /// Records `level` for `folder` (the chat's folder, its repository, or for Undo the folder the
  /// answer was made for): the chat's folder takes it from there.
  const save = useCallback(
    async (level: TrustLevel, folder?: string) => {
      if ((!ask && !cwd) || saving.current || !mounted.current || !sameAuthority() || !sameVisit()) return;
      bumpRevision();
      saving.current = true;
      const asked = { sessionId, cwd: ask?.cwd ?? cwd! };
      // The chat the answer was made in: the asked folder can be another spelling of its folder
      // (the one acpmux named in a refusal).
      const chatCwd = current.current.cwd;
      const refusalBeforeSave = refusedTrust.current.get(sessionId);
      const repo = ask?.repo ?? (scope?.cwd === asked.cwd ? scope.repo : undefined);
      const recorded = folder ?? asked.cwd;
      const stillHere = () =>
        mounted.current &&
        sameAuthority() &&
        sameVisit() &&
        current.current.authorityEpoch === authorityEpoch &&
        owner.current.epoch === ownerEpoch &&
        current.current.sessionId === asked.sessionId &&
        current.current.cwd === chatCwd;
      try {
        await source.set(recorded, level);
        // Fence every effect, including cache/refusal mutations and forced composer replay.
        // The same UUID and cwd can now belong to another machine or a newer connection.
        if (!mounted.current || !sameAuthority()) return;
        // A newer refusal for this chat may arrive while the older Trust save is in flight. It
        // owns the question and its replay even on the same render/visit; never replace it with
        // the older save's folder or consume its callback.
        if (refusedTrust.current.get(asked.sessionId) !== refusalBeforeSave) return;
        if (refusedTrust.current.get(asked.sessionId) === refusalBeforeSave)
          refusedTrust.current.delete(asked.sessionId);
        if (askFromRefusal.current?.sessionId === asked.sessionId) askFromRefusal.current = undefined;
        // In an alternate-cwd refusal, `asked.cwd` is the folder acpmux named while `chatCwd`
        // is the folder whose read is still in flight. Invalidate both generations so that a
        // late answer from the chat's spelling cannot put the question back after Trust.
        const answerFolders = [asked.cwd, recorded, chatCwd].filter((value): value is string => Boolean(value));
        for (const key of new Set(answerFolders)) {
          answers.current.set(key, (answers.current.get(key) ?? 0) + 1);
        }
        // Undo leaves each agent's own level to answer: the next read says which.
        const where = { ...(repo ? { repo } : {}), ...(recorded !== asked.cwd ? { via: recorded } : {}) };
        const answer: FolderTrust | undefined =
          level === "unknown" ? undefined : { cwd: asked.cwd, level, decided: true, ...where };
        if (remembers) {
          // Another folder's kept answer may be the one just changed (the repository's): read again.
          if (recorded !== asked.cwd) forgetUnder(recorded);
          rememberTrust(asked.cwd, answer);
        }
        lastRead.current = answer && { cwd: asked.cwd, trust: answer };
        if (!stillHere()) {
          // The user may have switched to another chat in the same folder while saving. Its
          // old refresh may already have drawn the pre-answer question; reconcile the folder
          // answer there too, while preserving that chat's own later refusal. Never resend A in B.
          const now = current.current;
          if (!mounted.current || !chatCwd || now.cwd !== chatCwd || now.canAnswer !== canAnswer || now.local !== local)
            return;
          // Equal paths on different peers are not the same folder. Only a local answer can be
          // projected by path; a remote/peer chat must ask its current source again instead of
          // inheriting another host's trust decision.
          if (!answer || !remembers) {
            setReading(Boolean(chatCwd));
            setReads((count) => count + 1);
            return;
          }
          const read = shownTrust({ ...answer, cwd: chatCwd }, chatCwd, familyNow.current, canAnswer);
          const forced = refusedShown(
            refusedTrust.current.get(now.sessionId),
            chatCwd,
            read,
            answer.repo,
            familyNow.current,
            canAnswer,
          );
          const shown = forced ?? read;
          askFromRefusal.current = forced ? { sessionId: now.sessionId } : undefined;
          setReading(false);
          setAsk(shown.ask);
          setTrusted(shown.trusted);
          setScope((was) => (sameScope(was, shown.scope) ? was : shown.scope));
          return;
        }
        decidedAt.current = level === "unknown" ? undefined : prompts;
        setTrusted(level === "trusted");
        setScope(level === "unknown" ? { cwd: asked.cwd, ...(repo ? { repo } : {}) } : { cwd: asked.cwd, ...where });
        clearTimeout(undoTimer.current);
        setJustTrusted(level === "trusted");
        if (level === "trusted") undoTimer.current = setTimeout(() => setJustTrusted(false), 4000);
        setAsk(
          level === "unknown"
            ? { cwd: asked.cwd, ...(repo ? { repo } : {}), state: "ask" }
            : { cwd: asked.cwd, ...where, state: "decided", level },
        );
        // The prompt acpmux refused goes now that the folder is trusted; another answer keeps it.
        const found = heldRetry(asked.sessionId, visitValue);
        if (level === "trusted") {
          if (found) found.held.ready = true;
        } else if (found) {
          resend.current.delete(found.key);
          found.held.declined?.();
        }
      } catch (error) {
        if (stillHere()) setAsk(failedAsk(asked.cwd, error));
      } finally {
        if (sameAuthority()) saving.current = false;
      }
    },
    [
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
    ],
  );

  // Both Composer.send and failed-row retries pass through this one gate. Retain the callback
  // (and its prompt/attachments/gesture) while the folder answer saves; never replay in another chat.
  useEffect(() => {
    // A retry Trust already released waits only on the folder choice: leaving its chat drops it.
    // One still waiting for Trust stays with its chat (sent after Trust there, as before).
    // Fresh chats share no session id: the visit a retry was refused in tells them apart.
    const mine = new Set(retryKeys(sessionId, visitValue));
    for (const [key, waiting] of resend.current) if (!mine.has(key) && waiting.ready) resend.current.delete(key);
    const found = heldRetry(sessionId, visitValue);
    if (!found) return;
    const { key, held } = found;
    if (!held.cwds.includes(cwd) || held.family !== family) {
      resend.current.delete(key);
      return;
    }
    if (!held.ready || !trusted || blockSend || !cwd || !mounted.current) return;
    // The client may already have selected another chat or connection while React still shows
    // this one: its render-time values pass, the live ones do not. Keep the callback; the next
    // render, for the chat now selected, drops this chat's released retry.
    if (!sameAuthority() || !sameVisit()) return;
    resend.current.delete(key);
    try {
      held.again();
    } catch (error) {
      // A failed retry stays in its row/draft and keeps the question recoverable, as save did.
      setAsk(failedAsk(cwd, error));
    }
  }, [ask, trusted, blockSend, sessionId, cwd, family, sameAuthority, sameVisit, visitValue]);

  const blocked: SendBlock | undefined = reading
    ? READING
    : ask?.state === "ask" || ask?.state === "failed"
      ? ANSWER_FIRST
      : ask?.state === "remote"
        ? REMOTE
        : ask?.state === "decided" && ask.level === "untrusted"
          ? NOT_TRUSTED
          : undefined;

  // The seed a relaunch's first render draws from (the `else` branch above, with no read or refusal yet,
  // and the agent the chat names: the gate's family map starts empty).
  const launchSeed = cwd
    ? ((remembers ? knownTrust().get(cwd) : undefined) ?? (local ? agentHomeTrust(cwd) : undefined))
    : undefined;
  const drawnAtLaunch = askDrawnAtLaunch(ask, cwd, launchSeed, family, canAnswer, askFromRefusal.current !== undefined);

  return {
    ask,
    /// The next launch's first frame draws this ask too (``askDrawnAtLaunch``); when false the
    /// relaunch copy leaves it out.
    drawnAtLaunch,
    revision,
    trusted,
    /// Where the folder's answer lives (its repository, a parent folder), for the trusted grant.
    scope,
    justTrusted,
    blocked,
    /// Explicit Retry shares the same hard stop as Trust's automatic retry. While blocked,
    /// leave the failed rows and any held trust callback intact. A manual send that can run
    /// supersedes that callback, so the next effect cannot send the same prompt a second time.
    retry: <T>(again: () => Promise<T>): Promise<T | undefined> => {
      if (blockSend) return Promise.resolve(undefined);
      for (const key of retryKeys(sessionId, visitValue)) resend.current.delete(key);
      return again();
    },
    /// Cancel leaves the draft or failed row in place for a later explicit send/retry.
    cancelResend: useCallback(() => {
      for (const key of retryKeys(sessionId, visitValue)) resend.current.delete(key);
    }, [sessionId, visitValue]),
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
      if (!mounted.current || !sameAuthority() || !sameVisit()) return;
      const refused = refusedTrust.current.get(sessionId);
      refusedTrust.current.delete(sessionId);
      for (const key of retryKeys(sessionId, visitValue)) resend.current.delete(key);
      askFromRefusal.current = undefined;
      for (const folder of [refused?.cwd, cwd])
        if (folder) answers.current.set(folder, (answers.current.get(folder) ?? 0) + 1);
      lastRead.current = undefined;
      setAsk(undefined);
      setReading(Boolean(cwd));
      setReads((count) => count + 1);
    }, [sessionId, cwd, visitValue, sameAuthority, sameVisit]),
    /// Takes a refusal from acpmux: for its folder trust it reads the folder it named again (the
    /// question shows), keeps `again` to send after Trust, and is true; any other refusal is false.
    refused: useCallback(
      (error: unknown, again?: () => void, declined?: () => void): boolean => {
        if (!mounted.current || !sameAuthority() || !sameVisit()) return false;

        const said = trustRefusal(error);
        if (!said) return false;
        bumpRevision();
        const named = said.cwd;
        if (named) setRefusal({ sessionId, cwd: named, authorityEpoch });
        const refusedFolder = named ?? cwd;
        if (refusedFolder)
          refusedTrust.current.set(sessionId, {
            cwd: refusedFolder,
            level: said.reason === "trust.untrusted" ? "untrusted" : "unknown",
            ...(named ? {} : { unnamed: true }),
          });
        else refusedTrust.current.delete(sessionId);
        // acpmux says the folder is not trusted now: its record is stale, and Send waits for the read.
        for (const folder of [named, cwd]) if (typeof folder === "string" && folder) rememberTrust(folder, undefined);
        lastRead.current = undefined;
        setTrusted(false);
        setReading(true);
        // A refusal without its own re-run (a prompt the client routed first) keeps the one set.
        if (again)
          resend.current.set(retryKey(sessionId, visitValue), {
            again,
            declined,
            cwds: [cwd, refusedFolder],
            family,
            ready: false,
          });
        else {
          const found = heldRetry(sessionId, visitValue);
          if (found) found.held.ready = false;
        }

        setReads((count) => count + 1);
        return true;
      },
      [sessionId, cwd, family, authorityEpoch, bumpRevision, sameAuthority, sameVisit, visitValue],
    ),
  };
}
