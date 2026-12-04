import { agentDisplayName } from "../../../agent-session/acpmux/agents";
import { Icon } from "../icons";
import type { ModelConnection, ModelMoveReason, ModelMoveRow } from "../ops";
import { t } from "../strings";
import { GroupHeader } from "./GroupHeader";
import { ModelProviderMark } from "./ModelProviderMark";

const REASONS = {
  none: "settingsWindow.models.places.reason.none",
  mac_only: "settingsWindow.models.places.reason.macOnly",
  cloud_off: "settingsWindow.models.places.reason.cloudOff",
  signed_out: "settingsWindow.models.status.signInNeeded",
  off: "settingsWindow.models.status.turnedOff",
  plan_stays: "settingsWindow.models.places.reason.planStays",
  no_mac_login: "settingsWindow.models.places.reason.noMacLogin",
} as const satisfies Record<ModelMoveReason, string>;

const CELL = "py-2 pr-4 text-left align-top";
const WRAP = { whiteSpace: "normal", overflowWrap: "anywhere" } as const;

/** Settings > Models' Local | Cloud table: per agent the daemon's connections serve, what runs its chats on
 * this Mac and on Cloud machines, and whether a chat moves each way and keeps working, with the reason when
 * it does not. Every row and answer is acpmux's (`connections.moves`, built from the routes and the move's
 * own rules); this draws them. */
export function ModelPlacesSection({
  rows,
  connections,
}: {
  rows: readonly ModelMoveRow[];
  connections: readonly ModelConnection[];
}) {
  const label = (id: string) => connections.find((connection) => connection.id === id)?.label ?? id;
  // Two families the app calls by one name (gemini and antigravity both read "Antigravity") are told
  // apart here by their own id.
  const names = rows.map((row) => row.label ?? agentDisplayName(row.family));
  const name = (index: number, family: string) =>
    names.indexOf(names[index]!) === names.lastIndexOf(names[index]!)
      ? names[index]!
      : family.charAt(0).toUpperCase() + family.slice(1);
  return (
    <section className="group" data-models-section="places">
      <GroupHeader title={t("settingsWindow.models.places.title")} help={t("settingsWindow.models.places.help")} />
      <div className="rows models-rows">
        <div className="row">
          <table className="border-collapse" style={{ width: "100%", tableLayout: "fixed" }} data-models-places="">
            <colgroup>
              <col style={{ width: "20%" }} />
              <col style={{ width: "23%" }} />
              <col style={{ width: "23%" }} />
              <col style={{ width: "34%" }} />
            </colgroup>
            <thead>
              <tr className="row-help">
                <th className={CELL} scope="col">
                  {t("settingsWindow.models.places.agent")}
                </th>
                <th className={CELL} scope="col">
                  {t("settingsWindow.models.places.mac")}
                </th>
                <th className={CELL} scope="col">
                  {t("settingsWindow.models.places.cloud")}
                </th>
                <th className={CELL} scope="col">
                  {t("settingsWindow.models.places.moves")}
                </th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row, index) => (
                <tr key={row.family} data-models-place={row.family}>
                  <th className={CELL} scope="row" style={WRAP}>
                    <span className="inline-flex items-center gap-2">
                      <ModelProviderMark mark={{ agent: row.family }} />
                      {name(index, row.family)}
                    </span>
                  </th>
                  <Side ids={row.local} label={label} side="mac" />
                  <Side ids={row.cloud} label={label} side="cloud" />
                  <td className={CELL} style={WRAP}>
                    <MoveLine to="toCloud" move={row.toCloud} />
                    <MoveLine to="toMac" move={row.toLocal} />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>
    </section>
  );
}

function Side({ ids, label, side }: { ids: readonly string[]; label(id: string): string; side: "mac" | "cloud" }) {
  return (
    <td className={CELL} style={WRAP} data-models-place-side={side}>
      {ids.length ? (
        ids.map((id) => <div key={id}>{label(id)}</div>)
      ) : (
        <span className="row-help">{t("settingsWindow.models.places.notSetUp")}</span>
      )}
    </td>
  );
}

function MoveLine({ to, move }: { to: "toCloud" | "toMac"; move: ModelMoveRow["toCloud"] }) {
  return (
    <div className="flex items-start gap-1" data-models-move={to} data-ok={move.ok ? "" : undefined}>
      <Icon name={move.ok ? "checkmark" : "xmark"} />
      <span>
        {t(to === "toCloud" ? "settingsWindow.models.places.toCloud" : "settingsWindow.models.places.toMac")}
        <span className="row-help">
          {" · "}
          {move.ok ? t("settingsWindow.models.places.keepsWorking") : t(REASONS[move.reason ?? "none"] ?? REASONS.none)}
        </span>
      </span>
    </div>
  );
}
