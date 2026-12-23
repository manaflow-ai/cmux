// A Cloud chat before its first message: the local New Tab's screen (newtab/NewTabScreen.tsx, its
// frame and sheet), so a chat starts the same way on this Mac and on Cloud. Its lists, folder and
// web search are this Mac's and stay out.
import { type MouseEvent, type ReactNode, useRef } from "react";
import { ComposerFoot } from "../../agent-session/acpmux/ComposerFoot";
import { useT } from "../../agent-session/acpmux/i18n";
import { MarkdownField, type MarkdownFieldHandle } from "../../agent-session/acpmux/MarkdownField";
import { OnNewTab } from "../../agent-session/acpmux/newTabComposer";
import { focusRoute } from "../../ui/focusRoute";
import { CloudChips, CloudPlace, CloudPlus, CloudSend, useAgentName } from "./CloudControls";
import type { CloudComposerProps } from "./CloudComposer";

export function CloudNewChat({
  state,
  draft,
  notices,
  onDraft,
  onSend,
  onCall,
}: CloudComposerProps & { notices: ReactNode }) {
  const t = useT();
  const field = useRef<MarkdownFieldHandle | null>(null);
  const placeholder = t("newTabPage.placeholder.agent", { agent: useAgentName(state) });
  const send = () => onSend(field.current?.value() ?? draft);
  // As New Tab's row: a press beside the text puts the caret in it, and a control keeps its own.
  const focusFromRow = (event: MouseEvent) => {
    const target = event.target as Element;
    if (field.current?.element()?.contains(target) || target.closest("button, [role='menu']")) return;
    event.preventDefault();
    focusRoute(field.current, "person", "a press in the new Cloud chat's box");
  };
  return (
    <OnNewTab.Provider value={true}>
      <div className="nt-screen" data-template="composer">
        <div className="nt-composer">
          <div className="nt-above">
            <div className="nt-location">
              <CloudPlace workspace={state.workspace} />
            </div>
          </div>
          <div className="ui-glass ui-glass-floats nt-composer-surface nt-box" data-host-glass="popover">
            {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- A pointer convenience only, as New Tab's. */}
            <div className="nt-input" data-split="true" onMouseDown={focusFromRow}>
              <div className="nt-field-slot">
                <MarkdownField
                  ref={field}
                  className="nt-field"
                  value={draft}
                  placeholder={placeholder}
                  plainInput
                  onChange={(value) => onDraft(value)}
                  onSubmit={send}
                  onReturnInput={send}
                  onReady={() => focusRoute(field.current, "system", "a new Cloud chat opened: its field")}
                  attributes={{ "aria-label": placeholder, "data-focus-ring": "none" }}
                />
              </div>
              <CloudPlus className="acpmux-newtab-plus nt-split-plus" onCall={onCall} />
              <div className="nt-foot">
                <ComposerFoot>
                  <CloudChips state={state} onCall={onCall} />
                </ComposerFoot>
              </div>
              {/* New Tab's sheet places the row only inside its chrome area. */}
              <div className="acpmux-chrome-area">
                <div className="nt-pickers" data-footer-look="plain">
                  <span className="acpmux-composer-actions">
                    <CloudSend state={state} draft={draft} onSend={send} onCall={onCall} />
                  </span>
                </div>
              </div>
            </div>
          </div>
        </div>
        {notices}
      </div>
    </OnNewTab.Provider>
  );
}
