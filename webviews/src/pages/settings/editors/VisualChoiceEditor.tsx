import type { ReactNode } from "react";
import { Tooltip } from "../../../ui/Tooltip";
import { useStore } from "../context";
import { locale, text } from "../strings";
import type { EditorProps } from "./types";
import { VISUAL_SHORT_LABELS } from "./visualChoiceKeys";

function VisualGlyph({ settingKey, value }: { settingKey: string; value: string }): ReactNode {
  switch (settingKey) {
    case "appearance.mode":
      return (
        <span className={`vc-mode vc-mode-${value}`} aria-hidden="true">
          <span className="vc-mode-dots">
            <span className="vc-dot" />
            <span className="vc-dot" />
            <span className="vc-dot" />
          </span>
          <span className="vc-mode-body">
            <span className="vc-mode-rail" />
            <span className="vc-mode-lines">
              <span className="vc-line" />
              <span className="vc-line vc-line-short" />
            </span>
          </span>
        </span>
      );

    case "appearance.backgroundBlur":
      return (
        <span className={`vc-mat vc-mat-${value}`} aria-hidden="true">
          <span className="vc-mat-pane" />
        </span>
      );

    case "appearance.statusIndicator.style":
      return <IndicatorGlyph style={value} />;

    case "sidebar.side":
      return (
        <span className={`vc-win vc-side-${value}`} aria-hidden="true">
          <span className="vc-win-rail" />
          <span className="vc-win-main" />
        </span>
      );

    case "appearance.sidebarSurface":
      return (
        <span className={`vc-win vc-surface-${value}`} aria-hidden="true">
          <span className="vc-win-rail" />
          <span className="vc-win-main" />
        </span>
      );

    case "workspaceColors.indicatorStyle":
      return (
        <span className={`vc-ws vc-ws-${value}`} aria-hidden="true">
          <span className="vc-ws-row">
            <span className="vc-ws-mark" />
            <span className="vc-ws-bars">
              <span className="vc-line" />
              <span className="vc-line vc-line-short" />
            </span>
          </span>
        </span>
      );

    case "tabs.barPosition":
      return (
        <span className={`vc-tabpos vc-tabpos-${value}`} aria-hidden="true">
          <span className="vc-tabbar">
            <span className="vc-tab vc-tab-on" />
            <span className="vc-tab" />
            <span className="vc-tab" />
          </span>
          <span className="vc-tabbody" />
        </span>
      );

    case "appearance.chromeStyle":
      return (
        <span className={`vc-chrome vc-chrome-${value}`} aria-hidden="true">
          <span className="vc-chrome-rail" />
          <span className="vc-chrome-stage">
            <span className="vc-chrome-tabs">
              <span className="vc-chrome-tab vc-chrome-tab-on" />
              <span className="vc-chrome-tab" />
            </span>
            <span className="vc-chrome-sheet" />
          </span>
        </span>
      );

    case "layout.splitSizing":
      return (
        <span className={`vc-splits vc-splits-${value}`} aria-hidden="true">
          <span className="vc-split-col vc-split-a" />
          <span className="vc-split-col vc-split-b" />
          <span className="vc-split-col vc-split-c" />
        </span>
      );

    case "agentPane.display.layout.composer":
      return (
        <span className={`vc-composer vc-composer-${value}`} aria-hidden="true">
          <span className="vc-composer-box">
            <span className="vc-composer-text" />
            <span className="vc-composer-send" />
          </span>
        </span>
      );

    default:
      return null;
  }
}

function IndicatorGlyph({ style }: { style: string }): ReactNode {
  switch (style) {
    case "arc":
      return (
        <svg className="vc-ind-svg" width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <circle cx="8" cy="8" r="5.5" stroke="currentColor" strokeOpacity="0.22" strokeWidth="1.6" />
          <path d="M8 2.5A5.5 5.5 0 0 1 13.5 8" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" />
        </svg>
      );
    case "native":
      return (
        <svg className="vc-ind-svg" width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
          <line x1="8" y1="2.2" x2="8" y2="4.6" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
          <line
            x1="12.1"
            y1="3.9"
            x2="10.4"
            y2="5.6"
            stroke="currentColor"
            strokeOpacity="0.82"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
          <line
            x1="13.8"
            y1="8"
            x2="11.4"
            y2="8"
            stroke="currentColor"
            strokeOpacity="0.65"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
          <line
            x1="12.1"
            y1="12.1"
            x2="10.4"
            y2="10.4"
            stroke="currentColor"
            strokeOpacity="0.5"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
          <line
            x1="8"
            y1="13.8"
            x2="8"
            y2="11.4"
            stroke="currentColor"
            strokeOpacity="0.38"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
          <line
            x1="3.9"
            y1="12.1"
            x2="5.6"
            y2="10.4"
            stroke="currentColor"
            strokeOpacity="0.28"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
          <line
            x1="2.2"
            y1="8"
            x2="4.6"
            y2="8"
            stroke="currentColor"
            strokeOpacity="0.2"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
          <line
            x1="3.9"
            y1="3.9"
            x2="5.6"
            y2="5.6"
            stroke="currentColor"
            strokeOpacity="0.14"
            strokeWidth="1.5"
            strokeLinecap="round"
          />
        </svg>
      );
    case "dot":
      return (
        <span className="vc-ind-dot" aria-hidden="true">
          <span className="vc-ind-dot-halo" />
          <span className="vc-ind-dot-core" />
        </span>
      );
    case "braille":
      return (
        <span className="vc-ind-braille" aria-hidden="true">
          ⠋
        </span>
      );
    default:
      return (
        <svg
          className="vc-ind-svg vc-ind-none"
          width="16"
          height="16"
          viewBox="0 0 16 16"
          fill="none"
          aria-hidden="true"
        >
          <circle cx="8" cy="8" r="5" stroke="currentColor" strokeWidth="1.4" />
          <line x1="4.5" y1="11.5" x2="11.5" y2="4.5" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" />
        </svg>
      );
  }
}

/**
 * Miniature visual diagram picker for purely visual/spatial settings (interface theme, material,
 * loading indicator, sidebar side/surface/color style, tab bar position, window style, split
 * sizing, and chat composer shape). Uses native radio inputs for keyboard arrows and VoiceOver.
 */
export function VisualChoiceEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const choices = row.choices ?? [];
  const current =
    typeof value === "string" && value !== ""
      ? value
      : row.key === "appearance.backgroundBlur"
        ? "none"
        : typeof row.default === "string" && row.default !== ""
          ? row.default
          : (choices[0]?.value ?? "");
  const isEnglish = locale() === "en";
  const shortMap = isEnglish ? VISUAL_SHORT_LABELS[row.key] : undefined;

  return (
    <div
      className="vchoice-group"
      role="radiogroup"
      aria-labelledby={labelId}
      data-visual-choice={row.key}
      data-mode-select={row.key === "appearance.mode" ? "" : undefined}
    >
      {choices.map((choice) => {
        const fullLabel = text(choice.title);
        const caption = shortMap?.[choice.value] ?? fullLabel;
        const checked = current === choice.value;
        const radio = (
          <label
            key={choice.value}
            className="vchoice-opt"
            data-on={checked ? "" : undefined}
            data-vchoice-value={choice.value}
          >
            <input
              type="radio"
              className="crafted-sr-radio"
              name={`vchoice-${row.key}`}
              value={choice.value}
              aria-label={fullLabel}
              checked={checked}
              disabled={disabled}
              onChange={() => void store.set(row.key, choice.value)}
            />
            <span className="vchoice-box" aria-hidden="true">
              <VisualGlyph settingKey={row.key} value={choice.value} />
            </span>
            <span className="vchoice-label">{caption}</span>
          </label>
        );
        return caption !== fullLabel ? (
          <Tooltip
            key={choice.value}
            /* tooltip-allow: full localized name for compact tile caption */ label={fullLabel}
          >
            {radio}
          </Tooltip>
        ) : (
          radio
        );
      })}
    </div>
  );
}
