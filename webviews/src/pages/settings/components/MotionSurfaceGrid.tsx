import { useId } from "react";
import { ContextMenu } from "../../../ui/ContextMenu";
import { useRowState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { Icon } from "../icons";
import { PHASE1_SUMMARIES, PHASE1_TITLES } from "../phase1Overhaul";
import { rowsByKey } from "../schema";
import { locale, text } from "../strings";
import "../motionControls.css";
import { MOTION_MASTER_KEY, MOTION_SURFACE_ITEMS, type MotionSurfaceItem } from "./motionSurfaceKeys";
import { useRowMenu } from "./SettingRow";

function MotionSurfaceCell({
  item,
  masterOff,
  focused,
}: {
  item: MotionSurfaceItem;
  masterOff: boolean;
  focused: boolean;
}) {
  const row = rowsByKey.get(item.key);
  const state = useRowState(item.key);
  const store = useStore();
  const menu = useRowMenu(item.key);
  const labelId = useId();
  const isEnglish = locale() === "en";
  const label = isEnglish ? item.shortLabel : row ? text(row.title) : item.shortLabel;
  const fullTitle = (isEnglish ? PHASE1_TITLES[item.key] : undefined) ?? (row ? text(row.title) : item.shortLabel);
  const summary =
    (isEnglish ? PHASE1_SUMMARIES[item.key] : undefined) ?? (row?.summary ? text(row.summary) : undefined);
  const checked = state.value === true;
  const disabled = masterOff || !state.connected || !state.readable || state.managed !== null;

  return (
    <ContextMenu className="motion-surface-menu" items={menu}>
      <div
        className="motion-surface-cell"
        data-row-key={item.key}
        data-kind="toggle"
        data-checked={checked ? "" : undefined}
        data-focused={focused ? "" : undefined}
        data-inactive={masterOff ? "" : undefined}
        tabIndex={-1}
        /* tooltip-allow: compact switch grid moves each surface's full summary into its cell tooltip */
        title={summary ? `${fullTitle} — ${summary}` : fullTitle}
      >
        <span className="motion-surface-label">
          <span className="motion-surface-icon" aria-hidden="true">
            <Icon name={item.icon} />
          </span>
          <span className="row-title motion-surface-name" id={labelId}>
            {label}
          </span>
        </span>
        <div className="row-control">
          <Switch
            checked={checked}
            disabled={disabled}
            labelId={labelId}
            onToggle={(next) => void store.set(item.key, next)}
          />
        </div>
      </div>
    </ContextMenu>
  );
}

/**
 * Replaces the four stacked per-surface animation toggle rows in Appearance > Motion
 * (`ui.animations.{sidebar,tabs,panes,overlays}`) with a compact 2-column native switch grid.
 * Each cell retains `data-row-key`, tooltip summary, and right-click Copy Key / Reset menu.
 */
export function MotionSurfaceGrid({ focusKey }: { focusKey?: string | null }) {
  const headId = useId();
  const master = useRowState(MOTION_MASTER_KEY);
  const masterOff = master.value === false;
  return (
    <div className="row motion-surfaces-row" data-motion-surface-grid="" data-inactive={masterOff ? "" : undefined}>
      <div className="motion-surfaces-head">
        <div className="row-title" id={headId}>
          Animated surfaces
        </div>
        <div className="row-help">Choose which parts of the interface animate.</div>
      </div>
      <div className="motion-surfaces-grid" aria-labelledby={headId}>
        {MOTION_SURFACE_ITEMS.map((item) => (
          <MotionSurfaceCell key={item.key} item={item} masterOff={masterOff} focused={focusKey === item.key} />
        ))}
      </div>
    </div>
  );
}
