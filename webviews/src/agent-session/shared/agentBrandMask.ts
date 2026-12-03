// An agent's mark (shared/agentBrands.generated.ts) as a CSS mask image, for a chip drawn outside
// React (the draft's link chips, composer/deeplinkTitles.ts), which paints a mask in its text
// color: the mark's silhouette, as the mono marks draw (Leo, 2026-11-29: "i wonder why these dont
// simply have the claude icon").
import { agentBrandSpec } from "./agentBrand";

const cache = new Map<string, string | undefined>();

/// `agent`'s mark as a CSS `url(…)` for `mask-image`, or undefined for an agent with no mark.
export function agentMaskUrl(agent: string | undefined): string | undefined {
  if (!agent) return undefined;
  if (cache.has(agent)) return cache.get(agent);
  const spec = agentBrandSpec(agent);
  let url: string | undefined;
  if (spec && !spec.wordmark) {
    const art = spec.small ?? spec;
    const paths = art.paths
      .filter((path) => path.monoOpacity !== 0)
      .map((path) => {
        const opacity = path.monoOpacity === undefined ? "" : ` opacity="${path.monoOpacity}"`;
        const paint =
          path.strokeWidth === undefined
            ? `fill="#000"${path.evenOdd ? ' fill-rule="evenodd"' : ""}` // colour-allow: a CSS mask, alpha only, never painted
            : `fill="none" stroke="#000" stroke-width="${path.strokeWidth}"`; // colour-allow: a CSS mask, alpha only, never painted
        return `<path d="${path.d}" ${paint}${opacity}/>`;
      })
      .join("");
    const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="${art.viewBox.join(" ")}">${paths}</svg>`;
    url = `url("data:image/svg+xml,${encodeURIComponent(svg)}")`;
  }
  cache.set(agent, url);
  return url;
}
