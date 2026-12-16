import { useQuery } from "@tanstack/react-query";
import { useState } from "react";
import { picksOwnModel } from "../../../agent-session/acpmux/agents";
import { isDefaultChoice } from "../../../agent-session/acpmux/defaultChoice";
import { mergeModelCatalog, modelLabel } from "../../../agent-session/acpmux/modelCatalog";
import { buildPickerCatalog } from "../../../agent-session/acpmux/modelCatalogData";
import { useStore } from "../context";
import { settingsKeys } from "../queries";
import { t } from "../strings";
import { SettingsErrorRow } from "./SettingsErrorRow";
import { ModelProviderMark } from "./ModelProviderMark";

// A CLI can supply models without owning a connection in the account store.
// Use the same catalog join as chat, including models a harness doesn't probe.
export function HarnessModels() {
  const store = useStore();
  const [open, setOpen] = useState(true);
  const query = useQuery(
    {
      queryKey: settingsKeys.harnessModels,
      enabled: open,
      staleTime: 0,
      refetchOnMount: true,
      retry: false,
      queryFn: async () => {
        const [reply, { BUNDLED_MODEL_CATALOG }] = await Promise.all([
          store.chiefCalls.call<{ harnesses: unknown; models: unknown }>("cmux.chief.backend.list", {}),
          import("../../../agent-session/acpmux/bundledModelCatalog"),
        ]);
        const acpmux = mergeModelCatalog(reply.harnesses, reply.models);
        return buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux }).harnesses
          .filter((entry) => entry.pickable && !picksOwnModel(entry.family))
          .map((entry) => ({ ...entry, models: entry.models.filter((model) => !isDefaultChoice(model)) }))
          .filter((entry) => entry.models.length > 0);
      },
    },
    store.queryClient,
  );
  return (
    <details
      open={open}
      className="group"
      data-harness-models=""
      onToggle={(event) => setOpen(event.currentTarget.open)}
    >
      <summary className="group-title cursor-pointer">{t("settingsWindow.harnesses.title")}</summary>
      {open && (
        <div className="rows">
          {query.isPending ? (
            <output className="row row-help">{t("settingsPage.agents.checking")}</output>
          ) : query.isError ? (
            <SettingsErrorRow
              message={t("settingsWindow.harnesses.problem.unreachable")}
              retry={() => void query.refetch()}
            />
          ) : query.data.length === 0 ? (
            <div className="row row-help">{t("settingsWindow.harnesses.empty")}</div>
          ) : (
            query.data.map((entry) => {
              const { models } = entry;
              return (
                <details className="row" key={entry.id} data-harness-models-for={entry.id}>
                  <summary className="row-title cursor-pointer">
                    <ModelProviderMark mark={{ agent: entry.id }} /> {entry.name} ({models.length})
                  </summary>
                  {entry.unavailable && <div className="row-help">{entry.unavailable}</div>}
                  <ul className="pl-6 select-text">
                    {models.map((model) => (
                      <li className="row-help break-words" key={model.id}>
                        {modelLabel(model)}
                      </li>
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
