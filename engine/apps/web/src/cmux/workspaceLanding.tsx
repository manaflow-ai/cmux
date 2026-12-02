// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * The cmux pane's landing: in cmux an agent pane belongs to a workspace, so a new pane opens
 * straight to a composer in that workspace's folder (the folder a terminal in the workspace uses),
 * not on "Add project / Start without a project".
 *
 * The host answers the folder over the bridge (`requestCmuxWorkspaceFolder`): the workspace's
 * folder, else the home folder. The landing opens the engine project for it (an existing one, or a
 * new one) and a new thread draft there, in place of the index page. The engine's own project
 * picker stays reachable (command palette, Add project) for another folder.
 *
 * A pane that opens on a chat or one of the client's pages never shows this landing: the page's
 * URL names it (embed.ts), and the index route opens it in place of the landing. A pane that got
 * one after its page loaded is `pending` too: the host sends it as a command (hostLink.ts), so
 * the landing opens nothing.
 *
 * A prewarmed pane loads before it has a workspace: the host says `pending`, and the landing waits
 * for the folder the host pushes when a workspace adopts the pane. A push that names another folder
 * after the landing also moves the draft it opened, while the person still shows it untouched.
 */
import { DESKTOP_APP_ACTIVATION_PROTOCOL_VERSION } from "@cmux-engine/contracts";
import { type AnyRouter, useRouter } from "@tanstack/react-router";
import { type ReactNode, useEffect, useEffectEvent, useRef, useState } from "react";

import {
  composerDraftHasUserContent,
  type DraftId,
  useComposerDraftStore,
} from "../composerDraftStore";
import { useOpenLocalWorkspace } from "../hooks/useOpenLocalWorkspace";
import { randomUUID } from "../lib/utils";
import {
  type CmuxWorkspaceFolder,
  isCmuxEngineBridgeAvailable,
  onCmuxWorkspaceFolderChange,
  requestCmuxWorkspaceFolder,
} from "./bridgeTransport";

/** How long a landing with a folder waits for this Mac's server before the engine's own landing. */
const READY_LIMIT_MS = 20_000;

/** The draft the landing last opened: its folder and its page. */
let landed: {
  readonly folder: string;
  readonly pathname: string;
  readonly router: AnyRouter;
} | null = null;
/** The folder the host pushed after the landing last asked, if any. */
let pushedFolder: string | null = null;
let following = false;

/** True when the draft page `pathname` holds text, images or other input the person added. */
function draftHasInput(pathname: string): boolean {
  const match = /^\/draft\/([^/]+)$/.exec(pathname);
  if (match?.[1] === undefined) return false;
  const draftId = decodeURIComponent(match[1]) as DraftId;
  return composerDraftHasUserContent(useComposerDraftStore.getState().getComposerDraft(draftId));
}

/** Lands again when the host's folder is not the one the open draft uses, and the draft still shows. */
function relandIfMoved(): void {
  const current = landed;
  if (current === null || pushedFolder === null || pushedFolder === current.folder) return;
  const pathname = current.router.state.location.pathname;
  if (pathname !== current.pathname || draftHasInput(pathname)) return;
  landed = null;
  void current.router.navigate({ to: "/", replace: true });
}

function followFolderChanges(): void {
  if (following) return;
  following = true;
  onCmuxWorkspaceFolderChange(({ folder }) => {
    pushedFolder = folder;
    relandIfMoved();
  });
}

/** True inside the cmux app, where the pane's workspace folder decides the landing. */
export function usesCmuxWorkspaceLanding(): boolean {
  return isCmuxEngineBridgeAvailable();
}

function hostPlatform(): "darwin" | "linux" | "win32" {
  if (typeof navigator === "undefined") return "darwin";
  if (/Win/.test(navigator.platform)) return "win32";
  return /Linux/.test(navigator.platform) ? "linux" : "darwin";
}

/**
 * Opens a new thread draft in the pane's folder. Renders `fallback` (the engine's own landing)
 * only when the host gives no folder, the local server does not connect in time, or the project
 * cannot open.
 */
export function CmuxWorkspaceLanding({ fallback }: { readonly fallback: ReactNode }) {
  const openLocalWorkspace = useOpenLocalWorkspace();
  const router = useRouter();
  const [folder, setFolder] = useState<CmuxWorkspaceFolder | null | undefined>(undefined);
  const [failed, setFailed] = useState(false);
  const startedRef = useRef(false);
  // Read at effect time; this page can stay mounted while the router is already navigating away.
  const isStillOnIndex = useEffectEvent(() => router.state.location.pathname === "/");

  // oxlint-disable-next-line cmux-engine/no-unreasoned-state-sync -- asks the host for the pane's folder over the bridge and follows its pushes (an external system, not derived state)
  useEffect(() => {
    followFolderChanges();
    let live = true;
    const unsubscribe = onCmuxWorkspaceFolderChange((pushed) => {
      if (live) setFolder(pushed);
    });
    void requestCmuxWorkspaceFolder().then((answer) => {
      if (!live) return;
      // The answer is the host's current folder: an earlier push is no reason to move again.
      pushedFolder = null;
      setFolder((current) => (current === undefined || current?.pending ? answer : current));
    });
    return () => {
      live = false;
      unsubscribe();
    };
  }, []);

  // True when the draft opened; the caller shows the fallback otherwise.
  const land = useEffectEvent(async (target: string): Promise<boolean> => {
    const response = await openLocalWorkspace.open(
      {
        version: DESKTOP_APP_ACTIVATION_PROTOCOL_VERSION,
        requestId: randomUUID(),
        type: "open-workspace",
        workspaceRoot: target,
        platform: hostPlatform(),
      },
      { replace: true },
    );
    if (!response.ok) return false;
    landed = { folder: target, pathname: router.state.location.pathname, router };
    // A push that came while the project opened.
    relandIfMoved();
    return true;
  });

  // oxlint-disable-next-line cmux-engine/no-unreasoned-state-sync -- opens the folder's project and a draft once the folder and the local server are ready, while still on the index
  useEffect(() => {
    if (startedRef.current || folder === undefined || folder === null || folder.pending) return;
    if (!openLocalWorkspace.ready || !isStillOnIndex()) return;
    startedRef.current = true;
    void land(folder.folder).then(
      (opened) => {
        if (!opened) setFailed(true);
      },
      () => setFailed(true),
    );
  }, [folder, openLocalWorkspace.ready]);

  // oxlint-disable-next-line cmux-engine/no-unreasoned-state-sync -- a bounded wait for this Mac's server: without it a pane whose server never connects would stay blank
  useEffect(() => {
    if (folder === undefined || folder === null || folder.pending || openLocalWorkspace.ready)
      return;
    const timer = setTimeout(() => {
      if (!startedRef.current) setFailed(true);
    }, READY_LIMIT_MS);
    return () => clearTimeout(timer);
  }, [folder, openLocalWorkspace.ready]);

  // No folder from the host (an older host, or no answer): the engine's own landing.
  return failed || folder === null ? fallback : null;
}
