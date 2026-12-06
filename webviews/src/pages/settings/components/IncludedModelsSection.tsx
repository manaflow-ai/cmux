// Settings > Cloud > Included models: the models the plan covers on Cloud machines, which data tier they run in,
// and the shared-data switch. Every word of substance is the backend's (`cmux.settings.cloud.inference.get`: the
// model's name, its provider, the tier, "N× more" from `retained_multiplier`); nothing is drawn until it answers,
// and nothing at all where the host has no such part or the backend offers no included model.
//
// The switch turns shared-data mode on only through the consent sheet (acpmux/InferenceConsentDialog.tsx, the
// same sheet a chat shows); turning it off revokes at once. In a team whose admin has not allowed the mode, a
// member sees why the switch is off; an admin sees the team's own switch.
import { useId, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { useT } from "../../../agent-session/acpmux/i18n";
import { consentView, type ConsentPort, type InferenceTiers } from "../../../agent-session/acpmux/inferenceConsent";
import { InferenceConsentDialog } from "../../../agent-session/acpmux/InferenceConsentDialog";
import { intl } from "../../../ui/intl";
import { Switch } from "../../../ui/Switch";
import { useStore } from "../context";
import type { CloudInferenceChange } from "../ops";
import { settingsKeys } from "../queries";
import { locale } from "../strings";
import { GroupHeader } from "./GroupHeader";

const INCLUDED_MODELS_KEY = [...settingsKeys.all, "cloudInference"] as const;

export function IncludedModelsSection() {
  const store = useStore();
  const query = useQuery(
    {
      queryKey: INCLUDED_MODELS_KEY,
      queryFn: async () => {
        const reply = await store.cloudInference();
        // A host without the part, signed out, or a failed read: the section stays hidden (never an error row for
        // something the person did not ask for).
        return reply.ok ? reply.value : null;
      },
      staleTime: 30_000,
      retry: false,
    },
    store.queryClient,
  );
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);
  const [asking, setAsking] = useState(false);
  const tiers = query.data ?? undefined;
  if (!tiers || tiers.state === "unavailable") return null;
  const heard = (next: InferenceTiers) => store.queryClient.setQueryData(INCLUDED_MODELS_KEY, next);
  const change = async (to: CloudInferenceChange) => {
    setBusy(true);
    setFailed(false);
    try {
      const reply = await store.cloudInferenceSet(to);
      if (reply.ok) heard(reply.value);
      else setFailed(true);
      return reply;
    } finally {
      setBusy(false);
    }
  };
  // The sheet's port: the host op is the gate (it runs only on a click in Settings), so the press needs no ticket
  // of the pane's kind; a refused set throws and the sheet says nothing changed.
  const port: ConsentPort = {
    ticket: async () => "settings",
    set: async (_configId, value) => {
      const reply = await store.cloudInferenceSet(value as CloudInferenceChange);
      if (!reply.ok) throw new Error(reply.error.code);
      heard(reply.value);
      return { inference: reply.value };
    },
  };
  return (
    <IncludedModelsView
      tiers={tiers}
      busy={busy}
      failed={failed}
      onShared={(on) => (on ? setAsking(true) : void change("revoke"))}
      onTeam={(on) => void change(on ? "team:on" : "team:off")}
    >
      {asking &&
        (() => {
          const view = consentView(tiers);
          if (!view.show) return null;
          return (
            <InferenceConsentDialog
              view={view}
              port={port}
              onClose={() => setAsking(false)}
              onAgreed={() => setAsking(false)}
            />
          );
        })()}
    </IncludedModelsView>
  );
}

export function IncludedModelsView({
  tiers,
  busy = false,
  failed = false,
  onShared,
  onTeam,
  children,
}: {
  tiers: InferenceTiers;
  busy?: boolean;
  failed?: boolean;
  /** The shared-data switch: on opens the consent sheet, off revokes at once. */
  onShared(on: boolean): void;
  /** A team admin's switch. */
  onTeam(on: boolean): void;
  children?: React.ReactNode;
}) {
  const t = useT();
  const sharedId = useId();
  const teamId = useId();
  const offer = [...(tiers.offer ?? [])].sort((left, right) => left.rank - right.rank);
  const r = tiers.retention;
  if (offer.length === 0 && !r?.available) return null;
  const tier = tiers.tier ?? tiers.default?.tier ?? "zdr";
  const times =
    r && typeof r.retained_multiplier === "number" && r.retained_multiplier > 1
      ? intl.NumberFormat(locale(), { maximumFractionDigits: 1 }).format(r.retained_multiplier)
      : undefined;
  const teamOff = !!r && r.team_required && !r.team_enabled;
  // A member of a team that has the mode off cannot turn it on; an admin turns the team's on in the sheet.
  const memberBlocked = teamOff && !r.can_manage_team;
  const provider = r?.providers.join(", ") ?? "";
  return (
    <section className="group" data-card="cloudIncluded" data-included-tier={tier} aria-busy={busy}>
      <GroupHeader title={t("cloudIncluded.settings.title")} help={t("cloudIncluded.settings.help")} />
      <div className="rows">
        {offer.map((entry) => (
          <div className="row" key={entry.id} data-included-model={entry.id}>
            <div className="flex items-center justify-between gap-4">
              <span>{entry.name}</span>
              <span className="row-help m-0" data-included-model-tier={entry.tier}>
                {t(entry.tier === "retained" ? "cloudIncluded.settings.tierShared" : "cloudIncluded.settings.tierZdr")}
              </span>
            </div>
          </div>
        ))}
        {r?.available && (
          <div className="row" data-included-shared={r.active ? "on" : "off"}>
            <div className="flex items-center justify-between gap-4">
              <div className="flex min-w-0 flex-col gap-0.5">
                <span id={sharedId}>
                  {t("cloudIncluded.settings.shared")}
                  {times && (
                    <>
                      {" "}
                      <span className="row-help" data-included-more="">
                        {t("cloudIncluded.settings.sharedMore", { times })}
                      </span>
                    </>
                  )}
                </span>
                <p className="row-help m-0" data-included-shared-note="">
                  {memberBlocked
                    ? t("cloudIncluded.settings.teamOff")
                    : r.active
                      ? t("cloudIncluded.settings.sharedOn", { provider })
                      : t("cloudIncluded.settings.sharedOff")}
                </p>
              </div>
              <Switch
                checked={r.active}
                disabled={busy || memberBlocked}
                aria-labelledby={sharedId}
                data-included-action="shared"
                onCheckedChange={(on) => onShared(on)}
              />
            </div>
          </div>
        )}
        {r?.available && r.team_required && r.can_manage_team && (
          <div className="row" data-included-team={r.team_enabled ? "on" : "off"}>
            <div className="flex items-center justify-between gap-4">
              <div className="flex min-w-0 flex-col gap-0.5">
                <span id={teamId}>{t("cloudIncluded.settings.team")}</span>
                <p className="row-help m-0">{t("cloudIncluded.settings.teamHelp")}</p>
              </div>
              <Switch
                checked={r.team_enabled}
                disabled={busy}
                aria-labelledby={teamId}
                data-included-action="team"
                onCheckedChange={(on) => onTeam(on)}
              />
            </div>
          </div>
        )}
        {failed && (
          <div className="row settings-error-row" data-included-failed="">
            <p className="row-help m-0" role="alert">
              {t("inferenceConsent.failed")}
            </p>
          </div>
        )}
      </div>
      {children}
    </section>
  );
}
