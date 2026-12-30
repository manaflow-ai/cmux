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

const swallow = () => undefined;
const EMPTY_IDS: string[] = [];

// Debounced: the host answers every filter it hears with the whole Activity state (hostFilter.ts).
const filterToHost = hostFilterSender((value) => void native.request("filter", { value }).catch(swallow));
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
  let followKey = "";
  if (state.layout === "split") {
    followKey = state.selectedSessionID ?? "";
  } else {
    for (let i = 0; i < projectedGroups.length; i += 1) {
      const sessions = projectedGroups[i]!.sessions;
      for (let j = 0; j < sessions.length; j += 1) {
        const id = sessions[j]!.id;
        followKey = followKey ? `${followKey},${id}` : id;
      }
    }
  }
  useEffect(() => {
    const ids = followKey ? followKey.split(",") : EMPTY_IDS;
    void native.request("follow", { ids }).catch(swallow);
  }, [followKey]);
  // Stable across renders, so memoized rows (view.tsx SessionRow) skip a re-render on a state change.
  const dispatch = useCallback((action: any) => {
    setState((s) => reduceActivity(s, action));
    switch (action.type) {
      case "select":
        void native.request("select", { id: action.id }).catch(swallow);
        break;
      case "scrub":
        void native.request("scrub", { seq: action.seq ?? null }).catch(swallow);
        break;
      case "open":
        // A frame opened from the timeline or grid: its session and that frame, in one request.
        void native.request("open", { id: action.id, seq: action.seq ?? null }).catch(swallow);
        break;
      case "filter":
        filterToHost.update(action.value);
        break;
      case "layout":
        void native.request("layout", { value: action.value }).catch(swallow);
        break;
    }
  }, []);
  return <ActivityView state={state} dispatch={dispatch} error={error} groups={projectedGroups} />;
}

(document.documentElement as HTMLElement).dataset.cmuxWebviewKind = "agent-activity";
createRoot(document.getElementById("root")!).render(<App />);
