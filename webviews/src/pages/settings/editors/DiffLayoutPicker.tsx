import { useId } from "react";
import { useStore } from "../context";
import { text } from "../strings";
import "../editorPickers.css";
import type { EditorProps } from "./types";

function DiffThumbnail({ value }: { value: string }) {
  if (value === "split") {
    return (
      <span className="dl-box" aria-hidden="true">
        <span className="dl-col">
          <span className="dl-line" />
          <span className="dl-line dl-line-del" />
          <span className="dl-line dl-line-short" />
        </span>
        <span className="dl-divider" />
        <span className="dl-col">
          <span className="dl-line" />
          <span className="dl-line dl-line-add" />
          <span className="dl-line dl-line-short" />
        </span>
      </span>
    );
  }
  if (value === "unified") {
    return (
      <span className="dl-box" aria-hidden="true">
        <span className="dl-col">
          <span className="dl-line dl-line-short" />
          <span className="dl-line dl-line-del" />
          <span className="dl-line dl-line-add" />
          <span className="dl-line" />
        </span>
      </span>
    );
  }
  // Auto: adaptive split/unified preview with a subtle dashed divider.
  return (
    <span className="dl-box" aria-hidden="true">
      <span className="dl-col">
        <span className="dl-line dl-line-short" />
        <span className="dl-line dl-line-del" />
        <span className="dl-line" />
      </span>
      <span className="dl-divider dl-divider-auto" />
      <span className="dl-col">
        <span className="dl-line" />
        <span className="dl-line dl-line-add" />
        <span className="dl-line dl-line-short" />
      </span>
    </span>
  );
}

/**
 * Clean 56×32 token-strict visual thumbnail picker for `diff.layout` (`Auto`, `Side by Side`,
 * `Unified`), matching the visual thumbnail style of `#83006`.
 */
export function DiffLayoutPicker({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const radioName = useId();
  const choices = row.choices ?? [];
  const current = typeof value === "string" && value !== "" ? value : ((row.default as string | null) ?? "auto");

  return (
    <div className="dl-group" data-diff-layout-picker="" role="radiogroup" aria-labelledby={labelId}>
      {choices.map((choice) => {
        const on = choice.value === current;
        const caption = text(choice.title);
        return (
          <label key={choice.value} className="dl-opt" data-on={on ? "" : undefined}>
            <input
              type="radio"
              className="crafted-sr-radio"
              name={radioName}
              value={choice.value}
              aria-label={caption}
              checked={on}
              disabled={disabled}
              onChange={() => void store.set(row.key, choice.value)}
            />
            <DiffThumbnail value={choice.value} />
            <span>{caption}</span>
          </label>
        );
      })}
    </div>
  );
}
