import type { AcpmuxRow } from "../model";

export type RunArtifact = {
  id: string;
  name: string;
  kind: "screenshot" | "recording" | "patch";
  digest: string;
  verified: boolean;
};

export type RunAttempt = {
  id: string;
  label: string;
  direction: string;
  worker: string;
  sessionId: string;
  /** False when the Run API says no terminal is retained to attach to; unset in fixtures. */
  attachable?: boolean;
  state: "running" | "completed" | "failed";
  activity: string;
  build: "pending" | "passed" | "failed";
  tests: { passed: number; failed: number };
  artifacts: RunArtifact[];
  rows: AcpmuxRow[];
};

/** A projection from the Run owner, separate from the existing agent transcript. */
export type RunBoardSnapshot = {
  id: string;
  title: string;
  intent: string;
  source: string;
  cursor: string;
  attempts: RunAttempt[];
};

export type ApprovalIntent = { runId: string; attemptId: string; cursor: string; digests: string[] };

export type AttachTicket = {
  runId: string;
  attemptId: string;
  sessionId: string;
  cursor: string;
  ticket?: string;
  expiresAt?: string | number;
  expiresAtUnix?: number;
};

export type RunBoardState = {
  snapshot: RunBoardSnapshot;
  connection: "live" | "disconnected";
  selected: string;
  attached?: string;
  attachTicket?: AttachTicket;
  reviewed?: string;
  approval?: ApprovalIntent;
};

export type RunBoardAction =
  | { type: "select"; attemptId: string }
  | { type: "attach"; ticket?: AttachTicket }
  | { type: "review"; checked: boolean }
  | { type: "approve" }
  | { type: "disconnect" }
  | { type: "reset"; snapshot: RunBoardSnapshot; disconnected?: boolean }
  | { type: "receive"; snapshot: RunBoardSnapshot };

export function initialBoard(snapshot: RunBoardSnapshot, disconnected = false): RunBoardState {
  return { snapshot, selected: snapshot.attempts[0]?.id ?? "", connection: disconnected ? "disconnected" : "live" };
}

function findAttempt(attempts: readonly RunAttempt[], id: string): RunAttempt | undefined {
  for (let i = 0; i < attempts.length; i += 1) {
    const attempt = attempts[i]!;
    if (attempt.id === id) return attempt;
  }
  return undefined;
}

export function selectedAttempt(state: RunBoardState): RunAttempt | undefined {
  return findAttempt(state.snapshot.attempts, state.selected);
}

export function evidenceReady(attempt: RunAttempt): boolean {
  if (
    attempt.state !== "completed" ||
    attempt.build !== "passed" ||
    attempt.tests.passed <= 0 ||
    attempt.tests.failed !== 0
  ) {
    return false;
  }
  const artifacts = attempt.artifacts;
  let kindsMask = 0;
  for (let i = 0; i < artifacts.length; i += 1) {
    const artifact = artifacts[i]!;
    if (!artifact.verified || artifact.digest.length === 0) return false;
    if (artifact.kind === "screenshot") kindsMask |= 1;
    else if (artifact.kind === "recording") kindsMask |= 2;
    else if (artifact.kind === "patch") kindsMask |= 4;
  }
  return kindsMask === 7;
}

function evidenceKey(snapshot: RunBoardSnapshot, attempt: RunAttempt): string {
  const artifacts = attempt.artifacts;
  let key = `${snapshot.id.length}:${snapshot.id}|${attempt.id.length}:${attempt.id}|${snapshot.cursor.length}:${snapshot.cursor}|${artifacts.length}`;
  for (let i = 0; i < artifacts.length; i += 1) {
    const digest = artifacts[i]!.digest;
    key += `|${digest.length}:${digest}`;
  }
  return key;
}

function matchLenPrefixed(key: string, pos: number, value: string): number {
  const keyLen = key.length;
  let parsed = 0;
  let i = pos;
  while (i < keyLen) {
    const ch = key.charCodeAt(i);
    if (ch === 58) break;
    if (ch < 48 || ch > 57) return -1;
    parsed = parsed * 10 + (ch - 48);
    i += 1;
  }
  if (i === pos || i >= keyLen || parsed !== value.length) return -1;
  const start = i + 1;
  if (!key.startsWith(value, start)) return -1;
  return start + parsed;
}

function evidenceMatches(reviewed: string, snapshot: RunBoardSnapshot, attempt: RunAttempt): boolean {
  let pos = matchLenPrefixed(reviewed, 0, snapshot.id);
  if (pos < 0 || reviewed.charCodeAt(pos) !== 124) return false;
  pos = matchLenPrefixed(reviewed, pos + 1, attempt.id);
  if (pos < 0 || reviewed.charCodeAt(pos) !== 124) return false;
  pos = matchLenPrefixed(reviewed, pos + 1, snapshot.cursor);
  if (pos < 0 || reviewed.charCodeAt(pos) !== 124) return false;
  pos += 1;
  const artifacts = attempt.artifacts;
  const keyLen = reviewed.length;
  let count = 0;
  const countStart = pos;
  while (pos < keyLen) {
    const ch = reviewed.charCodeAt(pos);
    if (ch === 124) break;
    if (ch < 48 || ch > 57) return false;
    count = count * 10 + (ch - 48);
    pos += 1;
  }
  if (pos === countStart || count !== artifacts.length) return false;
  for (let i = 0; i < artifacts.length; i += 1) {
    if (reviewed.charCodeAt(pos) !== 124) return false;
    pos = matchLenPrefixed(reviewed, pos + 1, artifacts[i]!.digest);
    if (pos < 0) return false;
  }
  return pos === keyLen;
}

function cursorLessThan(nextCursor: string, currentCursor: string): boolean {
  if (nextCursor === currentCursor) return false;
  const nLen = nextCursor.length;
  const cLen = currentCursor.length;
  if (nLen > 0 && cLen > 0) {
    let nStart = 0;
    let cStart = 0;
    let valid = true;
    for (let i = 0; i < nLen; i += 1) {
      const ch = nextCursor.charCodeAt(i);
      if (ch < 48 || ch > 57) {
        valid = false;
        break;
      }
      if (nStart === i && ch === 48) nStart = i + 1;
    }
    if (valid) {
      for (let i = 0; i < cLen; i += 1) {
        const ch = currentCursor.charCodeAt(i);
        if (ch < 48 || ch > 57) {
          valid = false;
          break;
        }
        if (cStart === i && ch === 48) cStart = i + 1;
      }
    }
    if (valid) {
      const nSig = nLen - nStart;
      const cSig = cLen - cStart;
      if (nSig !== cSig) return nSig < cSig;
      for (let i = 0; i < nSig; i += 1) {
        const a = nextCursor.charCodeAt(nStart + i);
        const b = currentCursor.charCodeAt(cStart + i);
        if (a !== b) return a < b;
      }
      return false;
    }
  }
  return BigInt(nextCursor) < BigInt(currentCursor);
}

export function canApprove(state: RunBoardState): boolean {
  if (state.connection !== "live" || state.approval || !state.reviewed) return false;
  const attempt = selectedAttempt(state);
  return Boolean(attempt && evidenceReady(attempt) && evidenceMatches(state.reviewed, state.snapshot, attempt));
}

/** Only local selection and human intent live here. The server owns execution and acceptance. */
export function reduceBoard(state: RunBoardState, action: RunBoardAction): RunBoardState {
  switch (action.type) {
    case "select":
      return findAttempt(state.snapshot.attempts, action.attemptId)
        ? { ...state, selected: action.attemptId, reviewed: undefined }
        : state;
    case "attach": {
      if (state.connection !== "live") return state;
      const attempt = selectedAttempt(state);
      return attempt ? { ...state, attached: attempt.id, attachTicket: action.ticket } : state;
    }
    case "review": {
      const attempt = action.checked ? selectedAttempt(state) : undefined;
      return {
        ...state,
        reviewed: attempt && evidenceReady(attempt) ? evidenceKey(state.snapshot, attempt) : undefined,
      };
    }
    case "approve": {
      if (state.connection !== "live" || state.approval || !state.reviewed) return state;
      const attempt = selectedAttempt(state);
      if (!attempt || !evidenceReady(attempt) || !evidenceMatches(state.reviewed, state.snapshot, attempt))
        return state;
      const artifacts = attempt.artifacts;
      const digests: string[] = [];
      for (let i = 0; i < artifacts.length; i += 1) digests.push(artifacts[i]!.digest);
      return {
        ...state,
        approval: {
          runId: state.snapshot.id,
          attemptId: attempt.id,
          cursor: state.snapshot.cursor,
          digests,
        },
      };
    }
    case "disconnect":
      return { ...state, connection: "disconnected" };
    case "reset":
      return initialBoard(action.snapshot, action.disconnected);
    case "receive": {
      if (action.snapshot.id !== state.snapshot.id || cursorLessThan(action.snapshot.cursor, state.snapshot.cursor))
        return state;
      const changed = action.snapshot.cursor !== state.snapshot.cursor;
      const nextAttempts = action.snapshot.attempts;
      return {
        ...state,
        snapshot: action.snapshot,
        connection: "live",
        selected: findAttempt(nextAttempts, state.selected) ? state.selected : (nextAttempts[0]?.id ?? ""),
        reviewed: changed ? undefined : state.reviewed,
        approval: changed ? undefined : state.approval,
      };
    }
  }
}
