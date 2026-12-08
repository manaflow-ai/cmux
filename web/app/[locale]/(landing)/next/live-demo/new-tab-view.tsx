import { ArrowUp, ChevronDown, Laptop, Mic, Plus, ShieldCheck } from "./icons";
import { Toolbar } from "./browser-view";
import type { NewTab } from "./model";

/** The orange asterisk cmux draws beside a Claude model's name. */
function ModelMark() {
  return (
    <svg className="nt-mark" width="13" height="13" viewBox="0 0 13 13">
      {Array.from({ length: 10 }, (_, i) => (
        <path
          key={i}
          d="M6.5 6.5L6.5 0.8"
          stroke="#d97757"
          strokeWidth="1.5"
          strokeLinecap="round"
          transform={`rotate(${i * 36} 6.5 6.5)`}
        />
      ))}
    </svg>
  );
}

/**
 * cmux NEXT's New Tab: the browser toolbar row in its New Tab treatment (the omnibar in its own row
 * under the tabs, as the nightly draws it), then a project and machine picker over one box that takes
 * a question, a command or a URL, centered on the wallpaper.
 */
export function NewTabView({ tab }: { tab: NewTab }) {
  return (
    <div className="newtab">
      <Toolbar id={tab.id} url="" typing={null} newTab />
      <div className="nt-group">
        <div className="nt-pickers">
          <span className="nt-pick" data-t="nt-project">
            <span className="nt-proj-ic">
              <svg width="8" height="8" viewBox="0 0 8 8">
                <path
                  d="M1.6 1.4L4.4 4 1.6 6.6"
                  stroke="#fff"
                  strokeWidth="1.3"
                  fill="none"
                  strokeLinecap="round"
                />
              </svg>
            </span>
            cmuxterm-hq
            <ChevronDown className="nt-chev" size={9} strokeWidth={2} />
          </span>
          <span className="nt-pick">
            <Laptop size={14} strokeWidth={1.7} />
            This Mac
            <ChevronDown className="nt-chev" size={9} strokeWidth={2} />
          </span>
        </div>
        <div className="ntc-box" data-t={`nt-box-${tab.id}`}>
          <div className={`ntc-input${tab.typing ? "" : " ph"}`}>
            {tab.typing || "Type a question, command, or URL"}
            {tab.typing && <span className="caret" />}
          </div>
          <div className="ntc-bar">
            <Plus size={15} strokeWidth={1.7} />
            <span className="nt-perm">
              <ShieldCheck size={13} strokeWidth={1.8} />
              Bypass permissions
              <ChevronDown className="nt-chev" size={9} strokeWidth={2} />
            </span>
            <span className="nt-model">
              <ModelMark />
              <b>Opus 5.5</b>
              <span>Medium</span>
            </span>
            <Mic size={14} strokeWidth={1.8} />
            <ArrowUp size={14} strokeWidth={1.8} />
          </div>
        </div>
      </div>
    </div>
  );
}
