import { useQuery } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { useId, useState } from "react";
import { picksOwnModel } from "../../../agent-session/acpmux/agents";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import { mergeModelCatalog } from "../../../agent-session/acpmux/modelCatalog";
import { buildPickerCatalog, type PickerHarness } from "../../../agent-session/acpmux/modelCatalogData";
import { familyTabs, initialOf } from "../../../agent-session/acpmux/quickModelMenuModel";
import { isPickerHarness } from "../../../agent-session/acpmux/routerKinds";
import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import type { HarnessesState } from "../ops";
import { settingsKeys } from "../queries";
import { t } from "../strings";
import { stackById } from "./modelStacks";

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
          import("../../../agent-session/acpmux/bundledModelCatalog"),
        ]);
        const acpmux = mergeModelCatalog(reply.harnesses, reply.models);
        const entries = buildPickerCatalog({
          catalog: BUNDLED_MODEL_CATALOG,
          acpmux,
        }).harnesses.filter(
          (entry) => entry.pickable && !picksOwnModel(entry.family) && entry.id !== "cloud-v2" && entry.id !== "unii",
        );
        const byId = new Map(entries.map((entry) => [entry.id, entry]));
        // A picker tab can have several routes. Keep the setup for each, even before
        // a probe returns any models (Cursor, Pi and other CLI-only harnesses).
        const tabs = familyTabs(
          entries.map((entry) => ({
            id: entry.id,
            name: entry.name,
            mark: entry.brand ?? entry.id,
            models: [],
            more: [],
          })),
        );
        return tabs
          .map((tab): HarnessSettings => {
            const routes = tab.routes.map((route) => byId.get(route.id)!);
            const first = routes[0]!;
            return {
              id: stackId(tab.key === "gemini" ? "gemini" : first.id),
              name: tab.name,
              mark: tab.mark ?? first.brand ?? first.id,
              routes,
            };
          })
          .sort((a, b) => Number(b.routes.some((r) => r.installed)) - Number(a.routes.some((r) => r.installed)));
      },
    },
    store.queryClient,
  );
}

export function ModelHarnessRow({
  harness,
  state,
  busy,
  connect,
}: {
  harness: HarnessSettings;
  state: HarnessesState | null;
  busy: boolean;
  connect: (id: string, trigger: HTMLElement) => void;
}) {
  const store = useStore();
  const [failed, setFailed] = useState(false);
  const [running, setRunning] = useState(false);
  const title = useId();
  const provider = stackById(harness.id)?.catalogId ?? (harness.id === "endpoint:vercel" ? "vercel" : undefined);
  const installed = harness.routes.flatMap((route) => {
    const id = route.acpmuxHarness ?? route.id;
    return state?.harnesses.filter((row) => row.id === id && isPickerHarness(row)) ?? [];
  });
  // A CLI that reports its own sign-in needs no action here; Agents keeps its health checks.
  const signedIn = installed.some((row) => row.auth === "signedIn");
  const docs = harness.routes.find((route) => route.docsUrl?.startsWith("https://"))?.docsUrl;
  const signIn = async (id: string) => {
    setRunning(true);
    try {
      const reply = await store.runHarnesses({ action: "signIn", id });
      setFailed(!reply.ok);
    } catch {
      setFailed(true);
    } finally {
      setRunning(false);
    }
  };
  return (
    <div className="row models-connection" data-model-harness={harness.id}>
      <div className="row-main">
        <span className="models-provider-mark" aria-hidden="true">
          <AgentMark agent={harness.mark} size={16} fallback={<strong>{initialOf(harness.name)}</strong>} />
        </span>
        <div className="row-label">
          <div className="row-title" id={title}>
            {harness.name}
          </div>
        </div>
        <div className="row-control">
          {provider ? (
            <Button
              size="sm"
              disabled={busy}
              data-harness-connect={provider}
              aria-describedby={title}
              onClick={(event) => connect(provider, event.currentTarget)}
            >
              {t("settingsWindow.models.connect")}
            </Button>
          ) : signedIn ? (
            <span className="row-help" data-harness-signed-in="">
              {t("settingsWindow.harnesses.authenticated")}
            </span>
          ) : installed[0] ? (
            <Button
              size="sm"
              disabled={running || busy}
              data-model-route={installed[0].id}
              data-harness-action="signIn"
              aria-describedby={title}
              onClick={() => void signIn(installed[0]!.id)}
            >
              {t("settingsWindow.harnesses.signIn")}
            </Button>
          ) : (
            <Button
              size="sm"
              nativeButton={false}
              aria-describedby={title}
              render={
                docs ? (
                  <a href={docs} target="_blank" rel="noreferrer" />
                ) : (
                  <Link to="/settings/$section" params={{ section: "agents" }} search={{ focus: "agents.registry" }} />
                )
              }
            >
              {t("settingsWindow.cloud.setUp")}
            </Button>
          )}
        </div>
      </div>
      {failed && (
        <div className="row-error" role="alert">
          {t("settingsWindow.harnesses.problem.unreachable")}
        </div>
      )}
    </div>
  );
}
