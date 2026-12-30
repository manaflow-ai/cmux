import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useState,
  type Dispatch,
  type RefObject,
  type SetStateAction,
} from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useChatDisplay, useChatMinimap } from "../chatDisplay";
import { MINIMAP_EDGE, minimapReserve, minimapWidth } from "../chatMinimap/paint";
import { CHAT_LAYOUT_EVENT, chatColumnOf, useChatSizing } from "../chatWidth";
import { transcriptColumn } from "../model";
import { experimentArm } from "../../../experiments/experiment";
import { threadMinimapGutter } from "./gutter.experiment";
import { threadMinimapRestTick } from "./restTick.experiment";
import { railPlacement } from "./model";
import type { RailSide } from "./railSide";
import { readAtFirstLayout } from "../firstLayout";

/// What the pane edge holds outside the rail: on the right, the VS Code minimap (ChatMinimap.tsx) when it
/// is on and has its room, so the right rail sits on its inner side instead of under it. The same gutter
/// test as ChatMinimap's.
export function railEdgeReserve(side: RailSide, chatMinimap: boolean, textInset: number): number {
  const width = side === "right" && chatMinimap ? minimapWidth(textInset) : 0;
  return width ? width + MINIMAP_EDGE : 0;
}

/// The rail's spacing steps, in px: the 4, 8, 12 and 16 of the `--cmux-space-1` to `--cmux-space-4` scale
/// (conversation/renderBase.ts). They were read computed off the scroller, but no rule or inline write
/// declares those names in the chat page (only a rendered page's frame, renderBase.ts), so the read always
/// gave these fallbacks; it also restyled whatever was dirty first, at a chat page's start every element
/// of its drawn copy (chatSnapshot/paint.ts) too.
const RAIL_SPACE = { 1: 4, 2: 8, 3: 12, 4: 16 } as const;
const RAIL_SPACE_TIGHT = {
  min: RAIL_SPACE[1],
  max: RAIL_SPACE[4],
  compact: RAIL_SPACE[3],
  narrowest: RAIL_SPACE[3],
} as const;
const RAIL_SPACE_DEFAULT = {
  min: RAIL_SPACE[2],
  max: RAIL_SPACE[4],
  compact: RAIL_SPACE[3],
} as const;

/// The pane edge owns x; the actual remaining text gutter only controls compression and occlusion.
/// Reuses VirtualTranscript's resize measurements and Session Info's layout event. No observer or
/// frame loop, and no DOM work on a streamed token. The scoped listener is removed on unmount.
/// `reserve` is the px at the rail's edge before its own inset (railEdgeReserve); the placement's
/// `gutter` and overlap are measured from there.

type RailPlacementState<G extends string, R extends string> = ReturnType<typeof railPlacement> & {
  reserve: number;
  gutterArm: G;
  restTickArm: R;
};

function measureRailPlacement<G extends string, R extends string>({
  scroller,
  paneWidth,
  columnWidth,
  display,
  scale,
  side,
  chatMinimap,
  gutterArm,
  restTickArm,
  setPlacement,
}: {
  scroller: RefObject<HTMLElement | null>;
  paneWidth: number;
  columnWidth: number;
  display: ReturnType<typeof useChatDisplay>;
  scale: number;
  side: RailSide;
  chatMinimap: boolean;
  gutterArm: G;
  restTickArm: R;
  setPlacement: Dispatch<SetStateAction<RailPlacementState<G, R>>>;
}) {
  const node = scroller.current;
  if (!node) return undefined;
  const shell = node.closest<HTMLElement>(".acpmux-shell");
  const update = () => {
    // The column's own inset, unless Session Info pushes: the chat keeps its width and the column,
    // pinned at its whole-pane width, centers in what the panel leaves (session-info/sessionInfo.css
    // --acpmux-session-info-room and --acpmux-session-info-column, set on the shell before its
    // CHAT_LAYOUT_EVENT), so the gutter on the rail's side is that centered column's.
    const column = chatColumnOf(display, scale);
    const own = transcriptColumn(columnWidth, column);
    // On the right, the column's end, which keeps the VS Code minimap's room while it is on (App.tsx
    // data-vscode-minimap, chatMinimap.css).
    let inset =
      side === "right" && node.closest(".acpmux-main")?.hasAttribute("data-vscode-minimap")
        ? transcriptColumn(columnWidth, column, minimapReserve(columnWidth)).insetEnd
        : own.inset;
    if (shell?.dataset.sessionInfoChatPlacement === "push") {
      const room = Number.parseFloat(shell.style.getPropertyValue("--acpmux-session-info-room")) || 0;
      const pinned = Number.parseFloat(shell.style.getPropertyValue("--acpmux-session-info-column")) || own.width;
      const start = Math.max(transcriptColumn(0, column).inset, (columnWidth - room - pinned) / 2);
      inset = side === "left" ? start : Math.max(0, columnWidth - start - pinned);
    }
    const reserve = railEdgeReserve(side, chatMinimap, inset);
    const next: RailPlacementState<G, R> = {
      ...railPlacement(
        paneWidth,
        inset - reserve,
        gutterArm === "tight" ? RAIL_SPACE_TIGHT : RAIL_SPACE_DEFAULT,
        restTickArm === "inset-first",
      ),
      reserve,
      gutterArm,
      restTickArm,
    };
    setPlacement((was) =>
      was.left === next.left &&
      was.width === next.width &&
      was.overlapsText === next.overlapsText &&
      was.gutter === next.gutter &&
      was.reserve === next.reserve
        ? was
        : next,
    );
  };
  update();
  return { shell, update };
}

export function useRailPlacement(
  scroller: RefObject<HTMLElement | null>,
  paneWidth: number,
  columnWidth: number,
  side: RailSide = "left",
) {
  const display = useChatDisplay();
  const chatMinimap = useChatMinimap();
  const { scale } = useChatSizing();
  /// How the rail fits a narrow gutter (gutter.experiment.ts), read once per pane: `tight` lets its
  /// inset shrink to the smallest spacing step before it overlaps any text.
  const [gutterArm] = useState(() => experimentArm(threadMinimapGutter));
  /// Whether a short gutter shortens the resting ticks or only the room beside them
  /// (restTick.experiment.ts), read once per pane.
  const [restTickArm] = useState(() => experimentArm(threadMinimapRestTick));
  const [placement, setPlacement] = useState(() => {
    const column = chatColumnOf(display, scale);
    const own = transcriptColumn(columnWidth, column);
    const inset =
      side === "right" && chatMinimap
        ? transcriptColumn(columnWidth, column, minimapReserve(columnWidth)).insetEnd
        : own.inset;
    const reserve = railEdgeReserve(side, chatMinimap, inset);
    return {
      ...railPlacement(
        paneWidth,
        inset - reserve,
        gutterArm === "tight" ? RAIL_SPACE_TIGHT : RAIL_SPACE_DEFAULT,
        restTickArm === "inset-first",
      ),
      reserve,
      gutterArm,
      restTickArm,
    };
  });
  // The layout effect places the rail before paint when the scroller is already attached. On a mount
  // the child effect runs before the ancestor scroller's ref is set, so the passive effect, which
  // runs after every ref is attached, measures again and subscribes to the shell's layout event.
  const measure = useCallback(
    () =>
      measureRailPlacement({
        scroller,
        paneWidth,
        columnWidth,
        display,
        scale,
        side,
        chatMinimap,
        gutterArm,
        restTickArm,
        setPlacement,
      }),
    [scroller, paneWidth, columnWidth, display, scale, side, chatMinimap, gutterArm, restTickArm],
  );
  // At the frame's own layout, before it paints (firstLayout.ts): no style pass of its own.
  useLayoutEffect(() => {
    const node = scroller.current;
    if (!node) return;
    return readAtFirstLayout(node, () => void measure());
  }, [scroller, measure]);
  useEffect(() => {
    const placed = measure();
    if (!placed?.shell) return;
    const { shell, update } = placed;
    const doc = shell.ownerDocument;
    let attached = false;
    const attach = () => {
      if (attached) return;
      shell.addEventListener(CHAT_LAYOUT_EVENT, update);
      attached = true;
    };
    const detach = () => {
      if (!attached) return;
      shell.removeEventListener(CHAT_LAYOUT_EVENT, update);
      attached = false;
    };
    if (!isPageHidden(doc)) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detach();
      } else {
        attach();
        update();
      }
    }, doc);
    return () => {
      stopVisibility();
      detach();
    };
  }, [measure]);
  return placement;
}
