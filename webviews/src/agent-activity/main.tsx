// DESKTOP-FEEL (R139): the shared desktop layer loads first.
import "../pages/shared/desktop";
import { useCallback, useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { groups, initialActivityState, reduceActivity } from "./model";
import { native } from "./native";
import "../ui/ui.css";
import "./styles.css";
import { ActivityView } from "./view";
import { hostFilterSender } from "./hostFilter";

// Debounced: the host answers every filter it hears with the whole Activity state (hostFilter.ts).
const filterToHost = hostFilterSender((value) => void native.request("filter", { value }).catch(() => undefined));
window.addEventListener("pagehide", () => filterToHost.flush());

function App() {
  const [state, setState] = useState(initialActivityState);
  const [error, setError] = useState<string>();
  useEffect(() => {
    native.onState((raw) => setState((current) => reduceActivity(current, { type: "snapshot", state: raw })));
    native.request("ready").catch((e) => setError(String(e)));
    return () => {
      delete (window as any).cmuxActivityReceive;
    };
  }, []);
  const projectedGroups = groups(state);
  const followIDs =
    state.layout === "split"
      ? state.selectedSessionID
        ? [state.selectedSessionID]
        : []
      : projectedGroups.flatMap((group) => group.sessions).map((session) => session.id);
  const followKey = followIDs.join(",");
  useEffect(() => {
    const ids = followKey ? followKey.split(",") : [];
    void native.request("follow", { ids }).catch(() => undefined);
  }, [followKey]);
  // Stable across renders, so memoized rows (view.tsx SessionRow) skip a re-render on a state change.
  const dispatch = useCallback((action: any) => {
    setState((s) => reduceActivity(s, action));
    if (action.type === "select") void native.request("select", { id: action.id }).catch(() => undefined);
    if (action.type === "scrub") void native.request("scrub", { seq: action.seq ?? null }).catch(() => undefined);
    // A frame opened from the timeline or grid: its session and that frame, in one request.
    if (action.type === "open")
      void native.request("open", { id: action.id, seq: action.seq ?? null }).catch(() => undefined);
    if (action.type === "filter") filterToHost.update(action.value);
    if (action.type === "layout") void native.request("layout", { value: action.value }).catch(() => undefined);
  }, []);
  return <ActivityView state={state} dispatch={dispatch} error={error} groups={projectedGroups} />;
}

(document.documentElement as HTMLElement).dataset.cmuxWebviewKind = "agent-activity";
createRoot(document.getElementById("root")!).render(<App />);
