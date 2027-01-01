// Settings > Cloud > Machines: what the card says when an action on a machine did not work.
import { componentEntry } from "../../../gallery/format";
import type { MachineOpKind } from "./useMachineOps";

type Props = { kind: MachineOpKind; name: string };

async function load() {
  const { installCatalog } = await import("../strings");
  installCatalog((await import("../generated/strings.json")).default);
  const { MachineOpFailureRow } = await import("./MachineOpFailureRow");
  const { Button } = await import("../../../ui/Button");
  return function MachineOpFailureGallery({ kind, name }: Props) {
    return (
      <main className="content" style={{ padding: 16 }}>
        <section className="group" data-card="cloud-machines">
          <h3 className="group-title">Machines</h3>
          <div className="rows">
            <MachineOpFailureRow failure={{ kind, name }} />
            <div className="row">
              <div className="row-main flex items-center justify-between">
                <div className="row-label">
                  <div className="row-title">{name}</div>
                  <div className="row-help">{kind === "resume" ? "Paused" : "Running"}</div>
                </div>
                <Button type="button" size="sm" variant="subtle">
                  {kind === "resume" ? "Resume" : "Pause"}
                </Button>
              </div>
            </div>
          </div>
        </section>
      </main>
    );
  };
}

export default componentEntry<Props>({
  id: "settings.cloud-machine-failure",
  title: "Cloud machine action failed",
  area: "Settings",
  height: 220,
  widths: { narrow: 520, normal: 760 },
  covers: ["pages/settings/components/MachineOpFailureRow.tsx"],
  keywords: ["cloud", "machine", "pause", "error"],
  load,
  styles: () => Promise.all([import("../page.css"), import("../tailwind.css")]),
  variants: {
    pause: {
      note: "A Pause that did not happen: the machine may still cost.",
      props: { kind: "pause", name: "builder" },
    },
    resume: { note: "A Resume that did not happen.", props: { kind: "resume", name: "builder" } },
    delete: { note: "A Delete that did not happen.", props: { kind: "delete", name: "builder" } },
    other: { note: "Another action (a snapshot, Open, a pause setting).", props: { kind: "other", name: "builder" } },
  },
});
