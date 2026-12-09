"use client";

import { TerminalGlyph } from "./brand-marks";
import { Plus } from "./icons";
import type { DiffLine } from "./interactive-data";

type Props = {
  embedded?: boolean;
  focused?: boolean;
  title: string;
  lines: DiffLine[];
  promptMode?: boolean;
  typedCommand?: string;
  onNewTab: () => void;
};

/**
 * Ghostty GPU terminal pane matched pixel-for-pixel to cmux NEXT:
 * Either a clean generic macOS zsh prompt typing `git diff`, or colored diff pager output.
 */
export function TerminalPane({
  embedded = false,
  focused = true,
  title,
  lines,
  promptMode = false,
  typedCommand = "",
  onNewTab,
}: Props) {
  const body = promptMode ? (
    <div className="cm-term-body cm-term-prompt-view" data-tour="term-prompt">
      <div className="cm-term-line cm-term-login">Last login: Tue Dec  8 18:58:41 on ttys000</div>
      <div className="cm-term-cmd-row">
        <span className="cm-term-prompt-prefix">dev@MacBook cmux % </span>
        <span className="cm-term-typed" data-tour="term-typed">
          {typedCommand}
        </span>
        <span
          className={`cm-term-block-cursor${focused ? " is-focused" : ""}`}
          aria-hidden="true"
        />
      </div>
    </div>
  ) : (
    <div className="cm-term-body">
      {lines.map((line, i) => (
        <div key={i} className={`cm-term-line cm-diff-${line.kind}`}>
          {line.text || "\u00a0"}
        </div>
      ))}
      <div className="cm-term-line cm-term-pager">
        <span>:</span>
        <span
          className={`cm-term-cursor${focused ? " is-focused" : ""}`}
          aria-hidden="true"
        />
      </div>
    </div>
  );

  if (embedded) return body;

  return (
    <section className="cm-pane cm-term-pane" aria-label="Ghostty terminal">
      <div className="cm-tabbar">
        <div className="cm-tab on">
          <TerminalGlyph size={12} className="cm-tab-ic" />
          <span className="cm-tab-title">{title}</span>
        </div>
        <button
          type="button"
          className="cm-tab-plus"
          aria-label="New terminal tab"
          onClick={onNewTab}
        >
          <Plus size={14} strokeWidth={1.6} />
        </button>
      </div>
      {body}
    </section>
  );
}
