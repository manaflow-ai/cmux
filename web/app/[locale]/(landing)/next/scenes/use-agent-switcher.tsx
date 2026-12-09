"use client";

import { useState } from "react";
import { BrowserUseScene } from "./scene-browser-use";
import { ComputerUseScene } from "./scene-computer-use";

type Point = { title: string; body: string };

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
  points,
}: {
  title: string;
  body: string;
  browserLabel: string;
  computerLabel: string;
  points: Point[];
}) {
  const [active, setActive] = useState<Mode>("browser");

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
            aria-selected={active === "browser"}
            className={`next-seg-btn${active === "browser" ? " is-active" : ""}`}
            onClick={() => setActive("browser")}
          >
            Browser Use
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={active === "computer"}
            className={`next-seg-btn${active === "computer" ? " is-active" : ""}`}
            onClick={() => setActive("computer")}
          >
            Computer Use
          </button>
        </div>
      </div>

      <div className="next-switch-stage">
        <div
          className={`next-switch-panel${active === "browser" ? " is-active" : ""}`}
          aria-hidden={active !== "browser"}
          inert={active !== "browser"}
        >
          <BrowserUseScene label={browserLabel} />
        </div>
        <div
          className={`next-switch-panel is-overlay${active === "computer" ? " is-active" : ""}`}
          aria-hidden={active !== "computer"}
          inert={active !== "computer"}
        >
          <ComputerUseScene label={computerLabel} />
        </div>
      </div>

      <div className="next-switch-captions">
        <button
          type="button"
          className={`next-switch-cap${active === "browser" ? " is-active" : ""}`}
          onClick={() => setActive("browser")}
        >
          <span className="next-switch-cap-title">Browser Use</span>
          <span className="next-switch-cap-body">
            Mention <code>@Browser Use</code> to open tabs, inspect PRs, and click in real Chromium
            beside your chat.
          </span>
        </button>

        <button
          type="button"
          className={`next-switch-cap${active === "computer" ? " is-active" : ""}`}
          onClick={() => setActive("computer")}
        >
          <span className="next-switch-cap-title">Computer Use</span>
          <span className="next-switch-cap-body">
            Mention <code>@Computer Use</code> to drive native Mac apps in the background without
            moving your cursor.
          </span>
        </button>
      </div>

      {points.length > 0 && (
        <ul className="next-ch-points is-cols-3">
          {points.map((point) => (
            <li key={point.title}>
              <strong>{point.title}</strong>
              <span>{point.body}</span>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}
