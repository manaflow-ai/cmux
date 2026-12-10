"use client";

import { useState } from "react";
import { BrowserUseScene } from "./scene-browser-use";
import { ComputerUseScene } from "./scene-computer-use";

type Mode = "browser" | "computer";


/**
 * The Browser Use and Computer Use card: both scenes stay in the DOM (no
 * layout shift, both in the SSR HTML) and one plays at a time, handing over
 * when it ends, until a visitor picks one.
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
    <article className="next-card next-use-card">
      <div className="next-card-media is-whole">
        <div className="next-card-crop is-use">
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
        </div>
        <div className="next-seg-wrap next-use-seg" role="tablist" aria-label="Agent control mode">
          {(["computer", "browser"] as const).map((mode) => (
            <button
              key={mode}
              type="button"
              role="tab"
              aria-selected={active === mode}
              className={`next-seg-btn${active === mode ? " is-active" : ""}`}
              onClick={() => pick(mode)}
            >
              {mode === "computer" ? "Computer Use" : "Browser Use"}
            </button>
          ))}
        </div>
      </div>
      <p className="next-card-caption">
        <strong>{title}</strong> {body}
      </p>
    </article>
  );
}
