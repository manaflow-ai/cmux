import { type Translate } from "../../i18n";
import { sectionOrder } from "../sectionOrder";
import { type NativeInfoSection } from "./model";

/// Sections retain the person's single order, including drags across the three groups. The ones the
/// person turned off in Settings (`hidden`, shownSections.ts) are left out.
export function orderSections(
  sections: readonly (NativeInfoSection | undefined)[],
  t: Translate,
  hidden: readonly string[] = [],
): NativeInfoSection[] {
  const hiddenSet = hidden.length > 0 ? new Set(hidden) : undefined;
  const byId = new Map<string, NativeInfoSection>();
  for (let i = 0; i < sections.length; i += 1) {
    const section = sections[i];
    if (section && (!hiddenSet || !hiddenSet.has(section.id))) {
      byId.set(section.id, section);
    }
  }
  const order = sectionOrder();
  const ordered: NativeInfoSection[] = [];
  for (let i = 0; i < order.length; i += 1) {
    const section = byId.get(order[i]!);
    if (section) {
      ordered.push({
        ...section,
        reorderable: true,
        reorderLabel: t("sessionInfo.reorderSection", { section: section.title }),
      });
    }
  }
  return ordered;
}
