// A finished turn's line ("Worked for 42s") switches its time with its words when the pane's language
// changes. Before, the line read "作業時間 42s": TimedLabel formatted the time from a global the compiler
// does not see, so the time stayed in the first render's English while the words switched.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { currentLanguage, setPaneLanguage, useT } from "../i18n";
import { TimedLabel } from "./TurnTokens";
import { settleReact } from "../../../../test/support/domTeardown";

const scope = globalThis as Record<string, unknown>;
let cleanup: (() => void) | undefined;
let root: Root | undefined;

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  cleanup?.();
  cleanup = undefined;
});

function Worked({ ms }: { ms: number }) {
  const t = useT();
  return <TimedLabel text={(time) => t("turn.worked", { time })} time={ms} />;
}

test("the worked line's time follows the pane's language", async () => {
  const dom = new JSDOM("<!doctype html><main></main>");
  const keys = ["window", "document", "IS_REACT_ACT_ENVIRONMENT"];
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
  const language = currentLanguage();
  Object.assign(scope, { window: dom.window, document: dom.window.document, IS_REACT_ACT_ENVIRONMENT: true });
  cleanup = () => {
    setPaneLanguage(language);
    dom.window.close();
    for (const [key, had, value] of saved) {
      if (had) scope[key] = value;
      else delete scope[key];
    }
  };
  setPaneLanguage("en");
  const container = dom.window.document.querySelector("main")!;
  root = createRoot(container);
  await act(async () => root!.render(<Worked ms={42_000} />));
  expect(container.textContent).toBe("Worked for 42s");

  await act(async () => setPaneLanguage("ja"));
  expect(container.textContent).toBe("作業時間 42秒");
  await act(async () => setPaneLanguage("zh-Hans"));
  expect(container.textContent).toBe("已处理 42秒");
});
