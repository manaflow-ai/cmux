import { Tooltip } from "../../../ui/Tooltip";
import { useStore } from "../context";
import { locale, text } from "../strings";
import { SEGMENTED_SHORT_LABELS } from "./segmentedChoiceKeys";
import type { EditorProps } from "./types";

/**
 * Compact inline segmented pill control (`.crafted-seg`) for crisp 2-3 option choice rows.
 * Uses native radio inputs so keyboard arrow navigation and VoiceOver work out of the box.
 */
export function SegmentedChoiceEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const choices = row.choices ?? [];
  const current =
    typeof value === "string" && value !== ""
      ? value
      : typeof value === "number"
        ? String(value)
        : row.default !== null && row.default !== undefined
          ? String(row.default)
          : (choices[0]?.value ?? "");
  const isEnglish = locale() === "en";
  const shortMap = isEnglish ? SEGMENTED_SHORT_LABELS[row.key] : undefined;

  return (
    <div className="crafted-seg" role="radiogroup" aria-labelledby={labelId} data-segmented-choice={row.key}>
      {choices.map((choice) => {
        const fullLabel = text(choice.title);
        const shortLabel = shortMap?.[choice.value] ?? fullLabel;
        const checked = current === choice.value;
        const item = (
          <label
            key={choice.value}
            className="crafted-seg-item"
            data-on={checked ? "" : undefined}
            data-seg-value={choice.value}
          >
            <input
              type="radio"
              className="crafted-sr-radio"
              name={`seg-${row.key}`}
              value={choice.value}
              aria-label={fullLabel}
              checked={checked}
              disabled={disabled}
              onChange={() => void store.set(row.key, choice.value)}
            />
            <span>{shortLabel}</span>
          </label>
        );
        return shortLabel !== fullLabel ? (
          <Tooltip
            key={choice.value}
            /* tooltip-allow: full localized name for compact segment label */ label={fullLabel}
          >
            {item}
          </Tooltip>
        ) : (
          item
        );
      })}
    </div>
  );
}
