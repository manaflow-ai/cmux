// Copyright 2026 Manaflow, Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
/**
 * The index of a cmux pane that opens on a chat (`?thread=` in the URL the pane loaded; embed.ts):
 * the page's first location is that chat, so neither the workspace landing nor the index draft
 * runs. The chat takes the index's place in history; a later visit to the index lands as usual.
 */
import { useRouter } from "@tanstack/react-router";
import { useEffect, useRef } from "react";

import { cmuxBootThread, finishCmuxBootThread } from "./embed";
import { openCmuxThread } from "./hostLink";

export function CmuxBootThreadLanding({ threadId }: { readonly threadId: string }) {
  const router = useRouter();
  const startedRef = useRef(false);

  // oxlint-disable-next-line cmux-engine/no-unreasoned-state-sync -- opens the pane's chat once, as the page's first location (a route change, not derived state)
  useEffect(() => {
    if (startedRef.current) return;
    startedRef.current = true;
    void openCmuxThread(router, threadId, {
      replace: true,
      // A host command that came first wins (hostLink.ts finishes the boot chat).
      stillWanted: () => cmuxBootThread() === threadId,
    }).finally(finishCmuxBootThread);
  }, [router, threadId]);

  return null;
}
