// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * Embedded mode: the web client runs inside a cmux pane (macOS WKWebView or the iOS app), so cmux
 * owns the window, the title bar, the workspace sidebar, sign-in and onboarding.
 *
 * The page is embedded when the URL has `?embed=cmux` or when the host installs the `cmuxEngine`
 * bridge. The decision is made once at boot (the router later rewrites the URL) and is exposed to
 * CSS as `<html data-cmux-embed>` so `cmux/theme.css` applies the cmux palette only there.
 *
 * Query options (read once at boot):
 *   embed=cmux      embedded mode in a plain browser (dev), without the bridge
 *   sidebar=1       keep the engine's thread sidebar (default in embedded mode: hidden, because
 *                   the cmux sidebar lists the agent sessions)
 *   thread=<id>     the chat of this computer's engine the pane opens on (a reopened tab, a deep
 *                   link): the index route opens it in place of any landing (`cmuxBootThread`).
 *                   A page the pane opens on (`/usage`, `/settings/providers`) is the URL path, so
 *                   the router starts there and the index never mounts.
 */
import { isCmuxEngineBridgeAvailable } from "./bridgeTransport";

interface EmbedState {
  readonly embedded: boolean;
  readonly showSidebar: boolean;
  /** The `thread` the page opens on; null once the page left its first location. */
  bootThread: string | null;
}

/** Ids the engine makes and the host passes back: no path separators, no control characters. */
export const CMUX_THREAD_ID = /^[A-Za-z0-9_.:-]{1,200}$/;

let state: EmbedState | null = null;

function readState(): EmbedState {
  if (typeof window === "undefined") {
    return { embedded: false, showSidebar: true, bootThread: null };
  }
  const params = new URLSearchParams(window.location.search);
  const embedded = params.get("embed") === "cmux" || isCmuxEngineBridgeAvailable();
  const thread = params.get("thread");
  return {
    embedded,
    showSidebar: !embedded || params.get("sidebar") === "1",
    bootThread: embedded && thread !== null && CMUX_THREAD_ID.test(thread) ? thread : null,
  };
}

function currentState(): EmbedState {
  state ??= readState();
  return state;
}

/** Call once at boot, before React renders. Marks `<html>` for the embedded stylesheet. */
export function applyCmuxEmbedMode(): boolean {
  const { embedded, showSidebar } = currentState();
  if (embedded && typeof document !== "undefined") {
    document.documentElement.dataset.cmuxEmbed = "";
    if (showSidebar) document.documentElement.dataset.cmuxEmbedSidebar = "";
    followCmuxTheme();
  }
  return embedded;
}

/** True when the client runs inside a cmux pane. */
export function isCmuxEmbedded(): boolean {
  return currentState().embedded;
}

/**
 * The chat the page opens on (`?thread=` in the URL the pane loaded), until the page opened it.
 * The index route reads it to decide the page's first location once: this chat, else the
 * workspace landing, else the index draft. Null outside cmux and after the first location.
 */
export function cmuxBootThread(): string | null {
  return currentState().bootThread;
}

/** The page left its first location: a later visit to the index lands as usual. */
export function finishCmuxBootThread(): void {
  currentState().bootThread = null;
}

/** Whether the engine's own thread sidebar shows. Always true outside cmux. */
export function showsEngineSidebar(): boolean {
  return currentState().showSidebar;
}

/** The part of the cmux page theme payload (WebTheme.swift `window.cmuxTheme.current`) read here. */
interface CmuxThemePayload {
  readonly colorScheme?: string;
  readonly terminal?: {
    readonly background?: string;
    readonly foreground?: string;
    readonly selectionBackground?: string;
    readonly fontFamily?: string | null;
    readonly fallbackFamilies?: ReadonlyArray<string>;
  };
}

declare global {
  interface Window {
    cmuxTheme?: { current?: CmuxThemePayload | null };
  }
}

function currentCmuxTheme(): CmuxThemePayload | null {
  if (typeof window === "undefined") return null;
  return window.cmuxTheme?.current ?? null;
}

/**
 * The color scheme of the cmux theme, or null before the host sends one. In embedded mode the
 * engine's light and dark halves follow it (hooks/useTheme.ts), not the system setting: a dark
 * Ghostty theme can run under a light macOS appearance.
 */
export function cmuxColorScheme(): "dark" | "light" | null {
  if (!isCmuxEmbedded()) return null;
  const scheme = currentCmuxTheme()?.colorScheme;
  return scheme === "dark" || scheme === "light" ? scheme : null;
}

/** The event the cmux host fires after each theme push (WebTheme.swift). */
export const CMUX_THEME_EVENT = "cmux-theme";

function quoteFamily(family: string): string {
  return /^[\w-]+$/.test(family) ? family : `"${family.replaceAll('"', "")}"`;
}

/** Mirrors the terminal part of the cmux theme into the `--cmux-terminal-*` vars theme.css reads. */
function applyTerminalVariables(): void {
  const terminal = currentCmuxTheme()?.terminal;
  const root = document.documentElement;
  const set = (name: string, value: string | null | undefined) => {
    if (value) root.style.setProperty(name, value);
    else root.style.removeProperty(name);
  };
  set("--cmux-terminal-background", terminal?.background);
  set("--cmux-terminal-foreground", terminal?.foreground);
  set("--cmux-terminal-selection", terminal?.selectionBackground);
  const families = [terminal?.fontFamily, ...(terminal?.fallbackFamilies ?? [])].filter(
    (family): family is string => typeof family === "string" && family.length > 0,
  );
  set(
    "--cmux-terminal-font",
    families.length > 0 ? `${families.map(quoteFamily).join(", ")}, ui-monospace, monospace` : null,
  );
}

let themeListenerInstalled = false;

/** Keeps the terminal vars in step with the host theme. Called by applyCmuxEmbedMode. */
function followCmuxTheme(): void {
  if (themeListenerInstalled || typeof window === "undefined") return;
  themeListenerInstalled = true;
  applyTerminalVariables();
  window.addEventListener(CMUX_THEME_EVENT, applyTerminalVariables);
}
