import { UI_ANCHOR_GAP } from "../../../ui/anchor";
import type { UiVirtualAnchor } from "../../../ui/Popover";

/// The suggestions open 8 px under the card (the quiet row draws inside it, screen.css), at the composer's zoom
/// (`--cmux-composer-zoom`, density and the person's text size), so the gap reads the same at every size. The top edge
/// stays the composer's, so an upward popover still clears the whole composer.
export const SUGGESTIONS_GAP = 8;

export type SuggestionsAnchorLift = {
  sync(): void;
  liveOffsetY(): number;
  remainingGrowthY(): number;
};

export function suggestionsAnchor(
  composer: HTMLElement,
  box: HTMLElement,
  lift?: SuggestionsAnchorLift,
): UiVirtualAnchor {
  return {
    contextElement: composer,
    getBoundingClientRect() {
      // Ensure any composer lift for a newly grown draft lands in layout before Floating UI decides
      // which side has room, subtract the transient FLIP transform, and include any remaining
      // fieldGrowth height so the popover anchors at the destination rect (never flipping mid-glide).
      lift?.sync();
      const offsetY = lift?.liveOffsetY() ?? 0;
      const remainingGrowth = lift?.remainingGrowthY() ?? 0;
      const bounds = composer.getBoundingClientRect();
      const zoom = Number.parseFloat(getComputedStyle(composer).getPropertyValue("--cmux-composer-zoom")) || 1;
      const top = bounds.top - offsetY;
      // Cancel the shared popover gap, which the overlay adds under the anchor.
      const bottom =
        box.getBoundingClientRect().bottom - offsetY + remainingGrowth + SUGGESTIONS_GAP * zoom - UI_ANCHOR_GAP;
      return {
        x: bounds.x,
        y: top,
        left: bounds.left,
        right: bounds.right,
        top,
        bottom,
        width: bounds.width,
        height: bottom - top,
        toJSON: () => ({ ...bounds.toJSON(), y: top, top, bottom, height: bottom - top }),
      };
    },
  };
}
