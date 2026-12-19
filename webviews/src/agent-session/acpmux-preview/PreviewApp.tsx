import React, { useEffect, useMemo, useRef, useState } from "react";
import { AcpmuxApp } from "../acpmux/App";
import { applyAgentTheme } from "../shared/theme";
import type { AcpmuxRow, AcpmuxSnapshot } from "../acpmux/model";
import { previewFixtures, type PreviewFixture } from "./fixtures";
import { rangeDrag } from "../../ui/rangeRelease";

type BridgeMessage = { id?: string; method?: string; params?: Record<string, unknown> };

const DARK_THEME = {
  isDark: true,
  pageBackground: "#171717",
  surfaceBackground: "#202020",
  surfaceElevatedBackground: "#292929",
  inputBackground: "#111",
  border: "#3a3a3a",
  borderStrong: "#555",
  text: "#f2f2f2",
  mutedText: "#a1a1a1",
  softText: "#c4c4c4",
  accent: "#7c9cff",
  accentSoft: "#263866",
  danger: "#d55",
  shadow: "#0008",
} as const;

const LIGHT_THEME = {
  isDark: false,
  pageBackground: "#f6f6f6",
  surfaceBackground: "#fff",
  surfaceElevatedBackground: "#fff",
  inputBackground: "#fafafa",
  border: "#ddd",
  borderStrong: "#bbb",
  text: "#202020",
  mutedText: "#6b6b6b",
  softText: "#484848",
  accent: "#315dcc",
  accentSoft: "#e8efff",
  danger: "#d55",
  shadow: "#0002",
} as const;

class MockBridge {
  private snapshot: AcpmuxSnapshot;
  private replayTimer: number | undefined;
  private fixture: PreviewFixture;

  constructor(fixture: PreviewFixture) {
    this.fixture = fixture;
    this.snapshot = structuredClone(fixture.snapshot);
  }

  install(): void {
    window.webkit = {
      messageHandlers: {
        agentSession: { postMessage: (message: unknown) => Promise.resolve(this.handle(message as BridgeMessage)) },
      },
    } as unknown as typeof window.webkit;
  }

  select(fixture: PreviewFixture): void {
    if (this.replayTimer) window.clearTimeout(this.replayTimer);
    this.fixture = fixture;
    this.snapshot = structuredClone(fixture.snapshot);
    this.emit();
  }

  emit(): void {
    window.cmuxAcpmuxBridge?.receive(structuredClone(this.snapshot));
  }

  replay(): void {
    if (!this.fixture.replay?.length) return;
    const rows = new Map<string, AcpmuxRow>();
    const events = this.fixture.replay;
    let index = 0;
    const tick = () => {
      const row = events[index];
      if (!row) return;
      rows.set(row.id, structuredClone(row));
      this.snapshot = { ...this.snapshot, rows: [...rows.values()], isWorking: index < events.length - 1 };
      this.emit();
      index += 1;
      this.replayTimer = window.setTimeout(tick, Math.min(500, index < 3 ? 140 : 70));
    };
    tick();
  }

  private handle(message: BridgeMessage): { ok: true; value: unknown } {
    switch (message.method) {
      case "ready":
        this.emit();
        return {
          ok: true,
          value: { protocolVersion: 1, transport: "preview", account: { name: "Leo", detail: "Max" } },
        };
      case "chat.send": {
        const text = String(message.params?.text ?? "");
        const user: AcpmuxRow = { id: `preview-user-${Date.now()}`, version: 1, at: Date.now(), kind: "user", text };
        this.snapshot = { ...this.snapshot, rows: [...this.snapshot.rows, user], isWorking: true };
        this.emit();
        window.setTimeout(() => {
          const assistant: AcpmuxRow = {
            id: `preview-assistant-${Date.now()}`,
            version: 1,
            at: Date.now(),
            kind: "assistant",
            text: `Preview response for “${text}”`,
            streaming: false,
          };
          this.snapshot = { ...this.snapshot, rows: [...this.snapshot.rows, assistant], isWorking: false };
          this.emit();
        }, 400);
        break;
      }
      case "chat.select":
        this.snapshot = { ...this.snapshot, sessionId: String(message.params?.sessionId ?? "") };
        this.emit();
        break;
      case "chat.cancel":
        this.snapshot = { ...this.snapshot, isWorking: false };
        this.emit();
        break;
      case "chat.permission_group.respond": {
        const state = this.snapshot.permissionGroups;
        if (state) {
          const decision = message.params?.decision as "allow_once" | "allow_chat" | "deny";
          this.snapshot = {
            ...this.snapshot,
            permissionGroups: {
              ...state,
              chatAllowance: decision === "allow_chat" || state.chatAllowance,
              groups: state.groups.map((group) =>
                group.groupId === message.params?.groupId
                  ? {
                      ...group,
                      state: "resolved",
                      decision,
                      items: group.items.map((item) => ({ ...item, state: "resolved" })),
                    }
                  : group,
              ),
            },
          };
          this.emit();
        }
        return { ok: true, value: null };
      }
      case "chat.permission_chat.revoke":
        if (this.snapshot.permissionGroups) this.snapshot.permissionGroups.chatAllowance = false;
        this.emit();
        return { ok: true, value: null };
      case "chat.permission":
      // A plan built elsewhere answers its ask too.
      case "chat.plan.build":
        this.snapshot = { ...this.snapshot, permission: undefined };
        this.emit();
        break;
      default:
        break;
    }
    return { ok: true, value: null };
  }
}

const SLIM_DIRECT_SCENARIOS = [
  { id: "steer-send", label: "Steer send (mid-turn)" },
  { id: "markdown-emphasis", label: "Markdown emphasis" },
  { id: "annotation-newlines", label: "Annotation newlines" },
  { id: "narrow-hat", label: "Narrow composer hat (390px)" },
  { id: "subagent-stream", label: "Subagent stream" },
] as const;

const searchParams = new URLSearchParams(window.location.search);
/// `?fixture=<id>` opens a fixture directly, so a headless browser can capture it.
const initialFixture =
  previewFixtures.find((candidate) => candidate.id === searchParams.get("fixture")) ?? previewFixtures[0];
const initialDark = searchParams.get("theme") !== "light";
const initialWidth = Math.min(1280, Math.max(320, Number(searchParams.get("width")) || 900));
const hideChrome = searchParams.get("chrome") === "0" || searchParams.get("slim") === "1";

function PreviewControls({
  bridge,
  directHost,
  width,
  onWidth,
  onFixture,
}: {
  bridge?: MockBridge;
  directHost: boolean;
  width: number;
  onWidth: (next: number) => void;
  onFixture: (fixture: PreviewFixture) => void;
}) {
  const [fixtureId, setFixtureId] = useState(searchParams.get("fixture") ?? initialFixture.id);
  const [dark, setDark] = useState(initialDark);
  const [fps, setFps] = useState("—");
  const frameTimes = useRef<number[]>([]);
  const previousFrame = useRef(performance.now());
  const fixture = previewFixtures.find((candidate) => candidate.id === fixtureId) ?? previewFixtures[0];
  useEffect(() => {
    let frame = 0;
    let rafId = 0;
    const tick = (now: number) => {
      frameTimes.current.push(now - previousFrame.current);
      previousFrame.current = now;
      if (frame++ % 30 === 0) {
        const values = frameTimes.current.slice(-60);
        const average = values.reduce((sum, value) => sum + value, 0) / Math.max(1, values.length);
        setFps(`${(1000 / average).toFixed(0)} FPS · ${average.toFixed(2)} ms`);
      }
      rafId = requestAnimationFrame(tick);
    };
    rafId = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(rafId);
  }, []);
  const applyThemeFile = (css: string) => {
    let style = document.getElementById("acpmux-user-theme") as HTMLStyleElement | null;
    if (!style) {
      style = document.createElement("style");
      style.id = "acpmux-user-theme";
      document.head.append(style);
    }
    style.textContent = css;
  };
  return (
    <aside className="acpmux-preview-controls">
      <strong>{directHost ? "Slim UI preview (direct)" : "React pane preview"}</strong>
      <label>
        Fixture
        <select
          value={fixtureId}
          onChange={(event) => {
            const value = event.target.value;
            setFixtureId(value);
            if (directHost) {
              void fetch(`/__slim-ui/select?fixture=${encodeURIComponent(value)}`, { method: "POST" }).then(
                (response) => {
                  if (response.ok) window.location.reload();
                },
              );
              return;
            }
            const next = previewFixtures.find((candidate) => candidate.id === value) ?? previewFixtures[0];
            onFixture(next);
          }}
        >
          {(directHost ? SLIM_DIRECT_SCENARIOS : previewFixtures).map((candidate) => (
            <option key={candidate.id} value={candidate.id}>
              {candidate.label}
            </option>
          ))}
        </select>
      </label>
      <button
        type="button"
        onClick={() => {
          if (directHost) {
            void fetch("/__slim-ui/replay", { method: "POST" });
            return;
          }
          bridge?.replay();
        }}
      >
        Replay stream
      </button>
      <label>
        Width{" "}
        <input
          type="range"
          // Ends a drag whose release the page never hears (rangeRelease.ts).
          {...rangeDrag()}
          aria-label="Preview width"
          min="320"
          max="1280"
          value={width}
          onChange={(event) => onWidth(Number(event.target.value))}
        />{" "}
        {width}px
      </label>
      <button
        type="button"
        onClick={() => {
          const next = !dark;
          setDark(next);
          applyAgentTheme(next ? DARK_THEME : LIGHT_THEME);
        }}
      >
        Toggle {dark ? "light" : "dark"}
      </button>
      <label>
        theme.css{" "}
        <input
          type="file"
          aria-label="Load theme.css"
          accept=".css,text/css"
          onChange={async (event) => {
            const file = event.target.files?.[0];
            if (file) applyThemeFile(await file.text());
          }}
        />
      </label>
      <label>
        or paste CSS
        <textarea
          rows={3}
          aria-label="Paste theme CSS"
          placeholder=":root { --agent-accent: #e05; }"
          onChange={(event) => applyThemeFile(event.target.value)}
        />
      </label>
      <output>{fps}</output>
      <small>Pretext geometry is computed before paint. Rows are painted only while visible.</small>
      <span style={{ display: "none" }}>{fixture.label}</span>
    </aside>
  );
}

export function PreviewApp({ directHost = false }: { directHost?: boolean }) {
  const bridge = useMemo(() => {
    if (directHost) return undefined;
    const next = new MockBridge(initialFixture);
    next.install();
    return next;
  }, [directHost]);
  const [fixture, setFixture] = useState(initialFixture);
  const [width, setWidth] = useState(initialWidth);
  useEffect(() => {
    applyAgentTheme(initialDark ? DARK_THEME : LIGHT_THEME);
  }, []);
  void fixture;
  if (hideChrome) {
    return (
      <div style={{ width: "100%", height: "100%", overflow: "hidden", background: "var(--agent-page-bg)" }}>
        <AcpmuxApp />
      </div>
    );
  }
  return (
    <main className="acpmux-preview-page">
      <PreviewControls
        bridge={bridge}
        directHost={directHost}
        width={width}
        onWidth={setWidth}
        onFixture={(next) => {
          setFixture(next);
          bridge?.select(next);
        }}
      />
      <div className="acpmux-preview-frame" style={{ width: `min(100%, ${width}px)` }}>
        <AcpmuxApp />
      </div>
    </main>
  );
}
