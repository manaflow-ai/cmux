// A harness update receipt (acpmux `harness_updated`, hub/health_view/harness_updated.rs): one
// quiet tool row where the chat moved to a new agent CLI version, "Updated to 2.1.305", with the
// versions it came from in its tooltip. An update installed while the chat's turn ran says the chat
// moves when the turn ends; with `agents.restartChatsAfterUpdate` off, it says the version is
// installed (the chat's notice line offers Restart Chat). Drawn as a failover note is.
import { useT } from "../i18n";
import type { AcpmuxHarnessUpdated } from "../model";
import { Check, Retry } from "./icons";

export function HarnessUpdatedNote({ update }: { update: AcpmuxHarnessUpdated }) {
  const t = useT();
  const version = update.to;
  const text =
    update.when === "after-turn"
      ? t("harnessUpdated.afterTurn", { version })
      : update.when === "failed"
        ? t("harnessUpdated.failed", { version })
        : update.when === "manual"
          ? t("harnessUpdated.installed", { version })
          : t("harnessUpdated.receipt", { version });
  const agent = update.name ?? "";
  const title = update.from
    ? t("harnessUpdated.title", { agent, from: update.from, to: version })
    : t("harnessUpdated.titleNoFrom", { agent, to: version });
  return (
    <div className="cv-tools">
      <div className="cv-tool cv-harness-updated" data-when={update.when} title={title.trim()}>
        <span className="cv-tool__icon">{update.when === "now" ? <Check /> : <Retry />}</span>
        <span className="cv-tool__text">{text}</span>
      </div>
    </div>
  );
}
