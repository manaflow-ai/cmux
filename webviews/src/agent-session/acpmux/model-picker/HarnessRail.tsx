// Left vertical harness rail of the 3-column model picker (Starred + reorderable harness tabs +
// Add Harness button). Subscribes only to rail props so typing in search or hovering models never
// entangles rail layout logic.
import { useLayoutEffect, useRef } from "react";
import { AgentMark } from "../../shared/AgentMark";
import { DrivenList, DrivenRow } from "../../../ui/DrivenList";
import { useT } from "../i18n";
import { StarIcon, UsedMark } from "../QuickModelMenu";
import { startRailDrag } from "../railReorder";
import {
  initialOf,
  leadRoute,
  symbolOf,
  type QuickFamily,
  type QuickMenu,
  type UsedLook,
} from "../quickModelMenuModel";
import { PlusIcon } from "./Avatar";
import { markFades } from "./avatarUtils";

export interface RailTabEntry {
  key: string;
  name: string;
  mark?: string;
  starred: boolean;
  routes: QuickFamily[];
}

export function HarnessRail({
  tabs,
  shownTab,
  shown,
  currentFamily,
  query,
  focused,
  used,
  activeTabId,
  onSelectTab,
  onDropTab,
  onAddHarness,
}: {
  tabs: readonly RailTabEntry[];
  shownTab: RailTabEntry | undefined;
  shown: QuickFamily | undefined;
  currentFamily: string | undefined;
  query: string;
  focused: boolean;
  used: UsedLook | undefined;
  activeTabId: string | undefined;
  onSelectTab(index: number): void;
  onDropTab(key: string, to: number): void;
  onAddHarness: NonNullable<QuickMenu["families"]>["onAddHarness"];
}) {
  const t = useT();
  const railList = useRef<HTMLDivElement | null>(null);

  useLayoutEffect(() => {
    railList.current?.querySelector<HTMLElement>("[data-hl]")?.scrollIntoView?.({ block: "nearest" });
  }, [activeTabId]);

  return (
    <DrivenList
      ref={railList}
      kind="tablist"
      label={t("picker.harness")}
      className="acpmux-cols-list acpmux-cols-rail"
      onScroll={(event) => markFades(event.currentTarget)}
      data-col-focus={focused ? "" : undefined}
    >
      {tabs.map((entry, index) => {
        const family = entry === shownTab && shown ? shown : leadRoute(entry, currentFamily);
        const selected = !query && entry === shownTab;
        const ownTab = !!used && entry.routes.some((route) => route.id === currentFamily);
        return (
          <DrivenRow
            key={entry.key}
            kind="tab"
            aria-selected={selected}
            aria-label={entry.name}
            // tooltip-allow: tab shows only the mark; title names the family and whether this chat ran it.
            title={[entry.name, family.note, ownTab ? t("picker.usedHere") : undefined].filter(Boolean).join(" · ")}
            data-used={ownTab ? used : undefined}
            data-tooltip-side="left"
            className="acpmux-cols-tab"
            data-hl={selected ? "" : undefined}
            data-off={
              family.setUp || family.notInstalled || family.unavailable || (family.note && family.logInLabel)
                ? ""
                : undefined
            }
            // Starred stays first; other tabs move (railReorder.ts).
            data-tab-key={entry.key}
            data-movable={entry.starred ? undefined : ""}
            onPointerDown={entry.starred ? undefined : (event) => startRailDrag(event, "y", onDropTab)}
            onPick={() => onSelectTab(index)}
          >
            {family.starred ? (
              <StarIcon filled={selected} />
            ) : symbolOf({ mark: entry.mark ?? family.mark }) ? (
              <AgentMark agent={entry.mark ?? family.mark} size={16} />
            ) : (
              <span className="acpmux-cols-initial" aria-hidden="true">
                {initialOf(entry.name)}
              </span>
            )}
            {ownTab && used !== "glyph" && <UsedMark look={used} />}
          </DrivenRow>
        );
      })}
      {onAddHarness && (
        <DrivenRow
          tabbable
          kind="button"
          className="acpmux-cols-tab acpmux-cols-tab-add"
          aria-label={t("modelPicker.addHarness")}
          title={t("modelPicker.addHarness")}
          data-tooltip-side="left"
          onPick={onAddHarness}
        >
          <PlusIcon />
        </DrivenRow>
      )}
    </DrivenList>
  );
}
