import type { CSSProperties } from "react";
import { useRowState } from "../context";
import "../tabsPanesPreview.css";

const CHROME_LABELS: Readonly<Record<string, string>> = {
  flat: "Flat chrome",
  shell: "Shell chrome",
  "connected-tab-sheet": "Connected sheet",
};

/**
 * Compact miniature live cmux workspace preview at the top of Settings > Tabs and Panes.
 * Live-reflects tab bar position, vertical tabs, window chrome style, split sizing (`even` vs
 * `halve`), borders, and active-pane focus ring style + color.
 */
export function TabsPanesPreview() {
  const barPos = useRowState("tabs.barPosition").value === "bottom" ? "bottom" : "top";
  const vertical = useRowState("tabs.verticalTabs").value === true;
  const chromeRaw = useRowState("appearance.chromeStyle").value;
  const chrome = typeof chromeRaw === "string" && chromeRaw in CHROME_LABELS ? chromeRaw : "flat";
  const splits = useRowState("layout.splitSizing").value === "halve" ? "halve" : "even";
  const borders = useRowState("appearance.borders").value === "none" ? "none" : "default";
  const ringEnabled = useRowState("focusRing.enabled").value === true;
  const ringStyleRaw = useRowState("focusRing.style").value;
  const ringStyle = !ringEnabled || ringStyleRaw === "none" ? "none" : ringStyleRaw === "glow" ? "glow" : "ring";
  const ringColorRaw = useRowState("focusRing.color").value;
  const ringColor = typeof ringColorRaw === "string" && ringColorRaw.trim() ? ringColorRaw.trim() : undefined;

  const tabLabel = vertical ? "Vertical tabs" : barPos === "bottom" ? "Bottom tabs" : "Top tabs";
  const chromeLabel = CHROME_LABELS[chrome] ?? "Flat chrome";
  const splitLabel = splits === "halve" ? "Halve splits" : "Even splits";
  const ringLabel = ringStyle === "none" ? "Focus ring off" : ringStyle === "glow" ? "Focus glow" : "Focus ring";

  const paneStyle = ringColor ? ({ "--tp-ring-color": ringColor } as CSSProperties) : undefined;

  return (
    <div className="tp-preview-wrap" data-tabs-panes-preview="" aria-hidden="true">
      <div className="tp-preview-card">
        <div
          className="tp-window"
          data-tp-window=""
          data-tab-pos={barPos}
          data-vertical={vertical ? "" : undefined}
          data-chrome={chrome}
          data-borders={borders}
        >
          <div className="tp-tabstrip" data-tp-tabstrip="">
            <span className="tp-tab" data-active="">
              zsh
            </span>
            <span className="tp-tab">editor.tsx</span>
            <span className="tp-tab">Browser</span>
          </div>
          <div className="tp-panes" data-tp-panes="" data-splits={splits}>
            <div className="tp-pane" data-tp-focused-pane="" data-focused="" data-ring={ringStyle} style={paneStyle}>
              <span className="tp-pane-title">zsh · active</span>
              <div className="tp-pane-lines">
                <span className="tp-line" />
                <span className="tp-line tp-line-short" />
              </div>
            </div>
            <div className="tp-pane">
              <span className="tp-pane-title">editor.tsx</span>
              <div className="tp-pane-lines">
                <span className="tp-line tp-line-short" />
                <span className="tp-line" />
              </div>
            </div>
            <div className="tp-pane">
              <span className="tp-pane-title">Browser</span>
              <div className="tp-pane-lines">
                <span className="tp-line" />
                <span className="tp-line tp-line-short" />
              </div>
            </div>
          </div>
        </div>
        <div className="tp-caption" data-tp-caption="">
          {tabLabel} · {chromeLabel} · {splitLabel} · {borders === "none" ? "No borders" : "Borders"} · {ringLabel}
        </div>
      </div>
    </div>
  );
}
