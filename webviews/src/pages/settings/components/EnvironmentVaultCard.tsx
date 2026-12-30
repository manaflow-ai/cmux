import { Fragment, useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { formatDate } from "../../../ui/intl";
import { Select } from "../../../ui/Select";
import { DOTENV_LINE_BREAK, parseDotenv, type DotenvPair } from "../../shared/dotenv";
import { useCardWindow, windowGap } from "../cardWindow";
import { useStore, useCardMemory } from "../context";
import { Icon } from "../icons";
import type { VaultDelivery, VaultEntry, VaultRun, VaultState } from "../ops";
import { locale, t } from "../strings";
import { GroupHeader } from "./GroupHeader";
import { SettingsErrorRow } from "./SettingsErrorRow";

// Settings > Cloud > Environment (RFD 0222 (c)1, hq#37585, cmux#76199): the person's vault through the
// daemon's `vault-env`. Variables (env delivery) are put on the machine, where agents read them;
// Secrets (proxy delivery) never are: agents see a placeholder the egress proxy fills in only for the
// allowed hosts. Every value is write-only: it is typed (or pasted from a .env) and sent on Save, and no
// answer carries it back, so a saved value is replaced, never shown. Rust checks everything; this card
// only asks, and refuses a key-shaped variable before sending so the person can keep it a secret.

/** The daemon's `vault.key_shaped_variable` rule: such a name is a secret, never a plain variable. */
export const KEY_SHAPED = /(^|_)(API_KEY|APIKEY|TOKEN|SECRET|SECRET_KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD)$/i;

/** The shape the daemon's `name_ok` starts from; reserved names (PATH, CMUX_*, ...) it refuses itself. */
const NAME_SHAPE = /^[A-Za-z_][A-Za-z0-9_]{0,127}$/;

/** The daemon's refusal codes the card explains; any other reads as the action's failure. */
const REFUSAL: Record<string, string> = {
  "vault.invalid_name": "settingsPage.vault.invalidName",
  "vault.invalid_hosts": "settingsPage.vault.invalidHosts",
  "vault.too_large": "settingsPage.vault.tooLarge",
  "vault.invalid_value": "settingsPage.vault.tooLarge",
  "vault.model_key_proxy_only": "settingsPage.vault.modelKeyProxyOnly",
};

const refusal = (code: string | undefined, action: VaultRun["action"]) =>
  t(REFUSAL[code ?? ""] ?? (action === "rm" ? "settingsPage.vault.deleteFailed" : "settingsPage.vault.saveFailed"));

/** Hosts as the person typed them: commas or spaces between, empties dropped. */
const parseHosts = (text: string) =>
  text
    .split(/[\s,]+/)
    .map((host) => host.trim().toLowerCase())
    .filter(Boolean);

/** Whether pasted text is a .env and not one multi-line value (a PEM key, a wrapped token): every line that is not
 * blank or a comment is `KEY=value`. */
const looksDotenv = (text: string) =>
  text
    .split(DOTENV_LINE_BREAK)
    .map((line) => line.trim())
    .filter((line) => line && !line.startsWith("#"))
    .every((line) => /^(export\s+)?[A-Za-z_][A-Za-z0-9_.-]*=/.test(line)) && parseDotenv(text) !== null;

/** A vault row's height before it is measured: a name and one line of details. */
const ROW_ESTIMATE = 64;

/** One write of a batch that the daemon refused, by name. */
export type BatchFailure = { name: string; message: string };

/** A delivery's entries (up to the vault's 512), or a pasted .env file's import rows, drawn as the page's window over them (cardWindow.ts): the rows near the
 * viewport, the focused one and the one whose form is open stay mounted. */
function VaultRows<Row extends { name: string }>({
  rows,
  editing,
  className = "vault-rows",
  children,
}: {
  rows: Row[];
  editing: string | null;
  className?: string;
  children: (entry: Row, measure: (node: HTMLElement | null) => void, index: number) => ReactNode;
}) {
  const keys = useMemo(() => rows.map((entry) => entry.name), [rows]);
  const keep = useMemo(() => new Set(editing === null ? [] : [editing]), [editing]);
  const {
    items: windowRows,
    list: listRef,
    padBottom,
    onFocus,
    onBlur,
    measure: measureRow,
  } = useCardWindow(keys, ROW_ESTIMATE, (index) => (keys[index] === editing ? "editing" : ""), keep);
  return (
    <div className={className} ref={listRef} style={{ paddingBottom: padBottom }} onFocus={onFocus} onBlur={onBlur}>
      {windowRows.map(({ index, key, gap }) => (
        <Fragment key={key}>
          {windowGap(gap)}
          {children(rows[index]!, measureRow, index)}
        </Fragment>
      ))}
    </div>
  );
}

const when = (ms: number) => formatDate(ms, locale(), { dateStyle: "medium", timeStyle: "short" });

type Failure = { message: string; keyShaped?: string } | null;

export function EnvironmentVaultCard() {
  const store = useStore();
  const [state, setState] = useCardMemory<VaultState>("environmentVault");
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<Failure>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const inFlight = useRef(false);
  const refresh = useCallback(async () => {
    const next = await store.vault();
    setState(next ?? { available: false, unsupported: true, entries: [], grants: [] });
  }, [store, setState]);
  useEffect(() => {
    void refresh();
  }, [refresh]);
  /** Writes in order, then one fresh read; answers the ones the daemon refused. Null when another write is
   * still in flight (nothing was sent). */
  const runMany = useCallback(
    (gestures: VaultRun[]): Promise<BatchFailure[] | null> => {
      if (inFlight.current) return Promise.resolve(null);
      inFlight.current = true;
      setBusy(true);
      setFailure(null);
      setNotice(null);
      const execute = async (): Promise<BatchFailure[]> => {
        const failed: BatchFailure[] = [];
        let warned = false;
        for (const gesture of gestures) {
          const reply = await store.runVault(gesture);
          if (reply.error !== undefined)
            failed.push({ name: gesture.params.name, message: refusal(reply.code, gesture.action) });
          else if (reply.result?.warning) warned = true;
        }
        if (warned) setNotice(t("settingsPage.vault.noHostsWarning"));
        if (failed.length < gestures.length) await refresh();
        return failed;
      };
      return execute().finally(() => {
        inFlight.current = false;
        setBusy(false);
      });
    },
    [store, refresh],
  );
  /** One write; true when the daemon took it, else its refusal shows above the lists. */
  const run = useCallback(
    async (gesture: VaultRun): Promise<boolean> => {
      const failed = await runMany([gesture]);
      if (failed === null) return false;
      if (failed.length > 0) setFailure({ message: failed[0]!.message });
      return failed.length === 0;
    },
    [runMany],
  );
  // No `vault-env-v1` on this daemon: the card is not drawn at all.
  if (state?.unsupported) return null;
  const loading = state === null;
  const available = state?.available === true;
  const readFailed = available && state.error !== undefined;
  const refreshLabel = t("settingsPage.vault.refresh");
  return (
    <section className="group" data-card="environmentVault" data-cmux-sensitive="" aria-busy={busy || loading}>
      <GroupHeader title={t("settingsPage.vault.title")} help={t("settingsPage.vault.help")}>
        {available && (
          <Button
            icon
            variant="ghost"
            data-vault="refresh"
            disabled={busy}
            onClick={() => void refresh()}
            aria-label={refreshLabel}
            title={refreshLabel}
          >
            <Icon name="reset" />
          </Button>
        )}
      </GroupHeader>
      <div className="rows models-rows">
        {loading && <output className="row row-help">{t("settingsPage.vault.loading")}</output>}
        {state && !available && (
          <div className="row" data-vault-unavailable="">
            <span className="row-help">{t("settingsPage.vault.unavailable")}</span>
          </div>
        )}
        {readFailed && (
          <SettingsErrorRow
            message={t("settingsPage.vault.loadFailed")}
            retry={busy ? undefined : () => void refresh()}
          />
        )}
        {notice && (
          <output className="row row-help" data-vault-notice="">
            {notice}
          </output>
        )}
        {available && !readFailed && (
          <VaultLists
            entries={state.entries}
            busy={busy}
            failure={failure}
            clearFailure={() => setFailure(null)}
            run={run}
            runMany={runMany}
            refuse={(name, offerSecret = true) =>
              setFailure({
                message: t("settingsPage.vault.keyShaped", name),
                ...(offerSecret ? { keyShaped: name } : {}),
              })
            }
          />
        )}
      </div>
    </section>
  );
}

/** Variables beside Secrets, each saying in one line where its value goes (the difference that matters). */
function VaultKinds() {
  return (
    <div className="row vault-kinds" data-vault-kinds="">
      {(["env", "proxy"] as const).map((delivery) => (
        <div className="vault-kind" key={delivery} data-vault-kind={delivery}>
          <div className="row-title">
            <Icon name={delivery === "env" ? "eye" : "eye.slash"} />
            {t(delivery === "env" ? "settingsPage.vault.variables" : "settingsPage.vault.secrets")}
          </div>
          <div className="row-help">
            {t(delivery === "env" ? "settingsPage.vault.variablesHelp" : "settingsPage.vault.secretsHelp")}
          </div>
        </div>
      ))}
    </div>
  );
}

/** The lists and their forms; split out so the gallery draws them from a fixed state. */
export function VaultLists({
  entries,
  busy,
  failure,
  clearFailure,
  run,
  runMany,
  refuse,
}: {
  entries: VaultEntry[];
  busy: boolean;
  failure: Failure;
  clearFailure: () => void;
  run: (gesture: VaultRun) => Promise<boolean>;
  runMany: (gestures: VaultRun[]) => Promise<BatchFailure[] | null>;
  /** A key-shaped name refused as a variable; `offerSecret` false (from Edit) offers no move to the Secrets row. */
  refuse: (name: string, offerSecret?: boolean) => void;
}) {
  // One form at a time is open besides the two add rows: an entry's edit or the .env import.
  const [editing, setEditing] = useState<string | null>(null);
  const [confirming, setConfirming] = useState<string | null>(null);
  const [importing, setImporting] = useState<{ text: string; at: number } | null>(null);
  // A refused variable's name and value move into the Secrets add row as they were: nothing is retyped.
  const [carried, setCarried] = useState<{ name: string; value: string; at: number } | null>(null);
  const [lastDraft, setLastDraft] = useState<{ name: string; value: string } | null>(null);
  const names = useMemo(() => {
    const map = new Map<string, (typeof entries)[number]>();
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      map.set(entry.name, entry);
    }
    return map;
  }, [entries]);
  const add = async (draft: { name: string; value: string; delivery: VaultDelivery; hosts: string[] }) => {
    const name = draft.name.trim();
    setLastDraft({ name, value: draft.value });
    if (draft.delivery === "env" && KEY_SHAPED.test(name)) {
      refuse(name);
      return false;
    }
    const savedEntry = names.get(name);
    // The Variables row never turns a saved secret into a variable: a new value there keeps it a secret, with its
    // hosts. A saved secret replaced from the Secrets row keeps its hosts unless new ones are typed.
    const keepsSecret = draft.delivery === "env" && savedEntry?.delivery === "proxy";
    const keepsHosts = savedEntry?.delivery === "proxy" && draft.hosts.length === 0;
    const params = {
      name,
      value: draft.value,
      ...(keepsSecret ? {} : { delivery: draft.delivery }),
      ...(draft.delivery === "proxy" && !keepsHosts ? { allowedHosts: draft.hosts } : {}),
    };
    const saved = await run({ action: "set", params });
    // The row empties itself; `carried` stays as the rows' key so neither row remounts on a save.
    if (saved) setLastDraft(null);
    return saved;
  };
  const errorRow = failure && (
    <div className="row settings-error-row" data-vault-failure={failure.keyShaped ? "keyShaped" : ""}>
      <span className="row-error" role="alert">
        <Icon name="warning" />
        {failure.message}
      </span>
      {failure.keyShaped && (
        <span className="row-control">
          <Button
            type="button"
            data-vault="useSecret"
            disabled={busy}
            onClick={() => {
              const name = failure.keyShaped!;
              const moved: { name: string; value: string } =
                lastDraft !== null && lastDraft.name === name ? lastDraft : { name, value: "" };
              setLastDraft(null);
              clearFailure();
              setCarried({ ...moved, at: Date.now() });
            }}
          >
            {t("settingsPage.vault.useSecret")}
          </Button>
        </span>
      )}
    </div>
  );
  const list = (delivery: VaultDelivery) => {
    const rows = entries.filter((entry) => entry.delivery === delivery);
    const env = delivery === "env";
    return (
      <div className="vault-list" data-vault-list={delivery}>
        <div className="row vault-list-head">
          <div className="row-title">{t(env ? "settingsPage.vault.variables" : "settingsPage.vault.secrets")}</div>
        </div>
        <VaultRows rows={rows} editing={editing}>
          {(entry, measure, index) => (
            <div className="row environment-row" ref={measure} data-index={index} data-vault-entry={entry.name}>
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">
                    <code>{entry.name}</code>
                  </div>
                  <div className="row-help">
                    {t("settingsPage.vault.details", entry.revision, when(entry.updatedAt))}
                    {!env &&
                      " · " +
                        (entry.allowedHosts.length > 0
                          ? t("settingsPage.vault.hostsList", entry.allowedHosts.join(", "))
                          : t("settingsPage.vault.noHosts"))}
                  </div>
                </div>
                <span className="row-control">
                  <Button
                    type="button"
                    variant="ghost"
                    data-vault-action="edit"
                    disabled={busy || editing === entry.name}
                    onClick={() => {
                      clearFailure();
                      setConfirming(null);
                      setEditing(entry.name);
                    }}
                  >
                    {t("settingsPage.vault.edit")}
                  </Button>
                  {confirming === entry.name ? (
                    <Button
                      type="button"
                      danger
                      data-vault-action="confirmDelete"
                      disabled={busy}
                      autoFocus
                      onBlur={() => setConfirming(null)}
                      onClick={async () => {
                        setConfirming(null);
                        await run({ action: "rm", params: { name: entry.name } });
                      }}
                    >
                      {t("settingsPage.vault.confirmDelete")}
                    </Button>
                  ) : (
                    <Button
                      type="button"
                      variant="ghost"
                      data-vault-action="delete"
                      disabled={busy}
                      onClick={() => setConfirming(entry.name)}
                    >
                      {t("settingsPage.vault.delete")}
                    </Button>
                  )}
                </span>
              </div>
              {editing === entry.name && (
                <EditForm
                  entry={entry}
                  busy={busy}
                  onSave={async ({ value, delivery, hosts }) => {
                    if (delivery === "env" && KEY_SHAPED.test(entry.name)) return refuse(entry.name, false);
                    const policy = {
                      delivery,
                      ...(delivery === "proxy" ? { allowedHosts: hosts } : {}),
                    };
                    // A new value replaces the saved one with its policy in one write; without one only the policy moves.
                    const gesture: VaultRun = value
                      ? { action: "set", params: { name: entry.name, value, ...policy } }
                      : { action: "policy", params: { name: entry.name, ...policy } };
                    if (await run(gesture)) setEditing(null);
                  }}
                  onCancel={() => setEditing(null)}
                />
              )}
            </div>
          )}
        </VaultRows>
        <AddRow
          key={`${delivery}:${carried?.at ?? 0}`}
          delivery={delivery}
          initial={env ? null : carried}
          busy={busy}
          replaces={(name) => names.has(name.trim())}
          onAdd={add}
          onDotenv={(text) => {
            clearFailure();
            setEditing(null);
            setImporting({ text, at: Date.now() });
          }}
        />
      </div>
    );
  };
  return (
    <div data-cmux-sensitive="">
      <VaultKinds />
      {errorRow}
      {importing ? (
        <DotenvImport
          key={importing.at}
          initialText={importing.text}
          saved={names}
          busy={busy}
          runMany={runMany}
          onDone={() => setImporting(null)}
        />
      ) : (
        <div className="row vault-import-row">
          <span className="row-help">{t("settingsPage.vault.pasteHint")}</span>
          <span className="row-control">
            <Button
              type="button"
              variant="ghost"
              data-vault="import"
              disabled={busy}
              onClick={() => {
                clearFailure();
                setEditing(null);
                setImporting({ text: "", at: Date.now() });
              }}
            >
              {t("settingsPage.vault.importDotenv")}
            </Button>
          </span>
        </div>
      )}
      {list("env")}
      {list("proxy")}
    </div>
  );
}

/** A value field: what is typed shows for a variable, and is masked for a secret until Show. */
function ValueField({
  value,
  masked,
  placeholder,
  onChange,
  onEnter,
  onDotenv,
  autoFocus,
}: {
  value: string;
  masked: boolean;
  placeholder: string;
  onChange: (value: string) => void;
  onEnter?: () => void;
  onDotenv?: (text: string) => void;
  autoFocus?: boolean;
}) {
  const [shown, setShown] = useState(false);
  const label = t(shown ? "settingsPage.vault.hideValue" : "settingsPage.vault.showValue");
  return (
    <span className="vault-value">
      <Input
        className="field"
        data-vault-field="value"
        type={masked && !shown ? "password" : "text"}
        value={value}
        placeholder={placeholder}
        aria-label={t("settingsPage.vault.value")}
        spellCheck={false}
        autoComplete={masked ? "new-password" : "off"}
        autoFocus={autoFocus}
        onChange={(event) => onChange(event.currentTarget.value)}
        onKeyDown={(event) => {
          if (event.key === "Enter" && onEnter) {
            event.preventDefault();
            onEnter();
          }
        }}
        onPaste={(event) => {
          // Only several lines read as a .env here: one value may well hold `=` (a base64 token).
          const text = event.clipboardData.getData("text/plain");
          if (onDotenv && /\r?\n/.test(text.trim()) && looksDotenv(text)) {
            event.preventDefault();
            onDotenv(text);
          }
        }}
      />
      {masked && (
        <Button
          icon
          type="button"
          variant="ghost"
          data-vault="reveal"
          aria-label={label}
          title={label}
          aria-pressed={shown}
          onClick={() => setShown((now) => !now)}
        >
          <Icon name={shown ? "eye.slash" : "eye"} />
        </Button>
      )}
    </span>
  );
}

/** The blank row under a list, always there to type into: name, value and (a secret) its hosts. A pasted .env
 * (several KEY=value lines) opens the import instead. */
function AddRow({
  delivery,
  initial,
  busy,
  replaces,
  onAdd,
  onDotenv,
}: {
  delivery: VaultDelivery;
  initial?: { name: string; value: string } | null;
  busy: boolean;
  replaces: (name: string) => boolean;
  onAdd: (draft: { name: string; value: string; delivery: VaultDelivery; hosts: string[] }) => Promise<boolean>;
  onDotenv: (text: string) => void;
}) {
  const [name, setName] = useState(initial?.name ?? "");
  const [value, setValue] = useState(initial?.value ?? "");
  const [hosts, setHosts] = useState("");
  const secret = delivery === "proxy";
  const ready = !busy && name.trim() !== "" && value !== "";
  const submit = async () => {
    if (!ready) return;
    if (await onAdd({ name, value, delivery, hosts: parseHosts(hosts) })) {
      setName("");
      setValue("");
      setHosts("");
    }
  };
  const looksSecret = !secret && KEY_SHAPED.test(name.trim());
  return (
    <div className="row vault-add" data-vault-form={delivery}>
      <div className="vault-add-fields">
        <Input
          className="field vault-name"
          data-vault-field="name"
          value={name}
          placeholder={secret ? "API_TOKEN" : "NODE_ENV"}
          aria-label={t("settingsPage.vault.name")}
          spellCheck={false}
          autoComplete="off"
          autoCapitalize="off"
          onChange={(event) => setName(event.currentTarget.value)}
          onPaste={(event) => {
            const text = event.clipboardData.getData("text/plain");
            if (parseDotenv(text)) {
              event.preventDefault();
              onDotenv(text);
            }
          }}
        />
        <ValueField
          value={value}
          masked={secret}
          placeholder={t("settingsPage.vault.value")}
          autoFocus={initial?.value === ""}
          onChange={setValue}
          onEnter={() => void submit()}
          onDotenv={onDotenv}
        />
        {secret && (
          <Input
            className="field vault-hosts"
            data-vault-field="hosts"
            value={hosts}
            spellCheck={false}
            autoFocus={!!initial?.value}
            aria-label={t("settingsPage.vault.hosts")}
            placeholder="api.example.com"
            onChange={(event) => setHosts(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                void submit();
              }
            }}
          />
        )}
        <Button type="button" data-vault="add" disabled={!ready} onClick={() => void submit()}>
          {t(replaces(name) ? "settingsPage.vault.replace" : "settingsPage.vault.add")}
        </Button>
      </div>
      {looksSecret && (
        <div className="row-help vault-hint" data-vault-hint="keyShaped">
          {t("settingsPage.vault.keyShaped", name.trim())}
        </div>
      )}
      {secret && <div className="row-help">{t("settingsPage.vault.hostsHelp")}</div>}
    </div>
  );
}

/** Edit: a new value (left empty, the saved one stays), the kind and, for a secret, its hosts. */
export function EditForm({
  entry,
  busy,
  onSave,
  onCancel,
}: {
  entry: VaultEntry;
  busy: boolean;
  onSave: (draft: { value: string; delivery: VaultDelivery; hosts: string[] }) => void | Promise<void>;
  onCancel: () => void;
}) {
  const [value, setValue] = useState("");
  const [delivery, setDelivery] = useState<VaultDelivery>(entry.delivery);
  const [hosts, setHosts] = useState(entry.allowedHosts.join(", "));
  const save = () => void onSave({ value, delivery, hosts: parseHosts(hosts) });
  return (
    <div className="host-form environment-form" data-vault-policy={entry.name}>
      <label className="host-field">
        <span className="row-help">{t("settingsPage.vault.newValue")}</span>
        <ValueField
          value={value}
          masked={delivery === "proxy"}
          placeholder={t("settingsPage.vault.keepValue")}
          autoFocus
          onChange={setValue}
          onEnter={save}
        />
      </label>
      <label className="host-field">
        <span className="row-help">{t("settingsPage.vault.kind")}</span>
        <Select
          label={t("settingsPage.vault.kind")}
          value={delivery}
          closeOnPick
          options={[
            { value: "env", label: t("settingsPage.vault.asVariable") },
            { value: "proxy", label: t("settingsPage.vault.asSecret") },
          ]}
          onChange={(next: string) => setDelivery(next as VaultDelivery)}
        />
      </label>
      {delivery === "proxy" && (
        <>
          <label className="host-field">
            <span className="row-help">{t("settingsPage.vault.hosts")}</span>
            <Input
              className="field"
              data-vault-field="hosts"
              value={hosts}
              spellCheck={false}
              placeholder="api.example.com"
              onChange={(event) => setHosts(event.currentTarget.value)}
            />
          </label>
          <div className="row-help">{t("settingsPage.vault.hostsHelp")}</div>
        </>
      )}
      <div className="host-actions">
        <Button type="button" data-vault="save" disabled={busy} onClick={save}>
          {t("settingsPage.vault.save")}
        </Button>
        <Button type="button" variant="ghost" data-vault="cancel" disabled={busy} onClick={onCancel}>
          {t("settingsPage.vault.cancel")}
        </Button>
      </div>
    </div>
  );
}

type ImportRow = DotenvPair & { delivery: VaultDelivery; include: boolean; valid: boolean; error?: string };

const importRows = (pairs: DotenvPair[], saved: Map<string, VaultEntry>): ImportRow[] =>
  pairs.map((pair) => {
    const valid = NAME_SHAPE.test(pair.name) && pair.value !== "";
    const delivery = KEY_SHAPED.test(pair.name) ? "proxy" : (saved.get(pair.name)?.delivery ?? "env");
    return { ...pair, delivery, include: valid, valid };
  });

/** A .env's KEY=value lines, read into rows to check before anything is sent: each keeps a kind (a key-shaped name
 * is a secret), the new secrets share the hosts typed here, and a name already saved says it replaces. The values
 * are never drawn: the text box goes once the lines are read. */
export function DotenvImport({
  initialText,
  saved,
  busy,
  runMany,
  onDone,
}: {
  initialText: string;
  saved: Map<string, VaultEntry>;
  busy: boolean;
  runMany: (gestures: VaultRun[]) => Promise<BatchFailure[] | null>;
  onDone: () => void;
}) {
  const [rows, setRows] = useState<ImportRow[] | null>(() => {
    const pairs = parseDotenv(initialText);
    return pairs ? importRows(pairs, saved) : null;
  });
  const [text, setText] = useState("");
  const [hosts, setHosts] = useState("");
  const [fileFailed, setFileFailed] = useState(false);
  const file = useRef<HTMLInputElement>(null);
  // Read on a paste, a file or the button, never per keystroke: `FOO=` half typed is not a line yet.
  const [unread, setUnread] = useState(false);
  const read = (next: string) => {
    const pairs = parseDotenv(next);
    setUnread(!pairs);
    if (pairs) {
      setRows(importRows(pairs, saved));
      setText("");
    } else setText(next);
  };
  const edit = (name: string, patch: Partial<ImportRow>) =>
    setRows((now) => now?.map((row) => (row.name === name ? { ...row, ...patch } : row)) ?? null);
  const picked = rows?.filter((row) => row.include) ?? [];
  const newSecrets = picked.some((row) => row.delivery === "proxy" && saved.get(row.name)?.delivery !== "proxy");
  const save = async () => {
    const typedHosts = parseHosts(hosts);
    const gestures: VaultRun[] = picked.map((row) => {
      const keepsHosts = saved.get(row.name)?.delivery === "proxy";
      return {
        action: "set",
        params: {
          name: row.name,
          value: row.value,
          delivery: row.delivery,
          // A saved secret keeps its hosts; a new one goes to the hosts typed here.
          ...(row.delivery === "proxy" && !keepsHosts ? { allowedHosts: typedHosts } : {}),
        },
      };
    });
    const failed = await runMany(gestures);
    if (failed === null) return;
    if (failed.length === 0) return onDone();
    const byName = new Map<string, string>();
    for (let i = 0; i < failed.length; i += 1) {
      const failure = failed[i]!;
      byName.set(failure.name, failure.message);
    }
    // What was saved leaves the list; what was refused stays, with its reason.
    setRows(
      (now) =>
        now
          ?.filter((row) => !row.include || byName.has(row.name))
          .map((row) => ({ ...row, error: byName.get(row.name) })) ?? null,
    );
  };
  return (
    <div className="row vault-import" data-vault-import="">
      <div className="row-title">{t("settingsPage.vault.importDotenv")}</div>
      {rows === null ? (
        <>
          <textarea
            className="field vault-import-text"
            data-vault-field="dotenv"
            value={text}
            rows={5}
            spellCheck={false}
            autoFocus
            aria-label={t("settingsPage.vault.importDotenv")}
            placeholder={"NODE_ENV=production\nSTRIPE_SECRET_KEY=sk_live_..."}
            onChange={(event) => {
              setUnread(false);
              setText(event.currentTarget.value);
            }}
            onPaste={(event) => {
              const pasted = event.clipboardData.getData("text/plain");
              if (parseDotenv(pasted)) {
                event.preventDefault();
                read(pasted);
              }
            }}
          />
          <div className="row-help">
            {t(unread ? "settingsPage.vault.importNothing" : "settingsPage.vault.importHelp")}
          </div>
          {fileFailed && (
            <span className="row-error" role="alert">
              <Icon name="warning" />
              {t("settingsPage.vault.fileFailed")}
            </span>
          )}
        </>
      ) : (
        <>
          <VaultRows rows={rows} editing={null} className="vault-import-rows">
            {(row, measure, index) => {
              const keyShaped = KEY_SHAPED.test(row.name);
              return (
                <div
                  className="vault-import-entry"
                  ref={measure}
                  data-index={index}
                  data-vault-import-entry={row.name}
                  data-included={row.include || undefined}
                >
                  <div className="vault-import-main">
                    <label className="vault-import-name">
                      <input
                        type="checkbox"
                        aria-label={row.name}
                        checked={row.include}
                        disabled={!row.valid || busy}
                        onChange={(event) => edit(row.name, { include: event.currentTarget.checked })}
                      />
                      <code>{row.name}</code>
                    </label>
                    {(!row.valid || saved.has(row.name)) && (
                      <span className="row-help">
                        {!row.valid ? t("settingsPage.vault.invalidName") : t("settingsPage.vault.replaces")}
                      </span>
                    )}
                  </div>
                  <Select
                    label={t("settingsPage.vault.kind")}
                    value={row.delivery}
                    closeOnPick
                    disabled={!row.include || keyShaped || busy}
                    options={[
                      { value: "env", label: t("settingsPage.vault.asVariable") },
                      { value: "proxy", label: t("settingsPage.vault.asSecret") },
                    ]}
                    onChange={(next: string) => edit(row.name, { delivery: next as VaultDelivery })}
                  />
                  {row.error && (
                    <span className="row-error vault-import-error" role="alert">
                      <Icon name="warning" />
                      {row.error}
                    </span>
                  )}
                </div>
              );
            }}
          </VaultRows>
          {newSecrets && (
            <>
              <label className="host-field">
                <span className="row-help">{t("settingsPage.vault.hosts")}</span>
                <Input
                  className="field"
                  data-vault-field="hosts"
                  value={hosts}
                  spellCheck={false}
                  placeholder="api.example.com"
                  onChange={(event) => setHosts(event.currentTarget.value)}
                />
              </label>
              <div className="row-help">{t("settingsPage.vault.importHostsHelp")}</div>
            </>
          )}
        </>
      )}
      <div className="host-actions">
        {rows !== null && (
          <Button type="button" data-vault="save" disabled={busy || picked.length === 0} onClick={() => void save()}>
            {t("settingsPage.vault.save")}
          </Button>
        )}
        {rows === null && (
          <Button type="button" data-vault="read" disabled={!text.trim()} onClick={() => read(text)}>
            {t("settingsPage.vault.importDotenv")}
          </Button>
        )}
        {rows === null && (
          <Button type="button" variant="ghost" data-vault="chooseFile" onClick={() => file.current?.click()}>
            {t("settingsPage.vault.chooseFile")}
          </Button>
        )}
        <Button type="button" variant="ghost" data-vault="cancel" disabled={busy} onClick={onDone}>
          {t("settingsPage.vault.cancel")}
        </Button>
        <input
          ref={file}
          type="file"
          hidden
          aria-label={t("settingsPage.vault.chooseFile")}
          onChange={(event) => {
            const chosen = event.currentTarget.files?.[0];
            event.currentTarget.value = "";
            if (!chosen) return;
            setFileFailed(false);
            void chosen.text().then(
              (contents) => (parseDotenv(contents) ? read(contents) : setFileFailed(true)),
              () => setFileFailed(true),
            );
          }}
        />
      </div>
    </div>
  );
}
