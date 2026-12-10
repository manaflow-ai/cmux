"use client";

import { useEffect, useRef, useState } from "react";
import { TerminalGlyph } from "./brand-marks";
import { Plus } from "./icons";
import type { DiffLine } from "./interactive-data";

/** Ghostty's cell at 13 pt JetBrains Mono (hero-dark.png): 8 x 17 pt, 3 pt window padding. */
const TERM_ROW_PX = 17;
const TERM_PAD_PX = 3;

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
  // `less` fills the screen and keeps its ":" on the last row; whole rows only, like Ghostty.
  const bodyRef = useRef<HTMLDivElement>(null);
  const [rows, setRows] = useState<number | null>(null);
  useEffect(() => {
    const el = bodyRef.current;
    if (!el || promptMode) return;
    const measure = () =>
      setRows(Math.max(1, Math.floor((el.clientHeight - 2 * TERM_PAD_PX) / TERM_ROW_PX)));
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, [promptMode]);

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
    <div className="cm-term-body" ref={bodyRef}>
      <div
        className="cm-term-lines"
        style={rows ? { maxHeight: (rows - 1) * TERM_ROW_PX } : undefined}
      >
        {lines.map((line, i) => (
          <div key={i} className={`cm-term-line cm-diff-${line.kind}`}>
            {line.text || "\u00a0"}
          </div>
        ))}
      </div>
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
