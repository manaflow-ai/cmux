// Settings > Devices: pairing tickets. Make Ticket makes one one-time ticket for another computer; the host
// copies its join command itself, so this page never holds the ticket. Below it, every open ticket and every
// computer that used one, each with Revoke (a second click confirms). Texts come localized from the host.
import { useCallback, useState } from "react";
import { Button } from "../../../ui/Button";
import { deepEqual, useSettingsSelector, useStore } from "../context";
import type { DevicesPairingState } from "../ops";

export function PairingTicketsGroup() {
  const pairing = useSettingsSelector((s) => s.host?.devices_pairing ?? null, deepEqual);
  return pairing ? <PairingTickets pairing={pairing} /> : null;
}

function PairingTickets({ pairing }: { pairing: DevicesPairingState }) {
  const store = useStore();
  const [running, setRunning] = useState(false);
  const [confirming, setConfirming] = useState<string | null>(null);
  const [refusal, setRefusal] = useState<string | null>(null);
  // Another computer may have used a ticket since: the host reads again when the group mounts.
  const mounted = useCallback(
    (node: HTMLElement | null) => {
      if (node) void store.runPairing({ op: "refresh" });
    },
    [store],
  );
  const run = (gesture: Parameters<typeof store.runPairing>[0]) => {
    setRunning(true);
    setRefusal(null);
    setConfirming(null);
    void store
      .runPairing(gesture)
      .then(setRefusal)
      .finally(() => setRunning(false));
  };
  const error = refusal ?? pairing.error;
  return (
    <section className="group" data-devices-group="pairing" ref={mounted}>
      <h3 className="group-title">{pairing.title}</h3>
      <div className="rows">
        <div className="row">
          <div className="row-main">
            <div className="row-label">
              <div className="row-help">{pairing.help}</div>
            </div>
            <div className="row-control">
              <Button
                type="button"
                className="button"
                data-pairing-make=""
                disabled={running || pairing.busy}
                onClick={() => run({ op: "new" })}
              >
                {pairing.make_title}
              </Button>
            </div>
          </div>
          {/* Always mounted, so a screen reader hears the notice when it comes. */}
          <div className="row-help" role="status">
            {pairing.made}
          </div>
        </div>
        {error && (
          <div className="row">
            <div className="row-help" role="alert">
              {error}
            </div>
          </div>
        )}
      </div>
      <h3 className="group-title">{pairing.list_title}</h3>
      <div className="rows">
        {pairing.rows.length === 0 && (
          <div className="row">
            <div className="empty">{pairing.empty}</div>
          </div>
        )}
        {pairing.rows.map((row) => (
          <div className="row" key={row.id} data-pairing-row={row.id}>
            <div className="row-main">
              <div className="row-label">
                <div className="row-title">{row.title}</div>
                <div className="row-help">{row.subtitle}</div>
                {confirming === row.id && <div className="row-help">{pairing.revoke_help}</div>}
              </div>
              <Button
                type="button"
                className="button"
                data-pairing-revoke={row.id}
                aria-label={`${confirming === row.id ? pairing.revoke_confirm_title : pairing.revoke_title} ${row.title}`}
                disabled={running}
                onClick={() => (confirming === row.id ? run({ op: "revoke", id: row.id }) : setConfirming(row.id))}
                onBlur={() => setConfirming((current) => (current === row.id ? null : current))}
              >
                {confirming === row.id ? pairing.revoke_confirm_title : pairing.revoke_title}
              </Button>
            </div>
          </div>
        ))}
      </div>
    </section>
  );
}
