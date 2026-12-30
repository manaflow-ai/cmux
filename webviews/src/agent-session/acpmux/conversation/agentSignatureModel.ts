// The agent dot signature (appearance.agentSignature, off by default): a small particle glyph made
// from the chat's session id, drawn before the running line's words (AgentSignature.tsx). Leo
// (2026-11-19): "all of them" and "some of them maybe just as customizations lol if it affects
// default looks", so it changes nothing unless the person turns it on. acpmux computes the glyph
// (cmux-wallpaper signature.rs, `session/signature`), one source for every surface; the pane asks
// only while the setting is on, once per id, and keeps the answer for the page's life.
import { createContext, useContext, useEffect, useState, useSyncExternalStore } from "react";

export type SignatureDot = { x: number; y: number; r: number; phase: number };
export type SignatureGlyph = { seed: number; variant: string; accent: string; drift: number; dots: SignatureDot[] };

/// How the line reaches acpmux: the pane's own chat and the runtime's request path (App.tsx).
export type AgentSignatureSource = {
  sessionId: string;
  fetch: (sessionIds: string[]) => Promise<unknown>;
};

/// A source for one subtree (tests, the gallery); the pane's own chat is `setAgentSignatureSource`.
export const AgentSignatureContext = createContext<AgentSignatureSource | null>(null);

const HEX_ACCENT_RE = /^#[0-9a-fA-F]{6}$/;
const SWALLOW = () => undefined;

let on = false;
let paneSource: AgentSignatureSource | null = null;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

/// The host pushed the theme (`agentSignature`): only `true` turns the glyph on.
export function configureAgentSignature(value: unknown): void {
  const next = value === true;
  if (next === on) return;
  on = next;
  notifyListeners();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => on;

export const useAgentSignatureOn = (): boolean => useSyncExternalStore(subscribe, snapshot, snapshot);

const paneSnapshot = () => paneSource;

/// The page's pane names its chat (App.tsx); the returned cleanup clears it again.
export function setAgentSignatureSource(next: AgentSignatureSource): () => void {
  paneSource = next;
  notifyListeners();
  return () => {
    if (paneSource !== next) return;
    paneSource = null;
    notifyListeners();
  };
}

const unit = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value);

/// One glyph from the wire, or undefined when it is not one (an older acpmux, a bad answer).
export function readGlyph(raw: unknown): SignatureGlyph | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const glyph = raw as Record<string, unknown>;
  if (typeof glyph.accent !== "string" || !HEX_ACCENT_RE.test(glyph.accent)) return undefined;
  if (!Array.isArray(glyph.dots)) return undefined;
  const dots: SignatureDot[] = [];
  for (let i = 0; i < glyph.dots.length; i += 1) {
    const dot = glyph.dots[i] as Record<string, unknown> | null | undefined;
    if (!dot || !unit(dot.x) || !unit(dot.y) || !unit(dot.r)) continue;
    dots.push({ x: dot.x, y: dot.y, r: dot.r, phase: unit(dot.phase) ? dot.phase : 0 });
  }
  if (dots.length === 0) return undefined;
  return {
    seed: unit(glyph.seed) ? glyph.seed : 0,
    variant: typeof glyph.variant === "string" ? glyph.variant : "",
    accent: glyph.accent,
    drift: unit(glyph.drift) ? glyph.drift : 1,
    dots,
  };
}

/// Cap on cached session signature glyphs in LRU order (active mounted sessions are pinned).
export const MAX_SIGNATURE_GLYPHS = 256;

/// Glyphs by session id, and the asks in flight; `null` is an id acpmux gave no glyph for.
const glyphs = new Map<string, SignatureGlyph | null>();
const asking = new Map<string, Promise<SignatureGlyph | null>>();
const drawn = new Map<string, number>();
let signatureEpoch = 0;

function trimGlyphs(): void {
  if (glyphs.size <= MAX_SIGNATURE_GLYPHS) return;
  for (const key of glyphs.keys()) {
    if (glyphs.size <= MAX_SIGNATURE_GLYPHS) break;
    if (drawn.has(key) || asking.has(key)) continue;
    glyphs.delete(key);
  }
}

function rememberGlyph(sessionId: string, glyph: SignatureGlyph | null): void {
  glyphs.delete(sessionId);
  glyphs.set(sessionId, glyph);
  trimGlyphs();
}

function ask(source: AgentSignatureSource): Promise<SignatureGlyph | null> {
  const { sessionId } = source;
  const pending = asking.get(sessionId);
  if (pending) return pending;
  const epoch = signatureEpoch;
  const request = source
    .fetch([sessionId])
    .then((result) => {
      const signatures = (result as { signatures?: Record<string, unknown> } | null)?.signatures;
      return signatures && Object.hasOwn(signatures, sessionId) ? readGlyph(signatures[sessionId]) : undefined;
    })
    .catch(SWALLOW)
    .then((glyph) => {
      if (asking.get(sessionId) === request) asking.delete(sessionId);
      if (epoch === signatureEpoch) rememberGlyph(sessionId, glyph ?? null);
      return glyph ?? null;
    });
  asking.set(sessionId, request);
  return request;
}

/// The pane's glyph while the setting is on; nothing, and no request, while it is off.
export function useAgentSignature(): SignatureGlyph | undefined {
  const enabled = useAgentSignatureOn();
  const pane = useSyncExternalStore(subscribe, paneSnapshot, paneSnapshot);
  const source = useContext(AgentSignatureContext) ?? pane;
  const sessionId = enabled ? source?.sessionId : undefined;
  const [, redraw] = useState(0);
  useEffect(() => {
    if (!sessionId) return;
    drawn.set(sessionId, (drawn.get(sessionId) ?? 0) + 1);
    const cached = glyphs.get(sessionId);
    if (cached !== undefined) {
      glyphs.delete(sessionId);
      glyphs.set(sessionId, cached);
    }
    let live = true;
    if (source && cached === undefined) {
      void ask(source).then(() => live && redraw((n) => n + 1));
    }
    return () => {
      live = false;
      const count = (drawn.get(sessionId) ?? 1) - 1;
      if (count <= 0) drawn.delete(sessionId);
      else drawn.set(sessionId, count);
      trimGlyphs();
    };
  }, [sessionId, source]);
  return sessionId ? (glyphs.get(sessionId) ?? undefined) : undefined;
}

/// Tests: forget every glyph and the setting.
export function resetAgentSignatures(): void {
  signatureEpoch += 1;
  glyphs.clear();
  asking.clear();
  drawn.clear();
  configureAgentSignature(false);
  paneSource = null;
}
