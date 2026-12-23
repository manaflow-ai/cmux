// The Cloud chat's composer controls, drawn by the pane's own markup and menus. New Tab's frame
// (CloudNewChat.tsx) and the chat's composer (CloudComposer.tsx) lay out the same ones, as the
// local New Tab and chat do. Codex alone takes a reasoning level and a permission mode on Cloud.
import { useContext, useState } from "react";
import { AgentMark } from "../../agent-session/shared/AgentMark";
import { LocationFace } from "../../agent-session/acpmux/ComposerContext";
import {
  AccessChevronIcon,
  ModeIcon,
  Picker,
  PlusIcon,
  type Section,
} from "../../agent-session/acpmux/ComposerPickers";
import { SendSlotGlyph } from "../../agent-session/acpmux/composer/SendSlotGlyph";
import { newSlotMemory } from "../../agent-session/acpmux/composer/sendSlotGlyphModel";
import { useT } from "../../agent-session/acpmux/i18n";
import { Icon } from "../../agent-session/acpmux/icons/Icon";
import { OnNewTab } from "../../agent-session/acpmux/newTabComposer";
import { tooltipProps } from "../../agent-session/acpmux/shortcuts";
import { Menu, MenuButton, MenuPopup, MenuRadioGroup, MenuRadioItem } from "../../ui/Menu";
import type { StudioState } from "./state";

export type CloudCall = (op: string, params?: Record<string, unknown>) => void;
type ControlProps = { state: StudioState; onCall: CloudCall };

const EFFORTS = {
  low: "effort.level.low",
  medium: "effort.level.medium",
  high: "effort.level.high",
  xhigh: "effort.level.xhigh",
} as const;

const MODES = {
  "read-only": "trust.continueReadOnlyLabel",
  ask: "policy.ask",
  deny: "policy.denyAll",
  workspace: "cmuxLink.kind.workspace",
} as const;

const DEFAULT = "";
const MORE_MODELS = "more";

export function useAgentName(state: StudioState): string {
  const t = useT();
  return state.agents.find((item) => item.id === state.agent)?.name ?? t("transcript.agent");
}

/** What a message can do now: Send, Stop, or the answer to a question with no choices. */
export function sendState(state: StudioState, draft: string) {
  const empty = !draft.trim();
  const answering = state.question !== undefined && state.question.choices.length === 0;
  return {
    answering,
    stops: state.busy && (empty || !answering),
    canSend: state.link === "online" && !empty && (answering || !state.busy) && !state.retryable,
  };
}

/** Where the chat runs, over a new chat's box: Cloud, and the workspace once it has a name. */
export function CloudPlace({ workspace }: { workspace: string }) {
  const t = useT();
  return (
    <div className="acpmux-composer-strip">
      <div className="acpmux-composer-context" data-readonly="true">
        <div className="acpmux-location-leading">
          <span className="acpmux-location-picker">
            <span className="acpmux-location-readonly">
              <LocationFace icon={<Icon name="cloud" size={16} />} value={t("composer.cloud")} chevron={false} />
            </span>
          </span>
          {workspace && (
            <span className="acpmux-location-picker">
              <span className="acpmux-location-readonly">
                <LocationFace value={workspace} chevron={false} />
              </span>
            </span>
          )}
        </div>
      </div>
    </div>
  );
}

export function CloudPlus({ className = "", onCall }: { className?: string; onCall: CloudCall }) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  return (
    <Picker
      label={t("composer.add")}
      className={`acpmux-composer-plus ${className}`}
      button={<PlusIcon />}
      align="start"
      side={newTab ? "bottom" : "top"}
      sections={[
        {
          choices: [
            { id: "openTerminal", name: t("chatMenu.newTerminal"), icon: <Icon name="terminal" size={16} /> },
            { id: "openBrowser", name: t("header.browser"), icon: <Icon name="browser" size={16} /> },
          ],
          onPick: (id) => onCall(id),
        },
        { choices: [{ id: "options", name: t("picker.options") }], onPick: () => onCall("options") },
      ]}
    />
  );
}

export function CloudChips({ state, onCall }: ControlProps) {
  return (
    <div className="acpmux-chips">
      {state.modes.length > 0 && <CloudAccess state={state} onCall={onCall} />}
      <CloudModel state={state} onCall={onCall} />
    </div>
  );
}

function CloudAccess({ state, onCall }: ControlProps) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  const name = (id: string) => (id in MODES ? t(MODES[id as keyof typeof MODES]) : t("picker.default"));
  return (
    <span className="acpmux-mode acpmux-access" data-fit-title={name(state.mode)} data-fit-title-unit="access">
      <Menu>
        <MenuButton
          className="acpmux-picker-button acpmux-access-trigger"
          label={t("picker.mode")}
          disabled={state.busy}
          {...tooltipProps(t("picker.mode"), undefined)}
          aria-haspopup="menu"
        >
          <ModeIcon modeId={state.mode || undefined} />
          <span className="acpmux-mode-text" data-fit-part="access" data-fit-forms="full">
            {name(state.mode)}
          </span>
          <AccessChevronIcon />
        </MenuButton>
        <MenuPopup side={newTab ? "bottom" : "top"} align="start" className="acpmux-access-menu">
          <MenuRadioGroup value={state.mode} onValueChange={(mode: string) => onCall("configure", { mode })}>
            {[DEFAULT, ...state.modes].map((id) => (
              <MenuRadioItem key={id} value={id} className="acpmux-access-item">
                <span className="acpmux-access-item-icon" aria-hidden="true">
                  <ModeIcon modeId={id || undefined} />
                </span>
                <span className="acpmux-menu-text">
                  <span className="acpmux-menu-label">{name(id)}</span>
                </span>
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuPopup>
      </Menu>
    </span>
  );
}

function CloudModel({ state, onCall }: ControlProps) {
  const t = useT();
  const newTab = useContext(OnNewTab);
  const agent = useAgentName(state);
  const effort = (id: string) => (id in EFFORTS ? t(EFFORTS[id as keyof typeof EFFORTS]) : t("picker.default"));
  const sections: Section[] = [];
  // The first message fixes the agent.
  if (!state.sent)
    sections.push({
      title: t("transcript.agent"),
      current: state.agent,
      choices: state.agents.map(({ id, name }) => ({ id, name, icon: <AgentMark agent={id} size={16} /> })),
      onPick: (id) => onCall("agent", { agent: id }),
    });
  sections.push({
    title: t("picker.model"),
    current: state.model,
    choices: [
      { id: state.model, name: state.model || t("picker.default") },
      { id: MORE_MODELS, name: t("picker.moreModels") },
    ],
    onPick: (id) => {
      if (id === MORE_MODELS) onCall("model");
    },
  });
  if (state.efforts.length)
    sections.push({
      title: t("picker.effort"),
      current: state.effort,
      choices: [DEFAULT, ...state.efforts].map((id) => ({ id, name: effort(id) })),
      onPick: (id) => onCall("configure", { effort: id }),
    });
  return (
    <Picker
      label={t("picker.model")}
      className="acpmux-model"
      align="end"
      side={newTab ? "bottom" : "top"}
      button={
        <>
          <AgentMark agent={state.agent} size={16} />
          <span className="acpmux-model-name" data-fit-part="model" data-fit-forms="full icon">
            {state.model || agent}
          </span>
          {state.effort && (
            <span className="acpmux-model-detail" data-fit-part="effort" data-fit-forms="full short">
              {effort(state.effort)}
            </span>
          )}
        </>
      }
      sections={sections}
    />
  );
}

export function CloudSend({ state, draft, onSend, onCall }: ControlProps & { draft: string; onSend(): void }) {
  const t = useT();
  const [memory] = useState(() => newSlotMemory(state.session));
  const newTab = useContext(OnNewTab);
  const { stops, canSend } = sendState(state, draft);
  return stops ? (
    <button
      type="button"
      className="acpmux-send acpmux-cancel"
      aria-label={t(state.stopping ? "composer.stopping" : "composer.stop")}
      disabled={state.link !== "online" || state.stopping}
      onClick={() => onCall("cancel")}
    >
      <SendSlotGlyph glyph={state.stopping ? "stopping" : "stop"} memory={memory} scope={state.session} />
    </button>
  ) : (
    <button
      type="button"
      className={`acpmux-send${canSend ? " acpmux-send-ready" : ""}${newTab ? " nt-send" : ""}`}
      aria-label={t("composer.send")}
      disabled={!canSend}
      onClick={onSend}
    >
      <SendSlotGlyph glyph="arrow" memory={memory} scope={state.session} />
    </button>
  );
}
