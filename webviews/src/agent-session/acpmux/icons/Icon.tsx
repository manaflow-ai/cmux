import { useId, type CSSProperties } from "react";
import { MISSING_ICON, resolveIcon } from "./iconPack";
import type { IconLayerPaint } from "./iconLayers";
import { renderIconSvg } from "./IconSvg";
import { useIcons } from "./iconsContextModel";
import type { IconLayer } from "./types";

/// Drawn when neither the icon nor the pack's icon.missing exists: a dashed square.
const PLACEHOLDER: IconLayer[] = [{ d: "M5 5L19 5L19 19L5 19Z", op: "stroke", w: 1.5, dash: [2, 2] }];

const MAX_WARNED_ICONS = 256;
const warned = new Set<string>();

function recordMissingIconWarning(name: string): boolean {
  if (warned.has(name)) {
    warned.delete(name);
    warned.add(name);
    return false;
  }
  if (warned.size >= MAX_WARNED_ICONS) {
    const oldest = warned.keys().next().value;
    if (oldest !== undefined) warned.delete(oldest);
  }
  warned.add(name);
  return true;
}

/// One cmux icon from the active pack, in the text color. Selected draws the Solid form; `row`
/// crops the grid margin so the icon sits on a label line (size it with rowIconSize); `color`
/// replaces the text color (a machine's own color); `fit`, with `row`, centres the glyph's ink and sizes
/// it to one shared ink box at the pack's stroke weight (opticalFit.ts), for a column of mixed glyphs.
/// Decorative unless it has a title.
export function Icon({
  name,
  selected = false,
  size = 16,
  row = false,
  fit = false,
  title,
  className,
  color,
  style: cssStyle,
  layerPaint,
}: {
  name: string;
  selected?: boolean;
  size?: number;
  row?: boolean;
  fit?: boolean;
  title?: string;
  className?: string;
  color?: string;
  style?: CSSProperties;
  /** Recolors the drawing layers one by one (app scene symbol rendering modes). */
  layerPaint?: IconLayerPaint;
}) {
  const { pack, accent } = useIcons();
  const id = useId();
  const style = selected ? "solid" : "line";
  let layers = resolveIcon(pack, name, style, accent);
  if (!layers) {
    if (recordMissingIconWarning(name)) {
      console.warn(`cmux icon "${name}" is not in pack ${pack.id}`);
    }
    layers = resolveIcon(pack, MISSING_ICON, style, accent) ?? PLACEHOLDER;
  }
  return renderIconSvg({
    id,
    name,
    layers,
    selected,
    size,
    row,
    fit,
    title,
    className,
    color,
    style: cssStyle,
    layerPaint,
  });
}
