// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * The cmux pane's native right-click menu for a chat (Open on Right, Go to Chat, the chat's own
 * rows: AgentPaneContextMenu.swift). On `contextmenu`, before WebKit asks the host for its menu,
 * the page reports the chat under the pointer to the host's `cmuxAgentContextMenu` handler, in the
 * report shape the old cmux chat page sent (`{ part: { session } }`, else `null`):
 *
 *   - a thread row of the engine's thread list (`data-sidebar-row`; the list shows in a cmux pane
 *     only with `?sidebar=1`) names that thread;
 *   - a link to a thread in the chat (a thread chip: `/<environment>/<thread>`) names that thread;
 *   - anywhere else in the chat (its header, its transcript) names the thread the route shows;
 *   - an editable field (the composer) keeps its own Cut, Copy and Paste: nothing is reported.
 *
 * Only a thread of this computer's engine is named: the host opens it in a cmux tab, and a thread
 * of an SSH remote or a linked machine has none. Outside cmux nothing is installed.
 */
import { parseScopedThreadKey } from "@cmux-engine/client-runtime/environment";

import type { AppRouter } from "../router";
import { appAtomRegistry } from "../rpc/atomRegistry";
import { primaryEnvironmentIdAtom } from "../state/primaryEnvironment";
import { resolveThreadRouteTarget } from "../threadRoutes";

const HANDLER = "cmuxAgentContextMenu";

interface MenuHandler {
  postMessage(body: unknown): void;
}

function menuHandler(): MenuHandler | undefined {
  const handlers = (
    window as unknown as {
      webkit?: { messageHandlers?: Record<string, MenuHandler | undefined> };
    }
  ).webkit?.messageHandlers;
  return handlers?.[HANDLER];
}

/**
 * True when the cmux host builds the right-click menu: a thread row then lets the event through to
 * the native menu (which has the chat's own rows) instead of opening the engine's menu.
 */
export function cmuxOwnsThreadMenu(): boolean {
  return typeof window !== "undefined" && menuHandler() !== undefined;
}

const EDITABLE = '[contenteditable]:not([contenteditable="false"]), textarea, input';

/** The thread a link under `target` opens (`/<environment>/<thread>` on this origin), if any. */
function threadLinkAt(
  target: Element | null,
): { readonly environmentId: string; readonly threadId: string } | undefined {
  const href = target?.closest?.("a[href]")?.getAttribute("href");
  if (!href) return undefined;
  try {
    const url = new URL(href, window.location.href);
    if (url.origin !== window.location.origin) return undefined;
    const [environmentId, threadId, ...rest] = url.pathname
      .split("/")
      .filter((part) => part.length > 0)
      .map((part) => decodeURIComponent(part));
    if (environmentId === undefined || threadId === undefined || rest.length > 0) return undefined;
    return { environmentId, threadId };
  } catch {
    // A malformed link or escape names no thread.
    return undefined;
  }
}

/** The thread under `target`, when it is one of this computer's engine. */
function threadAt(target: Element | null, router: AppRouter): string | undefined {
  const primary = appAtomRegistry.get(primaryEnvironmentIdAtom);
  if (primary === null) return undefined;
  const row = target?.closest?.("[data-sidebar-row]")?.getAttribute("data-sidebar-row");
  if (row) {
    const ref = parseScopedThreadKey(row);
    return ref !== null && ref.environmentId === primary ? ref.threadId : undefined;
  }
  const linked = threadLinkAt(target);
  if (linked !== undefined) return linked.environmentId === primary ? linked.threadId : undefined;
  const shown = resolveThreadRouteTarget(router.state.matches.at(-1)?.params ?? {});
  return shown?.kind === "server" && shown.threadRef.environmentId === primary
    ? shown.threadRef.threadId
    : undefined;
}

/** Reports the chat under the pointer on every `contextmenu` (capture: a row that stops it still reports). */
export function installCmuxContextMenuReport(router: AppRouter): void {
  const handler = menuHandler();
  if (handler === undefined) return;
  document.addEventListener(
    "contextmenu",
    (event) => {
      const target = event.target instanceof Element ? event.target : null;
      const session = target?.closest?.(EDITABLE) ? undefined : threadAt(target, router);
      handler.postMessage(session === undefined ? null : { part: { session } });
    },
    true,
  );
}
