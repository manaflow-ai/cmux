"use client";

import { useEffect, useRef, useState } from "react";
import { ChiefPane, type ChiefItem } from "./live-demo/chief-pane";
import type { DemoWorkspace } from "./live-demo/interactive-data";
import { InteractiveSidebar } from "./live-demo/interactive-sidebar";
import "./live-demo/live-demo.css";
import "./chief-mock.css";

// The tour's cmux window (1180x710) drawn at the width of a DesktopStage
// window (860 of its 920x540 space).
const SCALE = 860 / 1180;

function workspace(
  id: string,
  title: string,
  extra: Partial<DemoWorkspace> = {},
): DemoWorkspace {
  return {
    id,
    title,
    kind: "split",
    chatTabTitle: title,
    messages: [],
    browserTab: "github-pr",
    diffTitle: "git diff",
    diffLines: [],
    ...extra,
  };
}

const WORKSPACES: DemoWorkspace[] = [
  workspace("cloud", "Particle on Cloud"),
  workspace("secrets", "Env vars and secrets UI"),
  workspace("auth", "GitHub auth sync"),
  workspace("release", "Release candidate"),
  workspace("dock", "Right dock shortcut"),
  workspace("videos", "Browser and computer use videos", { status: "spinner" }),
  workspace("hero", "Landing page demo video"),
  workspace("copy", "Landing page copy rewrite", { status: "dot", glow: "unread" }),
  workspace("ssh", "ssh native workspace"),
  workspace("fork", "Chat forking loading state"),
  workspace("shift", "Agent message shifting"),
  workspace("tui", "Terminal error analysis"),
  workspace("session", "Fix session info"),
];

const POPOVER_WORKSPACE = workspace("popover", "Native Chief popover", { status: "spinner" });

/** The Chief settings popover, as the screenshot sent in the conversation. */
function PopoverShot() {
  return (
    <div className="chief-shot" aria-hidden="true">
      <div className="chief-shot-av">CH</div>
      <div className="chief-shot-name">Chief</div>
      <div className="chief-shot-sub">Runs on this Mac</div>
      <div className="chief-shot-group">
        <div>
          <span>Harness</span>
          <span>Claude ⌃</span>
        </div>
        <div>
          <span>Model</span>
          <span>Default ⌃</span>
        </div>
        <div>
          <span>Effort</span>
          <span>Low ⌃</span>
        </div>
      </div>
      <div className="chief-shot-group">
        <div>
          <span>More settings…</span>
        </div>
      </div>
    </div>
  );
}

const HISTORY: ChiefItem[] = [
  { id: "t0", kind: "timestamp", label: "Today 8:12 PM" },
  {
    id: "h1",
    kind: "incoming",
    avatar: "CH",
    faded: true,
    text: "Checked in on everything: 6 PRs are green and ready for review, and the deploy finished.",
  },
];

// The conversation, one beat at a time: what arrives, and how long Chief
// "types" before it.
const SCRIPT: { item: ChiefItem; typing?: number; wait: number; addWorkspace?: boolean }[] = [
  {
    wait: 900,
    item: { id: "o1", kind: "outgoing", text: "who's working on the landing page?" },
  },
  {
    typing: 1300,
    wait: 400,
    item: {
      id: "i1",
      kind: "incoming",
      avatar: "CH",
      text: "Three agents are on the landing page:",
      bullets: [
        "Landing page demo video: hero video, PR open",
        "Landing page copy rewrite: new copy, in review",
        "Browser and computer use videos: just started",
      ],
    },
  },
  {
    wait: 2600,
    item: {
      id: "o2",
      kind: "outgoing",
      text: "send claude to fix this popover",
      attachment: <PopoverShot />,
    },
  },
  {
    wait: 900,
    item: { id: "o3", kind: "outgoing", text: "it needs to look more native", receipt: "Read 8:29 PM" },
  },
  {
    typing: 1400,
    wait: 400,
    addWorkspace: true,
    item: {
      id: "i2",
      kind: "incoming",
      avatar: "CH",
      text: "Sending Claude to make the Chief popover look native in ",
      linkText: "Native Chief popover",
      linkTargetWs: "popover",
      afterLink: ". I'll report back here with the PR.",
    },
  },
];

const FINAL_ITEMS = [...HISTORY, ...SCRIPT.map((beat) => beat.item)];

/**
 * A still cmux NEXT window on the Chief page, built from the live tour's own
 * components: when it scrolls into view, the conversation plays once (you
 * ask who is on the landing page, send a screenshot, Chief starts an agent
 * and its workspace appears in the sidebar). You can keep chatting after.
 */
export function ChiefMock({ label }: { label: string }) {
  const rootRef = useRef<HTMLDivElement>(null);
  const [items, setItems] = useState<ChiefItem[]>(HISTORY);
  const [typing, setTyping] = useState(false);
  const [draft, setDraft] = useState("");
  const [workspaces, setWorkspaces] = useState(WORKSPACES);
  const timers = useRef<ReturnType<typeof setTimeout>[]>([]);

  useEffect(() => {
    const root = rootRef.current;
    if (!root) return;
    const finish = () => {
      setItems(FINAL_ITEMS);
      setWorkspaces([POPOVER_WORKSPACE, ...WORKSPACES]);
    };
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
      finish();
      return;
    }
    const play = () => {
      let at = 0;
      for (const beat of SCRIPT) {
        at += beat.wait;
        if (beat.typing) {
          const start = at;
          timers.current.push(setTimeout(() => setTyping(true), start));
          at += beat.typing;
        }
        timers.current.push(
          setTimeout(() => {
            setTyping(false);
            setItems((current) => [...current, beat.item]);
            if (beat.addWorkspace) setWorkspaces([POPOVER_WORKSPACE, ...WORKSPACES]);
          }, at),
        );
      }
    };
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (!entry.isIntersecting) return;
        observer.disconnect();
        play();
      },
      { threshold: 0.5 },
    );
    observer.observe(root);
    const pending = timers.current;
    return () => {
      observer.disconnect();
      pending.forEach(clearTimeout);
    };
  }, []);

  const send = (text: string) => {
    setDraft("");
    setItems((current) => [...current, { id: `u${current.length}`, kind: "outgoing", text }]);
    setTyping(true);
    timers.current.push(
      setTimeout(() => {
        setTyping(false);
        setItems((current) => [
          ...current,
          {
            id: `r${current.length}`,
            kind: "incoming",
            avatar: "CH",
            text: "On it. I'll start an agent in its own workspace and report back here.",
          },
        ]);
      }, 1300),
    );
  };

  const noop = () => {};

  return (
    <div
      ref={rootRef}
      className="chief-mock sc-win"
      style={{ left: 30, top: 4, width: 860, height: 710 * SCALE }}
    >
      <div className="cmux-demo" data-ready="" role="region" aria-label={label}>
        <div className="stage cm-stage" style={{ transform: `scale(${SCALE})` }}>
          <div className="cm-window is-monet">
            <div
              className="cm-art-layer on"
              style={{ backgroundImage: "url(/next/live/dahl-cloud-study.avif)" }}
              aria-hidden="true"
            />
            <div className="cm-monet-scrim" aria-hidden="true" />
            <InteractiveSidebar
              workspaces={workspaces}
              activeId="chief"
              monet
              activeBrowserTab={null}
              showNewTabRow={false}
              onToggleSidebar={noop}
              onSelectChief={noop}
              onSelectWorkspace={noop}
              onOpenNewTab={noop}
              onOpenPalette={noop}
            />
            <div className="cm-vdivider" aria-hidden="true" />
            <div className="cm-workspace-area">
              <ChiefPane
                items={items}
                typing={typing}
                draft={draft}
                onDraftChange={setDraft}
                onSendMessage={send}
                onStopTyping={() => setTyping(false)}
                onJumpToWorkspace={noop}
                onUserInteract={noop}
              />
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}
