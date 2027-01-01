// A Chief's editor as a page (u2586): New Chief (#/new/chief) and Edit Chief (#/chief/<agent>/edit)
// on the right side of Home, and the same component in Settings > Chief > Chiefs. Name, role and
// picture; personality and instructions; the backend (an acpmux harness, its model and effort, or
// one the person brings); the grant (tools, harnesses); the lock; and the record's history with
// Undo. Every write goes through `service` (chiefEditing.ts). Creating a Chief and the gesture
// fields need the person's click, which the host relays: without a host they show read-only with
// "Do this in the cmux app". Instructions are added after cmux's base rules; they never replace them.
import {
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type FormEvent,
  type PointerEvent as ReactPointerEvent,
  type TextareaHTMLAttributes,
} from "react";
import type { Strings } from "../shared/i18n";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { Avatar } from "./Avatar";
import { ChiefBackendPicker, type BackendCheck } from "./ChiefBackendPicker";
import { describeError, engineChange, type ChiefEditorService } from "./chiefEditing";
import { AVATAR_TYPES } from "./daemonPeople";
import { CENTERED, preparePicture, readStill, type PictureCrop as Crop, type PreparedPicture } from "./picture";
import { PictureCrop } from "./PictureCrop";
import { Button } from "../../ui/Button";
import { Input } from "../../ui/Input";
import { HomeIcon } from "./icons";
import {
  chiefBackend,
  CHIEF_TOOLS,
  DEFAULT_CHIEF_TOOLS,
  type HomeChief,
  type HomeChiefEngine,
  type HomeChiefGrant,
  type HomeChiefGrantChange,
  type HomeChiefProfile,
} from "./types";
import "./chief-editor.css";

export interface ChiefPageProps {
  service: ChiefEditorService;
  strings: Strings;
  /** The Chief to edit; absent: a new Chief. */
  chief?: HomeChief;
  /** Its picture now (a data URL). */
  picture?: string;
  /** Names a Chief that made a revision (History: "who"). */
  chiefName?: (id: string) => string | undefined;
  /** Whether the `chiefs` (create/manage Chiefs) tool checkbox is shown. */
  allowChiefsTool?: boolean;
  /** Embedded directly on Settings > Chief (no Edit Chief header/back button, Cancel resets edits). */
  embedded?: boolean;
  /** Trailing action in Backend dropdown to open Settings > Models. */
  onConnectModels?: () => void;
}

const profileOf = (chief?: HomeChief): HomeChiefProfile => ({
  name: chief?.name ?? "",
  role: chief?.role ?? "",
  personality: chief?.personality ?? "",
  instructions: chief?.instructions ?? "",
});
const engineOf = (chief?: HomeChief): HomeChiefEngine => ({
  harness: chief?.engine?.harness ?? "",
  model: chief?.engine?.model ?? "",
  effort: chief?.engine?.effort ?? "",
});
// What the page shows: the record's grant, or the owner's defaults for a new Chief. A record with
// no harness named means every harness, so every harness shows checked.
const grantOf = (chief?: HomeChief): HomeChiefGrant => ({
  tools: chief ? chief.tools : [...DEFAULT_CHIEF_TOOLS],
  harnesses: chief ? chief.harnesses : [],
});
const AVATAR_ACCEPT = AVATAR_TYPES.join(",");
const CHIEF_TOOLS_WITHOUT_CHIEFS = CHIEF_TOOLS.filter((tool) => tool !== "chiefs");

function same(a: readonly string[], b: readonly string[]): boolean {
  if (a === b) return true;
  if (a.length === b.length) {
    let identical = true;
    for (let i = 0; i < a.length; i += 1) {
      if (a[i] !== b[i]) {
        identical = false;
        break;
      }
    }
    if (identical) return true;
    if (a.length <= 1) return false;
  }
  return [...a].sort().join() === [...b].sort().join();
}

export function ChiefPage({
  service,
  strings,
  chief,
  picture,
  allowChiefsTool = true,
  embedded = false,
  onConnectModels,
}: ChiefPageProps) {
  const { t, format } = strings;
  const titleId = useId();
  const personalityId = useId();
  const instructionsId = useId();
  const [profile, setProfile] = useState<HomeChiefProfile>(() => profileOf(chief));
  const [grant, setGrant] = useState<HomeChiefGrant>(() => grantOf(chief));
  const [engine, setEngine] = useState<HomeChiefEngine>(() => engineOf(chief));
  // The backend check of the harness the person picked (a real hello turn before it is saved).
  const [check, setCheck] = useState<BackendCheck>({ state: "idle" });
  // A GIF ready to send, null to go back to the default picture, undefined for no change.
  const [image, setImage] = useState<(PreparedPicture & { url: string }) | null | undefined>();
  // A still being placed in the circle; it is drawn at its crop when the page saves.
  const [placing, setPlacing] = useState<
    { file: File; url: string; size: { width: number; height: number } } | undefined
  >();
  const [crop, setCrop] = useState<Crop>(CENTERED);
  const [draggingPicture, setDraggingPicture] = useState(false);
  const [imageError, setImageError] = useState<string | undefined>();
  const [error, setError] = useState<string | undefined>();
  const [busy, setBusy] = useState(false);
  const fileInput = useRef<HTMLInputElement | null>(null);
  const pictureSeq = useRef(0);
  const first = useRef<HTMLInputElement | null>(null);
  useEffect(() => {
    if (!embedded) first.current?.focus({ preventScroll: true });
  }, [embedded]);

  const grants = service.grants;
  const readOnly = !grants;
  const startProfile = profileOf(chief);
  const startGrant = grantOf(chief);
  // Only the fields the person changed are sent.
  const grantChange: HomeChiefGrantChange = same(grant.tools, startGrant.tools) ? {} : { tools: grant.tools };
  const engineChanged = engineChange(chief, engine);
  const profileChanged =
    profile.name !== startProfile.name ||
    profile.role !== startProfile.role ||
    profile.personality !== startProfile.personality ||
    profile.instructions !== startProfile.instructions;
  const profileDirty = profileChanged || image !== undefined || placing !== undefined;
  const startHarness = chiefBackend(chief?.engine?.harness);
  // A new harness is saved only after its check passed (switching model/effort on the current harness needs no check).
  const harnessWaits =
    !embedded && engine.harness !== "" && engine.harness !== startHarness && check.state !== "passed";
  const ready =
    profile.name.trim() !== "" &&
    !busy &&
    (grants || chief !== undefined) &&
    !harnessWaits &&
    (!embedded || profileDirty);
  const lastRev = useRef(chief?.rev);
  const toolsSeq = useRef(0);
  const engineSeq = useRef(0);
  const pendingTools = useRef(0);
  const pendingEngine = useRef(0);
  const mountedRef = useRef(true);
  const submittingRef = useRef(false);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);
  useLayoutEffect(() => {
    if (!embedded || !chief || chief.rev === lastRev.current) return;
    lastRev.current = chief.rev;
    if (pendingTools.current === 0) setGrant(grantOf(chief));
    if (pendingEngine.current === 0) setEngine(engineOf(chief));
    if (!profileDirty) setProfile(profileOf(chief));
  }, [embedded, chief, profileDirty]);
  const field = (key: keyof HomeChiefProfile) => (value: string) => setProfile((p) => ({ ...p, [key]: value }));
  const toggle = (key: keyof HomeChiefGrant, name: string) => {
    const before = grant;
    const nextList = before[key].includes(name) ? before[key].filter((item) => item !== name) : [...before[key], name];
    const nextGrant = { ...before, [key]: nextList };
    setGrant(nextGrant);
    if (embedded && chief && grants && key === "tools") {
      const seq = ++toolsSeq.current;
      pendingTools.current += 1;
      setError(undefined);
      void service
        .update(chief, { profile: profileOf(chief), grant: { tools: nextList }, picture: undefined })
        .then((ok) => {
          if (!ok && seq === toolsSeq.current) setGrant(before);
        })
        .finally(() => {
          pendingTools.current -= 1;
        });
    }
  };
  const refuse = (kind: "type" | "size" | "tooBig" | "pixels" | "unreadable") =>
    setImageError(
      t(
        {
          type: "chief.picture.type",
          size: "chief.picture.size",
          tooBig: "chief.picture.tooBig",
          pixels: "chief.picture.pixels",
          unreadable: "chief.picture.type",
        }[kind],
      ),
    );
  const choose = async (file: File | undefined) => {
    if (!file) return;
    const seq = ++pictureSeq.current;
    setImageError(undefined);
    if (!(AVATAR_TYPES as readonly string[]).includes(file.type)) return refuse("type");
    if (file.type !== "image/gif") {
      // A still is placed first and drawn when the page saves (readStill: a data: URL, which the
      // page's CSP allows; a blob: URL never loaded, so every still was refused).
      const still = await readStill(file);
      if (seq !== pictureSeq.current) return;
      if ("error" in still) return refuse(still.error);
      setImage(undefined);
      setCrop(CENTERED);
      setPlacing({ file, ...still });
      return;
    }
    const read = await preparePicture(file, CENTERED, { width: 1, height: 1 });
    if (seq !== pictureSeq.current) return;
    if ("error" in read) return refuse(read.error);
    setPlacing(undefined);
    setImage({ ...read, url: `data:${read.mediaType};base64,${read.data}` });
  };
  // The person picked a harness: check it now (a real hello turn), so Save stays in their click.
  const runCheck = (harness: string) => {
    if (!harness || harness === startHarness) return setCheck({ state: "idle" });
    setCheck({ state: "checking", harness });
    service.checkBackend(harness, chief?.id).then(
      (result) =>
        setCheck((now) =>
          now.state === "checking" && now.harness === harness
            ? result.ok
              ? { state: "passed", harness }
              : { state: "failed", harness, step: result.steps.find((step) => !step.ok) }
            : now,
        ),
      (failure: unknown) =>
        setCheck((now) =>
          now.state === "checking" && now.harness === harness
            ? { state: "failed", harness, step: { name: "doctor", ok: false, detail: describeError(failure) } }
            : now,
        ),
    );
  };
  const pickEngine = (next: HomeChiefEngine, commit = true) => {
    const before = engine;
    setEngine(next);
    if (embedded && chief && grants) {
      if (!commit) return;
      const patch = engineChange(chief, next);
      if (!hasOwnKeys(patch)) return;
      const seq = ++engineSeq.current;
      pendingEngine.current += 1;
      setError(undefined);
      void service
        .update(chief, { profile: profileOf(chief), engine: patch, picture: undefined })
        .then((ok) => {
          if (!ok && seq === engineSeq.current) setEngine(before);
        })
        .finally(() => {
          pendingEngine.current -= 1;
        });
      return;
    }
    if (next.harness !== before.harness) runCheck(next.harness);
  };
  // A backend the person brought passed its check: pick it (Save then writes it).
  const brought = (harness: string, model: string) => {
    setEngine({ harness, model, effort: "" });
    setCheck({ state: "passed", harness });
  };
  const submit = async (event?: FormEvent) => {
    event?.preventDefault();
    // Return in a Bring Your Own field adds that backend; it never saves the Chief. The click
    // runs in the same Return key event, so the host still sees the person's gesture.
    const byo = event?.currentTarget.querySelector("[data-chief-byo]");
    if (byo?.contains(document.activeElement)) {
      byo.querySelector<HTMLButtonElement>("[data-chief-byo-add]:not(:disabled)")?.click();
      return;
    }
    if (!ready || submittingRef.current) return;
    submittingRef.current = true;
    setBusy(true);
    setError(undefined);
    let sent = image === null ? null : image && { mediaType: image.mediaType, data: image.data };
    if (placing) {
      const drawn = await preparePicture(placing.file, crop, placing.size).catch(() => ({
        error: "unreadable" as const,
      }));
      if (!mountedRef.current) {
        submittingRef.current = false;
        return;
      }
      if ("error" in drawn) {
        submittingRef.current = false;
        setBusy(false);
        return refuse(drawn.error);
      }
      sent = drawn;
    }
    const save = embedded
      ? { profile, picture: sent }
      : {
          profile,
          ...(grants && hasOwnKeys(grantChange) ? { grant: grantChange } : {}),
          ...(grants && hasOwnKeys(engineChanged) ? { engine: engineChanged } : {}),
          picture: sent,
        };
    const done = chief ? service.update(chief, save) : service.create(save);
    void done
      .then(
        (ok) => {
          if (ok && embedded && mountedRef.current) {
            setProfile((p) => ({ ...p, name: p.name.trim(), role: p.role.trim() }));
            setImage(undefined);
            setPlacing(undefined);
          }
        },
        () => {},
      )
      .finally(() => {
        submittingRef.current = false;
        if (mountedRef.current) setBusy(false);
      });
  };
  const shownPicture = image === null ? undefined : (image?.url ?? picture);
  const lead =
    !chief && readOnly
      ? `${t("sheet.newChief.lead")} ${t("chief.appOnly")}`
      : t(chief ? "sheet.editChief.lead" : "sheet.newChief.lead");
  return (
    <section
      className="chief-editor"
      aria-labelledby={embedded ? undefined : titleId}
      aria-label={embedded ? chief?.name || t("chief.badge") : undefined}
      data-chief-page={chief ? "edit" : "new"}
    >
      <form className="ce-form" onSubmit={(event) => void submit(event)} aria-busy={busy || undefined}>
        {!embedded && (
          <header className="ce-head">
            <Button
              variant="ghost"
              icon
              size="sm"
              className="ce-back"
              aria-label={t("chief.page.back")}
              onClick={() => service.close()}
            >
              <HomeIcon name="chevronLeft" size={16} />
            </Button>
            <div className="ce-head-text">
              <h1 id={titleId} className="ce-title">
                {chief ? format("sheet.editChief.title", chief.name) : t("sheet.newChief.title")}
              </h1>
              <p className="ce-lead">{lead}</p>
            </div>
          </header>
        )}
        <div className="ce-body">
          <div className="ce-card">
            <div className="ce-card-row">
              <div className="ce-identity lg-chief-identity">
                <div className="ce-avatar-col">
                  <button
                    type="button"
                    className="ce-picture"
                    data-dragging={draggingPicture || undefined}
                    aria-label={t("chief.field.picture")}
                    disabled={!chief && readOnly}
                    onClick={() => fileInput.current?.click()}
                    onDragOver={(event) => {
                      if (!chief && readOnly) return;
                      event.preventDefault();
                      if (!draggingPicture) setDraggingPicture(true);
                    }}
                    onDragLeave={() => setDraggingPicture(false)}
                    onDrop={(event) => {
                      event.preventDefault();
                      setDraggingPicture(false);
                      if (!chief && readOnly) return;
                      void choose(event.dataTransfer.files?.[0]);
                    }}
                  >
                    {shownPicture ? (
                      <img src={shownPicture} alt={t("chief.field.picture")} />
                    ) : (
                      <Avatar
                        participant={{ id: "", kind: "agent", name: profile.name.trim() || "Chief", chief: true }}
                        size={56}
                      />
                    )}
                    <span className="ce-picture-overlay" aria-hidden="true">
                      <HomeIcon name="camera" size={20} />
                    </span>
                  </button>
                  <span className="ce-picture-actions">
                    <Button
                      variant="subtle"
                      size="sm"
                      className="ce-picture-btn"
                      disabled={!chief && readOnly}
                      onClick={() => fileInput.current?.click()}
                    >
                      {t(shownPicture || placing ? "chief.picture.change" : "chief.picture.choose")}
                    </Button>
                    {(shownPicture || placing) && (
                      <Button
                        variant="ghost"
                        size="sm"
                        className="ce-picture-btn ce-picture-reset"
                        disabled={!chief && readOnly}
                        onClick={() => {
                          pictureSeq.current += 1;
                          setPlacing(undefined);
                          setImageError(undefined);
                          setImage(chief?.avatar ? null : undefined);
                        }}
                      >
                        {t("chief.picture.useDefault")}
                      </Button>
                    )}
                  </span>
                </div>
                <div className="ce-names">
                  <label className="ce-field">
                    <span className="ce-label">{t("chief.field.name")}</span>
                    <Input
                      ref={first}
                      variant="filled"
                      className="field ce-input"
                      aria-label={t("chief.field.name")}
                      value={profile.name}
                      maxLength={100}
                      required
                      disabled={!chief && readOnly}
                      placeholder={t("chief.field.namePlaceholder")}
                      onChange={(event) => field("name")(event.target.value)}
                    />
                  </label>
                  <label className="ce-field">
                    <span className="ce-label">{t("chief.field.role")}</span>
                    <Input
                      variant="filled"
                      className="field ce-input"
                      aria-label={t("chief.field.role")}
                      value={profile.role}
                      maxLength={200}
                      disabled={!chief && readOnly}
                      placeholder={t("chief.field.rolePlaceholder")}
                      onChange={(event) => field("role")(event.target.value)}
                    />
                  </label>
                </div>
              </div>
              <input
                ref={fileInput}
                className="ce-hidden"
                type="file"
                accept={AVATAR_ACCEPT}
                aria-label={t("chief.field.picture")}
                onChange={(event) => {
                  const file = event.currentTarget.files?.[0];
                  event.currentTarget.value = "";
                  void choose(file);
                }}
              />
              {imageError && <span className="ce-error">{imageError}</span>}
              {placing && (
                <PictureCrop
                  url={placing.url}
                  size={placing.size}
                  crop={crop}
                  onChange={setCrop}
                  labels={{ zoom: t("chief.picture.zoom"), hint: t("chief.picture.cropHint") }}
                />
              )}
            </div>
            <div className="ce-card-row">
              <div className="ce-field">
                <label className="ce-label" htmlFor={personalityId}>
                  {t("chief.field.personality")}
                </label>
                <ResizableTextarea
                  id={personalityId}
                  className="ce-textarea"
                  aria-label={t("chief.field.personality")}
                  rows={2}
                  maxLength={4000}
                  disabled={readOnly}
                  value={profile.personality}
                  placeholder={t("chief.field.personalityPlaceholder")}
                  onChange={(event) => field("personality")(event.target.value)}
                />
              </div>
              <div className="ce-field">
                <label className="ce-label" htmlFor={instructionsId}>
                  {t("chief.field.instructions")}
                </label>
                <ResizableTextarea
                  id={instructionsId}
                  className="ce-textarea ce-textarea-tall"
                  aria-label={t("chief.field.instructions")}
                  rows={4}
                  maxLength={32000}
                  disabled={readOnly}
                  value={profile.instructions}
                  onChange={(event) => field("instructions")(event.target.value)}
                />
                {readOnly && <span className="ce-note">{t("chief.appOnly")}</span>}
              </div>
            </div>
          </div>
          {embedded && profileDirty && (
            <div className="ce-actions ce-profile-actions lg-form-actions" data-chief-profile-actions="">
              <Button
                variant="subtle"
                disabled={busy}
                onClick={() => {
                  setProfile(profileOf(chief));
                  setImage(undefined);
                  pictureSeq.current += 1;
                  setPlacing(undefined);
                  setImageError(undefined);
                  setError(undefined);
                }}
              >
                {t("edit.cancel")}
              </Button>
              <Button type="submit" variant="solid" className="primary" disabled={!ready}>
                {t("chief.save")}
              </Button>
            </div>
          )}
          <div className="ce-card">
            <ChiefBackendPicker
              service={service}
              strings={strings}
              engine={engine}
              disabled={readOnly}
              check={check}
              onConnectModels={onConnectModels}
              onChange={pickEngine}
              onRecheck={() => runCheck(engine.harness)}
              onBrought={brought}
            />
          </div>
          <div className="ce-card">
            <div className="ce-card-row">
              <fieldset className="ce-field ce-grant lg-grant" disabled={readOnly}>
                <legend className="ce-label">{t("chief.field.tools")}</legend>
                <span className="ce-note ce-grant-note">Choose which workspace actions the Chief can run.</span>
                <span className="ce-grant-items">
                  {(allowChiefsTool ? CHIEF_TOOLS : CHIEF_TOOLS_WITHOUT_CHIEFS).map((tool) => {
                    const checked = grant.tools.includes(tool);
                    return (
                      <label key={tool} className="ce-chip" data-checked={checked ? "" : undefined}>
                        <input
                          type="checkbox"
                          className="ce-chip-input"
                          aria-label={t(`chief.tool.${tool}`)}
                          checked={checked}
                          onChange={() => toggle("tools", tool)}
                        />
                        <span className="ce-chip-mark" aria-hidden="true">
                          {checked && <HomeIcon name="check" size={11} />}
                        </span>
                        <span className="ce-chip-label">{t(`chief.tool.${tool}`)}</span>
                      </label>
                    );
                  })}
                </span>
              </fieldset>
            </div>
          </div>
          {error && (
            <output className="ce-error selectable" role="alert">
              {error}
            </output>
          )}
        </div>
        {!embedded && (
          <footer className="ce-actions lg-form-actions">
            {harnessWaits && check.state !== "failed" && (
              <span className="ce-note">{t("chief.backend.needsCheck")}</span>
            )}
            <Button variant="subtle" onClick={() => service.close()}>
              {t("edit.cancel")}
            </Button>
            <Button type="submit" variant="solid" className="primary" disabled={!ready}>
              {t(chief ? "chief.save" : "chief.create")}
            </Button>
          </footer>
        )}
      </form>
    </section>
  );
}

/** Vertical textarea resizer with explicit `ns-resize` cursor (macOS Chromium keeps I-beam on native resizer). */
function ResizableTextarea({ disabled, ...props }: TextareaHTMLAttributes<HTMLTextAreaElement>) {
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const dragRef = useRef<{
    pointerId: number;
    startY: number;
    startHeight: number;
    minHeight: number;
    frame: number;
    pendingHeight: number | null;
    lastHeight: string;
  } | null>(null);
  const [resizing, setResizing] = useState(false);
  const stopDragVisibility = useRef<(() => void) | null>(null);
  const stopDragWatch = () => {
    stopDragVisibility.current?.();
    stopDragVisibility.current = null;
  };
  const cancelResize = () => {
    stopDragWatch();
    const drag = dragRef.current;
    if (!drag) return;
    if (drag.frame) cancelAnimationFrame(drag.frame);
    dragRef.current = null;
    document.documentElement.style.cursor = "";
    setResizing(false);
  };

  useEffect(
    () => () => {
      stopDragVisibility.current?.();
      stopDragVisibility.current = null;
      const drag = dragRef.current;
      if (drag) {
        if (drag.frame) cancelAnimationFrame(drag.frame);
        document.documentElement.style.cursor = "";
        dragRef.current = null;
      }
    },
    [],
  );

  const onPointerDown = (event: ReactPointerEvent<HTMLSpanElement>) => {
    if (disabled || event.button !== 0 || isPageHidden(event.currentTarget.ownerDocument)) return;
    const el = textareaRef.current;
    if (!el) return;
    event.preventDefault();
    event.stopPropagation();
    const minHeight = Number.parseFloat(getComputedStyle(el).minHeight) || 56;
    dragRef.current = {
      pointerId: event.pointerId,
      startY: event.clientY,
      startHeight: el.getBoundingClientRect().height,
      minHeight,
      frame: 0,
      pendingHeight: null,
      lastHeight: el.style.height,
    };
    stopDragWatch();
    stopDragVisibility.current = onPageVisibilityChange((hidden) => {
      if (hidden) cancelResize();
    }, event.currentTarget.ownerDocument);
    event.currentTarget.setPointerCapture(event.pointerId);
    document.documentElement.style.cursor = "ns-resize";
    setResizing(true);
  };

  const onPointerMove = (event: ReactPointerEvent<HTMLSpanElement>) => {
    const drag = dragRef.current;
    const el = textareaRef.current;
    if (!drag || !el || drag.pointerId !== event.pointerId) return;
    if (isPageHidden(event.currentTarget.ownerDocument)) {
      cancelResize();
      return;
    }
    const next = Math.round(Math.min(600, Math.max(drag.minHeight, drag.startHeight + (event.clientY - drag.startY))));
    drag.pendingHeight = next;
    if (drag.frame) return;
    drag.frame = requestAnimationFrame(() => {
      drag.frame = 0;
      if (dragRef.current !== drag || drag.pendingHeight === null) return;
      const height = `${drag.pendingHeight}px`;
      drag.pendingHeight = null;
      if (height !== drag.lastHeight) {
        drag.lastHeight = height;
        el.style.height = height;
      }
    });
  };

  const endResize = (event: ReactPointerEvent<HTMLSpanElement>) => {
    const drag = dragRef.current;
    if (!drag || drag.pointerId !== event.pointerId) return;
    stopDragWatch();
    if (drag.frame) cancelAnimationFrame(drag.frame);
    const el = textareaRef.current;
    if (el && drag.pendingHeight !== null) {
      const height = `${drag.pendingHeight}px`;
      if (height !== drag.lastHeight) {
        drag.lastHeight = height;
        el.style.height = height;
      }
    }
    dragRef.current = null;
    document.documentElement.style.cursor = "";
    if (event.currentTarget.hasPointerCapture(event.pointerId)) {
      event.currentTarget.releasePointerCapture(event.pointerId);
    }
    setResizing(false);
  };

  return (
    <div className="ce-textarea-wrap">
      <textarea ref={textareaRef} disabled={disabled} {...props} />
      {!disabled && (
        <span
          className="ce-textarea-resizer"
          data-resizing={resizing ? "" : undefined}
          aria-hidden="true"
          onPointerDown={onPointerDown}
          onPointerMove={onPointerMove}
          onPointerUp={endResize}
          onPointerCancel={endResize}
        >
          <svg
            width="10"
            height="10"
            viewBox="0 0 10 10"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.25"
            strokeLinecap="round"
          >
            <path d="M8.5 2.5 2.5 8.5M8.5 6 6 8.5" />
          </svg>
        </span>
      )}
    </div>
  );
}

function hasOwnKeys(obj: object): boolean {
  for (const key in obj) {
    if (Object.hasOwn(obj, key)) return true;
  }
  return false;
}
