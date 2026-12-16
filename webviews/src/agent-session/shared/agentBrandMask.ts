// An agent's mark (shared/agentBrands.generated.ts) as a CSS mask image, for a chip drawn outside
// React (the draft's link chips, composer/deeplinkTitles.ts), which paints a mask in its text
// color: the mark's silhouette, as the mono marks draw (Leo, 2026-11-29: "i wonder why these dont
// simply have the claude icon").
import { agentBrandSpec } from "./agentBrand";
import { officialAgentIcons } from "./officialAgentIcons";

const cache = new Map<string, string | undefined>();

/// `agent`'s mark as a CSS `url(…)` for `mask-image`, or undefined for an agent with no mark. Its
/// official mark while official agent icons are on (officialAgentIcons.ts).
export function agentMaskUrl(agent: string | undefined): string | undefined {
  if (!agent) return undefined;
  const official = officialAgentIcons();
  const key = `${official ? "official" : "default"}:${agent}`;
  if (cache.has(key)) return cache.get(key);
  const spec = agentBrandSpec(agent, official);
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
  cache.set(key, url);
  return url;
}
