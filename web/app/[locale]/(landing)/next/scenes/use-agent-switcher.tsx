"use client";

import { useState } from "react";
import { BrowserUseScene } from "./scene-browser-use";
import { ComputerUseScene } from "./scene-computer-use";

type Mode = "browser" | "computer";


/**
 * Interactive full-width chapter for Browser Use and Computer Use.
 * Keeps both scenes in the DOM for zero layout shift and full SSR coverage while
 * running one focal view at a time at panoramic width.
 */
export function UseAgentSwitcher({
  title,
  body,
  browserLabel,
  computerLabel,
}: {
  title: string;
  body: string;
  browserLabel: string;
  computerLabel: string;
}) {
  const [active, setActive] = useState<Mode>("computer");
  // Each time a scene comes up it starts from its first step.
  const [turn, setTurn] = useState(0);
  // Computer Use plays, then Browser Use, and around, until a visitor picks one.
  const [picked, setPicked] = useState(false);
  // A scene that finishes its run hands over to the other one.
  const next = () => {
    if (picked) return;
    setActive((mode) => (mode === "computer" ? "browser" : "computer"));
    setTurn((n) => n + 1);
  };

  const pick = (mode: Mode) => {
    setPicked(true);
    if (mode !== active) setTurn((n) => n + 1);
    setActive(mode);
  };

  return (
    <section className="next-ch next-ch-switcher">
      <div className="next-ch-switch-head">
        <div className="next-ch-copy">
          <h3 className="next-ch-title">{title}</h3>
          <p className="next-ch-body">{body}</p>
        </div>

        <div className="next-seg-wrap" role="tablist" aria-label="Agent control mode">
          <button
            type="button"
            role="tab"
            aria-selected={active === "computer"}
            className={`next-seg-btn${active === "computer" ? " is-active" : ""}`}
            onClick={() => pick("computer")}
          >
            Computer Use
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={active === "browser"}
            className={`next-seg-btn${active === "browser" ? " is-active" : ""}`}
            onClick={() => pick("browser")}
          >
            Browser Use
          </button>
        </div>
      </div>

      <div className="next-switch-stage">
        <div
          className={`next-switch-panel${active === "browser" ? " is-active" : ""}`}
          aria-hidden={active !== "browser"}
          inert={active !== "browser"}
        >
          <BrowserUseScene
            key={active === "browser" ? turn : -1}
            label={browserLabel}
            onEnd={active === "browser" ? next : undefined}
          />
        </div>
        <div
          className={`next-switch-panel is-overlay${active === "computer" ? " is-active" : ""}`}
          aria-hidden={active !== "computer"}
          inert={active !== "computer"}
        >
          <ComputerUseScene
            key={active === "computer" ? turn : -1}
            label={computerLabel}
            onEnd={active === "computer" ? next : undefined}
          />
        </div>
      </div>

      <div className="next-switch-captions">
        <button
          type="button"
          className={`next-switch-cap${active === "computer" ? " is-active" : ""}`}
          onClick={() => pick("computer")}
        >
          <span className="next-switch-cap-title">Computer Use</span>
          <span className="next-switch-cap-body">
            Mention <code>@Computer Use</code> and it opens your Mac apps and clicks for you, in the
            background, without moving your cursor.
          </span>
        </button>

        <button
          type="button"
          className={`next-switch-cap${active === "browser" ? " is-active" : ""}`}
          onClick={() => pick("browser")}
        >
          <span className="next-switch-cap-title">Browser Use</span>
          <span className="next-switch-cap-body">
            Mention <code>@Browser Use</code> and it opens a site in a browser split beside the
            chat, finds the link and clicks through.
          </span>
        </button>
      </div>

    </section>
  );
}
