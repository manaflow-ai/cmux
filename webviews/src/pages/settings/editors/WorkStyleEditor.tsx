import { useStore } from "../context";
import { t } from "../strings";
import { menuChoices, pickMenuChoice } from "./menuChoices";
import type { EditorProps } from "./types";

const SEND_ARROW = "#20222a"; // colour-allow: the arrow sits on a white disc in both appearances.

/** Small illustrations of the two surfaces a new workspace can open. */
function WorkStylePreview({ terminal }: { terminal: boolean }) {
  return (
    <svg
      aria-hidden="true"
      className="thumb-box thumb-box-solid"
      viewBox="0 0 66 42"
      fill="none"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      {terminal ? (
        <>
          <path d="M7 17.5l4 3.5-4 3.5" stroke="currentColor" strokeOpacity=".9" strokeWidth="1.8" />
          <rect x="14.5" y="17" width="4" height="8" rx=".5" fill="currentColor" />
        </>
      ) : (
        <>
          <rect x="35" y="5.1" width="26" height="5.7" rx="2.3" fill="currentColor" fillOpacity=".34" />
          <rect x="5" y="15.3" width="26" height="5.7" rx="2.3" fill="currentColor" fillOpacity=".18" />
          <g transform="translate(0 -1.703)">
            <rect
              x="3"
              y="27"
              width="60"
              height="12"
              rx="4"
              fill="currentColor"
              fillOpacity=".07"
              stroke="currentColor"
              strokeOpacity=".24"
            />
            <g stroke="currentColor" strokeOpacity=".9" strokeWidth="2.5">
              <path d="M12 5v14M5 12h14" transform="translate(5 29) scale(.333333)" />
              <g transform="translate(44 30) scale(.25)" strokeWidth="3">
                <rect x="9" y="3" width="6" height="11.5" rx="3" />
                <path d="M5.5 11.5a6.5 6.5 0 0 0 13 0M12 18v3" />
              </g>
            </g>
            <circle cx="57" cy="33" r="4" fill="white" />
            <path
              d="M12 19V5M6 11l6-6 6 6"
              transform="translate(53 29) scale(.333333)"
              stroke={SEND_ARROW}
              strokeWidth="2.5"
            />
          </g>
        </>
      )}
    </svg>
  );
}

export function WorkStyleEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const { selected, options } = menuChoices(row, value);
  return (
    <div className="thumb-group" role="radiogroup" aria-labelledby={labelId} data-work-style-picker="">
      {options.map((option) => (
        <label key={option.value} className="thumb-opt" data-on={selected === option.value ? "" : undefined}>
          <input
            className="crafted-sr-radio"
            type="radio"
            name={labelId}
            value={option.value}
            checked={selected === option.value}
            disabled={disabled}
            onChange={() => pickMenuChoice(store, row, option.value)}
          />
          <WorkStylePreview terminal={option.value === "terminal"} />
          <span>{option.value === "terminal" ? t("settings.section.terminal") : option.label}</span>
        </label>
      ))}
    </div>
  );
}
