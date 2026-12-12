import { useNt } from "./strings";
import "./appSlot.css";

/// Why the extension the person picked (`tabs.newTabApp`) left its slot empty this visit, shown in the
/// slot's own room over cmux's composer: never an empty room with the reason only in a log. A failed
/// render names the host's reason as it is (a script's error and its file and line).
export function NewTabAppFailureNotice({ app, reason }: { app: string; reason: string }) {
  const nt = useNt();
  return (
    <output className="nt-app-failure" data-app={app}>
      <strong>{nt("appFailed.title", { app })}</strong>{" "}
      <span className="nt-app-failure-why">{reason || nt("appFailed.unknown")}</span> <span>{nt("appFailed.hint")}</span>
    </output>
  );
}
