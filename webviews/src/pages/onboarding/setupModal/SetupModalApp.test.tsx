import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import type { PageClient } from "../../shared/pageClient";
import { browserHeaderIcons } from "../browserImportModel";
import { computerUseState, importState, makeItYoursState } from "../fixtures";
import { SetupModalApp } from "./SetupModalApp";
import { SETUP_STEPS, type SetupModalPayload, type SetupModalStepId } from "./types";

afterAll(installDom());

function fixture(classic: boolean): SetupModalPayload {
  return {
    setupModal: true,
    upgradingClassic: classic,
    canSwitchToClassic: classic,
    switchingToClassic: false,
    classicRestoreProgress: null,
    step: "workStyle",
    completedSteps: [],
    completedCount: 0,
    totalSteps: 5,
    isPeekingWorkspace: false,
    launchAtLogin: false,
    mobileQRURL: "",
    mobileQRDataURI: null,
    chromeStyle: "flat",
    textSize: null,
    importer: importState().importer!,
    computerUse: computerUseState().computerUse!,
    makeItYours: makeItYoursState(classic ? "terminal" : "fresh").makeItYours!,
  };
}

async function mount(classic = false, step: SetupModalStepId = "workStyle", onReady?: () => void) {
  const calls: [string, unknown][] = [];
  const client: PageClient = {
    call: async (op, params) => {
      calls.push([op, params]);
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  await act(async () =>
    root.render(<SetupModalApp client={client} initial={{ ...fixture(classic), step }} onReady={onReady} />),
  );
  const click = (selector: string) => act(async () => host.querySelector<HTMLButtonElement>(selector)!.click());
  return {
    host,
    calls,
    click,
    close: async () => {
      await act(async () => root.unmount());
      host.remove();
    },
  };
}

test("selecting a style, continuing and skipping use distinct host actions", async () => {
  const { host, click, calls, close } = await mount();
  try {
    expect(host.querySelector('[aria-pressed="true"]')?.textContent).toContain("Chat");
    expect(host.textContent).not.toContain("switch back to cmux Classic");
    expect([...host.querySelectorAll(".imm-wf-name")].map((el) => el.textContent)).toEqual(["Terminal", "Chat"]);
    const artwork = [...host.querySelectorAll<HTMLImageElement>(".sm-wf-card img")];
    expect(artwork.map((image) => image.src.split("/").pop())).toEqual(["idle-terminal.webp", "composer.webp"]);
    expect(artwork.every((image) => image.alt === "" && !image.draggable)).toBe(true);
    await click(".sm-wf-card");
    expect(calls).toEqual([["cmux.onboarding.makeItYours.workStyle", { value: "terminal" }]]);
    await click(".sm-primary-cta");
    await click(".sm-footer-right .imm-quiet-link");
    await click(".sm-skip-all");
    expect(calls.slice(1).map(([op]) => op)).toEqual([
      "cmux.onboarding.setup.next",
      "cmux.onboarding.setup.skipStep",
      "cmux.onboarding.setup.skipAll",
    ]);
  } finally {
    await close();
  }
});

test("Classic shows the first frame when all three images settle, even if one fails", async () => {
  const proto = Object.getPrototypeOf(document.createElement("img"));
  const original = Object.getOwnPropertyDescriptor(proto, "decode");
  const images = Array.from({ length: 3 }, () => Promise.withResolvers<void>());
  let decoded = 0;
  let ready = 0;
  Object.defineProperty(proto, "decode", { configurable: true, value: () => images[decoded++]!.promise });
  try {
    const { close } = await mount(true, "workStyle", () => {
      ready++;
    });
    try {
      expect(decoded).toBe(3);
      images[0]!.resolve();
      images[1]!.reject(new Error("missing artwork"));
      await act(async () => {});
      expect(ready).toBe(0);
      images[2]!.resolve();
      await act(async () => {});
      expect(ready).toBe(1);
    } finally {
      await close();
    }
  } finally {
    if (original) Object.defineProperty(proto, "decode", original);
    else delete proto.decode;
  }
});

test("Classic welcome separates setup, return and dismiss actions", async () => {
  const { host, click, calls, close } = await mount(true);
  try {
    expect(host.querySelector("h1")?.textContent).toBe("The new cmux");
    expect([...host.querySelectorAll("article h2")].map((el) => el.textContent)).toEqual([
      "Chat or Terminal",
      "Meet Chief",
      "Built-in browser",
    ]);
    expect(host.textContent).toContain("Settings → General → Work style");
    expect(host.querySelector(".sm-rail")).toBeNull();
    // The welcome appears before the setup model has read the saved preference.
    expect(host.textContent).toContain("Chat with an agent right next to your terminal.");
    expect(host.textContent).not.toContain("New workspaces open in");
    expect(host.textContent).toContain("You can switch back to cmux Classic anytime.");
    expect(host.querySelector(".sm-primary-cta")?.textContent).toBe("Set up cmux");
    await click(".sm-primary-cta");
    // Assistive activation has no physical press and still reaches the native confirmation.
    await click(".sm-welcome-return button");
    await click(".sm-welcome-skip");
    await click('[aria-label="Close setup"]');
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
    expect(calls.map(([op]) => op)).toEqual([
      "cmux.onboarding.setup.begin",
      "cmux.onboarding.setup.switchToClassic",
      "cmux.onboarding.setup.close",
      "cmux.onboarding.setup.close",
      "cmux.onboarding.setup.close",
    ]);
  } finally {
    await close();
  }
});

test("Classic requires a deliberate press and release before requesting confirmation", async () => {
  const { host, calls, close } = await mount(true);
  const button = host.querySelector<HTMLButtonElement>(".sm-welcome-return button")!;
  const send = (event: Event, timeStamp: number) =>
    act(async () => {
      Object.defineProperty(event, "timeStamp", { value: timeStamp });
      button.dispatchEvent(event);
    });
  const pointer = (type: string, t: number) =>
    send(new window.PointerEvent(type, { bubbles: true, isPrimary: true, pointerId: 1 }), t);
  try {
    const icon = button.querySelector("svg")!;
    expect(icon.querySelector("path")).not.toBeNull();
    await pointer("pointerdown", 0);
    expect(button.querySelector("svg")).toBe(icon);
    expect(icon.querySelector("circle")).not.toBeNull();
    expect(icon.querySelector("path")).toBeNull();
    await pointer("pointerup", 100);
    expect(icon.querySelector("path")).not.toBeNull();
    await send(new window.MouseEvent("click", { bubbles: true, detail: 1 }), 100);
    await pointer("pointerdown", 200);
    await pointer("pointercancel", 300);
    await pointer("pointerup", 900);
    expect(calls).toEqual([]);

    await pointer("pointerdown", 1000);
    await pointer("pointerup", 1600);
    await send(new window.MouseEvent("click", { bubbles: true, detail: 1 }), 1600);
    expect(calls).toEqual([["cmux.onboarding.setup.switchToClassic", {}]]);
  } finally {
    await close();
  }
});

test("holding Return on Classic waits for release and cancels on focus loss", async () => {
  const { host, calls, close } = await mount(true);
  const button = host.querySelector<HTMLButtonElement>(".sm-welcome-return button")!;
  const key = (type: string, timeStamp: number, repeat = false) =>
    act(async () => {
      const event = new KeyboardEvent(type, { key: "Enter", bubbles: true, cancelable: true, repeat });
      Object.defineProperty(event, "timeStamp", { value: timeStamp });
      button.dispatchEvent(event);
    });
  try {
    await key("keydown", 0);
    await act(async () => {
      window.dispatchEvent(new Event("blur"));
    });
    await key("keyup", 700);
    await key("keydown", 800);
    await key("keydown", 1450, true);
    expect(calls).toEqual([]);
    await key("keyup", 1500);
    expect(calls).toEqual([["cmux.onboarding.setup.switchToClassic", {}]]);
  } finally {
    await close();
  }
});

test("Return starts setup without advancing past work style", async () => {
  const { calls, close } = await mount(true);
  try {
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter" }));
    expect(calls).toEqual([["cmux.onboarding.setup.begin", {}]]);
  } finally {
    await close();
  }
});

for (const { id } of SETUP_STEPS) {
  test(`Skip setup and Close stay available on ${id}`, async () => {
    const { host, click, calls, close } = await mount(false, id);
    try {
      expect(host.querySelector(".sm-main")?.getAttribute("data-step")).toBe(id);
      await click(".sm-skip-all");
      await click('[aria-label="Close setup"]');
      expect(calls.map(([op]) => op)).toEqual(["cmux.onboarding.setup.skipAll", "cmux.onboarding.setup.close"]);
    } finally {
      await close();
    }
  });
}

test("browser header uses the detected app icons once per browser, without profile avatars", async () => {
  const { host, close } = await mount(false, "importData");
  try {
    const rows = [...host.querySelectorAll<HTMLImageElement>(".sm-browser-icon")];
    const icons = [...host.querySelectorAll<HTMLImageElement>(".sm-stage-head .bi-stack-icon")];
    expect(host.querySelector(".sm-stage-title")?.textContent).toBe("Import Browser Data");
    expect(rows).toHaveLength(4);
    expect(icons.map((icon) => icon.style.getPropertyValue("--fan-rot"))).toEqual(["-14deg", "0deg", "14deg"]);
    expect(icons.map((icon) => icon.style.getPropertyValue("--fan-x-hover"))).toEqual(["-34.2px", "0.0px", "34.2px"]);
    expect(icons.map((icon) => icon.src)).toEqual([rows[0]!.src, rows[2]!.src, rows[3]!.src]);
    expect(host.querySelector(".sm-stage-head .bi-icon-stack")?.getAttribute("aria-hidden")).toBe("true");
  } finally {
    await close();
  }
});

test("browser header skips missing and template art and caps the row at four apps", () => {
  const apps = ["A", "B", "C", "D", "E", "F", "G"].map((name) => ({
    kind: "awaiting" as const,
    browserName: name,
    icon: { src: name, template: name === "B" },
  }));
  const missing = { kind: "awaiting" as const, browserName: "Missing" };
  expect(browserHeaderIcons([missing], new Set())).toEqual([]);
  expect(browserHeaderIcons([missing, ...apps], new Set(["D"])).map((icon) => icon.name)).toEqual(["A", "C", "E", "F"]);
});

test("browser import keeps Back and offers Allow Access for Safari", async () => {
  const { host, click, calls, close } = await mount(false, "importData");
  try {
    const footer = host.querySelector(".sm-footer")!;
    expect(footer.querySelector(".sm-footer-left")?.textContent?.trim()).toBe("Back");
    expect(footer.querySelector(".sm-footer-right")?.textContent).toContain("Skip");
    expect(footer.querySelector(".sm-primary-cta")?.textContent).toContain("Import Selected");
    expect(host.textContent).not.toContain("Import from Files");
    expect(host.textContent).not.toContain("Allow via Helper");
    const warning = host.querySelector('.sm-browser-status[data-tone="warn"]');
    expect(warning?.textContent).toBe("Needs Full Disk Access");
    expect(warning?.closest("button")?.querySelector(".sm-row-pill")?.textContent).toBe("Allow Access");
    await act(async () => warning!.closest("button")!.click());
    expect(calls.pop()).toEqual(["cmux.onboarding.import.openFullDiskAccess", {}]);
    await click(".sm-footer-left button");
    expect(calls).toEqual([["cmux.onboarding.setup.back", {}]]);
  } finally {
    await close();
  }
});

test("import options expose checked states and keep folder access separate from history sync", async () => {
  const { host, click, calls, close } = await mount(false, "importData");
  try {
    const options = [...host.querySelectorAll('[role="checkbox"]')];
    const selected = options.filter((option) => option.getAttribute("aria-checked") === "true");
    expect(selected.map((option) => option.textContent)).toEqual(["Bookmarks", "History", "Sign-ins"]);
    expect(options.find((option) => option.textContent === "Open Tabs")?.getAttribute("aria-checked")).toBe("false");
    await click('[role="checkbox"][aria-checked="false"]');
    await click('[role="switch"]');
    await click(".sm-browser-row:last-child button");
    expect(calls).toEqual([
      ["cmux.onboarding.import.toggleKind", { kind: "openTabs" }],
      ["cmux.onboarding.import.toggleKeepInSync", {}],
      ["cmux.onboarding.import.askAccess", { browser: "orbit" }],
    ]);
  } finally {
    await close();
  }
});

test("appearance previews select a window style and hide blur without a background", async () => {
  const { host, click, calls, close } = await mount(false, "makeItYours");
  try {
    const choices = [...host.querySelectorAll<HTMLInputElement>(".sm-window-choice input")];
    expect(choices.map((radio) => radio.value)).toEqual(["flat", "shell", "connected-tab-sheet"]);
    expect(choices.map((radio) => radio.checked)).toEqual([true, false, false]);
    expect(host.querySelectorAll(".sm-window-caption svg")).toHaveLength(1);
    expect(choices[0].closest("label")?.querySelector(".sm-window-caption svg")).toBeTruthy();
    const previews = [...host.querySelectorAll<HTMLImageElement>(".sm-window-choice img")];
    expect(previews.map((image) => image.src.split("/").pop())).toEqual([
      "window-flat.webp",
      "window-shell.webp",
      "window-tab-sheet.webp",
    ]);
    expect(previews.every((image) => image.getAttribute("alt") === "")).toBe(true);
    expect(host.querySelector('[aria-label="Surface blur"]')).toBeNull();
    expect(host.querySelector(".sm-backdrop-name")).toBeNull();
    expect(host.querySelector('.sm-bg-tile-btn[aria-pressed="true"]')?.textContent).toBe("None");
    await click('input[value="shell"]');
    expect(calls).toEqual([["cmux.onboarding.makeItYours.chromeStyle", { value: "shell" }]]);
  } finally {
    await close();
  }
});
