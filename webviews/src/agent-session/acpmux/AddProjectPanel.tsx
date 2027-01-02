import { KeyHint } from "../../ui/KeyHint";
import { useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent } from "react";
import { Combobox } from "../../ui/Combobox";
import { Dialog } from "../../ui/Dialog";
import { KeyboardScope } from "../../ui/KeyboardScope";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useAutoRetry } from "./autoRetry";
import { browseFailureMessage } from "./browseFailureModel";
import { useT } from "./i18n";
import {
  directoryName,
  projectDirectoryHost,
  type ProjectDirectory,
  type ProjectDirectoryHost,
} from "./projectDirectory";
import "./addProject.css";
import { type BrowseResult, isBrowseBusy } from "./addProjectPanelModel";

type Step = "environment" | "source" | "directory";
export type BrowseRequest = { deferPick?: boolean };
export type AddProjectPanelProps = {
  host?: ProjectDirectoryHost;
  localName?: string;
  peers?: readonly string[];
  /** Existing native folder chooser, used until a reviewed directory-list host operation exists. */
  onBrowse?(request?: BrowseRequest): Promise<BrowseResult> | BrowseResult | void;
  onPick(path: string): void;
  onClose(): void;
};

const EMPTY_PEERS: readonly string[] = [];

/** One command panel: its header, input and footer stay in place while its list changes. */
export function AddProjectPanel({
  host = projectDirectoryHost,
  localName,
  peers = EMPTY_PEERS,
  onBrowse,
  onPick,
  onClose,
}: AddProjectPanelProps) {
  const t = useT();
  const [step, setStep] = useState<Step>("environment");
  const [query, setQuery] = useState("");
  const [requested, setRequested] = useState("~");
  const [directory, setDirectory] = useState<ProjectDirectory>();
  const [loading, setLoading] = useState(false);
  const [browsing, setBrowsing] = useState(false);
  const [error, setError] = useState<string>();
  const [revealError, setRevealError] = useState<string>();
  const [retry, setRetry] = useState(0);
  const input = useRef<HTMLInputElement>(null);
  const request = useRef(0);
  const browseRequest = useRef(0);
  const revealRequest = useRef(0);
  const browsingRef = useRef(false);
  const mountedRef = useRef(true);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      browseRequest.current += 1;
      revealRequest.current += 1;
    };
  }, []);
  useLayoutEffect(() => {
    const field = input.current;
    if (!field) return;
    const doc = field.ownerDocument;
    const focusInput = () => {
      if (isPageHidden(doc)) return false;
      field.focus();
      return true;
    };
    if (focusInput()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      focusInput();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [step, directory?.path]);
  useEffect(() => {
    if (step !== "directory") return;
    const id = ++request.current;
    let live = true;
    setError(undefined);
    setRevealError(undefined);
    if (!host.list) {
      setLoading(false);
      return;
    }
    setLoading(true);
    void host
      .list(requested)
      .then((result) => {
        if (live && request.current === id) {
          setDirectory(result);
          setQuery("");
        }
      })
      .catch((failure: unknown) => {
        if (live && request.current === id) setError(failure instanceof Error ? failure.message : String(failure));
      })
      .finally(() => {
        if (live && request.current === id) setLoading(false);
      });
    return () => {
      live = false;
      setLoading(false);
    };
  }, [host, requested, step, retry]);

  // A folder list that failed is read again on its own (autoRetry.ts): asking again is the only answer, so it is not
  // the person's click. Only one that keeps failing says so, in one quiet line with no button.
  const listFailed = step === "directory" && host.list !== undefined ? error : undefined;
  const { stillTrying } = useAutoRetry(listFailed, () => setRetry((value) => value + 1), { busy: loading });

  const back = () => {
    browseRequest.current += 1;
    revealRequest.current += 1;
    browsingRef.current = false;
    setBrowsing(false);
    setStep(step === "directory" ? "source" : "environment");
    setQuery("");
    setError(undefined);
    setRevealError(undefined);
  };
  const browse = (path: string) => {
    setRequested(path);
    setRetry((value) => value + 1);
  };
  const add = () => {
    if (directory && !loading && !error) onPick(directory.path);
  };
  const choices =
    step === "environment"
      ? [
          { id: "local", label: localName || t("composer.thisMac"), disabled: false },
          ...peers.map((peer) => ({ id: `peer:${peer}`, label: peer, disabled: true })),
        ]
      : step === "source"
        ? [
            { id: "folder", label: t("project.localFolder"), disabled: false },
            { id: "new", label: t("project.new"), disabled: false },
            { id: "git", label: t("project.gitURL"), disabled: true },
            { id: "github", label: t("project.github"), disabled: true },
            { id: "other", label: t("project.otherSources"), disabled: true },
          ]
        : (loading || error ? [] : (directory?.directories ?? [])).map((path) => ({
            id: path,
            label: directoryName(path),
            disabled: false,
          }));
  const typed = query.trim().toLocaleLowerCase();
  // By id: the Combobox asks whether each suggestion is disabled on every key, and a folder of
  // thousands asked by a scan of the list each time cost a key half a second.
  const choiceById = new Map<string, (typeof choices)[number]>();
  const suggestionIds: string[] = [];
  for (let i = 0; i < choices.length; i += 1) {
    const choice = choices[i]!;
    choiceById.set(choice.id, choice);
    if (!typed || choice.label.toLocaleLowerCase().includes(typed)) suggestionIds.push(choice.id);
  }
  const chooseFolder = () => {
    if (host.list) {
      setStep("directory");
      setQuery("");
      return;
    }
    if (browsing || browsingRef.current) return;
    browsingRef.current = true;
    const id = ++browseRequest.current;
    setBrowsing(true);
    setError(undefined);
    void Promise.resolve()
      .then(() => onBrowse?.({ deferPick: true }))
      .then((path) => {
        if (!mountedRef.current || browseRequest.current !== id || isBrowseBusy(path)) return;
        if (typeof path === "string" && path) onPick(path);
        else if (path === undefined) onClose();
      })
      .catch((failure: unknown) => {
        if (mountedRef.current && browseRequest.current === id) setError(browseFailureMessage(failure));
      })
      .finally(() => {
        if (browseRequest.current === id) {
          browsingRef.current = false;
          if (mountedRef.current) setBrowsing(false);
        }
      });
  };
  const select = (id: string) => {
    const choice = choiceById.get(id);
    if (choice?.disabled) return;
    if (step === "environment" && choice?.id === "local") {
      setStep("source");
      setQuery("");
    } else if (step === "source" && (choice?.id === "folder" || choice?.id === "new")) chooseFolder();
    else if (step === "directory") {
      if (choice) browse(choice.id);
      else if (id.trim())
        browse(id.startsWith("/") || id.startsWith("~") ? id.trim() : `${directory?.path ?? "~"}/${id.trim()}`);
    }
  };
  const command = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (
      (event.metaKey || event.ctrlKey) &&
      !event.altKey &&
      !event.shiftKey &&
      event.key === "Enter" &&
      step === "directory"
    ) {
      event.preventDefault();
      event.stopPropagation();
      add();
    } else if (
      event.altKey &&
      !event.metaKey &&
      !event.ctrlKey &&
      !event.shiftKey &&
      event.key === "ArrowLeft" &&
      step !== "environment"
    ) {
      event.preventDefault();
      event.stopPropagation();
      back();
    }
  };
  const path = directory?.path ?? requested;
  const title =
    step === "environment" ? t("project.environment") : step === "source" ? t("project.add") : t("project.choose");
  return (
    <KeyboardScope handleKeyDown={command}>
      <div className="acpmux-add-project" data-add-project-step={step}>
        <div className="acpmux-add-project-heading">
          <button type="button" onClick={back} disabled={step === "environment"} aria-label={t("project.back")}>
            ←
          </button>
          <strong>{title}</strong>
          <button type="button" onClick={onClose} aria-label={t("project.close")}>
            ×
          </button>
        </div>
        <div className="acpmux-add-project-path">
          {step === "directory" ? (
            <>
              <button
                type="button"
                disabled={!directory?.parent || loading}
                onClick={() => browse(directory!.parent!)}
                aria-label={t("project.back")}
              >
                ↑
              </button>
              <span>
                {directory && path.startsWith(`${directory.home}/`)
                  ? `~/${path.slice(directory.home.length + 1)}`
                  : directory && path === directory.home
                    ? "~"
                    : path}
              </span>
            </>
          ) : (
            <span>{step === "environment" ? t("project.add") : localName || t("composer.thisMac")}</span>
          )}
        </div>
        <Combobox
          key={`${step}:${directory?.path ?? ""}`}
          inputRef={input}
          suggestions={suggestionIds}
          onQuery={setQuery}
          onSubmit={select}
          onCancel={onClose}
          cancelOnBlur={false}
          isItemDisabled={(id) => choiceById.get(id)?.disabled ?? step !== "directory"}
          autoHighlight
          rootClassName="acpmux-add-project-combobox"
          label={step === "directory" ? t("project.path") : title}
          placeholder={t("project.filter")}
          inputClassName="acpmux-add-project-input"
          listClassName="acpmux-add-project-list"
          itemClassName="acpmux-add-project-item"
          renderItem={(id) => {
            const choice = choiceById.get(id)!;
            return (
              <>
                <FolderIcon />
                <span className="acpmux-add-project-label">{choice.label}</span>
                {choice.disabled && <span className="acpmux-add-project-tag">{t("project.setupRequired")}</span>}
              </>
            );
          }}
          inline
        />
        <output
          className="acpmux-add-project-status"
          role={(error && !listFailed) || revealError ? "alert" : undefined}
        >
          {loading || browsing ? (
            t("project.loading")
          ) : listFailed ? (
            stillTrying ? (
              <span data-still-trying="">{t("project.stillLoading")}</span>
            ) : null
          ) : error ? (
            <>
              <span>{error}</span>
              <button type="button" disabled={browsing} onClick={() => chooseFolder()}>
                {/* retry-prompt-ok: opens the native folder chooser again, a sheet the person must want. */}
                {t("project.retry")}
              </button>
            </>
          ) : revealError ? (
            <span>{revealError}</span>
          ) : suggestionIds.length === 0 ? (
            t("project.emptyFolder")
          ) : null}
        </output>
        <div className="acpmux-add-project-actions">
          {step === "directory" && (
            <>
              <button
                type="button"
                disabled={!directory || loading || !!error || !host.reveal}
                onClick={() => {
                  if (directory && host.reveal) {
                    const revealId = ++revealRequest.current;
                    setRevealError(undefined);
                    void host.reveal(directory.path).catch((failure: unknown) => {
                      if (mountedRef.current && revealRequest.current === revealId) {
                        setRevealError(failure instanceof Error ? failure.message : String(failure));
                      }
                    });
                  }
                }}
              >
                {t("project.openFinder")}
              </button>
              <button
                type="button"
                className="acpmux-add-project-submit"
                disabled={!directory || loading || !!error}
                onClick={add}
              >
                {t("project.addFolder")} <KeyHint keys="⌘↩" />
              </button>
            </>
          )}
        </div>
        <div className="acpmux-add-project-footer">
          <span>
            <KeyHint keys="↑↓" /> {t("project.navigate")}
          </span>
          <span>
            <KeyHint keys="↩" /> {t("project.select")}
          </span>
          <span>
            <KeyHint keys="⌥←" /> {t("project.back")}
          </span>
          <span>
            <KeyHint keys={t("project.escape")} /> {t("project.close")}
          </span>
        </div>
      </div>
    </KeyboardScope>
  );
}

export function AddProjectDialog({ open, ...props }: AddProjectPanelProps & { open: boolean }) {
  const t = useT();
  if (!open) return null;
  return (
    <Dialog
      open={open}
      onOpenChange={(next) => {
        if (!next) props.onClose();
      }}
      label={t("project.add")}
      className="ui-glass ui-glass-floats acpmux-add-project-dialog"
    >
      <AddProjectPanel {...props} />
    </Dialog>
  );
}

function FolderIcon() {
  return (
    <svg
      width="16"
      height="16"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.25"
      aria-hidden="true"
    >
      <path d="M2 4h4l1.5 2H14v7H2z" />
    </svg>
  );
}
