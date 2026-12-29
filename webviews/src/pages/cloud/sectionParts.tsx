// Small parts the detail sections share: the "Not available yet" note, a number field that submits on
// plain Return, and byte sizes.
import { useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import type { Strings } from "../shared/i18n";
import { SECTION_OPS, type DetailSection, type MachineDetail } from "./detail";
import { plain } from "./model";
import type { CloudStore } from "./store";
import { format, L } from "./strings";
import { intl } from "../../ui/intl";

const NON_DIGIT_RE = /[^0-9]/g;
const BYTE_NUMBER_OPTIONS: Intl.NumberFormatOptions = { maximumFractionDigits: 1 };

async function runPortSubmit(onSubmit: (port: number) => Promise<boolean>, port: number): Promise<boolean> {
  return onSubmit(port);
}

export interface SectionProps {
  store: CloudStore;
  machine: string;
  detail: MachineDetail;
  /** Ops the owner does not serve yet. */
  unavailable: readonly string[];
  strings: Strings;
}

export const isUnavailable = (unavailable: readonly string[], section: DetailSection) =>
  unavailable.includes(SECTION_OPS[section]);

export function Unavailable({ t }: { t: (key: string) => string }) {
  return <p className="cloud-muted cloud-unavailable">{t(L.unavailable)}</p>;
}

function dispatchPlainKeys(event: KeyboardEvent, onReturn: () => void, onEscape?: () => void) {
  if (!plain(event) || event.shiftKey) return;
  if (event.key === "Enter") onReturn();
  else if (event.key === "Escape" && onEscape) onEscape();
  else return;
  event.preventDefault();
  event.stopPropagation();
}

/** Calls `onKey` for plain Return (and Escape when given); chords never act (model.ts `plain`). */
export function plainKeys(onReturn: () => void, onEscape?: () => void) {
  return (event: KeyboardEvent) => dispatchPlainKeys(event, onReturn, onEscape);
}

/** A port number field (1 to 65535) with a submit button; plain Return submits too. */
export function PortField({
  label,
  button,
  inputClass,
  buttonClass,
  before,
  pending = false,
  busyLabel,
  onSubmit,
}: {
  label: string;
  button: string;
  inputClass: string;
  buttonClass: string;
  before?: ReactNode;
  pending?: boolean;
  busyLabel: string;
  onSubmit: (port: number) => Promise<boolean>;
}) {
  const [value, setValue] = useState("");
  const submitting = useRef(false);
  const [waiting, setWaiting] = useState(false);
  const busy = pending || waiting;
  const port = Number(value);
  const valid = value !== "" && Number.isInteger(port) && port > 0 && port < 65536;
  const submit = () => {
    if (!valid || busy || submitting.current) return;
    submitting.current = true;
    setWaiting(true);
    void runPortSubmit(onSubmit, port)
      .then((ok) => {
        if (ok) setValue("");
      })
      .finally(() => {
        submitting.current = false;
        setWaiting(false);
      });
  };
  return (
    <span className="cloud-inline-form">
      {before}
      <input
        className={`cloud-input cloud-port-input ${inputClass}`}
        inputMode="numeric"
        placeholder={label}
        aria-label={label}
        disabled={busy}
        value={value}
        onChange={(event) => setValue(event.target.value.replace(NON_DIGIT_RE, ""))}
        onKeyDown={(event) => dispatchPlainKeys(event, submit)}
      />
      <button
        type="button"
        className={`cloud-button ${buttonClass}`}
        aria-label={label}
        disabled={!valid || busy}
        aria-busy={busy}
        // tooltip-allow: the button is a glyph ("+"), with no words of its own.
        title={busy ? busyLabel : label}
        onClick={submit}
      >
        {busy ? <output aria-label={busyLabel}>…</output> : button}
      </button>
    </span>
  );
}

export function formatBytes(bytes: number, strings: Strings): string {
  const { t, language } = strings;
  const number = (value: number) => intl.NumberFormat(language, BYTE_NUMBER_OPTIONS).format(value);
  if (bytes < 1024) return format(t(L.bytes), { value: number(bytes) });
  if (bytes < 1024 * 1024) return format(t(L.kilobytes), { value: number(bytes / 1024) });
  return format(t(L.megabytes), { value: number(bytes / (1024 * 1024)) });
}
