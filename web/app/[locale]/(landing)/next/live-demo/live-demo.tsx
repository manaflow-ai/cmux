"use client";

import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { AppWindow } from "./app-window";
import { chatDone } from "./chat-frame";
import { Cursor } from "./cursor";
import {
  AGENT_ASK,
  AGENT_DONE,
  CHAT_PROMPT,
  CHAT_TITLE,
  CONTENT_W,
  DEV_OUTPUT,
  DIVIDER,
  GIT_HELP,
  type BrowserTab,
  type Line,
  type NewTab,
  type State,
  STAGE_H,
  STAGE_W,
  type TerminalTab,
  colors,
  initialState,
} from "./model";
import "./live-demo.css";

class Stop extends Error {}

/**
 * A live, animated cmux NEXT window for the /next hero: a pointer opens the
 * profile menu's Appearance submenu, opens a terminal tab and a dev server, opens a browser from the
 * New Tab box, answers an agent in another workspace, asks a new agent chat a question there (the
 * chat is cmux NEXT's own agent pane, public/next/live/chat), and loops.
 *
 * It is drawn in HTML and CSS, matched pixel for pixel to the real NIGHTLY
 * captures in /public/next (the same window as the `hero` shot). The 1100x720
 * stage scales to the column. The story pauses while the demo is off screen,
 * and a visitor who asks for reduced motion gets the first frame, still.
 */
export function LiveDemo({ label }: { label: string }) {
  const [s, setS] = useState<State>(() => initialState());
  const box = useRef<HTMLDivElement>(null);
  const stage = useRef<HTMLDivElement>(null);
  const [k, setK] = useState(0);
  const kRef = useRef(1);
  const [ui, setUi] = useState<"system" | "inter">("system");
  const visible = useRef({ on: true, resume: null as null | (() => void) });

  // Scale the stage to the column, before the first paint after hydration.
  useLayoutEffect(() => {
    const el = box.current;
    if (!el) return;
    const fit = () => {
      kRef.current = el.clientWidth / STAGE_W || 1;
      setK(el.clientWidth / STAGE_W);
    };
    fit();
    const ro = new ResizeObserver(fit);
    ro.observe(el);
    // Macs draw the captures' SF Pro; elsewhere the tuned Inter stands in.
    const nav = navigator as Navigator & { userAgentData?: { platform?: string } };
    const platform = nav.userAgentData?.platform || navigator.platform || navigator.userAgent;
    setUi(/Mac|iPhone|iPad|macOS/.test(platform) ? "system" : "inter");
    return () => ro.disconnect();
  }, []);

  // Pause the story while the demo is off screen.
  useEffect(() => {
    const el = box.current;
    if (!el) return;
    const io = new IntersectionObserver(([e]) => {
      const v = visible.current;
      v.on = e.isIntersecting;
      if (v.on && v.resume) {
        const r = v.resume;
        v.resume = null;
        r();
      }
    });
    io.observe(el);
    return () => io.disconnect();
  }, []);

  useEffect(() => {
    let alive = true;
    // The story's one pending timer, cleared when the demo unmounts.
    let timer: ReturnType<typeof setTimeout> | undefined;
    // The wait for the agent chat's turn, ended when the demo unmounts.
    let chat: ReturnType<typeof chatDone> | undefined;
    const wait = (ms: number) =>
      new Promise<void>((res, rej) => {
        if (!alive) return rej(new Stop());
        timer = setTimeout(() => {
          timer = undefined;
          if (!alive) return rej(new Stop());
          const v = visible.current;
          if (v.on) return res();
          v.resume = () => (alive ? res() : rej(new Stop()));
        }, ms);
      });
    const set = (fn: (d: State) => void) =>
      setS((prev) => {
        const d = structuredClone(prev);
        fn(d);
        return d;
      });
    // Current state, read through the setter so the script never holds a stale copy.
    const read = () =>
      new Promise<State>((res) =>
        setS((p) => {
          res(p);
          return p;
        }),
      );

    /** Stage coordinates of the center (or an offset point) of a `data-t` element. */
    const at = (t: string, dx = 0.5, dy = 0.5) => {
      const el = stage.current?.querySelector(`[data-t="${t}"]`);
      const b = stage.current?.getBoundingClientRect();
      if (!el || !b) return { x: STAGE_W / 2, y: STAGE_H / 2 };
      const r = el.getBoundingClientRect();
      const kk = kRef.current;
      return {
        x: (r.left - b.left + r.width * dx) / kk,
        y: (r.top - b.top + r.height * dy) / kk,
      };
    };
    /** Glide the pointer; travel time grows with distance (Fitts-like). */
    const move = async (t: string | { x: number; y: number }, dx?: number, dy?: number) => {
      const p = typeof t === "string" ? at(t, dx, dy) : t;
      const cur = (await read()).cursor;
      const dist = Math.hypot(p.x - cur.x, p.y - cur.y);
      const dur = Math.round(Math.min(950, 260 + dist * 0.75));
      set((d) => {
        d.cursor = { ...d.cursor, x: p.x, y: p.y, dur, shown: true };
      });
      await wait(dur + 60);
    };
    const click = async () => {
      set((d) => {
        d.cursor.down = true;
      });
      await wait(110);
      set((d) => {
        d.cursor.down = false;
      });
      await wait(90);
    };
    const term = (d: State, ws: string, id: string) => {
      for (const p of d.workspaces[ws].panes)
        for (const t of p.tabs) if (t.id === id) return t as TerminalTab;
      throw new Error(id);
    };
    const web = (d: State, ws: string, id: string) => {
      for (const p of d.workspaces[ws].panes)
        for (const t of p.tabs) if (t.id === id) return t as BrowserTab;
      throw new Error(id);
    };
    const newTab = (d: State, id: string, ws = "web") => {
      for (const p of d.workspaces[ws].panes)
        for (const t of p.tabs) if (t.id === id) return t as NewTab;
      throw new Error(id);
    };
    /** Types `text` at a terminal prompt with a human rhythm, then Enter. */
    const typeIn = async (ws: string, id: string, text: string) => {
      for (const ch of text) {
        set((d) => {
          term(d, ws, id).input += ch;
        });
        await wait(ch === " " ? 95 : 45 + Math.random() * 55);
      }
      await wait(220);
      set((d) => {
        const t = term(d, ws, id);
        t.lines.push([{ t: t.prompt, c: colors.M }, { t: t.input }]);
        t.input = "";
      });
    };
    /** Streams lines into a terminal, `gap` ms apart. */
    const stream = async (ws: string, id: string, lines: Line[], gap: number) => {
      for (const l of lines) {
        set((d) => {
          term(d, ws, id).lines.push(l);
        });
        await wait(gap);
      }
    };

    async function story() {
      // 1. The window settles in; the right terminal opens the git man page.
      await wait(1100);
      set((d) => {
        d.focused = true;
      });
      await typeIn("web", "t-git", "git help git");
      set((d) => {
        term(d, "web", "t-git").busy = true;
      });
      await stream("web", "t-git", GIT_HELP, 14);
      await wait(500);

      // 2. The profile menu at the sidebar's foot: Appearance › Dark, as cmux NEXT draws it.
      set((d) => {
        d.cursor = { ...d.cursor, x: 560, y: 760, dur: 0 };
      });
      await wait(30);
      await move("avatar");
      await click();
      set((d) => {
        d.menu = true;
      });
      await wait(420);
      await move("pm-settings", 0.3);
      set((d) => {
        d.menuHover = "settings";
      });
      await wait(140);
      await move("pm-appearance", 0.3);
      set((d) => {
        d.menuHover = "appearance";
        d.submenu = true;
      });
      await wait(260);
      for (const [row, pause] of [
        ["mode-system", 160],
        ["mode-dark", 380],
      ] as const) {
        await move(`pm-${row}`, 0.35);
        set((d) => {
          d.menuHover = row;
        });
        await wait(pause);
      }
      await click();
      set((d) => {
        d.appearance = "dark";
        d.menu = false;
        d.submenu = false;
        d.menuHover = null;
      });
      await wait(300);

      // 3. A new terminal tab beside git, and a dev server in it.
      await move("plus-w2");
      await click();
      set((d) => {
        const p = d.workspaces.web.panes[1];
        p.tabs.push({
          kind: "terminal",
          id: "t-dev",
          title: "zsh",
          lines: [],
          input: "",
          prompt: "$ ",
        });
        p.active = 1;
      });
      await wait(300);
      await move({ x: 700, y: 360 });
      await typeIn("web", "t-dev", "bun run dev");
      set((d) => {
        const t = term(d, "web", "t-dev");
        t.busy = true;
        t.title = "bun run dev";
      });
      await wait(350);
      await stream("web", "t-dev", DEV_OUTPUT, 60);
      await wait(500);

      // 4. A browser opens in a new column to the right; the strip scrolls to it.
      await move("newweb-w2");
      await click();
      set((d) => {
        const w = d.workspaces.web;
        w.panes.push({
          id: "w3",
          width: 540,
          active: 0,
          tabs: [{ kind: "newtab", id: "b1", title: "New Tab", typing: "" }],
        });
        w.focusPane = "w3";
        const total = w.panes.reduce((n, p) => n + p.width, 0) + DIVIDER * (w.panes.length - 1);
        w.scroll = Math.max(0, total - CONTENT_W);
      });
      await wait(700);
      // cmux's New Tab takes a URL in the same box as a question or a command.
      await move("nt-box-b1", 0.25, 0.3);
      await click();
      for (const ch of "localhost:3000") {
        set((d) => {
          newTab(d, "b1").typing += ch;
        });
        await wait(50 + Math.random() * 50);
      }
      await wait(300);
      // Enter: the tab becomes Chromium, loading the dev server.
      set((d) => {
        const p = d.workspaces.web.panes.find((x) => x.id === "w3");
        if (!p) return;
        p.tabs[0] = {
          kind: "browser",
          id: "b1",
          title: "localhost:3000",
          url: "localhost:3000",
          typing: null,
          page: "loading",
        };
      });
      await wait(520);
      set((d) => {
        const b = web(d, "web", "b1");
        b.page = "app";
        b.title = "Acme";
        term(d, "web", "t-dev").lines.push([
          { t: "  12:04:31 ", c: colors.M },
          { t: "GET / 200", c: colors.G },
          { t: " 8ms", c: colors.M },
        ]);
      });
      await wait(1500);

      // 5. An agent in another workspace needs you: its row lights up.
      set((d) => {
        d.workspaces.api.ring = true;
        term(d, "api", "t-agent").lines.push(...AGENT_ASK);
      });
      await wait(900);
      await move("ws-api", 0.35, 0.5);
      await click();
      set((d) => {
        d.ws = "api";
        d.workspaces.api.ring = false;
      });
      await wait(900);
      await move({ x: 600, y: 520 });
      set((d) => {
        const t = term(d, "api", "t-agent");
        t.lines.splice(t.lines.length - AGENT_ASK.length, AGENT_ASK.length);
        t.lines.push(
          [
            { t: "● ", c: colors.G },
            { t: "Allowed", c: colors.M },
          ],
          "",
        );
      });
      await wait(600);
      await stream("api", "t-agent", AGENT_DONE, 260);
      await wait(1300);

      // 6. A question in a New Tab starts an agent chat: cmux NEXT's own agent pane runs the turn.
      await move("plus-a1");
      await click();
      set((d) => {
        const p = d.workspaces.api.panes[0];
        p.tabs.push({ kind: "newtab", id: "c1", title: "New Tab", typing: "", chat: true });
        p.active = p.tabs.length - 1;
      });
      await wait(700);
      await move("nt-box-c1", 0.25, 0.3);
      await click();
      for (const ch of CHAT_PROMPT) {
        set((d) => {
          newTab(d, "c1", "api").typing += ch;
        });
        await wait(40 + Math.random() * 45);
      }
      await wait(350);
      // Enter: the tab becomes the chat, which sends the question and works.
      chat = chatDone(20000);
      set((d) => {
        const p = d.workspaces.api.panes[0];
        p.tabs[p.active] = { kind: "agent", id: "c1", title: CHAT_TITLE };
      });
      await move({ x: 760, y: 640 });
      await chat.promise;
      chat = undefined;
      await wait(2200);

      // 7. Back to the web app, then loop.
      await move("ws-web", 0.35, 0.5);
      await click();
      set((d) => {
        d.ws = "web";
      });
      await wait(1800);
      set((d) => {
        d.leaving = true;
        d.cursor.shown = false;
      });
      await wait(700);
      const run = (await read()).run + 1;
      setS(initialState(run));
    }

    void (async () => {
      if (matchMedia("(prefers-reduced-motion: reduce)").matches) {
        set((d) => {
          d.focused = true;
        });
        return;
      }
      for (;;) await story();
    })().catch((e: unknown) => {
      if (!(e instanceof Stop)) throw e;
    });
    return () => {
      alive = false;
      clearTimeout(timer);
      chat?.cancel();
    };
  }, []);

  return (
    <div
      ref={box}
      className="cmux-demo"
      data-ui={ui}
      data-ready={k ? "" : undefined}
      role="img"
      aria-label={label}
    >
      <div
        className="stage"
        ref={stage}
        aria-hidden="true"
        style={{ transform: `scale(${k || 1})` }}
      >
        <AppWindow s={s} />
        <Cursor c={s.cursor} />
      </div>
    </div>
  );
}
