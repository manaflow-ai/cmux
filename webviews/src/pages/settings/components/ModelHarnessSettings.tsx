import { useQuery } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { useId, useState } from "react";
import { picksOwnModel } from "../../../agent-session/acpmux/agents";
import { isDefaultChoice } from "../../../agent-session/acpmux/defaultChoice";
import { mergeModelCatalog, modelLabel } from "../../../agent-session/acpmux/modelCatalog";
import { buildPickerCatalog, type PickerHarness } from "../../../agent-session/acpmux/modelCatalogData";
import { familyTabs } from "../../../agent-session/acpmux/quickModelMenuModel";
import { isPickerHarness } from "../../../agent-session/acpmux/routerKinds";
import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import type { HarnessesState } from "../ops";
import { settingsKeys } from "../queries";
import { categoryById } from "../categories";
import { t, text } from "../strings";
import { ModelRow } from "./ModelConnectionRow";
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

export function HarnessChoices({ harness }: { harness: HarnessSettings }) {
  const [expanded, setExpanded] = useState(false);
  const id = useId();
  const groups = harness.routes.map((route) => ({
    route,
    models: route.models.filter((model) => !isDefaultChoice(model)),
  }));
  const count = groups.reduce((total, group) => total + group.models.length, 0);
  if (!count) return null;
  return (
    <div data-model-choices={harness.id}>
      <Button variant="ghost" aria-expanded={expanded} aria-controls={id} onClick={() => setExpanded(!expanded)}>
        {text(categoryById("models").title)} ({count})
      </Button>
      <div id={id} hidden={!expanded}>
        {expanded &&
          groups.map(
            ({ route, models }) =>
              models.length > 0 && (
                <div key={route.id}>
                  {groups.length > 1 && <strong>{route.name}</strong>}
                  <ul className="select-text">
                    {models.map((model) => (
                      <li key={model.id} className="row-help break-words">
                        {modelLabel(model)}
                      </li>
                    ))}
                  </ul>
                </div>
              ),
          )}
      </div>
    </div>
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
    const row = state?.harnesses.find((item) => item.id === id && isPickerHarness(item));
    return row ? [row] : [];
  });
  const docs = harness.routes.find((route) => route.docsUrl?.startsWith("https://"))?.docsUrl;
  const run = async (action: "check" | "signIn", id: string) => {
    setRunning(true);
    try {
      const reply = await store.runHarnesses({ action, id });
      setFailed(!reply.ok);
    } catch {
      setFailed(true);
    } finally {
      setRunning(false);
    }
  };
  return (
    <div className="row" data-model-harness={harness.id}>
      <ModelRow nameId={title} mark={{ agent: harness.mark }} label={harness.name}>
        {provider && (
          <Button
            disabled={busy}
            data-harness-connect={provider}
            aria-describedby={title}
            onClick={(event) => connect(provider, event.currentTarget)}
          >
            {t("settingsWindow.models.connect")}
          </Button>
        )}
        {!provider &&
          !installed.length &&
          (docs ? (
            <a className="button" href={docs} target="_blank" rel="noreferrer" aria-describedby={title}>
              {t("settingsWindow.cloud.setUp")}
            </a>
          ) : (
            <Link
              className="button"
              to="/settings/$section"
              params={{ section: "agents" }}
              search={{ focus: "agents.registry" }}
              aria-describedby={title}
            >
              {t("settingsWindow.harnesses.registry")}
            </Link>
          ))}
      </ModelRow>
      {installed.map((row) => (
        <div key={row.id} className="row-main" data-model-route={row.id}>
          <span className="row-label row-help">{row.problem ?? row.name ?? row.id}</span>
          <div className="row-control">
            <Button
              disabled={running || busy}
              data-harness-action="check"
              aria-describedby={title}
              onClick={() => void run("check", row.id)}
            >
              {t("settingsWindow.harnesses.check")}
            </Button>
            {!provider && (
              <Button
                disabled={running || busy}
                data-harness-action="signIn"
                aria-describedby={title}
                onClick={() => void run("signIn", row.id)}
              >
                {t("settingsWindow.harnesses.signIn")}
              </Button>
            )}
          </div>
        </div>
      ))}
      {failed && (
        <div className="row-error" role="alert">
          {t("settingsWindow.harnesses.problem.unreachable")}
        </div>
      )}
      <HarnessChoices harness={harness} />
    </div>
  );
}
