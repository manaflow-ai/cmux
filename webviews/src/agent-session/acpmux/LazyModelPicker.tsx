// Lazy shell for ModelPicker (QuickModelColumns, QuickModelMenu, ModelSearchIndex, search/engine,
// modelSections/Rank/Variants, HarnessUpdates, ClaudeConnectRow). Renders the exact closed trigger
// chip on cold open and preloads the full picker chunk on pointer-enter, focus, click, shortcut,
// or programmatic opener calls so initial pane.js skips ~210 KiB of closed popup code.
import { useCallback, useContext, useEffect, useRef, useState } from "react";
import { AgentMark } from "../shared/AgentMark";
import { ContextMenu } from "../../ui/ContextMenu";
import { PickerButton } from "../../ui/PickerPrimitives";
import { BoltIcon } from "./BoltIcon";
import { chipFace as faceFor, harnessFace } from "./chipFace";
import { PICKER_LABELS } from "./composerPickerModel";
import { EffortPicker } from "./EffortPicker";
import { fastModeIsOn } from "./fastModeState";
import { useT } from "./i18n";
import { FORK_ICON } from "./icons/forkIcon";
import { Icon } from "./icons/Icon";
import { loadModelPicker, loadedModelPicker } from "./lazyAgentPaneChunks";
import { setModelChipIcon, useModelChipIcon } from "./modelChipIcon";
import type { ModelPickerProps } from "./modelPickerLayout";
import { uniqueHarnesses, withoutVendor } from "./modelPickerModel";
import {
  ChatViewParked,
  openAccountsSwitcher,
  openAddAccount,
  openPicker,
  registerAccountsOpener,
  registerAddAccountOpener,
  registerPicker,
} from "./pickerOpeners";
import { SHORTCUT_ACTIONS, useShortcut } from "./shortcuts";

type PendingOpen = "picker" | "addAccount" | "accounts" | null;
const RELATIVE_STYLE = { position: "relative" } as const;
const EMPTY_ATTRS: Record<string, string> = {};

function visibleCatalog(catalog: ModelPickerProps["catalog"], harness: string | undefined) {
  if (harness === "unii") return catalog;
  for (let i = 0; i < catalog.length; i += 1) {
    if (catalog[i]!.id === "unii") return catalog.filter((entry) => entry.id !== "unii");
  }
  return catalog;
}

function pickerTitle(
  chipLabel: string,
  forkText: string | undefined,
  fastModeText: string | undefined,
  usage: string | undefined,
): string {
  let out = chipLabel;
  if (forkText) out = out ? `${out} · ${forkText}` : forkText;
  if (fastModeText) out = out ? `${out} · ${fastModeText}` : fastModeText;
  if (usage) out = out ? `${out} · ${usage}` : usage;
  return out;
}

export function LazyModelPicker(props: ModelPickerProps) {
  const [mod, setMod] = useState(loadedModelPicker);
  const pendingOpen = useRef<PendingOpen>(null);
  const parked = useContext(ChatViewParked);
  const t = useT();
  const showChipIcon = useModelChipIcon();
  const modelText = t(PICKER_LABELS.model);
  const switchModelShortcut = useShortcut(SHORTCUT_ACTIONS.switchModel);

  const ensureLoaded = useCallback((action?: PendingOpen) => {
    if (action) pendingOpen.current = action;
    void loadModelPicker().then(
      (loaded) => setMod(() => loaded),
      () => undefined,
    );
  }, []);

  // Once the real ModelPicker mounts, replay any click/shortcut/programmatic open queued while
  // the chunk was loading.
  useEffect(() => {
    if (!mod) return;
    const action = pendingOpen.current;
    if (!action) return;
    pendingOpen.current = null;
    if (action === "picker") openPicker(modelText);
    else if (action === "addAccount") openAddAccount();
    else if (action === "accounts") openAccountsSwitcher();
  }, [mod, modelText]);

  // While unloaded (and not parked), keep programmatic openers wired so Cmd+M / debug openMenu /
  // unsigned sign-in links load and open ModelPicker seamlessly.
  useEffect(() => {
    if (mod || parked) return;
    const offPicker = registerPicker(modelText, () => ensureLoaded("picker"));
    const offAdd = registerAddAccountOpener(() => ensureLoaded("addAccount"));
    const offAccounts = registerAccountsOpener(() => ensureLoaded("accounts"));
    return () => {
      offPicker();
      offAdd();
      offAccounts();
    };
  }, [mod, parked, modelText, ensureLoaded]);

  if (mod) {
    const LoadedModelPicker = mod.ModelPicker;
    return <LoadedModelPicker {...props} />;
  }

  const harnesses = uniqueHarnesses(visibleCatalog(props.catalog, props.harness));
  const currentEntry = harnesses.find((entry) => entry.ids.includes(props.harness ?? ""));
  const current = currentEntry ?? harnesses[0];
  const held = props.fork?.held;
  const heldEntry = held
    ? (harnesses.find((entry) => entry.ids.includes(held.harness)) ??
      harnesses.find((entry) => props.profiles?.[entry.id]?.some((profile) => profile.id === held.harness)))
    : undefined;
  // Match ModelPicker.tsx: a switch the summary already runs draws its picked model face,
  // and a switch to another harness resolves its merged HarnessChoice mark.
  const switchingTo =
    props.switching && props.switching.harness !== props.harness && !current?.ids.includes(props.switching.harness)
      ? props.switching
      : undefined;
  const switchingMark = switchingTo
    ? (switchingTo.mark ??
      harnesses.find((entry) => entry.ids.includes(switchingTo.harness))?.mark ??
      switchingTo.harness)
    : undefined;
  const face = switchingTo
    ? harnessFace(switchingMark, switchingTo.name)
    : (props.face ??
      faceFor(
        held ? held.model : (props.model ?? props.predictedModel),
        props.label,
        held ? (heldEntry?.mark ?? heldEntry?.id ?? held.harness) : (current?.mark ?? current?.id ?? props.harness),
        {
          ...(props.detail ? { detail: props.detail } : {}),
          ...(props.detailShort ? { detailShort: props.detailShort } : {}),
        },
      ));
  const chipHarness = face.mark;
  const layoutEffort = props.reasoningMenu ? props.quick?.effort : undefined;
  const detail = props.reasoningMenu === "separate" && layoutEffort ? undefined : face.detail;
  const detailShort = detail ? face.detailShort : undefined;
  const unfit = detail ? face.detailUnfit : undefined;
  const unfitAttrs = unfit ? { "data-effort-unfit": "", title: unfit } : EMPTY_ATTRS;
  const forkText = held ? t("picker.forkNext", { harness: held.name }) : undefined;
  const chipLabel = face.name;
  const rowChip = switchingTo ? undefined : props.chip;
  const chipName = switchingTo ? chipLabel : withoutVendor(chipLabel, chipHarness);
  const chipShort = rowChip?.short && rowChip.short !== chipName ? rowChip.short : undefined;
  const chipFamily = rowChip?.family && rowChip.family !== (chipShort ?? chipName) ? rowChip.family : undefined;
  const fastOn = held ? held.fast === true : props.fastMode !== undefined && fastModeIsOn(props.fastMode);
  const fastModeText = fastOn ? t("picker.fastMode") : undefined;
  const asIcon = showChipIcon ? "" : " icon";

  const chipMenu = [
    {
      id: "model-chip-icon",
      label: t("modelChip.menu.showIcon"),
      checked: showChipIcon,
      onSelect: () => setModelChipIcon(!showChipIcon),
    },
  ];

  const modelPicker = (
    <span
      className="acpmux-picker acpmux-model"
      data-own-context-menu=""
      data-chip-icon={showChipIcon ? undefined : "off"}
      style={RELATIVE_STYLE}
      onPointerEnter={() => ensureLoaded()}
      onFocus={() => ensureLoaded()}
    >
      <ContextMenu className="acpmux-model-chip-menu" items={chipMenu} selection="menu">
        <PickerButton
          type="button"
          className="acpmux-picker-button"
          data-menu={modelText}
          aria-label={modelText}
          /* tooltip-allow: the chip drops the vendor its mark draws; the title keeps it */
          title={pickerTitle(chipLabel, forkText, fastModeText, props.usage)}
          data-tooltip-shortcut={switchModelShortcut}
          onClick={() => ensureLoaded("picker")}
          keyboard={(event) => {
            if (event.key === "ArrowUp" || event.key === "ArrowDown" || event.key === "Enter" || event.key === " ") {
              event.preventDefault();
              ensureLoaded("picker");
            }
          }}
        >
          {showChipIcon && <AgentMark agent={chipHarness} size={16} />}
          <span
            className="acpmux-model-name"
            {...(chipShort
              ? { "data-short": "" }
              : { "data-fit-part": "model", "data-fit-forms": chipFamily ? "full" : `full family${asIcon}` })}
          >
            {chipName}
          </span>
          {chipShort && (
            <span
              className="acpmux-model-short acpmux-fit-label"
              data-fit-part="model"
              data-fit-forms={chipFamily ? "full" : `full family${asIcon}`}
              data-label={chipShort}
            />
          )}
          {chipFamily && (
            <span
              className="acpmux-model-short acpmux-fit-label"
              data-fit-part="model"
              data-fit-forms={`family${asIcon}`}
              data-label={chipFamily}
            />
          )}
          {fastOn && (
            <span className="acpmux-model-bolt" data-fast-on="">
              <BoltIcon size={12} />
            </span>
          )}
          {(Boolean(props.quick) || Boolean(props.reasoningMenu)) && detail && (
            <>
              <span
                className="acpmux-model-detail"
                data-fit-part="effort"
                data-fit-forms={detailShort ? "full" : "full short"}
                {...unfitAttrs}
              >
                {detail}
              </span>
              {detailShort && (
                <span
                  className="acpmux-model-detail acpmux-fit-label"
                  data-fit-part="effort"
                  data-fit-forms="short"
                  data-label={detailShort}
                  {...unfitAttrs}
                />
              )}
            </>
          )}
          {forkText && (
            <span className="acpmux-model-fork">
              <Icon name={FORK_ICON} size={12} />
              <span className="sr-only">{forkText}</span>
            </span>
          )}
        </PickerButton>
      </ContextMenu>
    </span>
  );

  if (props.reasoningMenu !== "separate" || !layoutEffort) return modelPicker;
  return (
    <>
      {modelPicker}
      <EffortPicker
        label={t("picker.reasoning")}
        efforts={layoutEffort.levels}
        current={layoutEffort.current}
        onPick={layoutEffort.onPick}
        slider={layoutEffort.slider}
        sliderStyle={layoutEffort.sliderStyle}
      />
    </>
  );
}
