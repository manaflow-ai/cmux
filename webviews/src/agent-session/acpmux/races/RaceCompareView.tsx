import { useEffect, useState } from "react";
import { useT } from "../i18n";
import { newerRace, type RaceClient, type RaceRecord } from "./model";

export function RaceCompareView({
  parent,
  raceId,
  client,
  initialRace,
  onOpenSession,
}: {
  parent: string;
  raceId: string;
  client?: RaceClient;
  initialRace?: RaceRecord;
  onOpenSession?: (sessionId: string) => void;
}) {
  const t = useT();
  const [race, setRace] = useState(initialRace);
  const [error, setError] = useState<string>();
  const [cancelling, setCancelling] = useState(false);
  useEffect(() => {
    setRace((previous) => {
      const current = previous?.id === raceId && previous.parent === parent ? previous : undefined;
      return initialRace?.id === raceId && initialRace.parent === parent
        ? newerRace(current, initialRace, true, true)
        : current;
    });
  }, [parent, raceId, initialRace]);
  useEffect(() => setError(undefined), [client, parent, raceId]);
  useEffect(() => {
    if (!client) return;
    let active = true;
    let liveRevision = 0;
    const receive = (next: RaceRecord, fromFetch = false, fetchRevision = liveRevision) => {
      if (!active || next.id !== raceId || next.parent !== parent) return;
      const liveUpdateDuringFetch = fromFetch && liveRevision !== fetchRevision;
      setRace((previous) => newerRace(previous, next, fromFetch, liveUpdateDuringFetch));
      setError(undefined);
    };
    const unsubscribe = client.watchRaces((next) => {
      if (next.id === raceId && next.parent === parent) liveRevision++;
      receive(next);
    });
    const fetchRevision = liveRevision;
    void client.getRace(parent, raceId).then(
      (next) => receive(next, true, fetchRevision),
      (reason: unknown) => {
        if (active && liveRevision === fetchRevision) setError(String(reason));
      },
    );
    return () => {
      active = false;
      unsubscribe();
    };
  }, [client, parent, raceId]);
  const current = race?.id === raceId && race.parent === parent ? race : undefined;
  const needsCleanupRetry = current?.state === "cancelled" && current.cleanupPending === true;
  const canCancel =
    current?.state === "running" || current?.state === "reviewing" || current?.state === "failed" || needsCleanupRetry;
  return (
    <>
      {error && <p role="alert">{error}</p>}
      {current && (
        <>
          <div className="race-heading">
            <output>{t(`race.${current.state}`)}</output>
            {canCancel && (
              <button
                type="button"
                disabled={!client || cancelling}
                onClick={() => {
                  if (!client || cancelling) return;
                  setCancelling(true);
                  setError(undefined);
                  void client
                    .cancelRace(parent, raceId)
                    .then(
                      (next) => setRace((previous) => newerRace(previous, next)),
                      (reason: unknown) => setError(String(reason)),
                    )
                    .finally(() => setCancelling(false));
                }}
              >
                {/* retry-prompt-ok: cleanup can discard the race's worktrees. */}
                {t(needsCleanupRetry ? "retry.action" : "race.cancel")}
              </button>
            )}
          </div>
          <p className="race-prompt">{current.prompt}</p>
          {current.reason && <p className="race-decision">{current.reason}</p>}
          <div className="race-comparison">
            {current.candidates.map((candidate) => (
              <section
                key={candidate.id}
                className="race-candidate"
                data-winner={current.state === "completed" && candidate.id === current.winnerId}
              >
                <h3>
                  {candidate.target.harness} · {candidate.target.model}
                </h3>
                <p>
                  {current.state === "completed" && candidate.id === current.winnerId
                    ? t("race.winner")
                    : t(`race.${candidate.state}`)}
                </p>
                {current.state === "completed" &&
                  candidate.id === current.winnerId &&
                  candidate.sessionId &&
                  onOpenSession && (
                    <button type="button" onClick={() => onOpenSession(candidate.sessionId!)}>
                      {t("subsession.openChat")}
                    </button>
                  )}
                {candidate.error && <p role="alert">{candidate.error}</p>}
                <pre>{candidate.reply ?? t("race.noReply")}</pre>
                {candidate.cwd && candidate.state !== "discarded" && (
                  <p className="race-worktree">
                    {t("race.worktree")}: <code>{candidate.cwd}</code>
                  </p>
                )}
              </section>
            ))}
          </div>
        </>
      )}
    </>
  );
}
