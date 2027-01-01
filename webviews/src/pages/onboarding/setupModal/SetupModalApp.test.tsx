import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import type { PageClient } from "../../shared/pageClient";
import { browserHeaderIcons } from "../browserImportModel";
import { computerUseState, importState, makeItYoursState } from "../fixtures";
import { SetupModalApp } from "./SetupModalApp";
import { SETUP_STEPS, type SetupModalPayload, type SetupModalStepId } from "./types";

afterAll(installDom());

function fixture(classic: boolean): SetupModalPayload {
  return {
    setupModal: true,
    safariHelperAvailable: true,
    tracksBackdropEdits: true,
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

async function mount(
  classic = false,
  step: SetupModalStepId = "workStyle",
  onReady?: () => void,
  overrides: Partial<SetupModalPayload> = {},
  language = "en",
) {
  const calls: [string, unknown][] = [];
  let publish: (event: unknown) => void = () => {};
  const client: PageClient = {
    call: async (op, params) => {
      calls.push([op, params]);
      return {} as never;
    },
    subscribe: async <E,>(_stream: string, receive: (event: E, seq: number) => void) => {
      let seq = 0;
      publish = (event) => receive(event as E, ++seq);
      return () => {};
    },
    handle: () => () => {},
  };
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  await act(async () =>
    root.render(
      <SetupModalApp
        strings={createStrings(table, [language])}
        client={client}
        initial={{ ...fixture(classic), step, ...overrides }}
        onReady={onReady}
      />,
    ),
  );
  const click = (selector: string) => act(async () => host.querySelector<HTMLButtonElement>(selector)!.click());
  return {
    host,
    calls,
    client,
    emit: (event: unknown) => act(async () => publish(event)),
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
    const [terminal, chat] = host.querySelectorAll<HTMLImageElement>('.sm-wf-preview[aria-hidden="true"] > img');
    expect(terminal.src).toEndWith("idle-terminal.webp");
    expect(chat.src).toEndWith("composer.webp");
    for (const preview of [terminal, chat]) {
      expect(preview.alt).toBe("");
      expect(preview.draggable).toBe(false);
    }
    await click(".sm-wf-card");
    expect(calls).toEqual([["cmux.onboarding.makeItYours.workStyle", { value: "terminal" }]]);
    await click(".sm-primary-cta");
    expect(host.querySelector(".sm-footer-right .imm-quiet-link")).toBeNull();
    await click(".sm-skip-all");
    expect(calls.slice(1).map(([op]) => op)).toEqual(["cmux.onboarding.setup.next", "cmux.onboarding.setup.skipAll"]);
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
    expect(host.querySelector(".sm-primary-cta")?.textContent).toBe("Continue");
    await click(".sm-primary-cta");
    // Assistive activation has no physical press and still reaches the native confirmation.
    await click(".sm-welcome-return button");
    await click('[aria-label="Close setup"]');
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
    expect(calls.map(([op]) => op)).toEqual([
      "cmux.onboarding.setup.close",
      "cmux.onboarding.setup.switchToClassic",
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

test("Return dismisses the Classic welcome instead of forcing the setup modal", async () => {
  const { calls, close } = await mount(true);
  try {
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter" }));
    expect(calls).toEqual([["cmux.onboarding.setup.close", {}]]);
  } finally {
    await close();
  }
});

for (const { id } of SETUP_STEPS) {
  test(`Skip setup and Close stay available and Preview follows the step on ${id}`, async () => {
    const { host, click, calls, close } = await mount(false, id);
    try {
      expect(host.querySelector(".sm-main")?.getAttribute("data-step")).toBe(id);
      expect(host.querySelector(".sm-preview-btn") !== null).toBe(id === "makeItYours");
      await click(".sm-skip-all");
      await click('[aria-label="Close setup"]');
      expect(calls.map(([op]) => op)).toEqual(["cmux.onboarding.setup.skipAll", "cmux.onboarding.setup.close"]);
    } finally {
      await close();
    }
  });
}

test("a cold browser scan reserves the icon stack and four rows, with Skip setup available", async () => {
  const ready = { ...fixture(false), step: "importData" as const };
  const importer = { ...ready.importer, rows: [], editable: false };
  const { host, emit, click, calls, close } = await mount(false, "importData", undefined, {
    importer: { ...importer, phase: "idle" },
  });
  try {
    const placeholder = host.querySelector("output.sm-browser-list");
    expect(placeholder?.querySelectorAll(".sm-browser-row")).toHaveLength(4);
    expect(host.querySelectorAll(".bi-stack-placeholder")).toHaveLength(3);
    expect(host.querySelector(".sm-import-empty")).toBeNull();
    await emit({ ...ready, importer: { ...importer, phase: "detecting" } });
    expect(host.querySelector("output.sm-browser-list")).toBe(placeholder);
    expect(host.querySelector(".sm-primary-cta:disabled")).toBeTruthy();
    await click(".sm-skip-all");
    expect(calls).toEqual([["cmux.onboarding.setup.skipAll", {}]]);
    await emit({ ...ready, importer: { ...importer, phase: "ready", editable: true } });
    expect(host.querySelector(".sm-import-empty")).toBeTruthy();
    expect(host.querySelector(".ui-skeleton")).toBeNull();
    expect(host.querySelector(".sm-primary-cta:enabled")).toBeTruthy();
  } finally {
    await close();
  }
});

test("permission rechecks keep the same browser rows, scroll viewport and selected profiles", async () => {
  const ready = { ...fixture(false), step: "importData" as const };
  const { host, emit, calls, close } = await mount(false, "importData");
  try {
    const viewport = host.querySelector(".sm-browser-list .sm-import-viewport");
    const selected = host.querySelector('.sm-browser-row[data-checked="true"]');
    expect(selected).toBeTruthy();
    await emit({ ...ready, importer: { ...ready.importer, phase: "detecting", editable: false } });
    expect(host.querySelector(".sm-browser-list .sm-import-viewport")).toBe(viewport);
    expect(host.querySelector('.sm-browser-row[data-checked="true"]')).toBe(selected);
    expect(host.querySelector(".ui-skeleton")).toBeNull();
    expect(host.querySelector(".sm-browser-row-btn:enabled")).toBeNull();
    window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter" }));
    expect(calls).toEqual([]);
    await emit(ready);
    expect(host.querySelector(".sm-browser-list .sm-import-viewport")).toBe(viewport);
    expect(host.querySelector(".sm-browser-row-btn:enabled")).toBeTruthy();
    expect(host.querySelector(".sm-primary-cta:enabled")).toBeTruthy();
  } finally {
    await close();
  }
});

test("the iOS step keeps the download address visible even if the host cannot generate a QR code", async () => {
  const mobileQRURL = "https://apps.apple.com/us/app/cmux/id6783338052";
  const mobileQRDataURI = "data:image/png;base64,AA==";
  const { host, emit, close } = await mount(false, "mobileQR", undefined, { mobileQRURL, mobileQRDataURI });
  try {
    const code = host.querySelector<HTMLImageElement>(".sm-qr-img");
    expect(code?.src).toBe(mobileQRDataURI);
    expect(code?.alt).toContain(mobileQRURL);
    await emit({ ...fixture(false), step: "mobileQR", mobileQRURL, mobileQRDataURI: null });
    expect(host.querySelector(".imm-mobile-qr-plate")).toBeNull();
    expect(host.querySelector(".imm-mobile-url")?.textContent).toBe("cmux.com/ios");
  } finally {
    await close();
  }
});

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

test("a browser grant keeps the original icon slots and browser order across steps", async () => {
  const ready = { ...fixture(false), step: "importData" as const };
  const { host, emit, close } = await mount(false, "importData");
  try {
    const sources = (selector: string) => [...host.querySelectorAll<HTMLImageElement>(selector)].map((img) => img.src);
    const icons = sources(".sm-stage-head .bi-stack-icon");
    const rows = sources(".sm-browser-icon");
    const before = ready.importer.rows;
    const reordered = { ...ready.importer, rows: [...before.slice(2), ...before.slice(0, 2)] };
    await emit({ ...ready, importer: reordered });
    expect(sources(".sm-stage-head .bi-stack-icon")).toEqual(icons);
    expect(sources(".sm-browser-icon")).toEqual(rows);
    await emit({ ...ready, importer: reordered, step: "makeItYours" });
    await emit({ ...ready, importer: reordered });
    expect(sources(".sm-stage-head .bi-stack-icon")).toEqual(icons);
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

test("the rail keeps step numbers when returning to completed steps", async () => {
  const { host, click, close } = await mount(false, "permissions", undefined, {
    completedSteps: ["workStyle", "permissions"],
    completedCount: 2,
  });
  try {
    const numbers = () => [...host.querySelectorAll(".sm-rail-badge")].map((badge) => badge.textContent);
    expect(numbers()).toEqual(["1", "2", "3", "4", "5"]);
    expect(host.querySelector('[aria-current="step"] .sm-rail-badge')?.textContent).toBe("5");
    await click(".sm-rail-item:first-child");
    expect(numbers()).toEqual(["1", "2", "3", "4", "5"]);
    expect(host.querySelector('[aria-current="step"] .sm-rail-badge')?.textContent).toBe("1");
  } finally {
    await close();
  }
});

test("without a compatible Safari helper the row cannot ask for app access", async () => {
  const { host, calls, close } = await mount(false, "importData", undefined, { safariHelperAvailable: false });
  try {
    const status = host.querySelector('.sm-browser-status[data-tone="muted"]');
    expect(status?.textContent).toContain("Safari import is unavailable");
    const button = status?.closest("button");
    expect(button?.disabled).toBe(true);
    expect(button?.textContent).not.toContain("Allow Access");
    expect(calls).toEqual([]);
  } finally {
    await close();
  }
});

test("a refused setup step keeps the Terminal choice and lets the same step be tried again", async () => {
  const { host, client, click, calls, emit, close } = await mount();
  const customize = ".sm-rail-item:nth-child(2)";
  const step = () => host.querySelector(".sm-main")?.getAttribute("data-step");
  try {
    await click(".sm-wf-card");
    const setup = fixture(false);
    await emit({ ...setup, makeItYours: { ...setup.makeItYours, workStyle: "terminal" } });

    const call = client.call;
    client.call = async (op, params) => {
      calls.push([op, params]);
      throw new Error("setup unavailable");
    };
    // A fast refusal between mouse down and click must not send the request twice.
    await act(async () => {
      host.querySelector(customize)!.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true }));
    });
    await click(customize);
    expect(step()).toBe("workStyle");
    expect(host.querySelector('.sm-wf-card[aria-pressed="true"]')?.textContent).toContain("Terminal");
    expect(calls).toEqual([
      ["cmux.onboarding.makeItYours.workStyle", { value: "terminal" }],
      ["cmux.onboarding.setup.selectStep", { step: "makeItYours" }],
    ]);

    client.call = call;
    await click(customize);
    expect(step()).toBe("makeItYours");
    await emit({ ...setup, step: "makeItYours" });
    await click(".sm-skip-all");
    expect(calls.slice(2)).toEqual([
      ["cmux.onboarding.setup.selectStep", { step: "makeItYours" }],
      ["cmux.onboarding.setup.skipAll", {}],
    ]);
  } finally {
    await close();
  }
});

test("a late refusal cannot undo a newer visit to the same setup step", async () => {
  const { host, client, click, close } = await mount();
  const first = Promise.withResolvers<never>();
  try {
    const call = client.call;
    client.call = () => first.promise;
    await click(".sm-rail-item:nth-child(2)");
    client.call = call;
    await click(".sm-rail-item:nth-child(5)");
    await click(".sm-rail-item:nth-child(2)");
    await act(async () => first.reject(new Error("old step unavailable")));
    expect(host.querySelector(".sm-main")?.getAttribute("data-step")).toBe("makeItYours");
  } finally {
    await close();
  }
});

test("the footer follows the visible step while the host is still on browser import", async () => {
  const { host, click, close } = await mount(false, "importData");
  const label = () => host.querySelector(".sm-primary-cta > span")?.textContent;
  try {
    expect(label()).toBe("Import Selected");
    await click(".sm-rail-item:nth-child(2)");
    expect(label()).toBe("Continue");
    await click(".sm-rail-item:nth-child(5)");
    expect(label()).toBe("Done");
  } finally {
    await close();
  }
});

test("Safari requires an affirmative helper capability and the standard Safari source", async () => {
  const state = fixture(false);
  const { host, calls, close, emit } = await mount(false, "importData", undefined, {
    safariHelperAvailable: undefined,
  });
  try {
    expect(host.textContent).toContain("Safari import is unavailable");
    const rows = state.importer.rows.map((row) =>
      row.kind === "profile" && row.needsFullDiskAccess ? { ...row, browser: "safariTechnologyPreview" } : row,
    );
    await emit({ ...state, step: "importData", importer: { ...state.importer, rows } });
    expect(host.textContent).toContain("Safari import is unavailable");
    expect(calls.some(([message]) => message === "cmux.onboarding.import.openFullDiskAccess")).toBe(false);
  } finally {
    await close();
  }
});

test("browser import keeps Back and offers Allow Access for Safari", async () => {
  const { host, click, calls, close } = await mount(false, "importData");
  try {
    const footer = host.querySelector(".sm-footer")!;
    expect(footer.querySelector(".sm-footer-left")?.textContent?.trim()).toBe("Back");
    expect(footer.textContent).not.toContain("Skip");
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

test("setup shows a discovered browser before and after folder access", async () => {
  const state = { ...fixture(false), step: "importData" as const };
  const browser = "found.fixturefork";
  const awaiting = { kind: "awaiting" as const, browser, browserName: "FixtureFork", icon: null };
  const importer = { ...state.importer, rows: [awaiting] };
  const { host, click, calls, emit, close } = await mount(false, "importData", undefined, { importer });
  try {
    expect(host.querySelectorAll(".sm-browser-row")).toHaveLength(1);
    await click('[aria-label="Allow Access to FixtureFork folder"]');
    expect(calls).toEqual([["cmux.onboarding.import.askAccess", { browser }]]);
    const source = state.importer.rows.find((row) => row.kind === "profile")!;
    const profile = { ...source, browser, browserName: "FixtureFork", id: browser + "/Default", profileName: "Work" };
    await emit({ ...state, importer: { ...importer, rows: [profile] } });
    expect(host.querySelectorAll(".sm-browser-row")).toHaveLength(1);
    expect(host.querySelector(".sm-browser-row")?.textContent).toContain("Work");
    await click(".sm-browser-row-btn");
    expect(calls.at(-1)).toEqual(["cmux.onboarding.import.toggleProfile", { id: profile.id }]);
  } finally {
    await close();
  }
});

test("Allow Access makes one request and keeps the browser list in place", async () => {
  const { host, click, calls, emit, close } = await mount(false, "importData");
  try {
    const list = host.querySelector(".sm-import-viewport");
    const row = '[aria-label="Allow Access to Orbit folder"]';
    await click(row);
    expect(calls).toEqual([["cmux.onboarding.import.askAccess", { browser: "orbit" }]]);
    const state = { ...fixture(false), step: "importData" as const };
    await emit({ ...state, importer: { ...state.importer, editable: false } });
    expect(host.querySelector(".sm-import-viewport")).toBe(list);
    await emit(state);
    expect(host.querySelector(".sm-import-viewport")).toBe(list);
    expect(host.querySelector(row + ":enabled")).toBeTruthy();
    expect(calls).toHaveLength(1);
  } finally {
    await close();
  }
});

test("the Settings switch mirrors history sync and locks during import", async () => {
  const { host, click, calls, emit, close } = await mount(false, "importData");
  try {
    const selector = '.sm-sync-row .ui-switch[role="switch"]';
    const toggle = host.querySelector<HTMLButtonElement>(selector)!;
    expect(toggle.getAttribute("aria-checked")).toBe("true");
    expect(toggle.getAttribute("aria-labelledby")).toBe("sm-sync-label");
    await click(selector);
    const state = { ...fixture(false), step: "importData" as const };
    await emit({ ...state, importer: { ...state.importer, keepsHistoryInSync: false, editable: false } });
    expect(toggle.getAttribute("aria-checked")).toBe("false");
    expect(toggle.disabled).toBe(true);
    await click(selector);
    expect(calls).toEqual([["cmux.onboarding.import.toggleKeepInSync", {}]]);
  } finally {
    await close();
  }
});

test("import options expose checked states and keep folder access separate from history sync", async () => {
  const { host, click, calls, close } = await mount(false, "importData");
  try {
    const selected = [...host.querySelectorAll(".sm-kind-chip input:checked")];
    expect(selected.map((option) => option.closest("label")?.textContent)).toEqual([
      "Bookmarks",
      "History",
      "Sign-ins",
    ]);
    const unchecked = ".sm-kind-chip:has(input:not(:checked))";
    expect(host.querySelector(unchecked)?.textContent).toBe("Open Tabs");
    await click(unchecked);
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

test("work style explains both shortcuts once and marks the current choice", async () => {
  const { host, close } = await mount(false, "workStyle", undefined, {}, "ja");
  try {
    expect(host.querySelector("#sm-step-title")?.textContent).toBe(table.ja["onboarding.setup.work.title"]);
    for (const shortcut of ["⌘N", "⌘T"]) {
      expect(host.querySelector(".sm-body")?.textContent?.split(shortcut)).toHaveLength(2);
    }
    expect(host.querySelector(".sm-wf-card[aria-pressed=true] .imm-wf-name svg")).toBeTruthy();
    expect(host.querySelector(".sm-wf-card[aria-pressed=false] .imm-wf-name svg")).toBeNull();
  } finally {
    await close();
  }
});

test("Preview sits before Continue and Back to setup returns to Customize cmux", async () => {
  const { host, calls, click, emit, close } = await mount(false, "makeItYours");
  const current = { ...fixture(false), step: "makeItYours" };
  try {
    expect(host.querySelector(".sm-footer-right .sm-preview-btn")?.textContent).toBe("Preview");
    expect(host.querySelector(".sm-preview-btn + .sm-primary-cta")).toBeTruthy();
    await click(".sm-preview-btn");
    await emit({ ...current, isPeekingWorkspace: true });
    expect(host.querySelector(".sm-dialog")).toBeNull();
    await click(".sm-peek-btn");
    await emit(current);
    expect(host.querySelector(".sm-peek-wrap")).toBeNull();
    expect(host.querySelector<HTMLElement>(".sm-main")?.dataset.step).toBe("makeItYours");
    expect(calls).toEqual([
      ["cmux.onboarding.setup.togglePeek", { peeking: true }],
      ["cmux.onboarding.setup.togglePeek", { peeking: false }],
    ]);
  } finally {
    await close();
  }
});

test("the appearance preview hint and the window style group follow the selected language", async () => {
  const { host, calls, close } = await mount(false, "makeItYours", undefined, {}, "de");
  try {
    expect(host.querySelector("#sm-step-title")?.textContent).toBe(table.de["onboarding.setup.appearance.title"]);
    expect(host.querySelector('[aria-current="step"] .sm-rail-item-title')?.textContent).toBe(
      table.de["onboarding.setup.appearance.title"],
    );
    expect(host.textContent).toContain(table.de["onboarding.setup.appearance.peek"]);
    expect(host.querySelector(".sm-preview-btn")?.textContent).toBe(table.de["onboarding.imm.yours.preview"]);
    expect(host.querySelector(".sm-window-options")?.getAttribute("aria-label")).toBe(
      table.de["onboarding.imm.yours.windowStyle"],
    );
    expect(calls).toEqual([]);
  } finally {
    await close();
  }
});

test("density starts at Default unless Settings supplied a choice and never writes on open", async () => {
  for (const [saved, selected] of [
    ["", "cozy"],
    ["cozy", "cozy"],
    ["compact", "compact"],
    ["comfortable", "comfortable"],
    ["ultraCompact", "ultraCompact"],
    ["spacious", "spacious"],
  ] as const) {
    const makeItYours = { ...fixture(false).makeItYours, density: saved };
    const { host, calls, close } = await mount(false, "makeItYours", undefined, { makeItYours });
    try {
      expect(host.querySelector<HTMLInputElement>(".sm-segments input:checked")?.value).toBe(selected);
      expect(host.querySelector('input[value="cozy"]')?.closest("label")?.textContent).toBe("Default");
      expect(calls).toEqual([]);
    } finally {
      await close();
    }
  }
});

test("window choices describe the layout and send the selected style", async () => {
  const { host, click, calls, close } = await mount(false, "makeItYours");
  try {
    expect(host.querySelector("#sm-step-title")?.textContent).toBe("Customize cmux");
    expect(host.querySelector('[aria-current="step"] .sm-rail-item-title')?.textContent).toBe("Customize cmux");
    const choices = [...host.querySelectorAll<HTMLInputElement>(".sm-window-choice input")];
    expect(choices.map((radio) => radio.value)).toEqual(["flat", "shell", "connected-tab-sheet"]);
    expect(choices.map((radio) => radio.checked)).toEqual([true, false, false]);
    expect(
      choices.map((radio) => radio.labels?.[0].querySelector<HTMLElement>(".sm-window-preview")?.dataset.style),
    ).toEqual(choices.map((radio) => radio.value));
    expect(host.querySelectorAll(".sm-window-caption svg")).toHaveLength(1);
    expect(choices[0].closest("label")?.querySelector(".sm-window-caption svg")).toBeTruthy();
    await click('input[value="shell"]');
    expect(choices.map((radio) => radio.checked)).toEqual([false, true, false]);
    expect(choices[1].closest("label")?.querySelector(".sm-window-caption svg")).toBeTruthy();
    expect(calls).toEqual([["cmux.onboarding.makeItYours.chromeStyle", { value: "shell" }]]);
  } finally {
    await close();
  }
});

test("rapid appearance edits stay visible across partial, delayed and combined updates", async () => {
  const { host, click, emit, calls, close } = await mount(false, "makeItYours");
  const points = () => host.querySelector("output")?.textContent;
  const larger = '[aria-label="Larger text size"]';
  try {
    await click('input[value="shell"]');
    await click('input[value="connected-tab-sheet"]');
    await click('input[value="comfortable"]');
    expect(host.querySelector('input[value="comfortable"]:checked')).toBeTruthy();
    expect(host.querySelectorAll('.sm-window-preview[data-density="comfortable"]')).toHaveLength(3);
    expect(points()).toBe("15 pt");
    await click(larger);
    await click(larger);
    expect(calls.slice(-2).map(([, params]) => params)).toEqual([{ value: 16 }, { value: 17 }]);
    expect(points()).toBe("17 pt");
    expect(host.querySelector(larger + ":disabled")).toBeNull();

    // An older full snapshot and an intermediate size must not overwrite the last click.
    await emit({ ...fixture(false), step: "makeItYours", chromeStyle: "shell" });
    await emit({ setupAppearance: { chromeStyle: "connected-tab-sheet", density: "comfortable", textSize: 16 } });
    expect(host.querySelector('input[value="connected-tab-sheet"]:checked')).toBeTruthy();
    expect(points()).toBe("17 pt");
    await emit({ setupAppearance: { chromeStyle: "connected-tab-sheet", density: "comfortable", textSize: 17 } });
    expect(host.querySelectorAll(".sm-bg-tile").length).toBeGreaterThan(1);
    await emit({ ...fixture(false), step: "makeItYours" });
    expect(host.querySelector('input[value="flat"]:checked')).toBeTruthy();
    expect(host.querySelector('input[value="cozy"]:checked')).toBeTruthy();
    expect(points()).toBe("14 pt");
  } finally {
    await close();
  }
});

test("rejecting a click rolls back only that edit, even with other writes still pending", async () => {
  const { host, click, client, emit, close } = await mount(false, "makeItYours");
  const reject: (() => void)[] = [];
  client.call = () => new Promise<never>((_, fail) => reject.push(() => fail(new Error("refused"))));
  try {
    await click('input[value="shell"]');
    await click('input[value="connected-tab-sheet"]');
    await click('input[value="compact"]');
    await click('[aria-label="Larger text size"]');
    expect(host.querySelector("output")?.textContent).toBe("14 pt");
    await act(async () => reject[1]());
    expect(host.querySelector('input[value="shell"]:checked')).toBeTruthy();
    await emit({ setupAppearance: { chromeStyle: "shell", density: "compact", textSize: null } });
    await act(async () => reject[3]());
    expect(host.querySelector("output")?.textContent).toBe("13 pt");
    expect(host.querySelector('input[value="compact"]:checked')).toBeTruthy();
  } finally {
    await close();
  }
});

test("the first matching value cannot acknowledge a later click back to that value", async () => {
  const { host, click, emit, client, close } = await mount(false, "makeItYours");
  const ids: string[] = [];
  client.call = async (_op, _params, options) => {
    ids.push(options!.opid!);
    return {} as never;
  };
  try {
    await click('input[value="shell"]');
    await click('input[value="flat"]');
    await click('input[value="shell"]');
    expect(new Set(ids).size).toBe(3);
    const echo = (index: number, chromeStyle: string) =>
      emit({ setupAppearance: { appearanceOpID: ids[index], chromeStyle, density: "cozy", textSize: null } });
    await echo(0, "shell");
    await echo(1, "flat");
    expect(host.querySelector('input[value="shell"]:checked')).toBeTruthy();
    await echo(2, "shell");
    await emit({ ...fixture(false), step: "makeItYours", appearanceOpID: ids[2] });
    expect(host.querySelector('input[value="flat"]:checked')).toBeTruthy();
  } finally {
    await close();
  }
});

test("the three previews and background label change only after selection", async () => {
  const { host, click, calls, emit, close } = await mount(false, "makeItYours");
  try {
    const tile = 'input[value="van-gogh-starry-night"]';
    const radio = host.querySelector<HTMLInputElement>(tile)!;
    expect(host.querySelector('[aria-label="Surface blur"]')).toBeNull();
    expect(host.querySelector(".sm-backdrop-name")?.textContent).toBe("None");
    await act(async () => {
      radio.dispatchEvent(new window.MouseEvent("mouseover", { bubbles: true }));
      radio.focus();
    });
    expect(host.querySelector(".sm-window-art")).toBeNull();
    expect(host.querySelector(".sm-backdrop-name")?.textContent).toBe("None");
    expect(host.querySelector('input[value="none"]:checked')).toBeTruthy();
    expect(calls).toEqual([]);
    await act(async () => radio.blur());
    expect(host.querySelector(".sm-window-art")).toBeNull();
    await click(tile);
    expect(calls).toEqual([["cmux.onboarding.makeItYours.background", { id: "van-gogh-starry-night" }]]);
    const ready = fixture(false);
    await emit({
      ...ready,
      step: "makeItYours",
      makeItYours: { ...ready.makeItYours, background: "van-gogh-starry-night" },
    });
    const none = host.querySelector<HTMLInputElement>('input[name="Background"][value="none"]')!;
    await act(async () => {
      none.dispatchEvent(new window.MouseEvent("mouseover", { bubbles: true }));
      none.focus();
    });
    expect(host.querySelectorAll(".sm-window-art")).toHaveLength(3);
    expect(host.querySelector(".sm-backdrop-name")?.textContent).toBe("The Starry Night");
    expect(calls).toHaveLength(1);
  } finally {
    await close();
  }
});

test("a chosen background exposes blur, and None clears it", async () => {
  const { host, click, calls, close } = await mount(false, "makeItYours", undefined, {
    makeItYours: makeItYoursState("picked").makeItYours!,
  });
  try {
    expect(host.querySelector('[aria-label="Surface blur"] input:checked')?.getAttribute("value")).toBe("frosted");
    expect(host.querySelectorAll(".sm-bg-check")).toHaveLength(1);
    await click('input[value="glass"]');
    await click('input[name="Background"][value="none"]');
    expect(calls).toEqual([
      ["cmux.onboarding.makeItYours.material", { value: "glass" }],
      ["cmux.onboarding.makeItYours.background", { id: null }],
    ]);
  } finally {
    await close();
  }
});

test("the setup type size follows the rail immediately across the 13 to 14 pt boundary", async () => {
  const { host, click, emit, close } = await mount(false, "makeItYours", undefined, { textSize: 13 });
  const bodySize = () => host.querySelector<HTMLElement>(".sm-scrim")?.style.getPropertyValue("--text-body");
  try {
    expect(bodySize()).toBe("13px");
    await click('[aria-label="Larger text size"]');
    expect(host.querySelector("output")?.textContent).toBe("14 pt");
    expect(bodySize()).toBe("14px");
    await emit({ setupAppearance: { chromeStyle: "flat", density: "cozy", textSize: null } });
    expect(bodySize()).toBe("14px");
    await click(".sm-rail-item:first-child");
    expect(bodySize()).toBe("14px");
    await emit({ setupAppearance: { chromeStyle: "flat", density: "compact", textSize: null } });
    expect(bodySize()).toBe("13px");
  } finally {
    await close();
  }
});

test("dragging updates the workspace and setup before release, once per change", async () => {
  const { host, calls, emit, close } = await mount(false, "makeItYours");
  const track = host.querySelector<HTMLElement>(".ui-size-rail-track")!;
  const body = host.querySelector<HTMLElement>(".sm-scrim")!;
  let captured: number | undefined;
  track.setPointerCapture = (id) => {
    captured = id;
  };
  track.hasPointerCapture = (id) => captured === id;
  track.getBoundingClientRect = () => new window.DOMRect(100, 0, 110, 32);
  const pointer = (type: string, clientX: number) =>
    act(async () => {
      track.dispatchEvent(new window.PointerEvent(type, { bubbles: true, isPrimary: true, pointerId: 1, clientX }));
    });
  try {
    await pointer("pointerdown", 145);
    expect(calls).toHaveLength(0);
    await pointer("pointermove", 155);
    expect(body.style.getPropertyValue("--text-body")).toBe("15px");
    await pointer("pointermove", 158);
    await pointer("pointermove", 165);
    expect(calls).toEqual([
      ["cmux.onboarding.makeItYours.textSize", { value: 15 }],
      ["cmux.onboarding.makeItYours.textSize", { value: 16 }],
    ]);
    await emit({ setupAppearance: { chromeStyle: "flat", density: "cozy", textSize: 15 } });
    expect(body.style.getPropertyValue("--text-body")).toBe("16px");
    await pointer("pointerup", 165);
    captured = undefined;
    await pointer("lostpointercapture", 165);
    await pointer("pointermove", 195);
    expect(host.querySelector("output")?.textContent).toBe("16 pt");
    expect(calls).toHaveLength(2);
  } finally {
    await close();
  }
});

test("14 pt stays at the same stop across all three densities, without a text-size write", async () => {
  const { host, click, calls, close } = await mount(false, "makeItYours", undefined, { textSize: 14 });
  try {
    const thumb = host.querySelector<HTMLElement>(".ui-size-rail-thumb")!;
    const initial = thumb.style.left;
    expect(initial).not.toBe("");
    for (const density of ["compact", "cozy", "comfortable"]) {
      await click(`input[value="${density}"]`);
      expect(host.querySelector("output")?.textContent).toBe("14 pt");
      expect(thumb.style.left).toBe(initial);
      expect(host.querySelector('[aria-label="Smaller text size"]:disabled')).toBeNull();
    }
    expect(calls.map(([op]) => op)).toEqual(Array(3).fill("cmux.onboarding.makeItYours.density"));
  } finally {
    await close();
  }
});

test("both A buttons keep stepping by one point across the entire supported range", async () => {
  const { host, click, calls, close } = await mount(false, "makeItYours", undefined, { textSize: 10 });
  try {
    const smaller = '[aria-label="Smaller text size"]';
    const larger = '[aria-label="Larger text size"]';
    expect(host.querySelector(smaller + ":disabled")).toBeTruthy();
    for (let size = 11; size <= 20; size++) {
      await click(larger);
      expect(host.querySelector("output")?.textContent).toBe(`${size} pt`);
      expect(calls.at(-1)).toEqual(["cmux.onboarding.makeItYours.textSize", { value: size === 14 ? null : size }]);
    }
    expect(host.querySelector(larger + ":disabled")).toBeTruthy();
    for (let size = 19; size >= 10; size--) {
      await click(smaller);
      expect(host.querySelector("output")?.textContent).toBe(`${size} pt`);
    }
    expect(calls).toHaveLength(20);
  } finally {
    await close();
  }
});

test("a fractional saved size steps to the adjacent whole points", async () => {
  const { host, click, calls, close } = await mount(false, "makeItYours", undefined, { textSize: 16.5 });
  try {
    expect(host.querySelector("output")?.textContent).toBe("16.5 pt");
    expect(host.querySelector("[data-text-size]:checked")).toBeNull();
    await click('[aria-label="Smaller text size"]');
    await click('[aria-label="Larger text size"]');
    expect(calls).toEqual([
      ["cmux.onboarding.makeItYours.textSize", { value: 16 }],
      ["cmux.onboarding.makeItYours.textSize", { value: 17 }],
    ]);
  } finally {
    await close();
  }
});

test("Return continues after selecting a window style", async () => {
  const { click, calls, close } = await mount(false, "makeItYours");
  try {
    await click('input[value="shell"]');
    expect(document.activeElement?.getAttribute("value")).toBe("shell");
    await act(async () => {
      window.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter" }));
    });
    expect(calls.map(([op]) => op)).toEqual(["cmux.onboarding.makeItYours.chromeStyle", "cmux.onboarding.setup.next"]);
  } finally {
    await close();
  }
});

test("Return continues once from a selected work style or current step and leaves other actions alone", async () => {
  const { host, calls, close } = await mount();
  try {
    const enter = (selector: string, repeat = false) => {
      const target = host.querySelector<HTMLElement>(selector)!;
      target.focus();
      target.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true, repeat }));
    };
    enter('.sm-wf-card[aria-pressed="true"]');
    enter('.sm-wf-card[aria-pressed="true"]', true);
    enter('.sm-rail-item[aria-current="step"]');
    enter(".sm-rail-item:not([aria-current])");
    enter('.sm-wf-card[aria-pressed="false"]');
    enter(".sm-skip-all");
    expect(calls.map(([op]) => op)).toEqual(["cmux.onboarding.setup.next", "cmux.onboarding.setup.next"]);
  } finally {
    await close();
  }
});

test("password confirmation needs an explicit choice and shows no default Return shortcut", async () => {
  const { host, calls, close } = await mount(false, "importData", undefined, {
    importer: importState("consent").importer!,
  });
  try {
    expect(host.querySelector(".sm-primary-cta")?.textContent).toBe("Begin Importing");
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter" }));
    expect(calls).toHaveLength(0);
  } finally {
    await close();
  }
});

test("consecutive Returns move past the rail step that previously held focus", async () => {
  const { host, calls, emit, close } = await mount(false, "importData");
  try {
    const rail = host.querySelector<HTMLButtonElement>('.sm-rail-item[aria-current="step"]')!;
    rail.focus();
    const enter = () =>
      document.activeElement!.dispatchEvent(
        new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }),
      );
    enter();
    await emit({ ...fixture(false), step: "mobileQR" });
    expect(document.activeElement).toBe(host.querySelector(".sm-dialog"));
    enter();
    expect(calls.map(([op]) => op)).toEqual(["cmux.onboarding.setup.next", "cmux.onboarding.setup.next"]);
  } finally {
    await close();
  }
});

test("background clicks preserve the latest blur in all previews while older updates arrive", async () => {
  const { host, client, click, emit, close } = await mount(false, "makeItYours", undefined, {
    makeItYours: makeItYoursState("picked").makeItYours!,
  });
  const ids: string[] = [];
  client.call = async (_op, _params, options) => {
    ids.push(options!.opid!);
    return {} as never;
  };
  const check = () => {
    expect(host.querySelectorAll('.sm-window-preview[data-material="glass-clear"]')).toHaveLength(3);
    expect(host.querySelector('input[name="Surface blur"]:checked')?.getAttribute("value")).toBe("glass-clear");
    expect(host.querySelector('input[name="Background"]:checked')?.getAttribute("value")).toBe("hokusai-great-wave");
  };
  const echo = (index: number, background: string, material: string) =>
    emit({
      setupAppearance: {
        chromeStyle: "flat",
        density: "compact",
        textSize: null,
        appearanceOpID: ids[index],
        background,
        material,
      },
    });
  try {
    await click('input[value="van-gogh-starry-night"]');
    await click('input[value="glass-clear"]');
    await click('input[value="hokusai-great-wave"]');
    check();
    await echo(0, "van-gogh-starry-night", "frosted");
    check();
    await echo(1, "van-gogh-starry-night", "glass-clear");
    check();
    await echo(2, "hokusai-great-wave", "glass-clear");
    check();
    await click('input[name="Background"][value="none"]');
    expect(host.querySelector('[aria-label="Surface blur"]')).toBeNull();
    await click('input[value="van-gogh-starry-night"]');
    expect(host.querySelectorAll('.sm-window-preview[data-material="none"]')).toHaveLength(3);
  } finally {
    await close();
  }
});

test("a quick clear and reselect restores the plain window's original blur", async () => {
  const { host, click, close, emit } = await mount(true);
  try {
    await emit({
      ...fixture(false),
      step: "makeItYours",
      makeItYours: { ...makeItYoursState().makeItYours!, material: "frosted" },
    });
    await click('input[value="van-gogh-starry-night"]');
    await click('input[value="glass"]');
    await click('input[name="Background"][value="none"]');
    await click('input[value="hokusai-great-wave"]');
    expect(host.querySelectorAll('.sm-window-preview[data-material="frosted"]')).toHaveLength(3);
    expect(host.querySelector('input[name="Surface blur"]:checked')?.getAttribute("value")).toBe("frosted");
  } finally {
    await close();
  }
});

test("a tagged app without backdrop IDs can restore its blur after a rejected save", async () => {
  const state = {
    ...fixture(false),
    tracksBackdropEdits: false,
    step: "makeItYours" as const,
    appearanceOpID: "older-style",
    makeItYours: makeItYoursState("picked").makeItYours!,
  };
  const { host, click, emit, close } = await mount(false, "makeItYours", undefined, state);
  try {
    await click('input[value="glass"]');
    await emit({ ...state, makeItYours: { ...state.makeItYours, material: "glass" } });
    expect(host.querySelectorAll('.sm-window-preview[data-material="glass"]')).toHaveLength(3);
    await emit(state);
    expect(host.querySelectorAll('.sm-window-preview[data-material="frosted"]')).toHaveLength(3);
  } finally {
    await close();
  }
});

test("surface blur runs from None to Frosted and defaults to None on a custom background", async () => {
  const makeItYours = { ...makeItYoursState().makeItYours!, background: "custom" };
  const { host, click, calls, close } = await mount(false, "makeItYours", undefined, { makeItYours });
  try {
    expect(host.querySelector(".sm-backdrop-name")?.textContent).toBe("Current background");
    expect(host.querySelector('input[name="Background"]:checked')).toBeNull();
    expect(
      Array.from(host.querySelectorAll('input[name="Surface blur"]'), (el) => el.getAttribute("aria-label")),
    ).toEqual(["None", "Clear Glass", "Glass", "Frosted"]);
    expect(host.querySelector('input[name="Surface blur"]:checked')?.getAttribute("value")).toBe("none");
    await click('input[value="frosted"]');
    expect(calls).toEqual([["cmux.onboarding.makeItYours.material", { value: "frosted" }]]);
  } finally {
    await close();
  }
});

test("Classic welcome shows restore progress in a divider band and keeps it visible at 100%", async () => {
  const { host, emit, close } = await mount(true, "workStyle", undefined, {
    classicRestoreProgress: { fraction: 0.5, handled: 2, total: 4 },
  });
  try {
    const band = host.querySelector(".sm-classic-restore");
    expect(band).not.toBeNull();
    expect(band?.parentElement?.classList.contains("sm-welcome")).toBe(true);
    expect(band?.textContent).toContain("Restoring Classic workspaces");
    expect(band?.textContent).toContain("2 of 4 (50%)");
    expect(band?.textContent).toContain("You can dismiss this welcome while the restore continues.");

    await emit({
      ...fixture(true),
      classicRestoreProgress: { fraction: 1, handled: 4, total: 4 },
    });
    // The final tick counts handled workspaces, including skipped or failed ones.
    expect(band?.textContent).not.toContain("Classic workspaces restored");
    expect(band?.textContent).not.toContain("100%");
    await emit({
      ...fixture(true),
      classicRestoreProgress: { fraction: 1, handled: 4, total: 4, restored: true },
    });
    expect(host.querySelector(".sm-classic-restore")?.textContent).toContain("Classic workspaces restored");
    expect(host.querySelector(".sm-classic-restore")?.textContent).toContain("4 of 4 (100%)");
    expect(host.querySelector(".sm-classic-restore-note")).toBeNull();
    expect(host.textContent).not.toContain("Your workspaces are ready.");
  } finally {
    await close();
  }
});

test("a partial Classic restore keeps the reason visible through dismissal without starting setup", async () => {
  const { host, emit, click, calls, close } = await mount(true, "workStyle", undefined, {
    classicRestoreProgress: { fraction: 0.5, handled: 2, total: 4 },
  });
  try {
    const notice = "SSH workspaces whose host didn’t connect stay in classic cmux.";
    await emit({
      ...fixture(true),
      classicRestoreProgress: { fraction: 0, handled: 2, total: 4, restored: false, notice },
    });
    expect(host.querySelector('[role="status"]')?.textContent).toContain(notice);
    expect(host.textContent).not.toContain("Your workspaces are ready.");
    expect(host.querySelector(".sm-classic-restore-track")).toBeNull();
    await click(".sm-primary-cta");
    expect(calls).toEqual([["cmux.onboarding.setup.close", {}]]);
  } finally {
    await close();
  }
});

test("SetupModalApp keydown ignores WebKit IME 229, modified Escape/Enter, and select/contenteditable targets", async () => {
  const { host, calls, close } = await mount(false, "workStyle");
  try {
    const keyEvent = (key: string, init: KeyboardEventInit & { keyCode?: number } = {}) => {
      const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
      if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
      return event;
    };
    await act(async () => {
      window.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      window.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      window.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      window.dispatchEvent(keyEvent("Escape", { altKey: true }));
      window.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      window.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(calls).toEqual([]);

    const select = document.createElement("select");
    const editable = document.createElement("div");
    editable.setAttribute("contenteditable", "");
    editable.tabIndex = 0;
    host.append(select, editable);

    select.focus();
    await act(async () => {
      window.dispatchEvent(keyEvent("Enter"));
    });
    editable.focus();
    await act(async () => {
      window.dispatchEvent(keyEvent("Enter"));
    });
    expect(calls).toEqual([]);

    editable.blur();
    await act(async () => {
      window.dispatchEvent(keyEvent("Escape"));
    });
    expect(calls).toEqual([["cmux.onboarding.setup.close", {}]]);
  } finally {
    await close();
  }
});
