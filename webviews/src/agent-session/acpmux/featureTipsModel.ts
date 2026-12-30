import type { TipAnchor } from "../../ui/featureTips/controller";
import type { FeatureTipEntry, TipState } from "../../ui/featureTips/policy";
import type { TipHost } from "../../ui/featureTips/store";
import catalog from "../../ui/featureTips/tips.generated.json";
import { postNative } from "./native";

/** The controls of the chat a highlight's `tip:` line may name. */
export const PANE_TIP_ANCHORS: Readonly<Record<string, TipAnchor>> = {
  /** The header's Browser button (header/headerQuickTools.ts). */
  "agent.browser": {
    selector: '.acpmux-header-tools [data-quick-action="browser"]',
    side: "bottom",
    feature: "browser",
  },
  /** The header's Session Info or Summary toggle (header/PanelToggle.tsx). */
  "agent.sessionInfo": { selector: ".acpmux-header-tools .acpmux-header-panel-toggle", side: "bottom" },
  /** The composer (ComposerBox.tsx), for a feature typed there (/btw). */
  "composer.prompt": { selector: ".acpmux-composer-box", side: "top" },
};

/** The tips whose control this page has, each with its control's feature. */
export const PANE_TIPS: readonly FeatureTipEntry[] = (catalog as FeatureTipEntry[])
  .filter((tip) => tip.anchor in PANE_TIP_ANCHORS)
  .map((tip) => ({ ...tip, feature: PANE_TIP_ANCHORS[tip.anchor]?.feature }));

function call<T>(method: string, params: Record<string, unknown>): Promise<T> {
  const direct = window.cmuxAcpmuxActions?.[method];
  return direct ? (direct(params) as Promise<T>) : postNative<T>(method, params);
}

const tipState = (reply: unknown): TipState => {
  const { states, used } = (reply ?? {}) as { states?: unknown; used?: unknown };
  if (!states || typeof states !== "object" || Array.isArray(states)) throw new Error("tips.state.noRecords");
  const records: Record<string, string> = {};
  const rawStates = states as Record<string, unknown>;
  for (const key in rawStates) {
    if (!Object.prototype.hasOwnProperty.call(rawStates, key) || key === "__proto__") continue;
    const value = rawStates[key];
    if (typeof value === "string") records[key] = value;
  }
  const usedSet = new Set<string>();
  if (Array.isArray(used)) {
    for (let i = 0; i < used.length; i += 1) {
      const name = used[i];
      if (typeof name === "string") usedSet.add(name);
    }
  }
  return { records, used: usedSet };
};

/** `tips.state {}` reads the install's records and used features, `{id, state}` keeps one, and
 *  `{claim, feature}` asks the app to show a tip (`claimed`: once per tip per install, never after a
 *  use of its feature, at most one every 14 days). An older app refuses all three: no tips. */
export const paneTipHost: TipHost = {
  read: () => call<unknown>("tips.state", {}).then(tipState),
  write: (id, state) => call<unknown>("tips.state", { id, state }),
  claim: (id, feature) =>
    call<unknown>("tips.state", feature ? { claim: id, feature } : { claim: id }).then(
      (reply) => (reply as { claimed?: unknown } | null)?.claimed === true,
    ),
};

/** A draft in the composer counts as typing: the person is mid-thought. */
export function composerHasDraft(doc: Document = document): boolean {
  const field = doc.querySelector(".acpmux-composer-box .ProseMirror");
  if (field && (field.textContent ?? "").trim() !== "") return true;
  const areas = doc.querySelectorAll<HTMLTextAreaElement>(".acpmux-composer-box textarea");
  for (let i = 0; i < areas.length; i += 1) {
    if (areas[i]!.value.trim() !== "") return true;
  }
  return false;
}
