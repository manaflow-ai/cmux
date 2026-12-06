// A mark from the brand catalog (shared/agentBrands.generated.ts) in its brand colors, as an SVG data URL for an
// <img> (the composer's menus and draft badges draw cmux's built-in tools that way, toolMentions.ts). Vector, so
// it is sharp at every size and scale. It paints the mark's tone and its gradient overlays (the Computer Use
// cursor's blue gradient); a mark with a tile or glows draws through AgentMark instead.
import { agentBrandSpec, type BrandTone } from "./agentBrand";

const cache = new Map<string, string | undefined>();

const light = (tone: BrandTone) => (typeof tone === "string" ? tone : tone[1]);
const attr = (value: string) => value.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;");

/// `brand`'s mark as `data:image/svg+xml,…` in its colors on a light or dark surface alike (one tone), or
/// undefined for an unknown brand, a wordmark, or a mark this cannot paint (a tile, glows, two tones).
export function agentBrandImageUrl(brand: string): string | undefined {
  if (cache.has(brand)) return cache.get(brand);
  const spec = agentBrandSpec(brand);
  let url: string | undefined;
  if (spec && !spec.wordmark && !spec.tile && !spec.glows?.length && typeof spec.tone === "string") {
    const defs = (spec.overlays ?? [])
      .map(
        (overlay, index) =>
          `<linearGradient id="g${index}" gradientUnits="userSpaceOnUse" x1="${overlay.x1}" y1="${overlay.y1}" x2="${overlay.x2}" y2="${overlay.y2}">` +
          overlay.stops
            .map(
              ([offset, color, opacity]) =>
                `<stop offset="${offset}" stop-color="${color}" stop-opacity="${opacity}"/>`,
            )
            .join("") +
          `</linearGradient>`,
      )
      .join("");
    const paint = (fill: string) =>
      spec.paths
        .map((path) => {
          const color = path.tone ? light(path.tone) : fill;
          return path.strokeWidth === undefined
            ? `<path d="${attr(path.d)}" fill="${color}"${path.evenOdd ? ' fill-rule="evenodd"' : ""}/>`
            : `<path d="${attr(path.d)}" fill="none" stroke="${color}" stroke-width="${path.strokeWidth}"/>`;
        })
        .join("");
    // The tone first, then each overlay over the paths without their own tone, as AgentMark paints them.
    const overlays = (spec.overlays ?? [])
      .map((_, index) =>
        spec.paths
          .filter((path) => path.strokeWidth === undefined && !path.tone)
          .map(
            (path) => `<path d="${attr(path.d)}" fill="url(#g${index})"${path.evenOdd ? ' fill-rule="evenodd"' : ""}/>`,
          )
          .join(""),
      )
      .join("");
    const svg =
      `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${spec.viewBox.join(" ")}">` +
      (defs ? `<defs>${defs}</defs>` : "") +
      paint(spec.tone) +
      overlays +
      `</svg>`;
    url = `data:image/svg+xml,${encodeURIComponent(svg)}`;
  }
  cache.set(brand, url);
  return url;
}
