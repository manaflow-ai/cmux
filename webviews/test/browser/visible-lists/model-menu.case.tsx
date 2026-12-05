// The composer's compact model menu (QuickModelColumns, what the model chip and Ctrl-Cmd-M open
// when the composer passes `quick`), open, with the harnesses and model lists of Lawrence's Mac:
// the bundled catalog's Claude Code, Codex, Antigravity and Vercel AI Gateway, and the router lists
// OpenCode and Pi listed there (test/fixtures/lawrence-router-models.json; oh-my-pi lists Pi's).
// About 1,100 models. Lawrence 2026-12-03, typing "opus" in it: "our search is super slow here".
// The typing step types "opus" and takes it back, one key a step. `n` copies the router lists
// (n = 1: his Mac), so a step's cost can be read against a catalog ten times his.
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import { ModelPicker } from "../../../src/agent-session/acpmux/ModelPicker";
import type { ModelPickerProps } from "../../../src/agent-session/acpmux/modelPickerLayout";
import bundled from "../../../../web/data/model-catalog/snapshot.json";
import routers from "../../fixtures/lawrence-router-models.json";
import type { VisibleListCase } from "./case";

type Catalog = ModelPickerProps["catalog"];
type BundledModel = {
  id: string;
  name?: string;
  shortName?: string;
  family?: string;
  efforts?: string[];
};

const fromBundle = (id: string, as: { id: string; name: string } = { id, name: "" }) => {
  const entry = (bundled as { harnesses: { id: string; name: string; models: BundledModel[] }[] }).harnesses.find(
    (harness) => harness.id === id,
  )!;
  return { id: as.id, name: as.name || entry.name, pickable: true, models: entry.models };
};

const routed = (ids: readonly string[], copies: number) =>
  Array.from({ length: copies }, (_, copy) =>
    ids.map((id) => {
      const model = copy === 0 ? id : `${id}-copy${copy}`;
      return { id: model, name: model };
    }),
  ).flat();

export function lawrenceCatalog(copies = 1): Catalog {
  return [
    fromBundle("claude"),
    fromBundle("codex"),
    fromBundle("gemini", { id: "antigravity", name: "Antigravity" }),
    { id: "opencode", name: "OpenCode", pickable: true, models: routed(routers.opencode, copies) },
    { id: "pi", name: "Pi", pickable: true, models: routed(routers.pi, copies) },
    { id: "omp", name: "oh-my-pi", pickable: true, models: routed(routers.pi, copies) },
    fromBundle("vercel-ai-gateway"),
  ] as unknown as Catalog;
}

const modelMenuCase: VisibleListCase = {
  async mount(root, n) {
    const catalog = lawrenceCatalog(Math.max(1, n));
    flushSync(() =>
      createRoot(root).render(
        // The menu's account card reads the page's query client, as in the agent pane.
        <QueryClientProvider client={new QueryClient()}>
          {/* The chat column the menu keeps inside; its chip sits low, as the composer's does. */}
          <div
            className="acpmux-main"
            style={{ position: "relative", height: 680, display: "flex", alignItems: "flex-end" }}
          >
            <ModelPicker
              catalog={catalog}
              harness="antigravity"
              model="gemini-4-neon"
              label="Gemini 4 Neon"
              efforts={[]}
              recents={[]}
              onLand={() => {}}
              onEffort={() => {}}
              onCombo={() => {}}
              quick={{}}
            />
          </div>
        </QueryClientProvider>,
      ),
    );
    // Cmd-Ctrl-M opens the compact menu, as from the keyboard.
    window.dispatchEvent(new KeyboardEvent("keydown", { key: "m", metaKey: true, ctrlKey: true, bubbles: true }));
    // The menu is a popover: it draws in a portal on the page, not under `root`.
    const models = () => document.querySelector<HTMLElement>('.acpmux-cols-list[role="listbox"]');
    const since = performance.now();
    await new Promise<void>((done, fail) => {
      const ready = () => {
        if (models()?.querySelector('[role="option"]'))
          requestAnimationFrame(() => requestAnimationFrame(() => done()));
        else if (performance.now() - since > 20_000)
          fail(
            new Error(
              `the model menu showed no model rows (menu ${!!document.querySelector(".acpmux-cols")}, ` +
                `options ${document.querySelectorAll('[role="option"]').length})`,
            ),
          );
        else requestAnimationFrame(ready);
      };
      ready();
    });
    return {
      rowSelector: '[role="option"]',
      rowComponents: ["DrivenRow"],
      scroller: () => models()!,
      list: models as () => HTMLElement,
      filter: () => document.querySelector<HTMLElement>(".acpmux-cols input")!,
      keys: ["o", "p", "u", "s", "Backspace", "Backspace", "Backspace", "Backspace"],
    };
  },
};
export default modelMenuCase;
