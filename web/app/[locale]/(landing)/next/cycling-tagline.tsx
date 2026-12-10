"use client";

import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import "./cycling-tagline.css";

const reducedMotionQuery = "(prefers-reduced-motion: reduce)";
const STEP_MS = 2000;

function subscribeReducedMotion(onChange: () => void) {
  const query = window.matchMedia(reducedMotionQuery);
  query.addEventListener("change", onChange);
  return () => query.removeEventListener("change", onChange);
}

function readReducedMotion() {
  return window.matchMedia(reducedMotionQuery).matches;
}

// The server cannot see the visitor's motion preference, so it renders the
// first word still; clients that allow motion start cycling after hydration.
function readServerReducedMotion(): boolean | null {
  return null;
}

/**
 * "The open-source ___ multiplexer for agentic work.": the blank cycles through
 * `words`, each rising in as the last one rises out. Screen readers read
 * `label`, the plain tagline; under reduced motion the first word stays.
 */
export function CyclingTagline({
  label,
  before,
  after,
  words,
  className,
  as: Tag = "p",
}: {
  label: string;
  before: string;
  after: string;
  words: string[];
  className?: string;
  /** Element to render: a <p> by default, a <span> inside a heading. */
  as?: "p" | "span";
}) {
  const reducedMotion = useSyncExternalStore<boolean | null>(
    subscribeReducedMotion,
    readReducedMotion,
    readServerReducedMotion,
  );
  const [step, setStep] = useState(0);
  const [width, setWidth] = useState<number | null>(null);
  const measureRef = useRef<HTMLSpanElement>(null);
  const count = words.length;
  const index = step % count;
  const previous = step > 0 ? (step - 1) % count : null;

  useEffect(() => {
    if (reducedMotion !== false || count < 2) return;
    const id = window.setInterval(() => setStep((s) => s + 1), STEP_MS);
    return () => window.clearInterval(id);
  }, [reducedMotion, count]);

  useLayoutEffect(() => {
    if (measureRef.current) setWidth(measureRef.current.offsetWidth);
  }, [index]);

  return (
    <Tag className={className}>
      <span className="sr-only">{label}</span>
      <span aria-hidden="true">
        {before}
        <span className="cycling-word" style={width == null ? undefined : { width }}>
          <span ref={measureRef} className="cycling-word-measure">
            {words[index]}
          </span>
          {previous != null && (
            <span key={`out-${step}`} className="cycling-word-out">
              {words[previous]}
            </span>
          )}
          <span key={`in-${step}`} className={step > 0 ? "cycling-word-in" : undefined}>
            {words[index]}
          </span>
        </span>
        {after}
      </span>
    </Tag>
  );
}
