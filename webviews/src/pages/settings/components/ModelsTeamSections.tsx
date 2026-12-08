import { GroupHeader } from "./GroupHeader";
import { useId } from "react";
import { Switch } from "../editors/ToggleEditor";
import type { ModelsState } from "../ops";
import { t } from "../strings";
import { type Run } from "./modelConnections";

export function MembersSection({
  members,
  busy,
  run,
}: {
  members: NonNullable<ModelsState["members"]>;
  busy: boolean;
  run: Run;
}) {
  const ownId = useId();
  const runoutId = useId();
  const rows = [
    {
      id: ownId,
      row: "ownConnections",
      title: t("settingsWindow.models.members.own"),
      checked: members.ownConnections,
      toggle: (on: boolean) => void run({ action: "members", ownConnections: on }),
    },
    {
      id: runoutId,
      row: "chooseRunout",
      title: t("settingsWindow.models.members.runout"),
      checked: members.chooseRunout,
      toggle: (on: boolean) => void run({ action: "members", chooseRunout: on }),
    },
  ];
  return (
    <section className="group" data-models-section="members">
      <GroupHeader title={t("settingsWindow.models.members.title")} help={t("settingsWindow.models.members.help")} />
      <div className="rows models-rows">
        {rows.map((row) => (
          <div className="row" key={row.row} data-models-row={row.row}>
            <div className="row-main">
              <div className="row-label" id={row.id}>
                <div className="row-title">{row.title}</div>
              </div>
              <div className="row-control">
                <Switch checked={row.checked} disabled={busy} labelId={row.id} onToggle={row.toggle} />
              </div>
            </div>
          </div>
        ))}
      </div>
    </section>
  );
}
