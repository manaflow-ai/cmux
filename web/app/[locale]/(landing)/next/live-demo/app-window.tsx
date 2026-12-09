import { useState } from "react";
import { CommandPalette, KeyHud } from "./command-palette";
import { type State, DIVIDER, SIDEBAR_W, STAGE_H, STAGE_W, WALLPAPERS } from "./model";
import { PaneView } from "./pane-view";
import { Sidebar } from "./sidebar";

/** The cmux window: wallpaper, sidebar, the workspace's column strip, the command palette. */
export function AppWindow({ s }: { s: State }) {
  const ws = s.workspaces[s.ws];
  const f = s.frame ?? { w: STAGE_W, h: STAGE_H, sidebarW: SIDEBAR_W };
  const k = STAGE_W / f.w;
  // The wallpapers (Starry Night is 380 KB) load once one is shown, not with the page.
  const [walls, setWalls] = useState(false);
  if (!walls && s.wallpaper) setWalls(true);
  const wall = (css: string, i: number) => (i === 0 || walls ? css : "transparent");
  return (
    <div
      className={`window${s.wallpaper ? " glass" : ""}${s.leaving ? " leaving" : ""}`}
      key={s.run}
      style={{
        width: f.w,
        height: f.h,
        transform: k === 1 ? undefined : `scale(${k})`,
        transformOrigin: "0 0",
        borderRadius: 12 / k,
      }}
    >
      {WALLPAPERS.map((w, i) => (
        <div
          key={w.name}
          className="wallpaper"
          style={{ background: wall(w.css, i), opacity: s.wallpaper === i ? 1 : 0 }}
        />
      ))}
      <div
        className="tint"
        style={s.wallpaper ? { background: WALLPAPERS[s.wallpaper].tint } : undefined}
      />
      <Sidebar s={s} width={f.sidebarW} />
      <div className="sb-divider" style={{ left: f.sidebarW, width: DIVIDER }} />
      <main className="content" style={{ left: f.sidebarW + DIVIDER }}>
        <div className="ws-view" key={ws.id}>
          <div className="strip" style={{ transform: `translateX(${-ws.scroll}px)` }}>
            {ws.panes.map((p, i) => (
              <div key={p.id} className="col">
                {i > 0 && <div className="col-divider" />}
                <PaneView
                  pane={p}
                  focused={s.focused && ws.focusPane === p.id}
                  current={ws.focusPane === p.id}
                />
              </div>
            ))}
          </div>
        </div>
      </main>
      <CommandPalette s={s} />
      <KeyHud keys={s.keys} />
    </div>
  );
}
