"use client";

import { TerminalGlyph } from "./brand-marks";
import { Plus } from "./icons";
import { FakeShell } from "./fake-shell";

type Props = {
  embedded?: boolean;
  focused?: boolean;
  title: string;
  promptMode?: boolean;
  typedCommand?: string;
  onNewTab: () => void;
};

/**
 * Ghostty GPU terminal pane matched pixel-for-pixel to cmux NEXT:
 * the tour's zsh prompt typing a command, or a shell you can type in that
 * opens on `cmux welcome` (FakeShell).
 */
export function TerminalPane({
  embedded = false,
  focused = true,
  title,
  promptMode = false,
  typedCommand = "",
  onNewTab,
}: Props) {
  const body = promptMode ? (
    <div className="cm-term-body cm-term-prompt-view" data-tour="term-prompt">
      <div className="cm-term-line cm-term-login">
        Last login: Tue Dec 8 18:58:41 on ttys000
      </div>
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
    <FakeShell focused={focused} />
  );

  if (embedded) return body;

  return (
    <section className="cm-pane cm-term-pane" aria-label="Ghostty terminal">
      <div className="cm-tabbar">
        <div className="cm-tab on">
          <span className="cm-tab-icbox">
            <TerminalGlyph size={13} className="cm-tab-ic" />
          </span>
          <span className="cm-tab-title">{title}</span>
        </div>
        <button
          type="button"
          className="cm-tab-plus"
          aria-label="New terminal tab"
          onClick={onNewTab}
        >
          <Plus size={18} strokeWidth={2} />
        </button>
      </div>
      {body}
    </section>
  );
}
