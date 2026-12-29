// Pick people and Chiefs: one search field over a list of tall rows (avatar, name, a quiet Chief
// or Agent tag), each a checkbox. The arrow keys move between the field and the rows, Space
// toggles a row, Return submits the sheet. The picked ones stay at the top of the list in the
// order they were picked, so the person sees the choice while searching.
import { useMemo, useRef, useState, type KeyboardEvent } from "react";
import { KeyboardScope } from "../../ui/KeyboardScope";
import { useScrollEdges } from "../../ui/scrollEdges";
import type { Strings } from "../shared/i18n";
import { Avatar } from "./Avatar";
import { shownPeople } from "./peoplePickerFilter";
import type { HomeParticipant } from "./types";
import "./peoplePickerLoading.css";
import "../../ui/popupSurface.css";

const LOADING_PLACEHOLDERS = [0, 1, 2, 3] as const;

export interface PeoplePickerProps {
  people: readonly HomeParticipant[];
  picked: readonly string[];
  onPicked(picked: string[]): void;
  strings: Strings;
  /** Still reading the directory. */
  loading?: boolean;
}

export function PeoplePicker({ people, picked, onPicked, strings, loading }: PeoplePickerProps) {
  const { t, format } = strings;
  const initialLoading = loading === true && people.length === 0;
  const [query, setQuery] = useState("");
  const list = useRef<HTMLDivElement | null>(null);
  const rowsEdges = useScrollEdges();
  const pickedSet = useMemo(() => new Set(picked), [picked]);
  const shown = useMemo(() => {
    return shownPeople(people, pickedSet, picked, query.trim().toLocaleLowerCase());
  }, [people, pickedSet, picked, query]);
  const toggle = (id: string) => onPicked(pickedSet.has(id) ? picked.filter((p) => p !== id) : [...picked, id]);
  // Up and Down walk the field and the rows (each row is a checkbox the browser focuses).
  const keys = (event: KeyboardEvent<HTMLDivElement>) => {
    if (
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    ) {
      return;
    }
    // Return on a row submits the sheet (a checkbox has no implicit submission).
    const target = event.target as HTMLInputElement;
    if (event.key === "Enter" && target.type === "checkbox") {
      event.preventDefault();
      target.form?.requestSubmit();
      return;
    }
    if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
    const stops = list.current?.querySelectorAll<HTMLInputElement>("input");
    if (!stops || stops.length === 0) return;
    const active = document.activeElement;
    let at = -1;
    for (let i = 0; i < stops.length; i += 1) {
      if (stops[i] === active) {
        at = i;
        break;
      }
    }
    if (at < 0) return;
    event.preventDefault();
    stops[Math.min(Math.max(at + (event.key === "ArrowDown" ? 1 : -1), 0), stops.length - 1)]?.focus();
  };
  return (
    <KeyboardScope className="lg-picker" handleKeyDown={keys}>
      <div ref={list} className="lg-picker-inner">
        <input
          className="hc-link-field lg-picker-search"
          type="search"
          value={query}
          placeholder={t("sheet.search")}
          aria-label={t("sheet.search")}
          onChange={(event) => setQuery(event.target.value)}
        />
        <p className="lg-picker-count" aria-live="polite">
          {picked.length === 0
            ? ""
            : picked.length === 1
              ? t("sheet.selected.one")
              : format("sheet.selected.many", String(picked.length))}
        </p>
        <fieldset
          ref={rowsEdges}
          className="lg-picker-rows ui-scroll-edge-fade"
          aria-label={t("sheet.search")}
          aria-busy={loading === true || undefined}
        >
          {initialLoading &&
            LOADING_PLACEHOLDERS.map((index) => (
              <div key={index} className="lg-picker-row lg-picker-loading-row" aria-hidden="true">
                <span className="lg-picker-placeholder lg-picker-placeholder-check" />
                <span className="lg-picker-placeholder lg-picker-placeholder-avatar" />
                <span className="lg-picker-placeholder lg-picker-placeholder-name" />
              </div>
            ))}
          {shown.map((person) => (
            <label key={person.id} className="lg-picker-row">
              <input
                type="checkbox"
                aria-label={person.name}
                checked={pickedSet.has(person.id)}
                onChange={() => toggle(person.id)}
              />
              <Avatar participant={person} size={24} />
              <span className="lg-picker-name">{person.name}</span>
              {person.kind === "agent" && (
                <span className="hc-tag">{t(person.chief ? "chief.badge" : "agent.badge")}</span>
              )}
            </label>
          ))}
          {!loading && shown.length === 0 && <p className="lg-picker-none">{t("sheet.noMatch")}</p>}
        </fieldset>
      </div>
    </KeyboardScope>
  );
}
