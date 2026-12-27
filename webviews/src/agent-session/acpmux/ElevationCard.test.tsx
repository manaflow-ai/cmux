// The sudo card (request_elevation) shows the exact command sudo runs, sends the password only
// through onAnswer, empties its field as it sends, and denies with no value.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ElevationCard } from "./ElevationCard";
import { commandLine, commandWords, limitText } from "./elevationCommand";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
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
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const ask = {
  secretId: "e-1",
  name: "sudo",
  reason: "See which process writes to disk",
  elevation: { argv: ["fs_usage", "-w", "-t", "10", "it's"], host: "leos-mbp", timeoutSecs: 20 },
};

async function render(onAnswer: (value?: string) => Promise<unknown> | void) {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(<ElevationCard ask={ask} agent="Claude" onAnswer={onAnswer} />);
  });
  return container;
}

async function approve(container: HTMLElement, password: string) {
  const field = container.querySelector<HTMLInputElement>("input")!;
  await act(async () => {
    const set = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), "value")!.set!;
    set.call(field, password);
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    container
      .querySelector("form")!
      .dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await act(async () => {});
  return field;
}

test("the card shows the exact command, host and reason, and a password field", async () => {
  const container = await render(() => undefined);
  expect(container.querySelector("code")!.textContent).toBe(`sudo fs_usage -w -t 10 'it'\\''s'`);
  expect(container.querySelector("code")!.textContent).toBe(commandLine(ask.elevation.argv));
  expect(container.textContent).toContain("leos-mbp");
  expect(container.textContent).toContain("See which process writes to disk");
  expect(container.querySelector("input")!.type).toBe("password");
});

test("the card is an ask surface titled with the agent and host, with the limit in its largest unit", async () => {
  const container = await render(() => undefined);
  const card = container.querySelector("form")!;
  expect(card.dataset.surfaceRole).toBe("ask");
  expect(card.getAttribute("aria-label")).toBe("Claude asks to run this as root on leos-mbp");
  expect(card.querySelector(".ui-surface-title")!.textContent).toBe("Claude asks to run this as root on leos-mbp");
  expect(card.querySelector(".acpmux-elevation-card-note")!.textContent).toBe(
    "Stops after 20 sec · The agent never sees your password.",
  );
});

test("Approve is the one primary action and stays off until a password is typed", async () => {
  const container = await render(() => undefined);
  const button = (name: string) => [...container.querySelectorAll("button")].find((b) => b.textContent === name)!;
  expect(button("Approve").dataset.variant).toBe("solid");
  expect(button("Deny").dataset.variant).toBe("subtle");
  expect(button("Approve").disabled).toBe(true);
  const field = container.querySelector<HTMLInputElement>("input")!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), "value")!.set!.call(field, "x");
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  expect(button("Approve").disabled).toBe(false);
});

test("approve sends the password once, empties the field, and never draws it", async () => {
  const sent: (string | undefined)[] = [];
  const container = await render((value) => {
    sent.push(value);
  });
  const field = await approve(container, "sentinel-pw-3e1");
  expect(sent).toEqual(["sentinel-pw-3e1"]);
  expect(field.value).toBe("");
  expect(container.innerHTML).not.toContain("sentinel-pw-3e1");
});

test("deny answers with no value", async () => {
  const sent: (string | undefined)[] = [];
  const container = await render((value) => {
    sent.push(value);
  });
  const deny = [...container.querySelectorAll("button")].find((b) => b.textContent === "Deny")!;
  await act(async () => deny.click());
  expect(sent).toEqual([undefined]);
});

test("a password that could not be sent stays in the field and marks it", async () => {
  const field = await approve(await render(async () => Promise.reject(new Error("native.not_connected"))), "pw");
  expect(field.value).toBe("pw");
  expect(field.getAttribute("aria-invalid")).toBe("true");
});

test("commandWords keeps each argument whole, so the joined words are the command line again", () => {
  const argv = ["/bin/sh", "-c", "log collect --device-udid 0000-1C --last 2h"];
  expect(commandWords(argv)).toEqual(["sudo", "/bin/sh", "-c", "'log collect --device-udid 0000-1C --last 2h'"]);
  expect(commandWords(argv).join(" ")).toBe(commandLine(argv));
});

test("limitText reads a limit in its largest whole unit", () => {
  expect(limitText(600, "en")).toBe("10 min");
  expect(limitText(20, "en")).toBe("20 sec");
  expect(limitText(90, "en")).toBe("90 sec");
  expect(limitText(7200, "en")).toBe("2 hr");
});

test("commandLine quotes only what needs it", () => {
  expect(commandLine(["ls", "-la", "/var/db"])).toBe("sudo ls -la /var/db");
  expect(commandLine(["echo", "a b", ""])).toBe("sudo echo 'a b' ''");
});

test("a synchronous throw from onAnswer restores the password and re-enables the card", async () => {
  const container = await render(() => {
    throw new Error("sync failure");
  });
  const field = await approve(container, "pw-sync");
  expect(field.value).toBe("pw-sync");
  expect(field.getAttribute("aria-invalid")).toBe("true");
  const approveButton = [...container.querySelectorAll("button")].find((b) => b.textContent === "Approve")!;
  const denyButton = [...container.querySelectorAll("button")].find((b) => b.textContent === "Deny")!;
  expect(approveButton.disabled).toBe(false);
  expect(denyButton.disabled).toBe(false);
});

test("switching asks resets typed state and ignores a late rejection from the previous ask", async () => {
  let rejectFirst!: (error: Error) => void;
  const container = await render(
    () =>
      new Promise((_, reject) => {
        rejectFirst = reject;
      }),
  );
  const field = container.querySelector<HTMLInputElement>("input")!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), "value")!.set!.call(field, "old-secret-pw");
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    container
      .querySelector("form")!
      .dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  const denyButton = [...container.querySelectorAll("button")].find((b) => b.textContent === "Deny")!;
  expect(denyButton.disabled).toBe(true);

  const nextAsk = { ...ask, secretId: "e-2", reason: "Second root request" };
  await act(async () => {
    root!.render(<ElevationCard ask={nextAsk} agent="Claude" onAnswer={() => undefined} />);
  });
  expect(field.value).toBe("");
  expect(field.getAttribute("aria-invalid")).toBe("false");
  expect(denyButton.disabled).toBe(false);

  // Settling the first ask late must never leak the old password or mark the new ask invalid.
  await act(async () => {
    rejectFirst(new Error("late failure"));
    await Promise.resolve();
  });
  expect(field.value).toBe("");
  expect(field.getAttribute("aria-invalid")).toBe("false");
  expect(denyButton.disabled).toBe(false);
});

test("deny locks actions while pending and prevents duplicate submissions", async () => {
  let resolveDeny!: () => void;
  let calls = 0;
  const container = await render(() => {
    calls += 1;
    return new Promise<void>((resolve) => {
      resolveDeny = resolve;
    });
  });
  const denyButton = [...container.querySelectorAll("button")].find((b) => b.textContent === "Deny")!;
  await act(async () => {
    denyButton.click();
    denyButton.click();
  });
  expect(calls).toBe(1);
  expect(denyButton.disabled).toBe(true);
  await act(async () => {
    resolveDeny();
    await Promise.resolve();
  });
  expect(denyButton.disabled).toBe(false);
});
