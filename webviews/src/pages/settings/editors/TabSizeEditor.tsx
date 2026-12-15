import { useId, useState } from "react";
import { useRowState, useStore } from "../context";
import { familyStack } from "../fontPreviewModel";
import { t } from "../strings";
import "../editorPickers.css";
import { NumberField } from "./NumberField";
import type { EditorProps } from "./types";

const TAB_SIZE_PRESETS = [2, 4, 8] as const;

/**
 * Compact `.crafted-seg` segmented picker (`2 | 4 | 8 | Custom`) for `editor.tabSize`.
 * Keeps any custom stored value accessible and opens a compact inline `NumberField` on `Custom`.
 */
export function TabSizeEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const range = row.range!;
  const radioName = useId();
  const [customOpen, setCustomOpen] = useState(false);
  const [seenValue, setSeenValue] = useState(value);
  if (!Object.is(seenValue, value)) {
    setSeenValue(value);
    if (customOpen) setCustomOpen(false);
  }

  const stored = typeof value === "number" ? value : null;
  const current = stored ?? (typeof row.default === "number" ? row.default : 4);
  const isPreset = (TAB_SIZE_PRESETS as readonly number[]).includes(current);
  const customActive = customOpen || !isPreset;

  return (
    <span className="ed-tabsize-wrap" data-tab-size-picker="">
      {customOpen && (
        <span
          className="ed-tabsize-custom"
          onBlur={(event) => {
            if (!event.currentTarget.contains(event.relatedTarget as Node | null)) setCustomOpen(false);
          }}
        >
          <NumberField
            value={stored}
            range={range}
            placeholder={String(current)}
            disabled={disabled}
            labelId={labelId}
            onCommit={(next) => {
              setCustomOpen(false);
              void store.set(row.key, next);
            }}
          />
        </span>
      )}
      <span className="crafted-seg" role="radiogroup" aria-labelledby={labelId}>
        {TAB_SIZE_PRESETS.map((n) => {
          const on = !customOpen && current === n;
          return (
            <label key={n} className="crafted-seg-item" data-on={on ? "" : undefined}>
              <input
                type="radio"
                className="crafted-sr-radio"
                name={radioName}
                value={String(n)}
                aria-label={`${n} spaces`}
                checked={on}
                disabled={disabled}
                onChange={() => {
                  setCustomOpen(false);
                  void store.set(row.key, n);
                }}
              />
              <span>{n}</span>
            </label>
          );
        })}
        <label className="crafted-seg-item" data-on={customActive ? "" : undefined}>
          <input
            type="radio"
            className="crafted-sr-radio"
            name={radioName}
            value="__custom__"
            aria-label={t("settingsPage.custom")}
            checked={customActive}
            disabled={disabled}
            onChange={() => setCustomOpen(true)}
            onClick={() => {
              if (customActive && !customOpen) setCustomOpen(true);
            }}
          />
          <span>{!isPreset && !customOpen ? `${current}` : "Custom"}</span>
        </label>
      </span>
    </span>
  );
}

/**
 * Quiet 2-line live monospaced indentation preview rendered beneath `Tab size` on Code Editor.
 * Reflects live `editor.tabSize`, `editor.insertSpaces` (`·` vs `→`), and `editor.fontFamily`.
 */
export function TabSizePreview({ value }: { value: unknown }) {
  const spacesState = useRowState("editor.insertSpaces");
  const fontState = useRowState("editor.fontFamily");
  const width = typeof value === "number" && Number.isFinite(value) ? Math.max(1, Math.min(16, Math.round(value))) : 4;
  const insertSpaces = spacesState.value !== false;
  const fontName = typeof fontState.value === "string" && fontState.value.trim() ? fontState.value : null;
  const guide = insertSpaces ? "·".repeat(width) : `→${" ".repeat(Math.max(0, width - 1))}`;
  const meta = insertSpaces
    ? width === 1
      ? "1 space"
      : `${width} spaces`
    : width === 1
      ? "Tab (1 col)"
      : `Tab (${width} cols)`;

  return (
    <div className="ed-indent-preview" data-tab-size-preview="" data-width={width} aria-hidden="true">
      <div className="ed-indent-code" style={{ fontFamily: familyStack(fontName, "code") }}>
        <span>
          <span className="ed-indent-kw">function</span> greet(name) {"{"}
        </span>
        <span>
          <span className="ed-indent-guide" data-tab-size-guide="">
            {guide}
          </span>
          <span className="ed-indent-kw">return</span> `Hello, ${"{name}"}`;
        </span>
      </div>
      <span className="ed-indent-meta" data-tab-size-meta="">
        {meta}
      </span>
    </div>
  );
}
