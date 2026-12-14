import type { CSSProperties, ReactElement } from "react";
import { iconLayers, type IconLayerPaint } from "./iconLayers";
import { ICON_FLOOR, ICON_STROKE, ROW_VIEWBOX } from "./iconSize";
import { opticalRowFit } from "./opticalFit";
import type { IconLayer } from "./types";

export interface IconSvgProps {
  id: string;
  name: string;
  layers: IconLayer[];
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
}

/// Pure SVG element builder for cmux icons. Kept independent of `iconPack.ts` (`cmuxIcons.json`)
/// so lightweight surfaces (such as viewer annotations on Diff/Markdown/Editor pages) reuse the
/// exact same renderer without pulling the 462 kB icon catalog into their chunks or adding an
/// extra React fiber per icon.
export function renderIconSvg({
  id,
  name,
  layers,
  selected = false,
  size = 16,
  row = false,
  fit = false,
  title,
  className,
  color,
  style: cssStyle,
  layerPaint,
}: IconSvgProps): ReactElement {
  const cleanId = id.replace(/[^\w-]/g, "");
  const fitted = row && fit ? opticalRowFit(layers) : undefined;
  const px = Math.max(ICON_FLOOR, size);
  const viewBox = fitted?.viewBox ?? (row ? ROW_VIEWBOX : "0 0 24 24");
  const span = Number(viewBox.split(" ")[2]);
  // Normalize in viewBox units, including the optical crop. The same glyph then
  // has the same rendered stroke in a row, a fitted column, or a plain button.
  const strokeWidth = selected ? undefined : (ICON_STROKE * span) / 16;
  return (
    <svg
      viewBox={viewBox}
      width={px}
      height={px}
      overflow={row ? "visible" : undefined}
      className={className}
      style={color ? { ...cssStyle, color } : cssStyle}
      data-icon={name}
      role={title ? "img" : undefined}
      aria-hidden={title ? undefined : true}
      aria-label={title}
      focusable="false"
    >
      {title && <title>{title}</title>}
      {iconLayers(fitted?.layers ?? layers, `cmux-icon-${cleanId}`, strokeWidth, layerPaint)}
    </svg>
  );
}
