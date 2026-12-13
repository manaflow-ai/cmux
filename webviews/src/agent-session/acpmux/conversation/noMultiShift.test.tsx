// l10n-allow-file: unit test fixtures for transcript fold/composer multi-movement shift regressions.
import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact, teardownDom } from "../../../../test/support/domTeardown";
import { AgentMessageRow } from "./AgentMessageRow";
import { foldMotion, useFold } from "./fold";
import { configureMessageLineLook } from "./messageLineLook";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "CustomEvent",
  "MutationObserver",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
let saved: readonly (readonly [string, boolean, unknown])[] = [];
const origReducedMotion = foldMotion.reducedMotion;

type FakeAnimation = {
  keyframes: Keyframe[];
  duration: number;
  cancelled: boolean;
  onfinish: (() => void) | null;
  oncancel: (() => void) | null;
  finish: () => void;
  cancel: () => void;
};

function setupDom() {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  saved = KEYS.map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    CustomEvent: dom.window.CustomEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  foldMotion.reducedMotion = () => false;
  const animations: FakeAnimation[] = [];
  dom.window.HTMLElement.prototype.animate = function (keyframes, options) {
    const timing = (typeof options === "number" ? { duration: options } : (options ?? {})) as KeyframeAnimationOptions;
    const anim: FakeAnimation = {
      keyframes: keyframes as Keyframe[],
      duration: Number(timing.duration ?? 0),
      cancelled: false,
      onfinish: null,
      oncancel: null,
      finish() {
        this.onfinish?.();
      },
      cancel() {
        this.cancelled = true;
      },
    };
    animations.push(anim);
    return anim as unknown as Animation;
  };
  const host = dom.window.document.getElementById("root")!;
  root = createRoot(host);
  return { host, animations };
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  configureMessageLineLook("single");
  foldMotion.reducedMotion = origReducedMotion;
  const closing = dom?.window;
  dom = undefined;
  if (saved.length) await teardownDom(saved, { window: closing });
  else {
    await settleReact();
    closing?.close();
  }
  saved = [];
});

function FoldProbe({ open, bottomStack }: { open: boolean; bottomStack: boolean }): ReactNode {
  const fold = useFold(open);
  return (
    <div {...(bottomStack ? { "data-bottom-stack-fold": "" } : {})}>
      {fold.present && (
        <div ref={fold.ref} className="cv-fold">
          Body
        </div>
      )}
    </div>
  );
}

describe("disclosure collapse single-step motion", () => {
  test("useFold inside [data-bottom-stack-fold] skips exitLeadMs and shuts in one commit", async () => {
    const { host, animations } = setupDom();
    await act(async () => root!.render(<FoldProbe open={true} bottomStack={true} />));
    expect(host.querySelector(".cv-fold")).not.toBeNull();
    expect(animations).toHaveLength(0);

    await act(async () => root!.render(<FoldProbe open={false} bottomStack={true} />));
    expect(animations).toHaveLength(0);
    expect(host.querySelector(".cv-fold")).toBeNull();
  });

  test("useFold outside [data-bottom-stack-fold] plays exitLeadMs before unmounting", async () => {
    const { host, animations } = setupDom();
    await act(async () => root!.render(<FoldProbe open={true} bottomStack={false} />));
    expect(host.querySelector(".cv-fold")).not.toBeNull();

    await act(async () => root!.render(<FoldProbe open={false} bottomStack={false} />));
    expect(animations).toHaveLength(1);
    expect(animations[0]!.duration).toBeGreaterThan(0);
    expect(host.querySelector(".cv-fold")).not.toBeNull();

    await act(async () => animations[0]!.finish());
    expect(host.querySelector(".cv-fold")).toBeNull();
  });

  test("AgentMessageRow gates data-open and stacked below-preview on collapse.present for a single-commit collapse", async () => {
    const { host, animations } = setupDom();
    configureMessageLineLook("stacked");
    const renderRow = (open: boolean) => (
      <AgentMessageRow
        direction="received"
        icon={<span />}
        sentence={"Received message from \u0000"}
        name="worker-a"
        preview="First line preview"
        label="Message from worker-a"
        open={open}
        onToggle={() => {}}
        animates={() => true}
        body="Full message body"
      />
    );

    await act(async () => root!.render(renderRow(true)));
    const row = host.querySelector(".cv-agentmsg")!;
    expect(row.getAttribute("data-open")).toBe("true");
    expect(host.querySelector(".cv-agentmsg__below")).toBeNull();
    expect(host.querySelector(".cv-fold")).not.toBeNull();

    // Closing starts the exit lead: aria-expanded and chevron flip immediately, while layout-changing
    // data-open and .cv-agentmsg__below hold steady until .cv-fold actually unmounts.
    await act(async () => root!.render(renderRow(false)));
    expect(animations).toHaveLength(1);
    expect(host.querySelector(".cv-agentmsg__toggle")?.getAttribute("aria-expanded")).toBe("false");
    expect(host.querySelector(".cv-rotor")?.classList.contains("is-open")).toBe(false);
    expect(host.querySelector(".cv-fold")).not.toBeNull();
    expect(row.getAttribute("data-open")).toBe("true");
    expect(host.querySelector(".cv-agentmsg__below")).toBeNull();

    // Once the exit lead finishes, .cv-fold unmounts, data-open clears, and .cv-agentmsg__below mounts together.
    await act(async () => animations[0]!.finish());
    expect(host.querySelector(".cv-fold")).toBeNull();
    expect(row.getAttribute("data-open")).toBeNull();
    expect(host.querySelector(".cv-agentmsg__below")?.textContent).toBe("First line preview");
  });
});

describe("VirtualTranscript multi-shift handoff and dock guards", () => {
  const source = readFileSync(new URL("../VirtualTranscript.tsx", import.meta.url), "utf8");
  const dockSource = readFileSync(new URL("../list/listDockMotion.ts", import.meta.url), "utf8");
  const tanStackSource = readFileSync(new URL("../list/TanStackTranscript.tsx", import.meta.url), "utf8");

  test("startBottomStack cancels active rowFlip and rowFlip effect yields to bottomStackFold", () => {
    const startBlock = source.slice(
      source.indexOf("const startBottomStack = useCallback("),
      source.indexOf("const landForReader = useCallback("),
    );
    expect(startBlock).toContain("endRowFlip(rowFlip.current)");
    expect(startBlock).toContain("rowFlip.current = undefined");
    expect(source).toContain("!turnFold.current && !turnEnd.current && !bottomStackFold.current && playRowFlip(");
  });

  test("settleFold settles active dock/transaction motion via freezeGrowthRise before capturing anchor", () => {
    const settleBlock = source.slice(
      source.indexOf("const settleFold = (line: HTMLElement) => {"),
      source.indexOf("const keepFoldRoom = () => {"),
    );
    expect(settleBlock).toContain("hasDockMotion.current()");
    expect(settleBlock).toContain("threadTransaction(rows).active()");
    expect(settleBlock).toContain("freezeGrowthRise.current()");
  });

  test("TanStack disclosure freezes dock motion before stopping follow", () => {
    const freezeBlock = dockSource.slice(
      dockSource.indexOf("const freeze = () => {"),
      dockSource.indexOf("dock.addEventListener(FIELD_GROWTH_EVENT", dockSource.indexOf("const freeze = () => {")),
    );
    expect(freezeBlock.indexOf("takeRoom();")).toBeLessThan(freezeBlock.indexOf("release(false);"));
    expect(freezeBlock).toContain("list?.moveBy(drawnY(rows) - before)");
    expect(tanStackSource).toContain("stack.freeze();\n        stopFollowing();");
  });

  test("TanStack transcript preserves programmatic ownership across rail and touch input boundaries", () => {
    const wheelStart = tanStackSource.indexOf("const onNativeWheel = (event: WheelEvent) => {");
    const wheelEnd = tanStackSource.indexOf("const onPointerDown =", wheelStart);
    const wheelBlock = tanStackSource.slice(wheelStart, wheelEnd);
    expect(wheelBlock.indexOf("if (railOwnsWheel(event)) return;")).toBeGreaterThanOrEqual(0);
    expect(wheelBlock.indexOf("if (railOwnsWheel(event)) return;")).toBeLessThan(
      wheelBlock.indexOf("inputHandlersRef.current.invalidateProgrammaticWrites();"),
    );

    const touchStart = tanStackSource.indexOf("const onTouchStart = () => {");
    const listenerStart = tanStackSource.indexOf('el.addEventListener("wheel", onNativeWheel', touchStart);
    const cleanupStart = tanStackSource.indexOf('el.removeEventListener("wheel", onNativeWheel', listenerStart);
    const listenerBlock = tanStackSource.slice(touchStart, cleanupStart);
    const cleanupBlock = tanStackSource.slice(cleanupStart);
    expect(listenerBlock).toContain("const onTouchMove = () => {");
    expect(listenerBlock).toContain('el.addEventListener("touchstart", onTouchStart');
    expect(listenerBlock).toContain('el.addEventListener("touchmove", onTouchMove');
    expect(cleanupBlock).toContain('el.removeEventListener("touchstart", onTouchStart');
    expect(cleanupBlock).toContain('el.removeEventListener("touchmove", onTouchMove');
  });

  test("giveHeldRoomBack defers while a disclosure fold is active", () => {
    const giveBlock = source.slice(
      source.indexOf("const giveHeldRoomBack = useStableCallback("),
      source.indexOf("const heldRoomTimer = useRef"),
    );
    expect(giveBlock).toContain("foldHolding(foldAnchor.current)");
    expect(giveBlock).toContain("bottomStackFold.current");
  });

  test("leaving tray ghost is tracked in ownClockMoved and take() checks dockTrayRef", () => {
    const takeBlock = source.slice(
      source.indexOf("const take = (interactiveGrowth"),
      source.indexOf("const asksFolding = () =>"),
    );
    expect(takeBlock).toContain("Math.abs(nextTray - dockTrayRef.current) >= 0.5");
    const ownClockBlock = source.slice(
      source.indexOf("const queue = () =>"),
      source.indexOf("let waitedForGrowth = 0;"),
    );
    expect(ownClockBlock).toContain("TRAY_GHOST");
    expect(ownClockBlock).toContain("trayGhostPresent");
  });

  test("cardCleared does not hijack interactive fieldGrowth composer shrinks", () => {
    expect(source).toContain("!fieldGrowthInteractive.current &&");
  });
});
