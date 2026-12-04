// A streamed reply re-renders the composer on each summary update with the same session in new
// objects; the picker catalog is rebuilt only when the session's value changes (Leo, ask
// c-1105ee4cc6: "especially the fucking typing-related speed ones").
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { type PickerCatalog } from "./modelCatalogData";
import { settleReact } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";

const { usePickerCatalog } = await importWithDom(() => import("./modelCatalogHost"));

const noProfiles: Parameters<typeof usePickerCatalog>[0] = [];
let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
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

test("a new but equal session keeps the picker catalog; a changed one rebuilds it", async () => {
  const seen: PickerCatalog[] = [];
  function Probe({ session }: { session: { harness?: string; model?: string } }) {
    seen.push(usePickerCatalog(noProfiles, session).catalog);
    return null;
  }
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  root = createRoot(installDom());
  const draw = (session: { harness?: string; model?: string }) =>
    act(async () =>
      root!.render(
        <QueryClientProvider client={client}>
          <Probe session={session} />
        </QueryClientProvider>,
      ),
    );
  await draw({ harness: "claude", model: "opus" });
  await draw({ harness: "claude", model: "opus" });
  await draw({ harness: "claude", model: "opus" });
  expect(new Set(seen).size).toBe(1);
  await draw({ harness: "claude", model: "sonnet" });
  expect(seen.at(-1)).not.toBe(seen[0]);
});
