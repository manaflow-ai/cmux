// What a row's text cannot show, on the one hover card (Chief, 2026-11-21, after a1315's tooltip cuts):
// a tooltip only names a control that shows no text, so a folder's whole path, a link's address, a
// command, a commit or an agent's whole name, which a `title` showed before, shows here instead. It is
// a hover card, not a tooltip: the card glass (ui/Tooltip.tsx AnchoredCard), the card dwell and grace
// (useHoverCard), and it opens at once on keyboard focus. Its facts are also the trigger's accessible
// description, always, through a hidden element (`aria-describedby`), so VoiceOver reads them on any
// role (an `aria-description` is not allowed on a button, link or list item: jsx-a11y).
//
// The card (FactsCard.tsx, with the card glass and Base UI's positioner) is its own chunk: a trigger
// draws without it, and the first trigger fetches it once the page is idle, so a hover finds it
// loaded. A card asked for before then opens when the chunk arrives.
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type FocusEvent,
  type PointerEvent,
  type ReactNode,
} from "react";
import { lazyChunk } from "../../../lazyChunk";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { movedFrom, slidUnderStillPointer, trackPointerRest, type PointerPlace } from "../../../ui/scrollHover";
import { useHoverCard, type HoverCard } from "./useHoverCard";
import { useDescription } from "./useDescription";
import "./factsCard.css";

type FactsCardModule = typeof import("./FactsCard");
let factsCard: FactsCardModule | undefined;
let factsCardLoad: Promise<FactsCardModule> | undefined;

/** Fetches the card's chunk once; resolves to it. */
let stopDeferredIdle: (() => void) | undefined;
let resolveDeferredIdle: (() => void) | undefined;
let mountedTriggers = 0;
function clearDeferredIdle(wakePending = true): void {
  stopDeferredIdle?.();
  const wake = resolveDeferredIdle;
  stopDeferredIdle = resolveDeferredIdle = undefined;
  if (wakePending) wake?.();
}

export const loadFactsCard = lazyChunk((): Promise<FactsCardModule> => {
  clearDeferredIdle();
  factsCardLoad ??= import("./FactsCard").then(
    (module) => (factsCard = module),
    (error: unknown) => ((factsCardLoad = undefined), Promise.reject(error)),
  );
  return factsCardLoad;
});

let idleLoad: Promise<FactsCardModule> | undefined;
function loadFactsCardWhenIdle(): Promise<FactsCardModule> {
  idleLoad ??= new Promise<void>((resolve) => {
    const schedule = () =>
      typeof requestIdleCallback === "function"
        ? requestIdleCallback(() => resolve(), { timeout: 2000 })
        : setTimeout(resolve, 0);
    if (!isPageHidden()) return void schedule();
    stopDeferredIdle?.();
    resolveDeferredIdle = resolve;
    stopDeferredIdle = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stopDeferredIdle?.();
      stopDeferredIdle = resolveDeferredIdle = undefined;
      schedule();
    });
  })
    .then(loadFactsCard)
    .catch((error: unknown) => ((idleLoad = undefined), Promise.reject(error)));
  return idleLoad;
}

function scheduleIdleFactsCard(): void {
  if (factsCard || idleLoad || stopDeferredIdle) return;
  if (!isPageHidden()) return void loadFactsCardWhenIdle();
  stopDeferredIdle = onPageVisibilityChange((hidden) => {
    if (hidden) return;
    clearDeferredIdle();
    if (!factsCard && !idleLoad) void loadFactsCardWhenIdle();
  });
}

/** The card's module: at once when loaded, or immediately when `wanted`. */
function useFactsCard(wanted: boolean): FactsCardModule | undefined {
  const [module, setModule] = useState(factsCard);
  useEffect(() => {
    if (module) return;
    let live = true;
    (wanted ? loadFactsCard() : loadFactsCardWhenIdle()).then(
      (loaded) => live && setModule(() => loaded),
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [module, wanted]);
  return module;
}

type FactsActivation =
  | { mode: "focus"; target: HTMLElement }
  | { mode: "hover"; target: HTMLElement; point: { x: number; y: number } };

/** Lightweight trigger state for an idle `WithFacts` row until hover intent or keyboard focus. */
function useLazyFactsTrigger() {
  const anchorRef = useRef<HTMLElement | null>(null);
  const handlersRef = useRef<HoverCard["trigger"] | null>(null);
  const parkedRef = useRef<PointerPlace | null>(null);
  const cancelledRef = useRef(false);
  const [activation, setActivation] = useState<FactsActivation | null>(null);
  const [anchor, setAnchor] = useState<HTMLElement | null>(null);

  useEffect(() => {
    mountedTriggers += 1;
    trackPointerRest();
    scheduleIdleFactsCard();
    return () => {
      if ((mountedTriggers = Math.max(0, mountedTriggers - 1)) === 0 && stopDeferredIdle) {
        clearDeferredIdle(false);
        if (!factsCardLoad) idleLoad = undefined;
      }
    };
  }, []);

  const attachAnchor = useCallback((element: HTMLElement | null) => {
    anchorRef.current = element;
    setAnchor((current) => {
      if (element === null) return current === null ? current : null;
      return current !== null && current !== element ? element : current;
    });
  }, []);

  const syncAnchor = useCallback((fallback: HTMLElement) => {
    const target = anchorRef.current ?? fallback;
    setAnchor((current) => (current === target ? current : target));
    return target;
  }, []);

  const registerHandlers = useCallback((handlers: HoverCard["trigger"] | null) => {
    handlersRef.current = handlers;
  }, []);

  const consumeCancelled = useCallback(() => {
    const wasCancelled = cancelledRef.current;
    cancelledRef.current = false;
    return wasCancelled;
  }, []);

  const onPointerEnter = useCallback(
    (event: PointerEvent<HTMLElement>) => {
      const target = syncAnchor(event.currentTarget);
      if (handlersRef.current) {
        handlersRef.current.onPointerEnter(event);
        return;
      }
      cancelledRef.current = false;
      if (slidUnderStillPointer(event)) {
        parkedRef.current = { x: event.clientX, y: event.clientY };
        return;
      }
      parkedRef.current = null;
      setActivation({ mode: "hover", target, point: { x: event.clientX, y: event.clientY } });
    },
    [syncAnchor],
  );

  const onPointerMove = useCallback(
    (event: PointerEvent<HTMLElement>) => {
      if (handlersRef.current) {
        syncAnchor(event.currentTarget);
        handlersRef.current.onPointerMove(event);
        return;
      }
      const still = parkedRef.current;
      if (!still || !movedFrom(still, event)) return;
      parkedRef.current = null;
      cancelledRef.current = false;
      const target = syncAnchor(event.currentTarget);
      setActivation({ mode: "hover", target, point: { x: event.clientX, y: event.clientY } });
    },
    [syncAnchor],
  );

  const onPointerLeave = useCallback((event: PointerEvent<HTMLElement>) => {
    parkedRef.current = null;
    if (handlersRef.current) {
      handlersRef.current.onPointerLeave(event);
      return;
    }
    cancelledRef.current = true;
  }, []);

  const onFocus = useCallback(
    (event: FocusEvent<HTMLElement>) => {
      const target = syncAnchor(event.currentTarget);
      parkedRef.current = null;
      if (handlersRef.current) {
        handlersRef.current.onFocus(event);
        return;
      }
      cancelledRef.current = false;
      setActivation({ mode: "focus", target });
    },
    [syncAnchor],
  );

  const onBlur = useCallback(() => {
    if (handlersRef.current) {
      handlersRef.current.onBlur();
      return;
    }
    cancelledRef.current = true;
  }, []);

  return {
    attachAnchor,
    activation,
    anchor,
    registerHandlers,
    consumeCancelled,
    trigger: {
      onPointerEnter,
      onPointerMove,
      onPointerLeave,
      onFocus,
      onBlur,
    },
  };
}

/**
 * Mounted as a sibling only after a trigger receives hover intent or focus. Owns `useHoverCard`
 * and `FactsCard` so idle list rows pay zero hover-card hooks, refs, wheel listeners, or closed
 * tooltip trees while the trigger element itself never unmounts.
 */
function ActiveFactsCard({
  activation,
  anchor,
  side,
  lines,
  registerHandlers,
  consumeCancelled,
}: {
  activation: FactsActivation;
  anchor: HTMLElement | null;
  side: "top" | "bottom";
  lines: readonly HoverFact[];
  registerHandlers: (handlers: HoverCard["trigger"] | null) => void;
  consumeCancelled: () => boolean;
}) {
  const hover = useHoverCard(undefined, activation.mode === "focus");
  const card = useFactsCard(hover.open);
  const startedRef = useRef(false);
  const latestTrigger = useRef(hover.trigger);
  const latestStart = useRef({ startFocus: hover.startFocus, startHover: hover.startHover, dismiss: hover.dismiss });

  useLayoutEffect(() => {
    latestTrigger.current = hover.trigger;
    latestStart.current = { startFocus: hover.startFocus, startHover: hover.startHover, dismiss: hover.dismiss };
  });

  useLayoutEffect(() => {
    registerHandlers({
      onPointerEnter: (event) => latestTrigger.current.onPointerEnter(event),
      onPointerMove: (event) => latestTrigger.current.onPointerMove(event),
      onPointerLeave: (event) => latestTrigger.current.onPointerLeave(event),
      onFocus: (event) => latestTrigger.current.onFocus(event),
      onBlur: () => latestTrigger.current.onBlur(),
    });
    if (!startedRef.current) {
      startedRef.current = true;
      if (consumeCancelled()) {
        latestStart.current.dismiss();
      } else if (activation.mode === "focus") {
        latestStart.current.startFocus(activation.target);
      } else {
        latestStart.current.startHover(activation.target, activation.point);
      }
    }
    return () => {
      registerHandlers(null);
    };
  }, [activation, consumeCancelled, registerHandlers]);

  if (!card) return null;
  return <card.FactsCard anchor={hover.open ? anchor : null} side={side} lines={lines} card={hover.card} />;
}

/** One line of a facts card: a value, and what it is when the value alone does not say. */
export interface HoverFact {
  /** What the value is ("Schedule"), already localized; none when the value says it (a path, a URL). */
  label?: string;
  value: string;
  /** Monospace: a path, a command, a commit, an address. */
  code?: boolean;
}

/** What the trigger spreads: the hover and focus handlers, its anchor ref and its description. */
export interface FactsTrigger {
  ref: (element: HTMLElement | null) => void;
  "aria-describedby"?: string;
  onPointerEnter?: (event: PointerEvent<HTMLElement>) => void;
  onPointerMove?: (event: PointerEvent<HTMLElement>) => void;
  onPointerLeave?: (event: PointerEvent<HTMLElement>) => void;
  onFocus?: (event: FocusEvent<HTMLElement>) => void;
  onBlur?: () => void;
}

const EMPTY_FACTS: HoverFact[] = [];

/** The facts that say something: a fact with no value is left out. */
function shown(facts: readonly (HoverFact | false | null | undefined)[]): HoverFact[] {
  if (facts.length === 0) return EMPTY_FACTS;
  const out: HoverFact[] = [];
  for (let i = 0; i < facts.length; i += 1) {
    const fact = facts[i];
    if (fact && typeof fact.value === "string" && fact.value.trim() !== "") out.push(fact);
  }
  return out.length === 0 ? EMPTY_FACTS : out;
}

/** Its facts as one sentence for screen readers. */
function spoken(facts: readonly HoverFact[]): string {
  if (facts.length === 1) {
    const only = facts[0]!;
    return only.label ? `${only.label}: ${only.value}` : only.value;
  }
  let text = "";
  for (let i = 0; i < facts.length; i += 1) {
    const fact = facts[i]!;
    if (i > 0) text += ", ";
    text += fact.label ? `${fact.label}: ${fact.value}` : fact.value;
  }
  return text;
}

/**
 * Renders `children(trigger)` with a hover card of `facts`. Rows in a `.map` use it as is (it is a
 * component, not a hook). With no facts it renders the trigger alone, with no handlers.
 *
 * ```tsx
 * <WithFacts facts={[{ value: session.cwd, code: true }]}>
 *   {(trigger) => <span className="acpmux-home-project" {...trigger}>{project}</span>}
 * </WithFacts>
 * ```
 */
export function WithFacts({
  facts,
  side = "bottom",
  children,
}: {
  facts: readonly (HoverFact | false | null | undefined)[];
  side?: "top" | "bottom";
  children: (trigger: FactsTrigger) => ReactNode;
}) {
  const lines = shown(facts);
  const id = useId();
  const lazy = useLazyFactsTrigger();
  if (lines.length === 0) return <>{children({ ref: lazy.attachAnchor })}</>;
  return (
    <>
      {children({ ref: lazy.attachAnchor, "aria-describedby": id, ...lazy.trigger })}
      <span id={id} hidden>
        {spoken(lines)}
      </span>
      {lazy.activation && (
        <ActiveFactsCard
          activation={lazy.activation}
          anchor={lazy.anchor}
          side={side}
          lines={lines}
          registerHandlers={lazy.registerHandlers}
          consumeCancelled={lazy.consumeCancelled}
        />
      )}
    </>
  );
}

/** ``useDescription`` as a component, for a control inside a `.map`. */
export function Described({
  text,
  children,
}: {
  text: string | false | null | undefined;
  children: (props: { "aria-describedby"?: string }) => ReactNode;
}) {
  const description = useDescription(text);
  return (
    <>
      {children(description.props)}
      {description.node}
    </>
  );
}
