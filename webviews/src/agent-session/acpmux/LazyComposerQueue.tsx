// Lazy shell for ComposerQueue. Keeps ComposerQueue (~39 KiB) out of pane.js's synchronous
// cold-open entry script when a chat opens with an empty queue, loading on demand as soon as
// a prompt is queued (and preloaded in `bun test` via `lazyChunk`).
import { useEffect, useState, type ComponentProps } from "react";
import { loadComposerQueue, loadedComposerQueue } from "./lazyAgentPaneChunks";
import type { ComposerQueue as ComposerQueueComponent } from "./ComposerQueue";

export function LazyComposerQueue(props: ComponentProps<typeof ComposerQueueComponent>) {
  const [mod, setMod] = useState(loadedComposerQueue);
  const needed = props.queue.length > 0;
  useEffect(() => {
    if (mod || !needed) return;
    let live = true;
    void loadComposerQueue().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod, needed]);
  if (!mod || !needed) return null;
  const Loaded = mod.ComposerQueue;
  return <Loaded {...props} />;
}
