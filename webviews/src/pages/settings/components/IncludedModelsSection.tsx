// Settings > Models > Included models: the models the plan covers, which data tier they run in,
// and the shared-data switch. Every word of substance is the backend's (`cmux.settings.cloud.inference.get`: the
// model's name, its provider, the tier, "N× more" from `retained_multiplier`); nothing is drawn until it answers,
// and nothing at all where the host has no such part or the backend offers no included model.
//
// The switch is "Zero data retention", on for everyone until they turn it off (the person: "have a setting to turn
// off ZDR (warn user of what they are doing, and in return for [more] usage limits on particle)"). Turning it off
// opens the consent sheet as a warning (acpmux/InferenceConsentDialog.tsx `warn`: what is shared and with whom,
// what they get for it) and changes nothing until "Turn off and share data"; turning it back on is immediate. In a
// team whose admin has not allowed sharing, a member's switch stays on and says why; an admin has the team's.
import { useId, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import "../paneStrings";
import { useT } from "../../../agent-session/acpmux/i18n";
import { INCLUDED_MARK } from "../../../agent-session/acpmux/cloudV2Inference";
import {
  consentView,
  zdrTrialOf,
  type ConsentPort,
  type InferenceTiers,
} from "../../../agent-session/acpmux/inferenceConsent";
import { InferenceConsentDialog } from "../../../agent-session/acpmux/InferenceConsentDialog";
import { intl } from "../../../ui/intl";
import { Switch } from "../../../ui/Switch";
import { useStore } from "../context";
import type { CloudInferenceChange } from "../ops";
import { keepCloudIncluded } from "../../../agent-session/acpmux/cloudIncludedKept";
import { settingsKeys } from "../queries";
import { locale } from "../strings";
import { GroupHeader } from "./GroupHeader";
import { ModelProviderMark } from "./ModelProviderMark";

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
  // A chat that is open follows the change: it reads the answer kept here (cloudIncludedKept.ts).
  const heard = (next: InferenceTiers) => {
    store.queryClient.setQueryData(INCLUDED_MODELS_KEY, next);
    keepCloudIncluded(next);
  };
  const change = async (to: CloudInferenceChange) => {
    setBusy(true);
    setFailed(false);
    return store
      .cloudInferenceSet(to)
      .then((reply) => {
        if (reply.ok) heard(reply.value);
        else setFailed(true);
        return reply;
      })
      .finally(() => setBusy(false));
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
      onZdr={(on) => (on ? void change("revoke") : setAsking(true))}
      onTeam={(on) => void change(on ? "team:on" : "team:off")}
    >
      {asking &&
        (() => {
          const view = consentView(tiers);
          if (!view.show) return null;
          return (
            <InferenceConsentDialog
              warn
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
  onZdr,
  onTeam,
  children,
}: {
  tiers: InferenceTiers;
  busy?: boolean;
  failed?: boolean;
  /** The "Zero data retention" switch: off opens the warning sheet, on applies at once. */
  onZdr(on: boolean): void;
  /** A team admin's switch. */
  onTeam(on: boolean): void;
  children?: React.ReactNode;
}) {
  const t = useT();
  const sharedId = useId();
  const noteId = useId();
  const teamId = useId();
  const offer = [...(tiers.offer ?? [])]
    .filter((entry) => !entry.credits_required)
    .sort((left, right) => left.rank - right.rank);
  const trial = zdrTrialOf(tiers);
  const r = tiers.retention;
  if (offer.length === 0 && !r?.available) return null;
  // One row per provider (e.g. "Particle" covering all of Particle's models) rather than one row per model.
  const providers: { id: string; name: string; tier: "zdr" | "retained" }[] = [];
  const seenProviders = new Map<string, number>();
  for (const entry of offer) {
    const key = entry.provider.toLowerCase();
    const rowTier: "zdr" | "retained" =
      r?.available && r.active && r.models.some((model) => model.id === entry.model) ? "retained" : entry.tier;
    const existing = seenProviders.get(key);
    if (existing === undefined) {
      seenProviders.set(key, providers.length);
      providers.push({ id: key, name: entry.provider, tier: rowTier });
    } else if (rowTier === "retained") {
      providers[existing] = { ...providers[existing]!, tier: "retained" };
    }
  }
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
      <GroupHeader
        title={t("cloudIncluded.settings.title")}
        help={
          trial && !r?.active
            ? t("cloudIncluded.zdrTrial", { remaining: trial.remaining, limit: trial.limit })
            : t(r?.free ? "cloudIncluded.settings.helpFree" : "cloudIncluded.settings.help")
        }
      />
      <div className="rows">
        {providers.map((entry) => (
          <div className="row" key={entry.id} data-included-model={entry.id}>
            <div className="flex items-center justify-between gap-4">
              <div className="flex min-w-0 items-center gap-2.5">
                <ModelProviderMark mark={{ agent: INCLUDED_MARK }} />
                <span>{entry.name}</span>
              </div>
              <span className="row-help m-0" data-included-model-tier={entry.tier}>
                {entry.tier === "retained" && !r?.active
                  ? t("cloudIncluded.review")
                  : t(
                      entry.tier === "retained"
                        ? "cloudIncluded.settings.tierShared"
                        : "cloudIncluded.settings.tierZdr",
                    )}
              </span>
            </div>
          </div>
        ))}
        {r?.available && (
          <div className="row" data-included-zdr={r.active ? "off" : "on"}>
            <div className="flex items-center justify-between gap-4">
              <div className="flex min-w-0 flex-col gap-0.5">
                <span id={sharedId}>{t("cloudIncluded.settings.zdr")}</span>
                <p id={noteId} className="row-help m-0" data-included-zdr-note="">
                  {memberBlocked
                    ? t("cloudIncluded.settings.teamOff")
                    : r.active
                      ? t("cloudIncluded.settings.zdrOff", { provider })
                      : r.free && !trial?.remaining
                        ? t("cloudIncluded.settings.zdrOnFree", { provider })
                        : times
                          ? t("cloudIncluded.settings.zdrOnMore", { times })
                          : t("cloudIncluded.settings.zdrOn")}
                </p>
              </div>
              <Switch
                checked={!r.active}
                disabled={busy || memberBlocked}
                aria-labelledby={sharedId}
                aria-describedby={noteId}
                data-included-action="zdr"
                onCheckedChange={(on) => onZdr(on)}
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
