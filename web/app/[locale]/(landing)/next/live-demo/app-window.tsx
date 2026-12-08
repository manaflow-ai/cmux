import { useState } from "react";
import { Check } from "./icons";
import { type State, DIVIDER, SIDEBAR_W, STAGE_H, STAGE_W, WALLPAPERS } from "./model";
import { PaneView } from "./pane-view";
import { Sidebar } from "./sidebar";

/** The cmux window: wallpaper, sidebar, the workspace's column strip, menus. */
export function AppWindow({ s }: { s: State }) {
  const ws = s.workspaces[s.ws];
  const f = s.frame ?? { w: STAGE_W, h: STAGE_H, sidebarW: SIDEBAR_W };
  const k = STAGE_W / f.w;
  // The wallpapers (Starry Night is 380 KB) load once the menu first opens,
  // not with the page.
  const [walls, setWalls] = useState(false);
  if (!walls && (s.menu || s.wallpaper)) setWalls(true);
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
      <div className={`menu${s.menu ? " open" : ""}`}>
        <div className="menu-item">Settings…</div>
        <div className="menu-item">Keyboard Shortcuts</div>
        <div className="menu-sep" />
        <div className="menu-label">Background</div>
        <div className="swatches">
          {WALLPAPERS.map((w, i) => (
            <span key={w.name} className="swatch-wrap" data-t={`wall-${i}`}>
              <span className="swatch" style={{ background: wall(w.css, i) }}>
                {s.wallpaper === i && <Check size={12} strokeWidth={3} />}
              </span>
              <span className="swatch-name">{w.name}</span>
            </span>
          ))}
        </div>
      </div>
    </div>
  );
}
