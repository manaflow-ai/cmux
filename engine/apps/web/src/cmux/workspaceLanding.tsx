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
 * A prewarmed pane loads before it has a workspace: when a workspace adopts it, the host pushes the
 * new folder, and a draft this landing opened that the person has not left moves there.
 */
import { DESKTOP_APP_ACTIVATION_PROTOCOL_VERSION } from "@cmux-engine/contracts";
import { type AnyRouter, useRouter } from "@tanstack/react-router";
import { type ReactNode, useEffect, useEffectEvent, useRef, useState } from "react";

import { useOpenLocalWorkspace } from "../hooks/useOpenLocalWorkspace";
import { randomUUID } from "../lib/utils";
import {
  type CmuxWorkspaceFolder,
  isCmuxEngineBridgeAvailable,
  onCmuxWorkspaceFolderChange,
  requestCmuxWorkspaceFolder,
} from "./bridgeTransport";

/** The draft the landing last opened: its folder and its page. */
let landed: { readonly folder: string; readonly pathname: string; readonly router: AnyRouter } | null =
  null;
/** The folder the host pushed last, if any. */
let pushedFolder: string | null = null;
let following = false;

/** Lands again when the host's folder is not the one the open draft uses, and the draft still shows. */
function relandIfMoved(): void {
  const current = landed;
  if (current === null || pushedFolder === null || pushedFolder === current.folder) return;
  if (current.router.state.location.pathname !== current.pathname) return;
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
 * only when the host gives no folder or the project cannot open.
 */
export function CmuxWorkspaceLanding({ fallback }: { readonly fallback: ReactNode }) {
  const openLocalWorkspace = useOpenLocalWorkspace();
  const router = useRouter();
  const [folder, setFolder] = useState<CmuxWorkspaceFolder | null | undefined>(undefined);
  const [failed, setFailed] = useState(false);
  const startedRef = useRef(false);
  // Read at effect time; this page can stay mounted while the router is already navigating away.
  const isStillOnIndex = useEffectEvent(() => router.state.location.pathname === "/");

  // oxlint-disable-next-line cmux-engine/no-unreasoned-state-sync -- asks the host once for the pane's folder (a bridge round trip, not derived state)
  useEffect(() => {
    followFolderChanges();
    let live = true;
    void requestCmuxWorkspaceFolder().then((answer) => {
      if (live) setFolder(answer);
    });
    return () => {
      live = false;
    };
  }, []);

  const land = useEffectEvent(async (target: string) => {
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
    if (!response.ok) {
      setFailed(true);
      return;
    }
    landed = { folder: target, pathname: router.state.location.pathname, router };
    // A push that came while the project opened.
    relandIfMoved();
  });

  // oxlint-disable-next-line cmux-engine/no-unreasoned-state-sync -- opens the folder's project and a draft once the folder and the local server are ready, while still on the index
  useEffect(() => {
    if (startedRef.current || folder === undefined) return;
    if (folder === null) {
      startedRef.current = true;
      setFailed(true);
      return;
    }
    if (!openLocalWorkspace.ready || !isStillOnIndex()) return;
    startedRef.current = true;
    land(folder.folder).catch(() => setFailed(true));
  }, [folder, openLocalWorkspace.ready]);

  return failed ? fallback : null;
}
