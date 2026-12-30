import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "../settings/testDom";

const restore = installDom();
afterAll(() => restore());

const { englishScriptSources, localeScriptSource } = await import("./localeScripts");
const { setAppLanguage } = await import("./appLanguage");

afterEach(async () => {
  for (const script of Array.from(document.head.querySelectorAll("script[src]"))) script.remove();
  await setAppLanguage(null);
});

test("englishScriptSources matches both locales/en.js and pane-locales/en.js", () => {
  for (const src of [
    "locales/en.js",
    "pane-locales/en.js",
    "/g/locales/en.js?v=1",
    "/g/pane-locales/en.js?v=2",
    "app.js",
    "other-locales/en.js",
  ]) {
    const s = document.createElement("script");
    s.setAttribute("src", src);
    document.head.appendChild(s);
  }
  expect(englishScriptSources(document)).toEqual([
    "locales/en.js",
    "pane-locales/en.js",
    "/g/locales/en.js?v=1",
    "/g/pane-locales/en.js?v=2",
  ]);
  expect(localeScriptSource("pane-locales/en.js", "de")).toBe("pane-locales/de.js");
});

test("setAppLanguage refresh reloads both locales and pane-locales after an initial missing table", async () => {
  // Simulate home-channels opening before the language pack arrived: English tags plus failed de tags.
  for (const src of ["locales/en.js", "locales/de.js", "pane-locales/en.js", "pane-locales/de.js"]) {
    const s = document.createElement("script");
    s.setAttribute("src", src);
    document.head.appendChild(s);
  }

  // Intercept newly appended scripts so we can verify both tables are reloaded on pack activation.
  const loaded: string[] = [];
  const origAppend = document.head.appendChild.bind(document.head);
  document.head.appendChild = (<T extends Node>(node: T): T => {
    const res = origAppend(node);
    if (node.nodeName === "SCRIPT") {
      const script = node as unknown as HTMLScriptElement;
      const src = script.getAttribute("src") ?? "";
      loaded.push(src);
      const WindowEvent = document.defaultView?.Event ?? Event;
      queueMicrotask(() => script.dispatchEvent(new WindowEvent("load")));
    }
    return res;
  }) as typeof document.head.appendChild;

  try {
    await setAppLanguage("de", true);
    expect(loaded).toEqual(["locales/de.js", "pane-locales/de.js"]);
  } finally {
    document.head.appendChild = origAppend;
  }
});
