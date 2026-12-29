// Fleet: the CI machines from the fleet dashboard (its data.json, read by the app): load per
// core, CPU, free memory, busy runners and how many of the person's agents run on each, with the
// runner and queue totals on top. Without a dashboard named, or when it does not answer, the view
// says so and offers a field to name one.
import { memo, useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { fleetTotals, loadPerCore } from "../model";
import { agentsOf, Loaded } from "../parts";
import type { ChiefViewProps } from "../registry";
import type { FleetMachine } from "../types";
import { formatDate, intl } from "../../../ui/intl";

const PERCENT_OPTIONS: Intl.NumberFormatOptions = { style: "percent", maximumFractionDigits: 0 };
const LOAD_OPTIONS: Intl.NumberFormatOptions = { maximumFractionDigits: 1 };
const UPDATED_TIME_OPTIONS: Intl.DateTimeFormatOptions = { timeStyle: "medium" };

async function saveFleetUrl(onSave: (url: string) => Promise<boolean>, url: string): Promise<boolean> {
  try {
    return await onSave(url);
  } catch {
    return false;
  }
}

const percent = (value: number | null | undefined, language: string) =>
  value == null ? "–" : intl.NumberFormat(language, PERCENT_OPTIONS).format(value / 100);

function shortHost(host: string): string {
  const lower = host.toLocaleLowerCase();
  const dot = lower.indexOf(".");
  return dot < 0 ? lower : lower.slice(0, dot);
}

export function FleetView({ data, strings, placement, onSetFleetURL }: ChiefViewProps) {
  const agents = agentsOf(data);
  const fleet = data.fleet;
  const reply = "reply" in fleet ? fleet.reply : undefined;
  const totals = useMemo(() => fleetTotals(reply?.machines ?? []), [reply]);
  const agentCounts = useMemo(() => {
    const counts = new Map<string, number>();
    for (let i = 0; i < agents.length; i += 1) {
      const agent = agents[i]!;
      const key = shortHost(agent.machineName ?? agent.machine);
      counts.set(key, (counts.get(key) ?? 0) + 1);
    }
    return counts;
  }, [agents]);
  const machines = useMemo(() => {
    const list = reply?.machines;
    if (!list || list.length === 0) return [];
    const ranked = list.map((machine) => ({ machine, load: loadPerCore(machine) ?? -1 }));
    if (ranked.length > 1) {
      const collator = intl.Collator();
      ranked.sort((a, b) => b.load - a.load || collator.compare(a.machine.host, b.machine.host));
    }
    return ranked.map((entry) => entry.machine);
  }, [reply]);
  // Beside another view the table drops CPU and memory, which the load meter already sums up.
  const compact = placement !== "pane";
  const number = intl.NumberFormat(strings.language);
  return (
    <div className="cv-fleet">
      <Loaded
        status={fleet.status === "loading" && reply ? "ready" : fleet.status}
        strings={strings}
        unavailable={
          <FleetSetup
            strings={strings}
            configured={fleet.status === "unavailable" && fleet.configured !== false}
            onSave={onSetFleetURL}
          />
        }
      >
        <ul className="cv-tiles">
          <Tile
            label={strings.t("chiefViews.fleet.runners")}
            value={`${number.format(totals.busy)} / ${number.format(totals.online)}`}
          />
          <Tile label={strings.t("chiefViews.fleet.queue")} value={number.format(reply?.queued ?? 0)} />
          <Tile label={strings.t("chiefViews.fleet.agents")} value={number.format(agents.length)} />
          <Tile
            label={strings.t("chiefViews.fleet.unreachable")}
            value={number.format(totals.unreachable)}
            warn={totals.unreachable > 0}
          />
        </ul>
        {reply?.updated && (
          <p className="cv-caption">
            {strings.format(
              "chiefViews.fleet.updated",
              formatDate(Date.parse(reply.updated), strings.language, UPDATED_TIME_OPTIONS),
            )}
          </p>
        )}
        <table className="cv-table" data-compact={compact ? "" : undefined}>
          <thead>
            <tr>
              <th scope="col">{strings.t("chiefViews.fleet.col.machine")}</th>
              <th scope="col">{strings.t("chiefViews.fleet.col.load")}</th>
              {!compact && <th scope="col">{strings.t("chiefViews.fleet.col.cpu")}</th>}
              {!compact && <th scope="col">{strings.t("chiefViews.fleet.col.memory")}</th>}
              <th scope="col">{strings.t("chiefViews.fleet.col.runners")}</th>
              <th scope="col">{strings.t("chiefViews.fleet.col.agents")}</th>
            </tr>
          </thead>
          <tbody>
            {machines.map((machine) => (
              <MachineRow
                key={machine.host}
                machine={machine}
                agents={agentCounts.get(shortHost(machine.host)) ?? 0}
                compact={compact}
                language={strings.language}
              />
            ))}
          </tbody>
        </table>
      </Loaded>
    </div>
  );
}

function Tile({ label, value, warn }: { label: string; value: string; warn?: boolean }) {
  return (
    <li className="cv-tile" data-warn={warn ? "" : undefined}>
      <span className="cv-tile-value">{value}</span>
      <span className="cv-tile-label">{label}</span>
    </li>
  );
}

// A Refresh keeps an unchanged machine's object (store.ts keptReply): its row draws again only
// when its own numbers or agent count changed.
const MachineRow = memo(function MachineRow({
  machine,
  agents,
  compact,
  language,
}: {
  machine: FleetMachine;
  agents: number;
  compact: boolean;
  language: string;
}) {
  const load = loadPerCore(machine);
  const dot = machine.host.indexOf(".");
  const label = dot < 0 ? machine.host : machine.host.slice(0, dot);
  return (
    <tr data-error={machine.error ? "" : undefined} data-hot={load !== undefined && load > 1 ? "" : undefined}>
      {/* tooltip-allow: a machine's error shows nowhere else. */}
      <th scope="row" className="cv-host" title={machine.error ?? undefined}>
        {label}
      </th>
      {machine.error ? (
        // An unreachable machine's numbers are stale zeros: its error says more.
        <td className="cv-host-error" colSpan={compact ? 3 : 5}>
          {machine.error}
        </td>
      ) : (
        <MachineCells machine={machine} load={load} agents={agents} compact={compact} language={language} />
      )}
    </tr>
  );
});

function MachineCells({
  machine,
  load,
  agents,
  compact,
  language,
}: {
  machine: FleetMachine;
  load: number | undefined;
  agents: number;
  compact: boolean;
  language: string;
}) {
  const number = intl.NumberFormat(language, LOAD_OPTIONS);
  return (
    <>
      <td>
        <span className="cv-meter" aria-hidden="true">
          <span className="cv-meter-fill" style={{ inlineSize: `${Math.min(100, Math.round((load ?? 0) * 100))}%` }} />
        </span>
        <span className="cv-num">{load === undefined ? "–" : number.format(load)}</span>
      </td>
      {!compact && <td className="cv-num">{percent(machine.cpuPct, language)}</td>}
      {!compact && <td className="cv-num">{percent(machine.memFreePct, language)}</td>}
      <td className="cv-num">
        {machine.runnersBusy}/{machine.runnersOnline}
      </td>
      <td className="cv-num">{agents || "–"}</td>
    </>
  );
}

function FleetSetup({
  strings,
  configured,
  onSave,
}: {
  strings: ChiefViewProps["strings"];
  configured: boolean;
  onSave: (url: string) => Promise<boolean>;
}) {
  const [url, setURL] = useState("");
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState(false);
  const mountedRef = useRef(true);
  const savingRef = useRef(false);
  const attemptRef = useRef(0);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (!url.trim() || busy || savingRef.current) return;
    savingRef.current = true;
    const attempt = ++attemptRef.current;
    setBusy(true);
    void saveFleetUrl(onSave, url)
      .then((ok) => {
        if (mountedRef.current && attempt === attemptRef.current) setRefused(!ok);
      })
      .finally(() => {
        savingRef.current = false;
        if (mountedRef.current) setBusy(false);
      });
  };
  return (
    <form className="cv-setup" onSubmit={submit}>
      <p className="cv-setup-title">{strings.t("chiefViews.fleet.unavailable.title")}</p>
      <p className="cv-note">
        {strings.t(configured ? "chiefViews.fleet.unreachable.body" : "chiefViews.fleet.unavailable.body")}
      </p>
      <div className="cv-setup-row">
        <Input
          size="sm"
          className="cv-filter"
          type="url"
          inputMode="url"
          value={url}
          placeholder="https://"
          aria-label={strings.t("chiefViews.fleet.url.label")}
          aria-invalid={refused || undefined}
          onChange={(event) => {
            attemptRef.current += 1;
            setURL(event.currentTarget.value);
            setRefused(false);
          }}
        />
        <Button type="submit" size="sm" className="cv-button" disabled={!url.trim() || busy}>
          {strings.t("chiefViews.fleet.url.save")}
        </Button>
      </div>
      {refused && (
        <p className="cv-note cv-host-error" role="alert">
          {strings.t("chiefViews.fleet.url.invalid")}
        </p>
      )}
    </form>
  );
}
