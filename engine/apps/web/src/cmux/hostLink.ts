// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * The page's link to the cmux pane that shows it (embedded mode, with the `cmuxEngine` bridge).
 *
 * page -> host, over the same message handler as the bridge:
 *   { type: "location", id: "location", path, threadId, environmentId, boot }
 *     after every resolved route; `boot` is true on the first one of a page load. `threadId` is
 *     set only for a thread of this computer's engine (the primary environment), so the cmux tab
 *     records which chat it shows; a thread of an SSH remote or a linked machine, a draft,
 *     settings or any other page sends null.
 *
 * The pane's first location is not sent here: it is part of the page's initial state, the URL the
 * host loads (a page's path, or `?thread=` for a chat; embed.ts), read once at boot.
 *
 * host -> page, `window.__cmuxEngineHost` (the host calls it with callAsyncJavaScript), commands
 * to a page that is already open. Each one answers its ack: true once the route resolved, false
 * when the page refused it (an id or path it does not accept). The host sends a command once.
 *   openThread(threadId)  shows a thread of this computer's engine
 *   navigate(path)        shows one of the client's own pages (`/usage`, `/settings/providers?...`)
 *
 * Outside cmux (a plain browser in dev mode) nothing is installed.
 */
import { scopeThreadRef } from "@cmux-engine/client-runtime/environment";
import type { EnvironmentId, ThreadId } from "@cmux-engine/contracts";
import type { AnyRouter } from "@tanstack/react-router";

import type { AppRouter } from "../router";
import { appAtomRegistry } from "../rpc/atomRegistry";
import { primaryEnvironmentIdAtom } from "../state/primaryEnvironment";
import { buildThreadRouteParams, resolveThreadRouteTarget } from "../threadRoutes";
import { isCmuxEngineBridgeAvailable } from "./bridgeTransport";
import { installCmuxContextMenuReport } from "./contextMenuReport";
import { CMUX_THREAD_ID, finishCmuxBootThread, isCmuxEmbedded } from "./embed";

interface CmuxEngineHost {
  openThread(threadId: string): Promise<boolean>;
  navigate(path: string): Promise<boolean>;
}

declare global {
  interface Window {
    __cmuxEngineHost?: CmuxEngineHost;
  }
}

function hasControlCharacter(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) return true;
  }
  return false;
}

/** A client route: one absolute path on this origin, with an optional query. */
function isClientPath(path: string): boolean {
  return (
    path.startsWith("/") &&
    !path.startsWith("//") &&
    path.length <= 2048 &&
    !path.includes("\\") &&
    !hasControlCharacter(path)
  );
}

/** This computer's environment id, at once or when the catalog first has it. */
function primaryEnvironment(): Promise<EnvironmentId> {
  const now = appAtomRegistry.get(primaryEnvironmentIdAtom);
  if (now !== null) return Promise.resolve(now);
  return new Promise((resolve) => {
    let done = false;
    const unsubscribe = appAtomRegistry.subscribe(primaryEnvironmentIdAtom, (environmentId) => {
      if (done || environmentId === null) return;
      done = true;
      unsubscribe();
      resolve(environmentId);
    });
  });
}

/**
 * Shows thread `threadId` of this computer's engine; true once its route resolved, false for an id
 * the engine never makes. `replace` takes the place of the current entry (the page's first location);
 * `stillWanted`, read once the environment is known, drops a move another one replaced meanwhile.
 */
export async function openCmuxThread(
  router: AnyRouter,
  threadId: string,
  options: { readonly replace?: boolean; readonly stillWanted?: () => boolean } = {},
): Promise<boolean> {
  if (!CMUX_THREAD_ID.test(threadId)) return false;
  const environmentId = await primaryEnvironment();
  if (options.stillWanted !== undefined && !options.stillWanted()) return false;
  await router.navigate({
    to: "/$environmentId/$threadId",
    params: buildThreadRouteParams(scopeThreadRef(environmentId, threadId as ThreadId)),
    replace: options.replace === true,
  });
  return true;
}

function post(message: Record<string, unknown>): void {
  window.webkit?.messageHandlers?.cmuxEngine?.postMessage(message);
}

/** Starts the link once, after the router exists. Does nothing outside a cmux pane. */
export function startCmuxHostLink(router: AppRouter): void {
  if (typeof window === "undefined" || !isCmuxEmbedded() || !isCmuxEngineBridgeAvailable()) return;

  let last = "";
  let boot = true;
  const report = () => {
    const target = resolveThreadRouteTarget(router.state.matches.at(-1)?.params ?? {});
    const primary = appAtomRegistry.get(primaryEnvironmentIdAtom);
    const local =
      target?.kind === "server" && primary !== null && target.threadRef.environmentId === primary
        ? target.threadRef
        : null;
    const path = router.state.location.pathname;
    // The page left its first location (the boot chat opened, a command, a redirect): a later
    // visit to the index lands as usual.
    if (path !== "/") finishCmuxBootThread();
    const key = `${path}\n${local?.threadId ?? ""}`;
    if (key === last) return;
    last = key;
    post({
      type: "location",
      id: "location",
      path,
      threadId: local?.threadId ?? null,
      environmentId: local?.environmentId ?? null,
      boot,
    });
    boot = false;
  };

  router.subscribe("onResolved", report);
  // The native right-click menu's chat rows (Open on Right, Go to Chat).
  installCmuxContextMenuReport(router);
  // The primary environment can arrive after the first route: a thread route reports its id then.
  appAtomRegistry.subscribe(primaryEnvironmentIdAtom, () => {
    last = "";
    report();
  });

  window.__cmuxEngineHost = {
    // A host command replaces the page's first location: the boot chat no longer opens.
    openThread(threadId) {
      finishCmuxBootThread();
      return openCmuxThread(router, threadId);
    },
    async navigate(path) {
      if (!isClientPath(path)) return false;
      finishCmuxBootThread();
      await router.navigate({ href: path });
      return true;
    },
  };

  report();
}
