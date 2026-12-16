import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { picksOwnModel } from "../../../agent-session/acpmux/agents";
import { isDefaultChoice } from "../../../agent-session/acpmux/defaultChoice";
import { mergeModelCatalog, modelLabel } from "../../../agent-session/acpmux/modelCatalog";
import { useStore } from "../context";
import { settingsKeys } from "../queries";
import { t } from "../strings";
import { SettingsErrorRow } from "./SettingsErrorRow";
import { ModelProviderMark } from "./ModelProviderMark";

// A CLI can supply models without owning a connection in the account store.
// Read the host's local harness and model replies only when the list is requested.
export function HarnessModels() {
  const store = useStore();
  const [open, setOpen] = useState(false);
  const query = useQuery(
    {
      queryKey: [...settingsKeys.all, "harnessModels"],
      enabled: open,
      retry: false,
      queryFn: async () => {
        const reply = await store.chiefCalls.call<{ harnesses: unknown; models: unknown }>(
          "cmux.chief.backend.list",
          {},
        );
        return mergeModelCatalog(reply.harnesses, reply.models).filter(
          (entry) => entry.pickable !== false && !picksOwnModel(entry.family),
        );
      },
    },
    store.queryClient,
  );
  return (
    <details className="group" data-harness-models="" onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary className="group-title">{t("settingsWindow.harnesses.title")}</summary>
      {open && (
        <div className="rows">
          {query.isPending ? (
            <output className="row row-help">{t("settingsPage.agents.checking")}</output>
          ) : query.isError ? (
            <SettingsErrorRow message={t("settingsWindow.harnesses.problem.unreachable")} retry={() => void query.refetch()} />
          ) : query.data.length === 0 ? (
            <div className="row row-help">{t("settingsWindow.harnesses.empty")}</div>
          ) : (
            query.data.map((entry) => {
              const models = entry.models.filter((model) => !isDefaultChoice(model));
              return (
                <details className="row" key={entry.id} data-harness-models-for={entry.id}>
                  <summary className="row-title">
                    <ModelProviderMark mark={{ agent: entry.id }} /> {entry.name} ({models.length})
                  </summary>
                  {entry.unavailable && <div className="row-help">{entry.unavailable}</div>}
                  <ul className="max-h-64 overflow-auto pl-6 select-text">
                    {models.map((model) => (
                      <li className="row-help break-words" key={model.id}>{modelLabel(model)}</li>
                    ))}
                  </ul>
                </details>
              );
            })
          )}
        </div>
      )}
    </details>
  );
}
