// Lazy shells for non-first-frame transcript overlays (ThreadMinimap and ChatFindBar).
// Keeps ~83 KiB (35 modules) out of pane.js's synchronous cold-open entry script while preloading
// automatically in `bun test` via `lazyChunk`.
import { useEffect, useState, type ComponentProps } from "react";
import { loadChatFindBar, loadedChatFindBar, loadThreadMinimap, loadedThreadMinimap } from "../lazyAgentPaneChunks";
import type { ThreadMinimap as ThreadMinimapComponent } from "../threadMinimap/ThreadMinimap";
import type { ChatFindBar as ChatFindBarComponent } from "../conversation/ChatFindBar";

export function LazyThreadMinimap(props: ComponentProps<typeof ThreadMinimapComponent>) {
  const [mod, setMod] = useState(loadedThreadMinimap);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadThreadMinimap().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.ThreadMinimap;
  return <Loaded {...props} />;
}

export function LazyChatFindBar(props: ComponentProps<typeof ChatFindBarComponent>) {
  const [mod, setMod] = useState(loadedChatFindBar);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadChatFindBar().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.ChatFindBar;
  return <Loaded {...props} />;
}
