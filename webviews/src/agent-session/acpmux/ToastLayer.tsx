// The pane's toasts (paneToasts.ts): the shared stack (ui/NoticeStack) as a deck over the
// transcript's foot, just above the bottom stack (bottomStack.css), centred on the composer's
// column, where the person is looking while text streams in (Leo, 2026-11-07: "I'm often looking at
// the bottom because the composer's at the bottom"). It lies over the transcript and takes no room:
// the composer and the rows never move when a toast comes or goes. A toast dragged elsewhere
// settles at one of six anchors (ui/anchors.ts): the bottom row stands on this same line, so a
// bottom toast still never covers the composer; the top row hangs under the chat's header.
import { memo } from "react";
import type { DeckAlign, DragFeel } from "../../ui/NoticeDeck";
import { NoticeStack, type NoticeQueue, type StackLayout } from "../../ui/NoticeStack";
import type { ToastLook } from "../../ui/toastsV2.experiment";
import { useT } from "../../chat/transcript/i18n";
import "./toastLayer.css";

/// `layout` and `align` are the gallery's compared options; the pane ships the default deck.
function ToastLayerView({
  queue,
  topHost,
  layout = "stacked",
  align = "center",
  drag = "ghosts",
  look,
}: {
  queue: NoticeQueue;
  /** The box at the chat's top edge (under the header) where the top anchors' decks are drawn. */
  topHost?: HTMLElement | null;
  layout?: StackLayout;
  align?: DeckAlign;
  /** How a dragged toast feels; the pane ships `ghosts` (ToastLayer.gallery.tsx says why). */
  drag?: DragFeel;
  /** The toasts-v2 arm (the gallery pins one); default the experiment's. */
  look?: ToastLook;
}) {
  const t = useT();
  return (
    <div className="acpmux-toasts">
      <NoticeStack
        queue={queue}
        layout={layout}
        align={align}
        drag={drag}
        topHost={topHost}
        look={look}
        dismissLabel={t("toast.dismiss")}
        label={t("toast.region")}
      />
    </div>
  );
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const ToastLayer = memo(ToastLayerView);
