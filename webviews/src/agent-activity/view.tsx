// The Agent Activity page's view: the header (title, filter, layout) over the split, timeline or
// grid of computer-use sessions. Pure over `state`; `dispatch` carries every user action to the
// page (main.tsx), which also tells the host. The gallery renders it over fixture states.
// Screenshots go through the frame viewer (viewer.tsx): inline in the split, over the page from a
// frame clicked in the timeline or grid.
import { memo, useId, useMemo, type ReactNode } from "react";
import {
  connectionText,
  currentFrameEvent,
  displayFrame,
  frameEvents,
  latestFrameEvent,
  groups,
  selectedEvents,
  selectedSession,
  stepLabel,
  type ActivityEvent,
  type ActivityGroup,
  type ActivitySession,
  type ActivityState,
} from "./model";
import { SplitEdge } from "../ui/SplitEdge";
import { native } from "./native";
import { FrameDialog, FrameLoaderProvider, FrameThumb, FrameViewer, frameTime, type FrameLoader } from "./viewer";

const EMPTY_EVENTS: readonly ActivityEvent[] = [];

/** The host's bytes of a frame as a `data:` URL (AgentActivityRequests `frame`). */
const hostFrames: FrameLoader = (frame, size, session) =>
  native.request<string>("frame", { blob: frame.blob, width: frame.width, height: frame.height, size, session });

function Status({ session, strings }: { session: ActivitySession; strings: ActivityState["strings"] }) {
  const live = typeof session.status === "string";
  const label =
    typeof session.status === "string" ? strings[session.status as "active" | "idle" | "paused"] : session.status.ended;
  return <span className={`status ${live ? "live" : ""}`}>{label}</span>;
}

/**
 * One session in the list. Memoized on its own inputs (the session, whether it is selected, the
 * strings, a stable dispatch) so a selection change re-renders only the two rows whose selection
 * flipped instead of every row.
 */
const SessionRow = memo(function SessionRow({
  session,
  selected,
  strings,
  dispatch,
}: {
  session: ActivitySession;
  selected: boolean;
  strings: ActivityState["strings"];
  dispatch: (a: any) => void;
}) {
  return (
    <button
      className={`session ${selected ? "selected" : ""}`}
      onClick={() => dispatch({ type: "select", id: session.id })}
    >
      <span className="dot" style={{ background: session.colorHex }} />
      <span className="session-text">
        <b>{session.agentName}</b>
        <small>
          {session.machineName} · {session.label}
        </small>
      </span>
      <Status session={session} strings={strings} />
    </button>
  );
});

/**
 * The grouped session sidebar. Memoized on `groups`, `selectedSessionID`, `strings`, and `dispatch`
 * so scrubbing events in the detail pane skips walking all session rows in O(1).
 */
const SessionSidebar = memo(function SessionSidebar({
  groups,
  selectedSessionID,
  strings,
  dispatch,
}: {
  groups: ActivityGroup[];
  selectedSessionID: string | undefined;
  strings: ActivityState["strings"];
  dispatch: (a: any) => void;
}) {
  return (
    <aside>
      <div className="groups">
        {groups.map((group) => (
          <section key={group.id}>
            <h3>{group.name}</h3>
            {connectionText(group.connection, strings) && (
              <p className="connection">{connectionText(group.connection, strings)}</p>
            )}
            {group.sessions.map((s) => (
              <SessionRow
                key={s.id}
                session={s}
                selected={s.id === selectedSessionID}
                strings={strings}
                dispatch={dispatch}
              />
            ))}
          </section>
        ))}
      </div>
      {/* Its line is the split's divider and drags as one (ui/SplitEdge.tsx). */}
      <SplitEdge
        side="right"
        property="--agent-activity-list-width"
        storageKey="cmux.agentActivity.list.width"
        min={180}
        max={480}
        on="parent"
      />
    </aside>
  );
});

const DetailHeader = memo(function DetailHeader({
  selected,
  watching,
  strings,
}: {
  selected: ActivitySession;
  watching: boolean;
  strings: ActivityState["strings"];
}) {
  const perform = (op: string, extra: Record<string, unknown> = {}) => {
    native.request("perform", { op, session: selected.id, ...extra }).catch(() => undefined);
  };
  return (
    <header>
      <strong>{selected.label}</strong>
      <Status session={selected} strings={strings} />
      <span className="actions">
        <button onClick={() => perform("stop")}>{strings.stop}</button>
        <button
          onClick={() =>
            perform(typeof selected.status === "string" && selected.status === "paused" ? "resume" : "pause")
          }
        >
          {typeof selected.status === "string" && selected.status === "paused" ? strings.resume : strings.pause}
        </button>
        <button onClick={() => perform("watch", { on: !watching })}>
          {watching ? strings.unwatch : strings.watch}
        </button>
      </span>
    </header>
  );
});

const EventRow = memo(function EventRow({
  event,
  current,
  strings,
  dispatch,
}: {
  event: ActivityEvent;
  current: boolean;
  strings: ActivityState["strings"];
  dispatch: (a: any) => void;
}) {
  const text = (
    <>
      <span className="event-text">
        {stepLabel(event, strings)}
        {event.target ? <small>{event.target}</small> : null}
      </span>
      <small>{frameTime(event)}</small>
    </>
  );
  const className = `event ${event.ok ? "" : "bad"}`;
  return displayFrame(event) ? (
    <button
      type="button"
      className={className}
      aria-current={current || undefined}
      onClick={() => dispatch({ type: "scrub", seq: event.seq })}
    >
      {text}
    </button>
  ) : (
    <div className={className}>{text}</div>
  );
});

/** Every step of the session, newest first; a step with a screenshot opens it in the viewer. */
const EventList = memo(function EventList({
  events,
  shownSeq,
  strings,
  dispatch,
}: {
  events: readonly ActivityEvent[];
  shownSeq: number | undefined;
  strings: ActivityState["strings"];
  dispatch: (a: any) => void;
}) {
  const reversed = useMemo(() => events.slice().reverse(), [events]);
  return (
    <div className="events">
      {reversed.map((event) => (
        <EventRow
          key={event.seq}
          event={event}
          current={event.seq === shownSeq}
          strings={strings}
          dispatch={dispatch}
        />
      ))}
    </div>
  );
});

function Split({
  state,
  selected,
  dispatch,
  groups,
}: {
  state: ActivityState;
  selected: ActivitySession | undefined;
  dispatch: (a: any) => void;
  groups: ActivityGroup[];
}) {
  const events = selectedEvents(state);
  const shownSeq = currentFrameEvent(state)?.seq;
  return (
    <div className="split">
      <SessionSidebar
        groups={groups}
        selectedSessionID={state.selectedSessionID}
        strings={state.strings}
        dispatch={dispatch}
      />
      <main className="detail">
        {selected ? (
          <>
            <DetailHeader selected={selected} watching={state.watching.includes(selected.id)} strings={state.strings} />
            <FrameViewer state={state} dispatch={dispatch} session={selected} />
            <EventList events={events} shownSeq={shownSeq} strings={state.strings} dispatch={dispatch} />
          </>
        ) : (
          <Empty strings={state.strings} />
        )}
      </main>
    </div>
  );
}

const TimelineLane = memo(function TimelineLane({
  session,
  selected,
  events,
  strings,
  dispatch,
}: {
  session: ActivitySession;
  selected: boolean;
  events: readonly ActivityEvent[];
  strings: ActivityState["strings"];
  dispatch: (a: any) => void;
}) {
  const frames = frameEvents(events);
  return (
    <div className="lane">
      <SessionRow session={session} selected={selected} strings={strings} dispatch={dispatch} />
      <div className="ticks">
        {frames.length ? (
          frames.map((event) => {
            const label = stepLabel(event, strings);
            const time = frameTime(event);
            return (
              <button
                type="button"
                className={`film ${event.ok ? "" : "bad"}`}
                key={event.seq}
                aria-label={`${label}, ${time}`}
                title={`${label} · ${time}`}
                onClick={() => dispatch({ type: "open", id: session.id, seq: event.seq })}
              >
                <FrameThumb event={event} session={session.id} />
              </button>
            );
          })
        ) : (
          <small className="no-frames">{strings.noFrames}</small>
        )}
      </div>
    </div>
  );
});

const Timeline = memo(function Timeline({
  groups,
  eventsBySession,
  selectedSessionID,
  strings,
  dispatch,
}: {
  groups: ActivityGroup[];
  eventsBySession: ActivityState["eventsBySession"];
  selectedSessionID: string | undefined;
  strings: ActivityState["strings"];
  dispatch: (a: any) => void;
}) {
  const sessions = useMemo(() => {
    const out: ActivitySession[] = [];
    for (let i = 0; i < groups.length; i += 1) {
      const list = groups[i]!.sessions;
      for (let j = 0; j < list.length; j += 1) out.push(list[j]!);
    }
    return out;
  }, [groups]);
  return (
    <div className="timeline">
      {sessions.map((session) => (
        <TimelineLane
          key={session.id}
          session={session}
          selected={session.id === selectedSessionID}
          events={eventsBySession[session.id] ?? EMPTY_EVENTS}
          strings={strings}
          dispatch={dispatch}
        />
      ))}
    </div>
  );
});

const GridTile = memo(function GridTile({
  session,
  events,
  noFrames,
  dispatch,
}: {
  session: ActivitySession;
  events: readonly ActivityEvent[];
  noFrames: string;
  dispatch: (a: any) => void;
}) {
  const latest = latestFrameEvent(events);
  return (
    <button type="button" className="tile" onClick={() => dispatch({ type: "open", id: session.id, seq: latest?.seq })}>
      <span className="tile-frame">
        {latest ? <FrameThumb event={latest} session={session.id} /> : <small>{noFrames}</small>}
      </span>
      <b>{session.agentName}</b>
      <small>{session.label}</small>
    </button>
  );
});

const Grid = memo(function Grid({
  groups,
  eventsBySession,
  noFrames,
  dispatch,
}: {
  groups: ActivityGroup[];
  eventsBySession: ActivityState["eventsBySession"];
  noFrames: string;
  dispatch: (a: any) => void;
}) {
  const tiles: ReactNode[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const list = groups[i]!.sessions;
    for (let j = 0; j < list.length; j += 1) {
      const session = list[j]!;
      tiles.push(
        <GridTile
          key={session.id}
          session={session}
          events={eventsBySession[session.id] ?? EMPTY_EVENTS}
          noFrames={noFrames}
          dispatch={dispatch}
        />,
      );
    }
  }
  return <div className="grid">{tiles}</div>;
});

function Empty({ strings }: { strings: ActivityState["strings"] }) {
  return (
    <div className="empty">
      <b>{strings.emptyTitle}</b>
      <span>{strings.emptyDetail}</span>
    </div>
  );
}

/** A segmented control of native radios, as Settings draws them. */
function Segmented<T extends string>({
  label,
  value,
  options,
  onChange,
}: {
  label: string;
  value: T;
  options: readonly (readonly [T, string])[];
  onChange: (value: T) => void;
}) {
  const name = useId();
  return (
    <fieldset className="segmented" aria-label={label}>
      {options.map(([option, title]) => (
        <label key={option} className="segment" data-checked={value === option ? "" : undefined}>
          <input
            type="radio"
            name={name}
            value={option}
            aria-label={title}
            checked={value === option}
            onChange={() => onChange(option)}
          />
          {title}
        </label>
      ))}
    </fieldset>
  );
}

const ActivityNav = memo(function ActivityNav({
  strings,
  filter,
  layout,
  dispatch,
}: {
  strings: ActivityState["strings"];
  filter: string;
  layout: ActivityState["layout"];
  dispatch: (a: any) => void;
}) {
  return (
    <nav>
      <strong>{strings.title}</strong>
      <input
        type="search"
        aria-label={strings.filter}
        placeholder={strings.filter}
        value={filter}
        onChange={(e) => dispatch({ type: "filter", value: e.target.value })}
      />
      <Segmented
        label={strings.layout}
        value={layout}
        options={[
          ["split", strings.layoutSplit],
          ["timeline", strings.layoutTimeline],
          ["grid", strings.layoutGrid],
        ]}
        onChange={(nextLayout) => dispatch({ type: "layout", value: nextLayout })}
      />
    </nav>
  );
});

export function ActivityView({
  state,
  dispatch,
  error,
  groups: projectedGroups,
  loadFrame = hostFrames,
}: {
  state: ActivityState;
  dispatch: (a: any) => void;
  error?: string;
  /** The App-level grouped projection, shared with the native follow subscription. */
  groups?: ActivityGroup[];
  /** Where frames come from: the host by default; the gallery and tests pass their own. */
  loadFrame?: FrameLoader;
}) {
  const groupsForRender = projectedGroups ?? groups(state);
  const selected = selectedSession(state);
  const body =
    state.layout === "timeline" ? (
      <Timeline
        groups={groupsForRender}
        eventsBySession={state.eventsBySession}
        selectedSessionID={state.selectedSessionID}
        strings={state.strings}
        dispatch={dispatch}
      />
    ) : state.layout === "grid" ? (
      <Grid
        groups={groupsForRender}
        eventsBySession={state.eventsBySession}
        noFrames={state.strings.noFrames}
        dispatch={dispatch}
      />
    ) : (
      <Split state={state} selected={selected} dispatch={dispatch} groups={groupsForRender} />
    );
  const viewing = state.viewing && state.layout !== "split" ? selected : undefined;
  return (
    <FrameLoaderProvider value={loadFrame}>
      <div className="activity">
        <ActivityNav strings={state.strings} filter={state.filter} layout={state.layout} dispatch={dispatch} />
        {error ? <div className="error">{error}</div> : body}
        {viewing && !error && <FrameDialog state={state} dispatch={dispatch} session={viewing} />}
      </div>
    </FrameLoaderProvider>
  );
}
