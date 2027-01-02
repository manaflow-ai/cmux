import { useEffect, useRef, useState, useLayoutEffect } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { SubsessionLimits } from "../model";
import { clampRunning, MAX_RUNNING } from "../subsessionLimits";
import { nextSubagentLimitAsk, type SubagentLimitAsk } from "./native/limit";

/// How long a refused change says so.
const REFUSAL_MS = 4_000;
const NOOP = () => {};

export type SubagentLimitController = {
  /// The effective value to display, including the latest optimistic request.
  max: number;
  /// The requested value while one or more calls are in flight for this chat.
  pendingMax?: number;
  /// `pending` while a request is in flight, `failed` for the short refusal message.
  state?: "pending" | "failed";
  set(value: number | null, from?: number): void;
  step(by: number): void;
  reset(): void;
};

/**
 * Keeps the running-limit interaction optimistic while preserving out-of-order replies.
 *
 * Each request remembers the limit values it was based on. A reply only removes the optimistic
 * value after the last request settles; an older reply therefore cannot overwrite a newer click.
 * A rejection is surfaced for the same four seconds as the visible stepper.
 */
export function useSubagentLimitController({
  chatId,
  limits,
  onSet,
}: {
  chatId?: string;
  limits?: SubsessionLimits;
  onSet?: (maxRunning: number | null, from?: number) => Promise<unknown>;
}): SubagentLimitController {
  const [asked, setAsked] = useState<SubagentLimitAsk>();
  const askedRef = useRef<SubagentLimitAsk | undefined>(undefined);
  const [refused, setRefused] = useState<{ chat?: string; at: number }>();
  const [inFlightCount, setInFlightCount] = useState(0);
  const inFlight = useRef(0);
  const mounted = useRef(true);
  const chatGeneration = useRef(0);
  const requestSeq = useRef(0);
  const latestSuccessSeq = useRef(0);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      chatGeneration.current += 1;
      inFlight.current = 0;
      askedRef.current = undefined;
    };
  }, []);
  const [trackedChatId, setTrackedChatId] = useState(chatId);
  if (trackedChatId !== chatId) {
    setTrackedChatId(chatId);
    if (asked !== undefined) setAsked(undefined);
    if (inFlightCount !== 0) setInFlightCount(0);
    if (refused !== undefined) setRefused(undefined);
  }
  useLayoutEffect(() => {
    chatGeneration.current += 1;
    inFlight.current = 0;
    requestSeq.current = 0;
    latestSuccessSeq.current = 0;
    askedRef.current = undefined;
  }, [chatId]);
  useEffect(() => {
    if (!refused) return;
    const start = Date.now();
    const dueAt = start + REFUSAL_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = NOOP;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      setRefused(undefined);
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        fire();
        return;
      }
      // timeout: clear subagent-limit refusal notice; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        fire();
      }, left);
    };
    if (!isPageHidden()) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  }, [refused]);

  const current = limits?.maxRunning ?? MAX_RUNNING.min;
  const standing = asked !== undefined && asked.chat === chatId && asked.over.includes(current);
  const pendingMax = standing ? asked?.value : undefined;
  const max = pendingMax ?? current;
  const latestMax = useRef(max);
  useLayoutEffect(() => {
    latestMax.current = max;
  }, [max]);
  const set = (value: number | null, from?: number) => {
    if (!onSet || !limits) return;
    const chat = chatId;
    const gen = chatGeneration.current;
    const seq = ++requestSeq.current;
    setRefused(undefined);
    if (value !== null) {
      const next = nextSubagentLimitAsk(askedRef.current, chat, current, value);
      askedRef.current = next;
      setAsked(next);
    }
    inFlight.current += 1;
    setInFlightCount(inFlight.current);
    const answered = (ok: boolean) => {
      if (!mounted.current || chatGeneration.current !== gen) return;
      inFlight.current = Math.max(0, inFlight.current - 1);
      setInFlightCount(inFlight.current);
      if (inFlight.current === 0) {
        askedRef.current = undefined;
        setAsked(undefined);
      }
      if (ok) {
        if (seq > latestSuccessSeq.current) latestSuccessSeq.current = seq;
      } else if (seq > latestSuccessSeq.current && seq === requestSeq.current) {
        setRefused({ chat, at: Date.now() });
      }
    };
    Promise.resolve()
      .then(() => onSet(value, from))
      .then(
        () => answered(true),
        () => answered(false),
      );
  };
  const controller: SubagentLimitController = {
    max,
    set,
    step: (by) => {
      const from = latestMax.current;
      const value = clampRunning(from + by);
      if (value === from) return;
      latestMax.current = value;
      set(value, from);
    },
    reset: () => set(null),
  };
  if (pendingMax !== undefined) controller.pendingMax = pendingMax;
  if (refused !== undefined && refused.chat === chatId) controller.state = "failed";
  else if (inFlightCount > 0) controller.state = "pending";
  return controller;
}
