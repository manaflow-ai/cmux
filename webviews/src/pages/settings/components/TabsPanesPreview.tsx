import type { CSSProperties } from "react";
import { useRowState } from "../context";
import { Icon } from "../icons";
import "../tabsPanesPreview.css";

const CHROME_LABELS: Readonly<Record<string, string>> = {
  flat: "Flat chrome",
  shell: "Shell chrome",
  "connected-tab-sheet": "Connected sheet",
};

/**
 * Authentic miniature cmux split workspace preview at the top of Settings > Tabs and Panes.
 * Each split pane renders its own tab strip with real cmux icons (`Chat`, `zsh`, `editor.tsx`,
 * `Browser`), live-reflecting tab position, vertical tab rail, chrome style, split sizing,
 * borders, and active-pane focus ring style + color.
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
  const splitLabel = splits === "halve" ? "Halve splits (2:1:1)" : "Even splits";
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
          {vertical && (
            <div className="tp-vrail" data-tp-vrail="">
              <span className="tp-tab" data-active="">
                <Icon name="sparkles" />
                <span>Chat</span>
              </span>
              <span className="tp-tab">
                <Icon name="terminal" />
                <span>zsh</span>
              </span>
              <span className="tp-tab">
                <Icon name="chevron.left.forwardslash.chevron.right" />
                <span>editor.tsx</span>
              </span>
              <span className="tp-tab">
                <Icon name="globe" />
                <span>Browser</span>
              </span>
            </div>
          )}

          <div className="tp-panes" data-tp-panes="" data-splits={splits}>
            <div className="tp-pane" data-tp-focused-pane="" data-focused="" data-ring={ringStyle} style={paneStyle}>
              {!vertical && (
                <div className="tp-tabstrip" data-tp-tabstrip="">
                  <span className="tp-tab" data-active="">
                    <Icon name="sparkles" />
                    <span>Chat</span>
                  </span>
                  <span className="tp-tab">
                    <Icon name="terminal" />
                    <span>zsh</span>
                  </span>
                  <span className="tp-tab-plus">+</span>
                </div>
              )}
              <div className="tp-body">
                <span className="tp-chat-bubble">Polish settings previews</span>
                <div className="tp-lines">
                  <span className="tp-line tp-line-med" />
                  <span className="tp-line tp-line-short" />
                </div>
              </div>
            </div>

            <div className="tp-pane">
              {!vertical && (
                <div className="tp-tabstrip">
                  <span className="tp-tab" data-active="">
                    <Icon name="chevron.left.forwardslash.chevron.right" />
                    <span>editor.tsx</span>
                  </span>
                  <span className="tp-tab">
                    <Icon name="globe" />
                    <span>Browser</span>
                  </span>
                  <span className="tp-tab-plus">+</span>
                </div>
              )}
              <div className="tp-body">
                <div className="tp-lines">
                  <div className="tp-code-row">
                    <span className="tp-gutter">1</span>
                    <span className="tp-line tp-line-med" />
                  </div>
                  <div className="tp-code-row">
                    <span className="tp-gutter">2</span>
                    <span className="tp-line tp-line-accent" />
                  </div>
                  <div className="tp-code-row">
                    <span className="tp-gutter">3</span>
                    <span className="tp-line tp-line-short" />
                  </div>
                </div>
              </div>
            </div>

            {splits === "halve" && (
              <div className="tp-pane">
                {!vertical && (
                  <div className="tp-tabstrip">
                    <span className="tp-tab" data-active="">
                      <Icon name="terminal" />
                      <span>logs</span>
                    </span>
                    <span className="tp-tab-plus">+</span>
                  </div>
                )}
                <div className="tp-body">
                  <div className="tp-lines">
                    <span className="tp-line tp-line-med" />
                    <span className="tp-line tp-line-short" />
                  </div>
                </div>
              </div>
            )}
          </div>
        </div>

        <div className="tp-chips" data-tp-caption="">
          <span className="tp-chip">{tabLabel}</span>
          <span className="tp-chip">{chromeLabel}</span>
          <span className="tp-chip">{splitLabel}</span>
          <span className="tp-chip">{borders === "none" ? "No borders" : "Borders"}</span>
          <span className="tp-chip">{ringLabel}</span>
        </div>
      </div>
    </div>
  );
}
