// oxlint-disable jsx-a11y/prefer-tag-over-role -- A search input drives an ARIA combobox with grouped options.
import { useCallback, useId, useRef, useState, type ReactNode, type RefObject } from "react";
import { Button } from "../../../ui/Button";
import { DrivenList, DrivenRow } from "../../../ui/DrivenList";
import { cx } from "../../../ui/cx";
import { focusRoute } from "../../../ui/focusRoute";
import { isPageHidden } from "../../../ui/visibleInterval";
import { Input } from "../../../ui/Input";
import { Popover } from "../../../ui/Popover";
import { usePopoverTrigger } from "../../../ui/popoverTrigger";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { Icon } from "../icons";
import {
  canAddProvider,
  listedInConnectPicker,
  providerDisabledReason,
  providerGroupName,
  providerName,
  searchProviders,
} from "../providerCatalog";
import { t } from "../strings";
import { initialOf, symbolOf } from "../../../agent-session/acpmux/quickModelMenuModel";
import { AgentMark } from "../../../agent-session/shared/AgentMark";
import type { HarnessSettings } from "./ModelHarnessSettings";
import { ModelProviderMark } from "./ModelProviderMark";

const custom = "endpoint";
// Agent options share the list with catalog ids: a prefix keeps them apart ("grok" is both).
const agentPrefix = "agent:";
const isArrow = (key: string) =>
  key === "ArrowDown" || key === "ArrowUp" || key === "ArrowLeft" || key === "ArrowRight";
// Keep each plan beside its provider's key even when a plan is unavailable on Cloud.
const planKeys: Record<string, string> = {
  chatgpt: "openai",
  claude: "anthropic",
  antigravity: "google",
  grok: "xai",
  "glm-coding-plan": "zai",
  "kimi-code": "moonshot",
  "minimax-coding-plan": "minimax",
};

function assignRef<T>(ref: RefObject<T>, value: T): void {
  ref.current = value;
}

export function ModelProviderPicker({
  open,
  setOpen,
  trigger,
  cloud,
  disabled,
  handingOff,
  connected,
  agents,
  onPick,
  onPickAgent,
}: {
  open: boolean;
  setOpen(open: boolean): void;
  trigger: RefObject<HTMLButtonElement | null>;
  cloud: boolean;
  disabled: boolean;
  handingOff: boolean;
  /** Catalog ids that already have an account here: their stack's + adds another, so they leave the list. */
  connected?: ReadonlySet<string>;
  /** Coding agents no catalog provider covers, set up through their own CLI. */
  agents?: readonly HarnessSettings[];
  onPick(id: string): void;
  onPickAgent?(agent: HarnessSettings): void;
}) {
  const triggerProps = usePopoverTrigger(open, setOpen);
  const search = useRef<HTMLInputElement>(null);
  const [anchor, setAnchor] = useState<HTMLButtonElement | null>(null);
  const attach = useCallback(
    (node: HTMLButtonElement | null) => {
      assignRef(trigger, node);
      setAnchor(node);
    },
    [trigger],
  );
  return (
    <>
      <Button
        {...triggerProps}
        ref={attach}
        variant="ghost"
        className="row models-add"
        disabled={disabled}
        focusableWhenDisabled
        data-models-add=""
        data-popup-open={open ? "" : undefined}
      >
        <span className="row-main">
          <span className="models-add-mark" aria-hidden="true">
            <Icon name="plus" />
          </span>
          <span className="row-title">Connect providers</span>
        </span>
      </Button>
      <Popover
        id={triggerProps["aria-controls"]}
        className={cx("models-picker", cloud && "models-picker-cloud")}
        anchor={anchor}
        align="start"
        open={open && anchor !== null}
        onOpenChange={setOpen}
        label="Connect providers"
        initialFocus={search}
        finalFocus={handingOff ? false : trigger}
      >
        {open && (
          <ProviderOptions
            search={search}
            cloud={cloud}
            connected={connected}
            agents={agents ?? []}
            onPick={onPick}
            onPickAgent={onPickAgent}
          />
        )}
      </Popover>
    </>
  );
}

function ProviderOptions({
  search,
  cloud,
  connected,
  agents,
  onPick,
  onPickAgent,
}: {
  search: RefObject<HTMLInputElement | null>;
  cloud: boolean;
  connected?: ReadonlySet<string>;
  agents: readonly HarnessSettings[];
  onPick(id: string): void;
  onPickAgent?(agent: HarnessSettings): void;
}) {
  const [query, setQuery] = useState("");
  const [highlight, setHighlight] = useState<string | null>(null);
  const resultsEdges = useScrollEdges();
  const searching = query.trim() !== "";
  const listId = useId();
  const optionId = (id: string) => `${listId}-${id}`;
  type CatalogProvider = ReturnType<typeof searchProviders>[number];
  const searched = searchProviders(query);
  const plans: CatalogProvider[] = [];
  const keys: CatalogProvider[] = [];
  const keyById = new Map<string, CatalogProvider>();
  let matchCount = 0;
  for (let i = 0; i < searched.length; i += 1) {
    const provider = searched[i]!;
    if (
      provider.group === "local" ||
      !canAddProvider(provider, cloud) ||
      !listedInConnectPicker(provider) ||
      providerDisabledReason(provider) ||
      connected?.has(provider.id)
    ) {
      continue;
    }
    matchCount += 1;
    if (provider.group === "subscriptions" || provider.group === "codingPlans") {
      plans.push(provider);
    } else if (provider.group === "keys" || provider.group === "gateways") {
      keys.push(provider);
      keyById.set(provider.id, provider);
    }
  }
  const needle = query.trim().toLowerCase();
  const agentMatches: HarnessSettings[] = [];
  const agentById = new Map<string, HarnessSettings>();
  const agentIds: string[] = [];
  if (!cloud) {
    for (let i = 0; i < agents.length; i += 1) {
      const agent = agents[i]!;
      if (needle && !agent.name.toLowerCase().includes(needle) && !agent.id.includes(needle)) continue;
      const prefixed = `${agentPrefix}${agent.id}`;
      agentMatches.push(agent);
      agentById.set(prefixed, agent);
      agentIds.push(prefixed);
    }
  }
  const pick = (id: string) => {
    const agent = agentById.get(id);
    if (agent) onPickAgent?.(agent);
    else onPick(id);
  };
  let orderedKeys: CatalogProvider[];
  if (searching) {
    orderedKeys = keys;
  } else {
    const pairedIds = new Set<string>();
    const paired: (CatalogProvider | undefined)[] = [];
    for (let i = 0; i < plans.length; i += 1) {
      const pairedId = planKeys[plans[i]!.id];
      const match = pairedId ? keyById.get(pairedId) : undefined;
      paired.push(match);
      if (match) pairedIds.add(match.id);
    }
    const priority = (id: string) => (id === "openrouter" ? 0 : id === "deepseek" ? 1 : 2);
    const remaining: CatalogProvider[] = [];
    for (let i = 0; i < keys.length; i += 1) {
      const key = keys[i]!;
      if (!pairedIds.has(key.id)) remaining.push(key);
    }
    remaining.sort((a, b) => priority(a.id) - priority(b.id));
    orderedKeys = [];
    let remIdx = 0;
    for (let i = 0; i < paired.length; i += 1) {
      const first = paired[i] ?? (remIdx < remaining.length ? remaining[remIdx++] : undefined);
      if (first) orderedKeys.push(first);
      if (remIdx < remaining.length) orderedKeys.push(remaining[remIdx++]!);
    }
    while (remIdx < remaining.length) orderedKeys.push(remaining[remIdx++]!);
  }
  const groups = [
    {
      id: "plans",
      caption: t("settingsWindow.models.catalog.plans"),
      providers: plans,
    },
    {
      id: "keys",
      caption: providerGroupName("keys"),
      providers: orderedKeys,
    },
  ] as const;
  // The column view's arrows: Plans is one column, the keys grid two. Right and Left cross between them on the same
  // row; Down and Up move within a column (a grid row at a time) and past either end reach Add custom provider.
  // Coding agents sit under Plans in the left column, so the arrows treat them as its rows.
  const planIds: string[] = [];
  const keyIds: string[] = [];
  const choices: string[] = [];
  const enabled = new Set<string>();
  for (let i = 0; i < plans.length; i += 1) {
    const id = plans[i]!.id;
    planIds.push(id);
    choices.push(id);
    enabled.add(id);
  }
  for (let i = 0; i < agentIds.length; i += 1) {
    const id = agentIds[i]!;
    planIds.push(id);
    choices.push(id);
    enabled.add(id);
  }
  for (let i = 0; i < orderedKeys.length; i += 1) {
    const id = orderedKeys[i]!.id;
    keyIds.push(id);
    choices.push(id);
    enabled.add(id);
  }
  choices.push(custom);
  enabled.add(custom);
  const gridStep = (from: string | undefined, key: string): string | undefined => {
    const first = choices[0];
    if (!from) return first;
    const step = (at: string): string | undefined => {
      const plan = planIds.indexOf(at);
      const keyAt = keyIds.indexOf(at);
      if (at === custom) {
        if (key === "ArrowDown") return planIds[0] ?? keyIds[0];
        if (key === "ArrowUp") return planIds.at(-1) ?? keyIds.at(-1);
        return undefined;
      }
      if (plan >= 0) {
        if (key === "ArrowDown") return planIds[plan + 1] ?? custom;
        if (key === "ArrowUp") return plan > 0 ? planIds[plan - 1] : custom;
        if (key === "ArrowRight") return keyIds.length ? keyIds[Math.min(plan * 2, keyIds.length - 1)] : undefined;
        return undefined;
      }
      if (keyAt >= 0) {
        if (key === "ArrowDown") return keyIds[keyAt + 2] ?? custom;
        if (key === "ArrowUp") return keyAt >= 2 ? keyIds[keyAt - 2] : custom;
        if (key === "ArrowRight") return keyAt % 2 === 0 ? keyIds[keyAt + 1] : undefined;
        if (keyAt % 2 === 1) return keyIds[keyAt - 1];
        return planIds.length ? planIds[Math.min(keyAt / 2, planIds.length - 1)] : undefined;
      }
      return first;
    };
    // A disabled row (Claude without Claude Code) is passed over in the same direction.
    let at: string | undefined = from;
    for (let guard = 0; guard < planIds.length + keyIds.length + 2; guard++) {
      at = at === undefined ? undefined : step(at);
      if (at === undefined) return from;
      if (enabled.has(at)) return at;
    }
    return from;
  };
  const active =
    highlight && choices.includes(highlight) ? highlight : query.trim() && choices.length > 1 ? choices[0] : undefined;
  const providerRow = (provider: CatalogProvider) => {
    const reason = providerDisabledReason(provider);
    return (
      <DrivenRow
        key={provider.id}
        id={optionId(provider.id)}
        kind="option"
        className="ui-menu-item models-picker-option"
        data-models-choice={provider.id}
        data-highlighted={active === provider.id ? "" : undefined}
        aria-selected={active === provider.id}
        aria-disabled={reason ? true : undefined}
        onPointerEnter={(event) => {
          if (!reason && event.pointerType !== "touch") setHighlight(provider.id);
        }}
        onPick={() => {
          if (!reason) onPick(provider.id);
        }}
      >
        <ModelProviderMark mark={provider.mark} />
        {reason ? (
          <span className="models-picker-provider">
            <span>
              {providerName(provider)}{" "}
              <span className="models-picker-disabled">{t("settingsWindow.models.catalog.disabled")}</span>
            </span>
            {reason !== t("settingsWindow.models.catalog.disabled") && <small className="row-help">{reason}</small>}
          </span>
        ) : (
          <span className="models-picker-name">{providerName(provider)}</span>
        )}
      </DrivenRow>
    );
  };
  const agentRow = (agent: HarnessSettings) => {
    const id = `${agentPrefix}${agent.id}`;
    return (
      <DrivenRow
        key={id}
        id={optionId(id)}
        kind="option"
        className="ui-menu-item models-picker-option"
        data-models-choice={id}
        data-models-agent={agent.id}
        data-highlighted={active === id ? "" : undefined}
        aria-selected={active === id}
        onPointerEnter={(event) => {
          if (event.pointerType !== "touch") setHighlight(id);
        }}
        onPick={() => pick(id)}
      >
        <span className="models-provider-mark" aria-hidden="true">
          {symbolOf({ mark: agent.mark }) ? (
            <AgentMark agent={agent.mark} size={16} />
          ) : (
            <span className="models-provider-initial">{initialOf(agent.name)}</span>
          )}
        </span>
        <span className="models-picker-name">{agent.name}</span>
      </DrivenRow>
    );
  };
  const searchLabel = t("settingsWindow.models.catalog.searchProviders");
  return (
    <>
      <div className="models-search-bar">
        <div className="models-search">
          <Icon name="search" />
          <Input
            type="search"
            variant="plain"
            role="combobox"
            tabIndex={0}
            ref={search}
            value={query}
            placeholder={searchLabel}
            aria-label={searchLabel}
            aria-expanded="true"
            aria-autocomplete="list"
            aria-controls={listId}
            aria-activedescendant={active ? optionId(active) : undefined}
            onChange={(event) => {
              setQuery(event.target.value);
              setHighlight(null);
            }}
            onKeyDown={(event) => {
              if (event.nativeEvent.isComposing) return;
              if (event.key === "Enter" && active) {
                event.preventDefault();
                pick(active);
              } else if (!searching && choices.length > 0 && isArrow(event.key)) {
                // The two columns move in two dimensions: across Plans and the keys grid, down a column.
                event.preventDefault();
                const id = gridStep(active, event.key);
                if (id) {
                  setHighlight(id);
                  const doc = event.currentTarget.ownerDocument;
                  if (!isPageHidden(doc)) doc.getElementById(optionId(id))?.scrollIntoView?.({ block: "nearest" });
                }
              } else if (choices.length > 0 && (event.key === "ArrowDown" || event.key === "ArrowUp")) {
                event.preventDefault();
                const current = active ? choices.indexOf(active) : -1;
                const next = event.key === "ArrowDown" ? current + 1 : current < 0 ? choices.length - 1 : current - 1;
                const id = choices[(next + choices.length) % choices.length]!;
                setHighlight(id);
                const doc = event.currentTarget.ownerDocument;
                if (!isPageHidden(doc)) doc.getElementById(optionId(id))?.scrollIntoView?.({ block: "nearest" });
              }
            }}
          />
          {query && (
            <Button
              bare
              type="button"
              className="models-search-clear"
              aria-label="Clear search"
              onClick={() => {
                setQuery("");
                setHighlight(null);
                focusRoute(search.current, "person", "provider search cleared");
              }}
            >
              <Icon name="xmark" />
            </Button>
          )}
        </div>
      </div>
      <DrivenList kind="listbox" id={listId} className="models-picker-list" label={searchLabel} data-models-catalog="">
        <div
          ref={resultsEdges}
          className={cx(
            "models-picker-scroll ui-scroll-edge-fade",
            searching ? "models-picker-results" : "models-picker-columns",
          )}
          role="presentation"
        >
          {(groups[0].providers.length > 0 || agentMatches.length > 0) && (
            <div className="models-picker-column" role="presentation" data-models-column="plans">
              {groups[0].providers.length > 0 && (
                <Group id="plans" caption={groups[0].caption} searching={searching}>
                  {groups[0].providers.map(providerRow)}
                </Group>
              )}
              {agentMatches.length > 0 && (
                <Group id="agents" caption={t("settingsWindow.models.catalog.agents")} searching={searching}>
                  {agentMatches.map(agentRow)}
                </Group>
              )}
            </div>
          )}
          {groups[1].providers.length > 0 && (
            <Group id="keys" caption={groups[1].caption} searching={searching} column grid>
              {groups[1].providers.map(providerRow)}
            </Group>
          )}
          {!matchCount && !agentMatches.length && (
            <div className="models-picker-caption" role="presentation">
              {t("settingsWindow.models.catalog.noProviders")}
            </div>
          )}
        </div>
        <div className="models-picker-footer" role="presentation">
          <DrivenRow
            id={optionId(custom)}
            kind="option"
            className="ui-menu-item models-picker-option"
            data-models-choice={custom}
            data-highlighted={active === custom ? "" : undefined}
            aria-selected={active === custom}
            onPointerEnter={(event) => {
              if (event.pointerType !== "touch") setHighlight(custom);
            }}
            onPick={() => onPick(custom)}
          >
            <Icon name="plus" />
            {t("settingsWindow.models.addCustom")}
          </DrivenRow>
        </div>
      </DrivenList>
    </>
  );
}

/** One captioned group of options. `column`: it is a column of its own (the keys grid). */
function Group({
  id,
  caption,
  searching,
  column = false,
  grid = false,
  children,
}: {
  id: string;
  caption: string;
  searching: boolean;
  column?: boolean;
  grid?: boolean;
  children: ReactNode;
}) {
  return (
    <div
      role="group"
      aria-label={caption}
      data-models-group={id}
      className={column ? "models-picker-column" : "models-picker-group"}
    >
      <div className="models-picker-caption" aria-hidden="true">
        {caption}
      </div>
      <div
        className={searching ? undefined : cx("models-picker-column-scroll", grid && "models-picker-grid")}
        role="presentation"
      >
        {children}
      </div>
    </div>
  );
}
