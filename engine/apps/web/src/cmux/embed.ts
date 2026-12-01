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
 */
import { isCmuxEngineBridgeAvailable } from "./bridgeTransport";

interface EmbedState {
  readonly embedded: boolean;
  readonly showSidebar: boolean;
}

let state: EmbedState | null = null;

function readState(): EmbedState {
  if (typeof window === "undefined") return { embedded: false, showSidebar: true };
  const params = new URLSearchParams(window.location.search);
  const embedded = params.get("embed") === "cmux" || isCmuxEngineBridgeAvailable();
  return { embedded, showSidebar: !embedded || params.get("sidebar") === "1" };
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
  }
  return embedded;
}

/** True when the client runs inside a cmux pane. */
export function isCmuxEmbedded(): boolean {
  return currentState().embedded;
}

/** Whether the engine's own thread sidebar shows. Always true outside cmux. */
export function showsEngineSidebar(): boolean {
  return currentState().showSidebar;
}
