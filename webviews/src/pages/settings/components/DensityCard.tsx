// Settings > Appearance > Density (plans/cmux-next/density-DESIGN.md, design A of
// plans/cmux-next/density-gallery): one tile per density (the built-ins, then the user's), each
// drawing a sidebar row, a tab and caption text at its sizes; Duplicate, Import and Export; and,
// for a custom density, an editor with a large live preview. Built-ins write appearance.density
// (the app then drops appearance.customDensity); a custom one writes appearance.customDensity;
// the list is appearance.customDensities. Text Size (appearance.metrics.chromeFontSize, once the
// separate Interface Size) is a normal row in the card: a custom size in points over any density.
import { useMemo, useState, type CSSProperties } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { shallowEqual, useSettingsSelector, useStore } from "../context";
import { rowsByKey } from "../schema";
import {
  CUSTOM_DENSITIES_KEY,
  CUSTOM_DENSITY_KEY,
  DEFAULT_DENSITY,
  DENSITY_KEY,
  FONT_RANGE,
  LEVEL_RANGE,
  PAIRS,
  PRESETS,
  SPACING_RANGE,
  TEXT_SIZE_KEY,
  customDensities,
  duplicate,
  densityRowFill,
  parseExport,
  resolve,
  setExactMetric,
  toJSON,
  type Density,
} from "../density";
import { t } from "../strings";
import { SettingRow } from "./SettingRow";
import { rangeFill } from "../format";
import { rangeDrag } from "../../../ui/rangeRelease";

const EXACT: ReadonlyArray<keyof typeof PAIRS> = ["sidebarRowHeight", "tabHeight", "itemCornerRadius", "iconSize"];
const PRESET_BY_ID = new Map(PRESETS.map((item) => [item.id, item]));
const DEFAULT_PRESET = PRESET_BY_ID.get(DEFAULT_DENSITY)!;
const PREVIEW_HEADER = "cmux-next app";
const PREVIEW_ITEMS = ["density rethink", "source control", "Home"] as const;

function displayName(density: Density): string {
  const preset = PRESET_BY_ID.get(density.id);
  return preset ? t(preset.nameKey) : density.name;
}

/** A sidebar group header, a selected row, a tab strip and a caption at `density`'s sizes. */
export function DensityPreview({ density, rows = 1 }: { density: Density; rows?: number }) {
  const r = resolve(density);
  const style = {
    "--density-row": `calc(${r.sidebarRowHeight}px * var(--page-density, 1))`,
    "--density-tab": `calc(${r.tabHeight}px * var(--page-density, 1))`,
    "--density-strip": `calc(${r.tabStripHeight}px * var(--page-density, 1))`,
    "--density-radius": `calc(${r.itemCornerRadius}px * var(--page-density, 1))`,
    "--density-icon": `calc(${r.iconSize}px * var(--page-density, 1))`,
    "--density-body": `calc(${r.body}px * var(--page-density-text, 1))`,
    "--density-caption": `calc(${r.caption}px * var(--page-density-text, 1))`,
    "--density-inset": `calc(${r.inset}px * var(--page-density, 1))`,
  } as CSSProperties;
  const previewCount = Math.min(rows, PREVIEW_ITEMS.length);
  return (
    <div
      className="density-preview"
      style={style}
      data-row-height={r.sidebarRowHeight}
      data-body={r.body}
      aria-hidden="true"
    >
      <div className="density-strip">
        <span className="density-tab" data-on="">
          <span className="density-icon" />
          <span className="density-text">zsh</span>
        </span>
        <span className="density-tab">
          <span className="density-text">README.md</span>
        </span>
      </div>
      <div className="density-list">
        <div className="density-item density-group">
          <span className="density-text">{PREVIEW_HEADER}</span>
        </div>
        {PREVIEW_ITEMS.map((name, index) =>
          index < previewCount ? (
            <div key={name} className="density-item" data-selected={index === 0 ? "" : undefined}>
              <span className="density-icon" />
              <span className="density-text">{name}</span>
            </div>
          ) : null,
        )}
      </div>
      <div className="density-caption">{t("settingsWindow.density.previewCaption", r.sidebarRowHeight, r.body)}</div>
    </div>
  );
}

function Slider({
  label,
  value,
  range,
  step,
  onChange,
  name,
}: {
  label: string;
  value: number;
  range: { min: number; max: number };
  step: number;
  onChange: (value: number) => void;
  name: string;
}) {
  return (
    <label className="density-field">
      <span>{label}</span>
      <input
        type="range"
        // Ends a drag whose release the page never hears (rangeRelease.ts).
        {...rangeDrag()}
        aria-label={label}
        name={name}
        min={range.min}
        max={range.max}
        step={step}
        value={value}
        style={rangeFill(value, range.min, range.max)}
        onChange={(event) => onChange(Number(event.target.value))}
      />
      <output>{value}</output>
    </label>
  );
}

export function DensityCard({ focus = null }: { focus?: string | null }) {
  const store = useStore();
  const { readable, customDensitiesValue, customID, densityValue, textSize } = useSettingsSelector(
    (state) => ({
      readable: state.readable,
      customDensitiesValue: state.rows.get(CUSTOM_DENSITIES_KEY)?.value,
      customID: state.rows.get(CUSTOM_DENSITY_KEY)?.value,
      densityValue: state.rows.get(DENSITY_KEY)?.value,
      textSize: state.rows.get(TEXT_SIZE_KEY)?.value,
    }),
    shallowEqual,
  );
  const customs = useMemo(() => customDensities(customDensitiesValue), [customDensitiesValue]);
  const builtIn = (densityValue ?? DEFAULT_DENSITY) as string;
  let currentCustom: Density | undefined;
  if (typeof customID === "string") {
    for (let i = 0; i < customs.length; i += 1) {
      if (customs[i]!.id === customID) {
        currentCustom = customs[i]!;
        break;
      }
    }
  }
  const current = currentCustom ? currentCustom.id : builtIn;
  const all: readonly Density[] = useMemo(() => (customs.length === 0 ? PRESETS : [...PRESETS, ...customs]), [customs]);
  const [draft, setDraft] = useState<Density | null>(null);
  const [importing, setImporting] = useState(false);
  const [importText, setImportText] = useState("");
  const [notice, setNotice] = useState<string | null>(null);
  const editing = draft ?? currentCustom ?? null;
  const resolvedEditing = editing ? resolve(editing) : null;
  // Text Size wins over each density's own text size in the app, so the tiles draw it too.
  const shown = (density: Density): Density =>
    typeof textSize === "number" ? { ...density, fontSize: textSize } : density;
  const textSizeRow = rowsByKey.get(TEXT_SIZE_KEY);

  const choose = (density: Density) => {
    setDraft(null);
    if (PRESET_BY_ID.has(density.id)) void store.set(DENSITY_KEY, density.id);
    else void store.set(CUSTOM_DENSITY_KEY, density.id);
  };
  const saveList = async (list: Density[], select: string | null) => {
    await store.set(CUSTOM_DENSITIES_KEY, list.map(toJSON));
    if (select) await store.set(CUSTOM_DENSITY_KEY, select);
  };
  const base = currentCustom ?? PRESET_BY_ID.get(current) ?? DEFAULT_PRESET;
  const onDuplicate = () => {
    const made = duplicate(base, t("settingsWindow.density.copyName", displayName(base)), customs);
    setDraft(made);
    void saveList([...customs, made], made.id);
  };
  const onSave = () => {
    if (!draft) return;
    const list = customs.some((item) => item.id === draft.id)
      ? customs.map((item) => (item.id === draft.id ? draft : item))
      : [...customs, draft];
    void saveList(list, draft.id);
    setDraft(null);
  };
  const onDelete = (density: Density) => {
    setDraft(null);
    const list = customs.filter((item) => item.id !== density.id);
    void (async () => {
      if (current === density.id)
        await store.set(
          DENSITY_KEY,
          density.basedOn && PRESET_BY_ID.has(density.basedOn) ? density.basedOn : DEFAULT_DENSITY,
        );
      await store.set(CUSTOM_DENSITIES_KEY, list.map(toJSON));
    })();
  };
  const onExport = () => {
    void navigator.clipboard?.writeText(JSON.stringify(toJSON(base), null, 2));
    setNotice(t("settingsWindow.density.copied", displayName(base)));
  };
  const onImport = () => {
    const parsed = parseExport(importText, customs);
    if (!parsed) {
      setNotice(t("settingsWindow.density.importFailed"));
      return;
    }
    setImporting(false);
    setImportText("");
    setNotice(null);
    void saveList([...customs, parsed], parsed.id);
  };
  const edit = (change: Partial<Density>) => editing && setDraft({ ...editing, ...change });

  return (
    <section className="group" data-card="density">
      <h3 className="group-title">{t("settings.appearance.density")}</h3>
      <p className="density-help">{t("settings.appearance.density.help")}</p>
      <div
        className="density-tiles"
        // ui-allow: the density tiles are buttons in the ARIA radio pattern (see the tile below).
        role="radiogroup"
        aria-label={t("settings.appearance.density")}
      >
        {all.map((density) => {
          const on = density.id === current;
          const custom = !PRESET_BY_ID.has(density.id);
          return (
            <button
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- ui-allow: the ARIA radio pattern on a tile button; an <input type="radio"> would change the tile's keys and look.
              role="radio"
              key={density.id}
              type="button"
              aria-checked={on}
              className="density-tile"
              data-density={density.id}
              data-on={on ? "" : undefined}
              disabled={!readable}
              onClick={() => choose(density)}
            >
              <DensityPreview density={shown(draft && draft.id === density.id ? draft : density)} />
              <span className="density-name">
                {displayName(density)}
                <small>
                  {on ? t("settingsWindow.density.inUse") : custom ? t("settingsWindow.density.custom") : ""}
                </small>
              </span>
            </button>
          );
        })}
      </div>
      {textSizeRow && (
        <div className="rows density-rows">
          <SettingRow row={textSizeRow} focused={focus === TEXT_SIZE_KEY} />
        </div>
      )}
      <div className="density-actions">
        <Button
          type="button"
          className="button"
          data-density-action="duplicate"
          disabled={!readable}
          onClick={onDuplicate}
        >
          {t("settingsWindow.density.duplicate")}
        </Button>
        <Button
          type="button"
          className="button"
          data-density-action="import"
          disabled={!readable}
          onClick={() => setImporting(!importing)}
        >
          {t("settingsWindow.density.import")}
        </Button>
        <Button type="button" className="button" data-density-action="export" onClick={onExport}>
          {t("settingsWindow.density.export")}
        </Button>
        {notice && <span className="density-notice">{notice}</span>}
      </div>
      {importing && (
        <div className="density-import">
          <textarea
            aria-label={t("settingsWindow.density.importHelp")}
            placeholder={t("settingsWindow.density.importHelp")}
            value={importText}
            onChange={(event) => setImportText(event.target.value)}
          />
          <Button type="button" className="button" data-density-action="import-confirm" onClick={onImport}>
            {t("settingsWindow.density.import")}
          </Button>
        </div>
      )}
      {editing && (
        <div className="density-editor" data-editing={editing.id}>
          <div className="density-fields">
            <label className="density-field">
              <span>{t("settingsWindow.density.name")}</span>
              <Input
                type="text"
                aria-label={t("settingsWindow.density.name")}
                name="density-name"
                value={editing.name}
                onChange={(event) => edit({ name: event.target.value })}
              />
            </label>
            <Slider
              name="level"
              label={t("settingsWindow.density.level")}
              value={editing.level}
              range={LEVEL_RANGE}
              step={0.05}
              onChange={(level) => edit({ level })}
            />
            <Slider
              name="spacing"
              label={t("settingsWindow.density.spacing")}
              value={editing.spacing ?? 1}
              range={SPACING_RANGE}
              step={0.05}
              onChange={(spacing) => edit({ spacing })}
            />
            <Slider
              name="fontSize"
              label={t("settingsWindow.density.textSize")}
              value={editing.fontSize ?? resolve({ ...editing, fontSize: undefined }).body}
              range={FONT_RANGE}
              step={0.5}
              onChange={(fontSize) => edit({ fontSize })}
            />
            <details>
              <summary>{t("settingsWindow.density.exactSizes")}</summary>
              {EXACT.map((name) => (
                <Slider
                  key={name}
                  name={name}
                  label={t(`settingsWindow.density.token.${name}`)}
                  value={resolvedEditing![name]}
                  range={{
                    min: name === "sidebarRowHeight" ? densityRowFill(editing) : 0,
                    max: Math.max(48, PAIRS[name][1] * 2),
                  }}
                  step={1}
                  onChange={(value) => setDraft(setExactMetric(editing, name, value))}
                />
              ))}
            </details>
            <div className="density-actions">
              <Button
                variant="solid"
                type="button"
                className="button button-primary"
                data-density-action="save"
                disabled={!draft || editing.name.trim() === ""}
                onClick={onSave}
              >
                {t("settingsWindow.density.save")}
              </Button>
              <Button type="button" className="button" data-density-action="delete" onClick={() => onDelete(editing)}>
                {t("settingsWindow.density.delete")}
              </Button>
            </div>
          </div>
          <DensityPreview density={editing} rows={3} />
        </div>
      )}
    </section>
  );
}
