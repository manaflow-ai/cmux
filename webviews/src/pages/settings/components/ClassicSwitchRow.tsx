// Updates > App Update: Switch to cmux Classic. cmux NEXT took Classic's place (same app, same update
// feed), so this row is the way back: the host asks in a native dialog (what stops, what stays), then
// downloads Classic's last release, checks it, puts it in place of this app and quits into it. The row
// looks like the Go Back row beside it: one quiet button, the host's reason under it when it would not
// run. Every text is the host's.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import type { ClassicSwitch } from "../ops";

type Props = {
  classic: ClassicSwitch;
  /** Locks the button while another of the card's actions runs. */
  busy?: boolean;
  /** Runs the switch; answers the host's refusal, else null (it quit into Classic, or the person cancelled). */
  onSwitch: () => Promise<string | null>;
};

export function ClassicSwitchRow({ classic, busy = false, onSwitch }: Props) {
  const [running, setRunning] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const refused = classic.refusal !== null;
  const run = async () => {
    setRunning(true);
    setFailure(null);
    const why = await onSwitch();
    // Success quits the app; a cancel or a refusal brings the button back (a refusal with its reason).
    setRunning(false);
    setFailure(why);
  };
  const note = classic.refusal ?? failure;
  return (
    <div
      className="row classic-switch"
      tabIndex={-1}
      data-action-row=""
      data-classic-switch={classic.version}
      data-refused={refused ? "" : undefined}
      data-running={running ? "" : undefined}
    >
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">{classic.title}</div>
          <div className="row-help">{classic.detail}</div>
          {note && (
            <div className="row-error" id="classic-switch-note" data-classic-switch-refusal="">
              {note}
            </div>
          )}
        </div>
        <div className="row-control action-row-control">
          <Button
            variant="subtle"
            type="button"
            className="button"
            data-classic-switch-go=""
            disabled={refused || running || busy}
            aria-describedby={note ? "classic-switch-note" : undefined}
            onClick={() => void run()}
          >
            {classic.action}
          </Button>
        </div>
      </div>
    </div>
  );
}
