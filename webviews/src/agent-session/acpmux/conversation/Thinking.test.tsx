// l10n-allow-file: the status copy is supplied by the pane's string table.
// The first streamed answer token turns the live line to "Writing" in the same frame, before that
// frame paints, so "Thinking" never flashes under the answer. The line never hides mid-turn.
import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../model";
import { LINE_DWELL_MS, Thinking } from "./Thinking";
import { WorkingFor } from "./WorkingFor";
import { translate } from "../i18n";
import { StatusVerbContext } from "../statusVerbs";
import { WaitingOnContext } from "./waitingOn";
import {
  LiveLinkProgressContext,
  LiveReconnectingContext,
  liveLinkRetryWords,
  type LiveLinkProgress,
} from "./reconnectingLine";
import { setChatDisplay } from "../chatDisplay";
import { WRITING_MS } from "./thinkingModel";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  setChatDisplay({});
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

test("the live line stays shown and reads Writing from the first streamed answer token", () => {
  act(() => root!.render(<Thinking quietKey={undefined} liveState="writing" />));
  expect(container.querySelector(".cv-worked")?.classList.contains("is-quiet")).toBe(false);
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Thinking");

  act(() => root!.render(<Thinking quietKey="assistant:1" liveState="writing" />));
  expect(container.querySelector(".cv-worked")?.classList.contains("is-quiet")).toBe(false);
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Writing");

  act(() => root!.render(<Thinking quietKey="assistant:2" liveState="writing" />));
  expect(container.querySelector(".cv-worked")?.classList.contains("is-quiet")).toBe(false);
});

test("a send in flight names who it goes to, on either live line", () => {
  act(() => root!.render(<Thinking doing="acpmux send coord 'hi'" doingShell sendTo="coord" />));
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Sending message to coord");
  expect(container.textContent).not.toContain("acpmux send");
  const row: AcpmuxRow = {
    id: "working",
    version: 1,
    at: Date.now(),
    kind: "working",
    doing: "acpmux send coord 'hi'",
    doingCommand: true,
    doingSendTo: "coord",
  };
  act(() => root!.render(<WorkingFor row={row} />));
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Sending message to coord");
  expect(container.textContent).not.toContain("acpmux send");
  expect(container.querySelector(".cv-worked__glyph")).toBeNull();
});

test("the live line uses a configured rotating verb", () => {
  act(() =>
    root!.render(
      <StatusVerbContext.Provider value={{ mode: "custom", verbs: ["Planning", "Reading"] }}>
        <Thinking since={0} now={() => 2_400} />
      </StatusVerbContext.Provider>,
    ),
  );
  const status = container.querySelector(".cv-thinking")!;
  expect(status.textContent).toContain("Reading");
  // Rotating copy is decorative: the implicit output live region keeps one stable accessible name
  // and never announces every cadence tick. Typed states below keep their factual output.
  expect(status.getAttribute("aria-label")).toBe("Thinking");
  expect(status.getAttribute("aria-live")).toBe("off");
});

test("thinking-only configuration keeps the traditional label", () => {
  act(() =>
    root!.render(
      <StatusVerbContext.Provider value={{ mode: "thinking", verbs: ["Thinking"] }}>
        <Thinking since={0} now={() => 60_000} />
      </StatusVerbContext.Provider>,
    ),
  );
  expect(container.querySelector(".cv-thinking")?.textContent).toContain("Thinking");
  expect(container.querySelector(".cv-thinking")?.textContent).not.toContain("Planning");
});

test("a typed wait keeps precedence over rotating verbs", () => {
  act(() =>
    root!.render(
      <StatusVerbContext.Provider value={{ mode: "custom", verbs: ["Planning"] }}>
        <WaitingOnContext.Provider value="permission">
          <Thinking since={0} now={() => 60_000} />
        </WaitingOnContext.Provider>
      </StatusVerbContext.Provider>,
    ),
  );
  expect(container.querySelector("[data-waiting=permission]")).not.toBeNull();
  expect(container.textContent).not.toContain("Planning");
});

test("saved display settings update an already mounted live line", () => {
  act(() => {
    setChatDisplay({ "agentPane.display.statusVerbs.mode": "rotate" });
    root!.render(<Thinking since={0} now={() => 2_400} />);
  });
  expect(container.querySelector(".cv-thinking")?.textContent).toContain("Thinking");
  act(() => setChatDisplay({ "agentPane.display.statusVerbs.mode": "thinking" }));
  expect(container.querySelector(".cv-thinking")?.textContent).toContain("Thinking");
  act(() =>
    setChatDisplay({
      "agentPane.display.statusVerbs.mode": "custom",
      "agentPane.display.statusVerbs.custom": "Planning, Reading",
    }),
  );
  expect(container.querySelector(".cv-thinking")?.textContent).toContain("Reading");
});

test("unreachable and subagent states remain factual with custom verbs", () => {
  act(() =>
    setChatDisplay({
      "agentPane.display.statusVerbs.mode": "custom",
      "agentPane.display.statusVerbs.custom": "Imagining",
    }),
  );
  act(() =>
    root!.render(<Thinking retry={{ attempt: 2, maxRetries: 5, errorStatus: 503 }} retryAt={Date.now() - 60_000} />),
  );
  expect(container.querySelector("[data-retrying]")).not.toBeNull();
  expect(container.textContent).not.toContain("Imagining");
  act(() => root!.render(<Thinking liveState="subagents" liveAgents={2} />));
  expect(container.querySelector("output.cv-thinking")?.textContent).toBe("Waiting on 2 subagents");
  expect(container.querySelector(".acpmux-live-count")).toBeNull();
  expect(container.textContent).not.toContain("Imagining");
});

test("waiting on a subagent times the wait, not the whole turn (Leo, 2026-11-20: '... for seven minutes and 39 seconds?')", () => {
  const T0 = 1_800_000_000_000;
  // The turn began 7m 39s ago; it worked 5m 39s, then has waited 2m on its subagent.
  const now = () => T0 + 459_000;
  act(() =>
    root!.render(
      <Thinking since={T0} now={now} liveState="subagents" liveAgents={1} waitAt={T0 + 339_000} turnTotal />,
    ),
  );
  const line = container.querySelector(".cv-worked")!;
  expect(line.textContent).toContain("Waiting on 1 subagent");
  expect(line.querySelector(".acpmux-live-count")).toBeNull();
  // The default look shows one clock: the wait's, never the turn's 7m 39s.
  expect(line.textContent).not.toContain("7m 39s");
  expect(container.querySelector(".cv-worked__time")?.textContent).toBe("2m");
  // A wait from the turn's very start has the turn's clock, which is already the wait's.
  act(() =>
    root!.render(<Thinking since={T0} now={now} liveState="subagents" liveAgents={1} waitAt={T0 + 200} turnTotal />),
  );
  expect(container.querySelector(".cv-worked__time")?.textContent).toBe("7m 39s");
});

/// The roll on its own, each change shown at once: the line's dwell has its own test below.
const rollAlone = () => {
  document.documentElement.dataset.liveDwell = "off";
};

test("a new call rolls the live line's words: the old rise out above, the new restart their roll in", () => {
  rollAlone();
  const output = () => container.querySelector("output.cv-thinking")!;
  act(() => root!.render(<Thinking since={0} now={() => 1_000} />));
  // The first words roll nothing in.
  expect(container.querySelector(".cv-roll-out")).toBeNull();
  expect(output().hasAttribute("data-roll")).toBe(false);

  act(() => root!.render(<Thinking since={0} now={() => 1_000} doing="Read App.tsx" doingAt={1} />));
  const first = output();
  let out = container.querySelector(".cv-roll-out")!;
  expect(out.getAttribute("data-text")).toBe("Thinking");
  expect(out.getAttribute("aria-hidden")).toBe("true");
  // The old words are drawn from attributes: the line's text says only the new call.
  expect(out.textContent).toBe("");
  expect(container.querySelector(".cv-worked")?.textContent).toBe("Read App.tsx1s");
  expect(first.getAttribute("data-roll")).toBe("odd");

  act(() => root!.render(<Thinking since={0} now={() => 1_000} doing="ls -la" doingShell doingAt={2} command />));
  out = container.querySelector(".cv-roll-out")!;
  // The action keeps its own span as it leaves.
  expect(out.getAttribute("data-lead")).toBe("Read");
  expect(out.getAttribute("data-text")).toBe(" App.tsx");
  // The same live region, its roll restarted by the swapped keyframes.
  expect(output()).toBe(first);
  expect(first.getAttribute("data-roll")).toBe("even");

  // The same words again (a tick) roll nothing.
  act(() => root!.render(<Thinking since={0} now={() => 2_000} doing="ls -la" doingShell doingAt={2} command />));
  expect(first.getAttribute("data-roll")).toBe("even");
});

// Leo, 2026-11-25: "the sending messages in rapid succession is really bad looking. it's just your tool
// call/thinking glimmer text rapidly flickering up". Words that change within the dwell wait for its end
// and roll once to the latest; words back to what the line shows roll nothing.
test("words that change within the line's dwell roll once, to the latest, at its end", async () => {
  jest.useFakeTimers();
  let clock = 1_000;
  const now = () => clock;
  const line = () => container.querySelector("output.cv-thinking")!;
  const wait = async (ms: number) => {
    clock += ms;
    await act(async () => void jest.advanceTimersByTime(ms));
  };
  try {
    act(() => root!.render(<Thinking since={0} now={now} />));
    act(() => root!.render(<Thinking since={0} now={now} doing="SendMessage" sendTo="tests" />));
    act(() => root!.render(<Thinking since={0} now={now} />));
    act(() => root!.render(<Thinking since={0} now={now} doing="SendMessage" sendTo="docs" />));
    // Held: the line still says Thinking and has rolled nothing.
    expect(line().textContent).toContain("Thinking");
    expect(line().hasAttribute("data-roll")).toBe(false);
    await wait(LINE_DWELL_MS);
    expect(line().textContent).toContain("docs");
    expect(line().getAttribute("data-roll")).toBe("odd");
    // Back to Thinking and away again within the next dwell: the line stays on docs, rolling nothing.
    act(() => root!.render(<Thinking since={0} now={now} />));
    act(() => root!.render(<Thinking since={0} now={now} doing="SendMessage" sendTo="docs" />));
    await wait(LINE_DWELL_MS);
    expect(line().textContent).toContain("docs");
    expect(line().getAttribute("data-roll")).toBe("odd");
  } finally {
    jest.useRealTimers();
  }
});

test("the playful verb's own rotation does not roll the live line", () => {
  act(() =>
    setChatDisplay({
      "agentPane.display.statusVerbs.mode": "custom",
      "agentPane.display.statusVerbs.custom": "Planning, Reading",
    }),
  );
  act(() => root!.render(<Thinking since={0} now={() => 0} />));
  act(() => root!.render(<Thinking since={0} now={() => 2_400} />));
  expect(container.querySelector(".cv-thinking")?.textContent).toContain("Reading");
  expect(container.querySelector(".cv-roll-out")).toBeNull();
});

test("the words back after a retry roll nothing in, and no old words rise again", () => {
  rollAlone();
  act(() => root!.render(<Thinking since={0} now={() => 1_000} />));
  act(() => root!.render(<Thinking since={0} now={() => 1_000} doing="Read App.tsx" doingAt={1} />));
  expect(container.querySelector(".cv-roll-out")).not.toBeNull();
  act(() =>
    root!.render(
      <Thinking
        since={0}
        now={() => 1_000}
        retry={{ attempt: 2, maxRetries: 5, errorStatus: 503 }}
        retryAt={-60_000}
      />,
    ),
  );
  act(() => root!.render(<Thinking since={0} now={() => 1_000} doing="Read App.tsx" doingAt={1} />));
  expect(container.querySelector(".cv-roll-out")).toBeNull();
  expect(container.querySelector("output.cv-thinking")?.hasAttribute("data-roll")).toBe(false);
});

test("no needs-input dot: not while an ask waits, not when it opens under a drawn line, not once answered", () => {
  const at = (waiting?: "permission") =>
    act(() =>
      root!.render(
        <WaitingOnContext.Provider value={waiting}>
          <Thinking since={0} now={() => 1_000} />
        </WaitingOnContext.Provider>,
      ),
    );
  at("permission");
  expect(container.querySelector(".cv-waiting")).not.toBeNull();
  expect(container.querySelector(".cv-needs-input-glyph")).toBeNull();
  at();
  expect(container.querySelector(".cv-needs-input-glyph")).toBeNull();
  at("permission");
  expect(container.querySelector(".cv-needs-input-glyph")).toBeNull();
});

/// A transcript's live line pulse (liveLinePulse.ts) driven by hand: `emit` stands for a chunk the line
/// hears with no draw of its own.
function handPulse(line: Partial<AcpmuxRow>, heard?: number) {
  const listeners = new Set<() => void>();
  let current = { id: "thinking-live", version: 1, at: 0, kind: "thinking", ...line } as AcpmuxRow;
  return {
    line: () => current,
    heard: () => heard,
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    emit(next: Partial<AcpmuxRow>, at?: number) {
      current = { ...current, ...next };
      heard = at ?? heard;
      for (const listener of listeners) listener();
    },
  };
}

// Review of the live line's pulse: the line's frame draws again for its place, long after a chunk the
// pulse already brought; that draw is no new event, so a silent line still reads Waiting.
test("a late draw bringing a key the pulse already heard keeps the time it was heard", () => {
  const T0 = 1_000_000;
  const now = () => T0 + 11_000;
  const pulse = handPulse({ heardKey: "h:2" }, T0 + 1_000);
  const line = (heardKey: string) => (
    <Thinking since={T0 - 60_000} now={now} heardAt={T0} heardKey={heardKey} turnTotal pulse={pulse} />
  );
  act(() => root!.render(line("h:1")));
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Waiting");
  act(() => root!.render(line("h:2")));
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Waiting");
});

test("a late draw bringing a key the pulse already heard does not start its Writing window again", () => {
  jest.useFakeTimers();
  try {
    let clock = 1_000_000;
    const now = () => clock;
    const quietAt = clock - 6_000;
    const pulse = handPulse({ quietKey: "a:1" });
    const line = (quietKey: string) => (
      <Thinking liveState="writing" quietKey={quietKey} quietAt={quietAt} now={now} pulse={pulse} />
    );
    act(() => root!.render(line("a:1")));
    expect(container.querySelector(".cv-worked")?.textContent).not.toContain("Writing");
    act(() => pulse.emit({ quietKey: "a:2" }));
    expect(container.querySelector(".cv-worked")?.textContent).toContain("Writing");
    act(() => {
      clock += WRITING_MS + 300;
      jest.advanceTimersByTime(WRITING_MS + 300);
    });
    expect(container.querySelector(".cv-worked")?.textContent).not.toContain("Writing");
    act(() => root!.render(line("a:2")));
    expect(container.querySelector(".cv-worked")?.textContent).not.toContain("Writing");
  } finally {
    jest.useRealTimers();
  }
});

test("reconnecting replaces a stale Waiting on the model line and hides the fake timer", () => {
  const T0 = 1_000_000;
  const now = () => T0 + 120_000;
  act(() =>
    root!.render(
      <LiveReconnectingContext.Provider value="Reconnecting to cloud-chats-5…">
        <Thinking
          since={T0}
          now={now}
          heardAt={T0}
          heardKey="h:1"
          liveWait={{ kind: "step", step: "Commit test then fix" }}
          turnTotal
        />
      </LiveReconnectingContext.Provider>,
    ),
  );
  const el = container.querySelector(".cv-worked")!;
  expect(el.hasAttribute("data-reconnecting")).toBe(true);
  expect(el.textContent).toContain("Reconnecting to cloud-chats-5");
  expect(el.textContent).not.toContain("Waiting on the model");
  expect(container.querySelector(".cv-worked__time")).toBeNull();
  expect(container.querySelector(".cv-worked__own")).toBeNull();

  act(() =>
    root!.render(
      <LiveReconnectingContext.Provider value="Reconnecting…">
        <Thinking since={T0} now={now} heardAt={T0} heardKey="h:1" turnTotal />
      </LiveReconnectingContext.Provider>,
    ),
  );
  expect(container.querySelector(".cv-worked")?.textContent).toContain("Reconnecting");
  expect(container.querySelector(".cv-worked")?.textContent).not.toContain("Waiting on the model");

  // Waiting on the person still takes precedence over reconnecting.
  act(() =>
    root!.render(
      <WaitingOnContext.Provider value="permission">
        <LiveReconnectingContext.Provider value="Reconnecting to cloud-chats-5…">
          <Thinking since={T0} now={now} heardAt={T0} heardKey="h:1" turnTotal />
        </LiveReconnectingContext.Provider>
      </WaitingOnContext.Provider>,
    ),
  );
  expect(container.querySelector(".cv-worked")?.hasAttribute("data-reconnecting")).toBe(false);
  expect(container.querySelector("[data-waiting='permission']")).not.toBeNull();

  // WorkingFor also replaces its ticking clock with Reconnecting.
  const row: AcpmuxRow = { id: "working", version: 1, at: T0, kind: "working", thinkingNow: true };
  act(() =>
    root!.render(
      <LiveReconnectingContext.Provider value="Reconnecting to cloud-chats-5…">
        <WorkingFor row={row} now={now} />
      </LiveReconnectingContext.Provider>,
    ),
  );
  expect(container.querySelector("[data-reconnecting]")?.textContent).toContain("Reconnecting to cloud-chats-5");
  expect(container.querySelector(".cv-worked__time")).toBeNull();
});

test("under a Working for header, Reconnecting is said once: the header says it, the live line does not", () => {
  const T0 = 1_000_000;
  const now = () => T0 + 120_000;
  const row: AcpmuxRow = { id: "working", version: 1, at: T0, kind: "working", thinkingNow: true };
  act(() =>
    root!.render(
      <LiveReconnectingContext.Provider value="Reconnecting…">
        <WorkingFor row={row} now={now} />
        <Thinking since={T0} now={now} heardAt={T0} heardKey="h:1" turnTotal headed />
      </LiveReconnectingContext.Provider>,
    ),
  );
  expect(container.querySelectorAll("[data-reconnecting]")).toHaveLength(1);
  expect(container.textContent?.match(/Reconnecting/g)).toHaveLength(1);
});

// cmux#74023: the line never says it reconnects when nothing does. A link on its way counts how long it
// has tried; one the app ended says it cannot reach the machine, plainly, with why as its tooltip and
// the time until the app connects it again on its own; no Retry for the person to click.
test("a link on its way counts its time and an ended one counts down to the app's own retry", () => {
  const T0 = 1_000_000;
  act(() =>
    root!.render(
      <LiveReconnectingContext.Provider value="Reconnecting to cloud-chats-11… the connection dropped">
        <LiveLinkProgressContext.Provider value={{ since: Date.now() - 42_400 }}>
          <Thinking since={T0} now={() => T0} heardAt={T0} heardKey="h:1" turnTotal />
        </LiveLinkProgressContext.Provider>
      </LiveReconnectingContext.Provider>,
    ),
  );
  let line = container.querySelector(".cv-worked")!;
  expect(line.hasAttribute("data-reconnecting")).toBe(true);
  expect(line.querySelector(".is-shimmer")).not.toBeNull();
  expect(line.querySelector(".cv-worked__time")?.textContent).toBe("42s");

  act(() =>
    root!.render(
      <LiveReconnectingContext.Provider value="Can't reach cloud-chats-11">
        <LiveLinkProgressContext.Provider
          value={{
            failed: true,
            retryAt: Date.now() + 25_400,
            retryWords: (left) => liveLinkRetryWords(left, translate),
            detail: "The machine's connection isn't ready yet",
          }}
        >
          <Thinking since={T0} now={() => T0} heardAt={T0} heardKey="h:1" turnTotal />
        </LiveLinkProgressContext.Provider>
      </LiveReconnectingContext.Provider>,
    ),
  );
  line = container.querySelector(".cv-worked")!;
  const failed = line.querySelector("[data-link-failed]")!;
  expect(failed.textContent).toContain("Can't reach cloud-chats-11");
  expect(failed.querySelector(".cv-worked__time")?.textContent).toBe("Retrying in 25s");
  // Why it ended is the line's ui/Tooltip (the next test hovers it), not a native title.
  expect(failed.hasAttribute("title")).toBe(false);
  expect(line.querySelector(".is-shimmer")).toBeNull();
  expect(line.querySelector("button")).toBeNull();
});

async function hoverTooltip(target: HTMLElement) {
  const view = dom!.window;
  // ui/Tooltip positions and fades its popup with the page's styles and frame clock.
  const extra: Record<string, unknown> = {
    getComputedStyle: view.getComputedStyle.bind(view),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
  };
  for (const key of Object.keys(extra)) saved.set(key, scope[key]);
  Object.assign(scope, extra);
  await act(async () => {
    for (const type of ["pointerover", "pointerenter", "pointermove"])
      target.dispatchEvent(new view.PointerEvent(type, { bubbles: true, pointerType: "mouse" }));
    for (const type of ["mouseover", "mouseenter", "mousemove"])
      target.dispatchEvent(new view.MouseEvent(type, { bubbles: true }));
    // timeout: a test's wait for the tooltip's open delay; past it the assertion below fails.
    const deadline = Date.now() + 5000;
    while (!view.document.querySelector('[role="tooltip"]') && Date.now() < deadline)
      await new Promise((resolve) => setTimeout(resolve, 0));
  });
  return view.document.querySelector('[role="tooltip"]');
}

test("the wait label names the subagents on hover and the clock gives the turn time", async () => {
  saved.set("cmuxExperiments", globalThis.cmuxExperiments);
  globalThis.cmuxExperiments = { ...globalThis.cmuxExperiments, "live-line-times": "hover" };
  act(() =>
    root!.render(
      <Thinking
        since={0}
        now={() => 5_000}
        waitAt={2_000}
        turnTotal
        liveState="subagents"
        liveAgents={2}
        liveAgentNames={["lint", "tests"]}
      />,
    ),
  );
  const output = container.querySelector<HTMLElement>("output.cv-thinking")!;
  expect(output.textContent).toBe("Waiting on subagents lint and tests");
  expect(container.querySelector(".cv-worked__own")?.getAttribute("title")).toBe("turn 5s");
  expect((await hoverTooltip(output))?.textContent).toBe("lint, tests");
  act(() => root!.render(<Thinking doing="ls" doingShell />));
  expect(container.querySelector("output.cv-thinking")).toBe(output);
  expect(dom!.window.document.querySelector('[role="tooltip"]')).toBeNull();
});

test("an ended link's line says why in its tooltip on hover, and stays the line it was while on its way", async () => {
  const view = dom!.window;
  const T0 = 1_000_000;
  const draw = (progress: LiveLinkProgress) =>
    act(() =>
      root!.render(
        <LiveReconnectingContext.Provider value="Can't reach cloud-chats-11">
          <LiveLinkProgressContext.Provider value={progress}>
            <Thinking since={T0} now={() => T0} heardAt={T0} heardKey="h:1" turnTotal />
          </LiveLinkProgressContext.Provider>
        </LiveReconnectingContext.Provider>,
      ),
    );
  draw({ since: Date.now() - 42_400 });
  const onItsWay = container.querySelector<HTMLElement>("output[data-reconnecting]")!;
  expect(onItsWay).not.toBeNull();
  draw({ failed: true, detail: "The machine's connection isn't ready yet" });
  const failed = container.querySelector<HTMLElement>("output[data-link-failed]")!;
  expect(failed).toBe(onItsWay);
  expect(view.document.querySelector('[role="tooltip"]')).toBeNull();
  const tip = await hoverTooltip(failed);
  expect(tip?.textContent).toBe("The machine's connection isn't ready yet");
  // The one tooltip look: the glass label, as a title tooltip draws.
  expect(tip?.className).toContain("ui-tooltip ui-glass");
  // An ended link with no words from the app has no tooltip; the open one goes at once.
  draw({ failed: true });
  expect(view.document.querySelector('[role="tooltip"]')).toBeNull();
});
