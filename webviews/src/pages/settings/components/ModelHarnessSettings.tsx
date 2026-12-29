import { useQuery } from "@tanstack/react-query";
import { useCallback } from "react";
import { picksOwnModel } from "../../../agent-session/acpmux/agents";
import { mergeModelCatalog } from "../../../agent-session/acpmux/modelCatalog";
import { buildPickerCatalog, type PickerHarness } from "../../../agent-session/acpmux/modelCatalogData";
import { familyTabs } from "../../../agent-session/acpmux/quickModelMenuModel";
import { isPickerHarness } from "../../../agent-session/acpmux/routerKinds";
import { useSettingsRouter, useStore } from "../context";
import type { HarnessesState } from "../ops";
import { settingsKeys } from "../queries";
import { sectionHref } from "../router";
import { providerById } from "../providerCatalog";
import { stackById } from "./modelStacks";

const loadBundledModelCatalog = () => import("../../../agent-session/acpmux/bundledModelCatalog");

export type HarnessSettings = {
  id: string;
  name: string;
  mark: string;
  routes: PickerHarness[];
};

// Account stack ids predate the picker rail. Match by the product, never by a model id.
function stackId(id: string) {
  switch (id) {
    case "gemini":
    case "agy":
      return "antigravity";
    case "github-copilot-cli":
      return "copilot";
    case "vercel-ai-gateway":
      return "endpoint:vercel";
    default:
      return id;
  }
}

export function matchesHarness(stack: string, harness: HarnessSettings) {
  return stack === harness.id || stack === `provider:${harness.id}` || stack === `endpoint:${harness.id}`;
}

export function useModelHarnesses(enabled: boolean) {
  const store = useStore();
  return useQuery(
    {
      queryKey: settingsKeys.modelHarnesses,
      enabled,
      staleTime: 0,
      refetchOnMount: true,
      retry: false,
      queryFn: async () => {
        const [reply, { BUNDLED_MODEL_CATALOG }] = await Promise.all([
          store.chiefCalls.call<{ harnesses: unknown; models: unknown }>("cmux.chief.backend.list", {}),
          loadBundledModelCatalog(),
        ]);
        const acpmux = mergeModelCatalog(reply.harnesses, reply.models);
        const rawHarnesses = buildPickerCatalog({
          catalog: BUNDLED_MODEL_CATALOG,
          acpmux,
        }).harnesses;
        const byId = new Map<string, PickerHarness>();
        const tabInputs: { id: string; name: string; mark: string; models: []; more: [] }[] = [];
        for (let i = 0; i < rawHarnesses.length; i += 1) {
          const entry = rawHarnesses[i]!;
          if (!entry.pickable || picksOwnModel(entry.family) || entry.id === "cloud-v2" || entry.id === "unii") {
            continue;
          }
          byId.set(entry.id, entry);
          tabInputs.push({
            id: entry.id,
            name: entry.name,
            mark: entry.brand ?? entry.id,
            models: [],
            more: [],
          });
        }
        // A picker tab can have several routes. Keep the setup for each, even before
        // a probe returns any models (Cursor, Pi and other CLI-only harnesses).
        const tabs = familyTabs(tabInputs);
        const installed: HarnessSettings[] = [];
        const other: HarnessSettings[] = [];
        for (let i = 0; i < tabs.length; i += 1) {
          const tab = tabs[i]!;
          const routes: PickerHarness[] = [];
          let anyInstalled = false;
          for (let j = 0; j < tab.routes.length; j += 1) {
            const route = byId.get(tab.routes[j]!.id)!;
            routes.push(route);
            if (route.installed) anyInstalled = true;
          }
          const first = routes[0]!;
          const item: HarnessSettings = {
            id: stackId(tab.key === "gemini" ? "gemini" : first.id),
            name: tab.name,
            mark: tab.mark ?? first.brand ?? first.id,
            routes,
          };
          if (anyInstalled) installed.push(item);
          else other.push(item);
        }
        for (let i = 0; i < other.length; i += 1) installed.push(other[i]!);
        return installed;
      },
    },
    store.queryClient,
  );
}

// A picker harness that a catalog provider already offers: the catalog's row stands for it, so
// "Connect providers" lists each product once (Grok Build is SuperGrok, Copilot CLI is Copilot).
const coveredBy: Record<string, string> = { opencode: "opencode-go" };

export function harnessProvider(harness: HarnessSettings): string | undefined {
  return (
    stackById(harness.id)?.catalogId ??
    (harness.id === "endpoint:vercel" ? "vercel" : undefined) ??
    coveredBy[harness.id] ??
    providerById(harness.id)?.id
  );
}

/** The coding agents "Connect providers" adds beside the catalog: no catalog provider covers
 * them, and none has an account here yet (that one has its own stack). */
export function pickerAgents(harnesses: HarnessSettings[] | undefined, stacks: { id: string }[]): HarnessSettings[] {
  if (!harnesses?.length) return [];
  const stackIds = new Set<string>();
  for (let i = 0; i < stacks.length; i += 1) stackIds.add(stacks[i]!.id);
  const out: HarnessSettings[] = [];
  for (let i = 0; i < harnesses.length; i += 1) {
    const harness = harnesses[i]!;
    if (
      !harnessProvider(harness) &&
      !stackIds.has(harness.id) &&
      !stackIds.has(`provider:${harness.id}`) &&
      !stackIds.has(`endpoint:${harness.id}`)
    ) {
      out.push(harness);
    }
  }
  return out;
}

/** The one installed route of an agent, if acpmux has it. */
export function installedRoute(harness: HarnessSettings, state: HarnessesState | null): string | undefined {
  const rows = state?.harnesses;
  if (!rows?.length) return undefined;
  const routes = harness.routes;
  if (routes.length === 1) {
    const id = routes[0]!.acpmuxHarness ?? routes[0]!.id;
    for (let j = 0; j < rows.length; j += 1) {
      const row = rows[j]!;
      if (row.id === id && isPickerHarness(row)) return id;
    }
    return undefined;
  }
  const pickerIds = new Set<string>();
  for (let j = 0; j < rows.length; j += 1) {
    const row = rows[j]!;
    if (isPickerHarness(row)) pickerIds.add(row.id);
  }
  for (let i = 0; i < routes.length; i += 1) {
    const route = routes[i]!;
    const id = route.acpmuxHarness ?? route.id;
    if (pickerIds.has(id)) return id;
  }
  return undefined;
}

/** Sets up an agent from the picker: its own sign-in when installed, else its install docs, else
 * the ACP registry on Agents. Resolves false when the sign-in did not start. */
export function useAgentSetup(state: HarnessesState | null) {
  const store = useStore();
  const router = useSettingsRouter();
  return useCallback(
    async (harness: HarnessSettings): Promise<boolean> => {
      const installed = installedRoute(harness, state);
      if (installed) {
        try {
          return (await store.runHarnesses({ action: "signIn", id: installed })).ok;
        } catch {
          return false;
        }
      }
      const docs = harness.routes.find((route) => route.docsUrl?.startsWith("https://"))?.docsUrl;
      if (docs) {
        // A link's own click: the host opens it in the browser, as every Settings link does.
        const link = document.createElement("a");
        link.href = docs;
        link.target = "_blank";
        link.rel = "noreferrer";
        link.click();
        return true;
      }
      router.history.push(sectionHref("agents", "agents.registry"));
      return true;
    },
    [router, state, store],
  );
}
