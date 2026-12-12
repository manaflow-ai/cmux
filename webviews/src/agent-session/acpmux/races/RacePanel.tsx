import { useEffect, useMemo, useState } from "react";
import { useT } from "../i18n";
import type { AcpmuxSnapshot } from "../model";
import { newerRace, raceChoices, type RaceClient, type RaceRecord } from "./model";
import { RaceCompareView } from "./RaceCompareView";
import "./styles.css";

export function RacePanel({
  parent,
  catalog,
  client,
  initialRace,
  onClose,
  onOpenSession,
}: {
  parent: string;
  catalog: AcpmuxSnapshot["catalog"];
  client?: RaceClient;
  initialRace?: RaceRecord;
  onClose(): void;
  onOpenSession?: (sessionId: string) => void;
}) {
  const t = useT();
  const choices = useMemo(() => raceChoices(catalog), [catalog]);
  const [selected, setSelected] = useState<string[]>([]);
  const [reviewer, setReviewer] = useState("");
  const [prompt, setPrompt] = useState("");
  const [starting, setStarting] = useState(false);
  const [error, setError] = useState<string>();
  const [listError, setListError] = useState<string>();
  const [races, setRaces] = useState<RaceRecord[]>([]);
  const [opened, setOpened] = useState<RaceRecord | undefined>(initialRace);
  useEffect(() => {
    if (initialRace) setOpened(initialRace);
  }, [initialRace]);
  useEffect(() => {
    if (!client) return;
    let active = true;
    const liveRevisions = new Map<string, number>();
    const merge = (incoming: RaceRecord[], fromFetch = false, fetchRevisions?: Map<string, number>) => {
      if (!active) return;
      setRaces((previous) => {
        const byId = new Map(previous.map((race) => [race.id, race]));
        for (const next of incoming) {
          if (next.parent !== parent) continue;
          const fetchedRevision = fetchRevisions?.get(next.id) ?? 0;
          const liveRevision = liveRevisions.get(next.id) ?? 0;
          byId.set(
            next.id,
            newerRace(byId.get(next.id), next, fromFetch, fromFetch && liveRevision !== fetchedRevision),
          );
        }
        return [...byId.values()].sort((a, b) => b.createdAt - a.createdAt);
      });
    };
    const unsubscribe = client.watchRaces((race) => {
      if (race.parent === parent) liveRevisions.set(race.id, (liveRevisions.get(race.id) ?? 0) + 1);
      merge([race]);
    });
    const fetchRevisions = new Map(liveRevisions);
    void client.listRaces(parent).then(
      (next) => {
        if (active) setListError(undefined);
        merge(next, true, fetchRevisions);
      },
      (reason: unknown) => {
        if (active) setListError(String(reason));
      },
    );
    return () => {
      active = false;
      unsubscribe();
    };
  }, [client, parent]);
  const candidates = choices.filter((choice) => selected.includes(choice.key));
  const reviewerChoice = choices.find((choice) => choice.key === reviewer);
  return (
    <section className="race-panel" aria-label={t("race.title")}>
      <header className="race-heading">
        <h2>{t("race.title")}</h2>
        <button type="button" onClick={onClose}>
          {t("race.back")}
        </button>
      </header>
      {opened ? (
        <>
          <button type="button" onClick={() => setOpened(undefined)}>
            {t("race.new")}
          </button>
          <RaceCompareView
            key={opened.id}
            parent={parent}
            raceId={opened.id}
            initialRace={opened}
            client={client}
            onOpenSession={onOpenSession}
          />
        </>
      ) : (
        <>
          {(error ?? listError) && <p role="alert">{error ?? listError}</p>}
          <form
            onSubmit={(event) => {
              event.preventDefault();
              if (!client || !reviewerChoice || candidates.length < 2 || !prompt.trim() || starting) return;
              setStarting(true);
              setError(undefined);
              void client
                .startRace({
                  parent,
                  prompt,
                  candidates: candidates.map((choice) => choice.target),
                  reviewer: reviewerChoice.target,
                })
                .then(setOpened, (reason: unknown) => setError(String(reason)))
                .finally(() => setStarting(false));
            }}
          >
            <label className="race-field">
              {t("race.task")}
              <textarea
                aria-label={t("race.task")}
                value={prompt}
                onChange={(event) => setPrompt(event.target.value)}
                required
                rows={4}
              />
            </label>
            <fieldset disabled={starting}>
              <legend>{t("race.models")}</legend>
              <div className="race-models">
                {choices.map((choice) => (
                  <label key={choice.key}>
                    <input
                      type="checkbox"
                      aria-label={choice.label}
                      checked={selected.includes(choice.key)}
                      onChange={(event) =>
                        setSelected((previous) =>
                          event.target.checked
                            ? [...previous, choice.key]
                            : previous.filter((key) => key !== choice.key),
                        )
                      }
                    />
                    {choice.label}
                  </label>
                ))}
              </div>
            </fieldset>
            <label className="race-field">
              {t("race.reviewer")}
              <select
                aria-label={t("race.reviewer")}
                value={reviewer}
                onChange={(event) => setReviewer(event.target.value)}
                required
                disabled={starting}
              >
                <option value="" disabled>
                  {t("race.reviewer")}
                </option>
                {choices.map((choice) => (
                  <option key={choice.key} value={choice.key}>
                    {choice.label}
                  </option>
                ))}
              </select>
            </label>
            <p
              aria-hidden={candidates.length >= 2 && !!reviewerChoice}
              style={{ visibility: candidates.length >= 2 && reviewerChoice ? "hidden" : undefined }}
            >
              {t("race.empty")}
            </p>
            <button
              type="submit"
              disabled={!client || starting || candidates.length < 2 || !reviewerChoice || !prompt.trim()}
            >
              {t(starting ? "race.starting" : "race.start")}
            </button>
          </form>
          {races.length > 0 && (
            <nav aria-label={t("race.recent")}>
              <h3>{t("race.recent")}</h3>
              {races.map((race) => (
                <button className="race-recent" type="button" key={race.id} onClick={() => setOpened(race)}>
                  {race.prompt} · {t(`race.${race.state}`)}
                </button>
              ))}
            </nav>
          )}
        </>
      )}
    </section>
  );
}
