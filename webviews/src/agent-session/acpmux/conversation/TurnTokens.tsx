// A turn's tokens on its line: "↓ 12.4K out ↑ 3.9M in", output first, as Anthropic talks about a
// turn's spend (Leo, 2026-10-21: "usually anthropic talks about output instead of read tokens... its
// ok if we show both, we just ought to split it up"). "out" is only what the model generated (the
// turn's count, direct.ts `turnTokens`); "in" is the uncached input, what the turn sent the model new
// (its fresh input and the prompt cache's writes), never every call's reads added up, since each call
// reads the whole context again (tokenSplit.ts); the hover names each part. The two are never folded
// into one total. A
// turn whose calls named their output but not what they read shows "2.1M out". Transcript
// running and completed status lines do not use this formatter; usage data remains available.
import type { ReactNode } from "react";
import { usePaneLanguage, useT } from "../i18n";
import type { TurnTokenSplit } from "../model";
import { uncachedTokens } from "../tokenSplit";
import { formatDuration, turnSpan } from "./turns";
import { Clock, clockSizer, clockSizerAcrossUnits } from "../../../ui/Typography";
import { compactTokens, workingTokens, hasTokens, tokenDetail } from "./turnTokensModel";
import { WithFacts } from "../chips/FactsHoverCard";
/// The tokens' span (no separator before it). `split` wins over `total` when both are known.
export function TurnTokens({ total, split }: { total?: number; split?: TurnTokenSplit }) {
  const t = useT();
  const language = usePaneLanguage();
  if (hasTokens(split))
    return (
      <WithFacts facts={[{ value: tokenDetail(t, language, split) }]}>
        {(facts) => (
          <span {...facts} className="cv-worked__tokens is-split">
            <span className="cv-worked__tokens-part">
              {t("turn.tokens.out", { tokens: compactTokens(language, split.output) })}
            </span>
            <span className="cv-worked__tokens-part">
              {t("turn.tokens.in", { tokens: compactTokens(language, uncachedTokens(split)) })}
            </span>
          </span>
        )}
      </WithFacts>
    );
  if (!total) return null;
  return <span className="cv-worked__tokens">{workingTokens(t, language, total)}</span>;
}

/// A translated turn label split around its duration, so the words keep their place in every language.
export function TimedLabel({
  text,
  time,
  ticking = false,
}: {
  text: (time: string) => string;
  time: number;
  /// A running clock: its time holds the widest width of its shape (ui/Typography.tsx `Clock`), so
  /// a tick never moves what follows it on the line.
  ticking?: boolean;
}): ReactNode {
  // The language is an input, not a global read: the compiler keeps `shown` per (time, language), so a
  // finished line's time switches with its words.
  const language = usePaneLanguage();
  const shown = turnSpan(time, language);
  const marker = "\u0000";
  const [before, after] = text(marker).split(marker);
  if (after === undefined) return text(shown);
  return (
    <>
      {before}
      {ticking ? (
        // Nothing after the time on the line's words ("Working for 59s"): its box holds the minutes'
        // width from the start, so the turn into "1m 0s" moves nothing after it either. Words after
        // the time ("{time} 作業中") keep to its shape's width, never a gap before them.
        <Clock
          text={shown}
          className="cv-worked__label-time"
          // "0s" holds the seconds' box, so its first tick to "1s" moves nothing either.
          size={
            after.trim()
              ? clockSizer(formatDuration(time, language))
              : clockSizerAcrossUnits(formatDuration(time, language))
          }
        />
      ) : (
        <span className="cv-worked__label-time">{shown}</span>
      )}
      {after}
    </>
  );
}
