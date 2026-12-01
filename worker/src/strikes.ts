// Strikes announced ahead. TfL has no category for them: weeks before, each line the strike is
// on carries a notice in words ("TUBE STRIKE: … planning to take strike action from 12:00
// Thursday 17 until 11:59 Friday 18 December"), with the strike's dates, in its status for a
// span of dates and nowhere else. TfL takes the notice down when the strike starts; on the day
// the trouble comes as ordinary statuses, which the live checks tell.
//
// A phone is told once when a strike is first seen on a day one of its alerts travels, again
// the evening before each such day, and once if TfL stops listing it before it starts.

import { dateKey, instant, localTime } from "./schedule.ts";
import type { LineStatus } from "./tfl.ts";
import type { Alert } from "./types.ts";

const MINUTE = 60_000;
/** How far ahead a strike is told: on a travel day within this many days. */
export const STRIKE_DAYS_AHEAD = 28;
/** With a strike told starting this soon, or one TfL has stopped listing, the look is hourly. */
export const STRIKE_SOON = 48 * 60 * MINUTE;
export const STRIKE_RECHECK = 60 * MINUTE;
/** A strike is told as no longer listed once a later look, this long after the first, agrees:
 * the next hourly look. When every strike told has gone at once, which is also what a fault
 * in TfL's feed looks like, one look more. */
const CONFIRM_AFTER = 55 * MINUTE;
const CONFIRM_ALL_AFTER = 115 * MINUTE;
/** After a look TfL failed to answer, how long before the next try. */
export const STRIKE_RETRY = 15 * MINUTE;
/** "No longer listed" waits for the day: not between 10 pm and 6 am. */
export const DAY_FROM = 6 * 60, DAY_TO = 22 * 60;

// "strike action", "industrial action", or a heading in capitals ("TUBE STRIKE:"). Not the word
// alone: a lorry's bridge strike and a lightning strike are delays, told as they happen.
const WORDS = /\b(?:strike|industrial) action\b/i;
const HEADING = /^\s*((?:[A-Z][A-Z&'-]*\s+)*)STRIKES?\s*:/;
const headed = (reason: string) => {
  const heading = HEADING.exec(reason);
  return !!heading && !/\b(?:BRIDGE|LIGHTNING)\b/.test(heading[1]);
};

/** A notice of a strike to come: one of TfL's information notices, which is how it announces a
 * strike (not live trouble, which on the day reads "no service due to strike action" and is
 * today's news; not planned works that mention someone else's strike), with dates still ahead. */
export function isStrikeAhead(status: LineStatus, now: number): boolean {
  return status.category === "Information" && (WORDS.test(status.reason) || headed(status.reason)) && status.periods.some((p) => p.from > now);
}

/** The lines with live trouble TfL puts down to a strike ("no service due to strike action"):
 * a strike there is on or starting, whatever has happened to its notice. */
export function strikeLive(statuses: LineStatus[]): Set<string> {
  return new Set(statuses.filter((s) => s.category === "RealTime" && WORDS.test(s.reason)).map((s) => s.lineId));
}

/** A strike TfL lists: its dates, the lines it is on, and TfL's words. */
export interface Listed {
  key: string;
  from: number;
  to: number;
  lines: string[];
  text: string;
}

/** A strike is known by its dates, not its words: TfL rewording a notice isn't news. */
export const strikeKey = (from: number, to: number) => `${Math.round(from / MINUTE)}-${Math.round(to / MINUTE)}`;

export function listedStrikes(statuses: LineStatus[], now: number): Listed[] {
  const found = new Map<string, Listed>();
  for (const status of statuses) {
    if (!isStrikeAhead(status, now)) continue;
    for (const period of status.periods) {
      if (period.from <= now) continue;
      const key = strikeKey(period.from, period.to);
      const seen = found.get(key) ?? { key, from: period.from, to: period.to, lines: [], text: words(status.reason) };
      if (!seen.lines.includes(status.lineId)) seen.lines.push(status.lineId);
      found.set(key, seen);
    }
  }
  return [...found.values()].map((s) => ({ ...s, lines: s.lines.sort() })).sort((a, b) => a.from - b.from);
}

const words = (reason: string) => {
  const text = reason.replace(/\s+/g, " ").trim();
  return text.length <= 400 ? text : `${text.slice(0, 399).trimEnd()}…`;
};

/** What the phone has been told about one strike. */
export interface StrikeMemo {
  from: number;
  to: number;
  lines: string[];
  text: string;
  /** "Tube strike", "DLR strike": how the notices name it. */
  what: string;
  /** The alert the notices are filed under: the apps show a notice only for an alert they have. */
  alert: string;
  told: number;
  /** The travel days it falls on, as local dates. */
  days: string[];
  /** The days whose evening-before reminder has gone. */
  eve?: string[];
  /** When TfL was first seen no longer listing it, before its start. */
  missing?: number;
}

export type Strikes = Record<string, StrikeMemo>;

/** One strike to tell, with the names of the alerts it is for. */
export interface Telling {
  key: string;
  memo: StrikeMemo;
  names: string[];
}

/** TfL's own lines only: its feed says nothing of a train operator's strike. */
const struck = (alert: Alert, lines: string[]) => alert.segments.some((s) => s.mode !== "national-rail" && lines.includes(s.line.id));

/** The lines to ask about: every TfL line on the phone's alerts. */
export function strikeLines(alerts: Alert[]): string[] {
  return [...new Set(alerts.flatMap((a) => a.segments.filter((s) => s.mode !== "national-rail").map((s) => s.line.id)))].sort();
}

/** The local date `offset` days after today. */
export function dayAhead(now: number, timeZone: string, offset: number): { key: string; weekday: number; from: number; to: number } {
  const today = localTime(now, timeZone);
  const date = new Date(Date.UTC(today.year, today.month - 1, today.day + offset));
  const next = new Date(Date.UTC(today.year, today.month - 1, today.day + offset + 1));
  const ymd = (d: Date) => [d.getUTCFullYear(), d.getUTCMonth() + 1, d.getUTCDate()] as const;
  const [y, m, d] = ymd(date);
  return {
    key: dateKey({ year: y, month: m, day: d }),
    weekday: date.getUTCDay() === 0 ? 7 : date.getUTCDay(),
    from: instant(y, m, d, 0, timeZone),
    to: instant(...ymd(next), 0, timeZone),
  };
}

/** The travel days a strike falls on, from today: any day it touches on which an alert with one
 * of its lines travels, whatever the hour (a strike from noon upsets the morning too). */
export function touched(alerts: Alert[], strike: { from: number; to: number; lines: string[] }, now: number, timeZone: string): { days: string[]; alerts: Alert[] } {
  const on = alerts.filter((a) => struck(a, strike.lines));
  const days: string[] = [];
  const hit = new Set<Alert>();
  if (on.length) {
    for (let offset = 0; offset <= STRIKE_DAYS_AHEAD; offset++) {
      const day = dayAhead(now, timeZone, offset);
      if (day.from >= strike.to) break;
      if (day.to <= strike.from) continue;
      const travelling = on.filter((a) => a.days.includes(day.weekday));
      if (!travelling.length) continue;
      days.push(day.key);
      for (const a of travelling) hit.add(a);
    }
  }
  return { days, alerts: on.filter((a) => hit.has(a)) };
}

/** "Tube strike" when every line is a Tube line, "DLR strike" for one line, else "Strike". */
function named(alerts: Alert[], lines: string[]): string {
  const segments = alerts.flatMap((a) => a.segments).filter((s) => s.mode !== "national-rail" && lines.includes(s.line.id));
  if (segments.length && segments.every((s) => s.mode === "tube")) return "Tube strike";
  const names = [...new Set(segments.map((s) => s.line.name))];
  return names.length === 1 ? `${names[0]} strike` : "Strike";
}

export interface StrikeLook {
  alerts: Alert[];
  timeZone: string;
  /** What TfL lists now, and the lines its answer covers. */
  listed: Listed[];
  answered: ReadonlySet<string>;
  /** Lines with live strike trouble now (`strikeLive`). */
  live?: ReadonlySet<string>;
}

/** One look ahead. `memory` comes back tidied (ended strikes and ones no alert travels on
 * dropped, TfL's latest words and lines kept), with nothing yet marked as told: `withTold`,
 * `withReminded` and `without` do that once each notice has gone.
 * - `fresh`: strikes not told yet, on a travel day within four weeks. Evenings only.
 * - `reminders`: strikes told, on a travel day tomorrow. Evenings only, and from memory: by
 *   the evening of a strike's first day TfL has taken its notice down.
 * - `gone`: strikes told that TfL no longer lists, before their start, on a second look (a
 *   third when every strike told has gone at once). A line missing from TfL's answer says
 *   nothing; nor does a notice taken down once a strike began, or while TfL reports live strike
 *   trouble on its lines.
 * A strike whose times TfL has edited (listed now with other dates that overlap the ones told,
 * on a line of its own) is the same strike: remembered under its new dates, and not told again. */
export function strikeStep(memory: Strikes, look: StrikeLook, now: number): { memory: Strikes; fresh: Telling[]; reminders: Telling[]; gone: Telling[] } {
  const local = localTime(now, look.timeZone);
  const evening = local.minutes >= EVENING, daytime = local.minutes >= DAY_FROM && local.minutes < DAY_TO;
  const tomorrow = dayAhead(now, look.timeZone, 1).key;
  const next: Strikes = {};
  const fresh: Telling[] = [], reminders: Telling[] = [], gone: Telling[] = [];
  const telling = (key: string, memo: StrikeMemo, alerts: Alert[]): Telling => ({ key, memo, names: [...new Set(alerts.map((a) => a.name))] });

  // The strike as TfL lists it now: under the dates told, or under edited ones that overlap them.
  const listedAs = (key: string, old: StrikeMemo) =>
    look.listed.find((l) => l.key === key)
    ?? look.listed.find((l) => !(l.key in memory) && l.from < old.to && l.to > old.from && l.lines.some((id) => old.lines.includes(id)));
  const ahead = Object.entries(memory).filter(([, old]) => old.from > now);
  const confirmAfter = ahead.length > 0 && ahead.every(([key, old]) => !listedAs(key, old)) ? CONFIRM_ALL_AFTER : CONFIRM_AFTER;

  for (const [told, old] of Object.entries(memory)) {
    if (old.to <= now) continue;
    const listed = listedAs(told, old);
    const key = listed?.key ?? told;
    if (key in next) continue;
    const period = listed ? { from: listed.from, to: listed.to } : { from: old.from, to: old.to };
    // TfL's lines for it now, and any of ours its answer left out.
    const lines = listed ? [...new Set([...listed.lines, ...old.lines.filter((id) => !look.answered.has(id))])].sort() : old.lines;
    const on = touched(look.alerts, { ...period, lines }, now, look.timeZone);
    if (!on.days.length) continue;
    const { missing: _, ...kept } = old;
    const memo: StrikeMemo = { ...kept, ...period, lines, days: on.days, alert: on.alerts[0].id, what: named(on.alerts, lines), ...(listed ? { text: listed.text } : {}) };
    if (!listed && old.from > now && old.lines.every((id) => look.answered.has(id)) && !old.lines.some((id) => look.live?.has(id))) {
      memo.missing = old.missing ?? now;
      if (now - memo.missing >= confirmAfter && daytime) gone.push(telling(key, memo, on.alerts));
    } else if (!listed && old.missing !== undefined && old.from > now) {
      // Not known either way this time (a line left out of the answer): the first miss stands.
      // Once the strike has started a miss means nothing: its notice comes down then anyway.
      memo.missing = old.missing;
    }
    next[key] = memo;
    if (evening && memo.missing === undefined && memo.days.includes(tomorrow) && !memo.eve?.includes(tomorrow)) reminders.push(telling(key, memo, on.alerts));
  }

  if (evening) {
    for (const listed of look.listed) {
      if (listed.key in next) continue;
      const on = touched(look.alerts, listed, now, look.timeZone);
      if (!on.days.length) continue;
      fresh.push(telling(listed.key, { from: listed.from, to: listed.to, lines: listed.lines, text: listed.text, what: named(on.alerts, listed.lines), alert: on.alerts[0].id, told: now, days: on.days }, on.alerts));
    }
  }
  return { memory: next, fresh, reminders, gone };
}

/** 7 pm, as for planned works (`PLANNED_CHECK_AT`). */
const EVENING = 19 * 60;

/** Whether a look is due for strikes already told: one starts soon, or TfL has stopped listing one. */
export function strikeSoon(memory: Strikes | undefined, now: number): boolean {
  return Object.values(memory ?? {}).some((m) => m.missing !== undefined || (m.from > now && m.from - now <= STRIKE_SOON));
}

/** The first notice has gone: remembered, and tomorrow's reminder with it if it said tomorrow. */
export function withTold(memory: Strikes, fresh: Telling[], tomorrow: string): Strikes {
  const next = { ...memory };
  for (const { key, memo } of fresh) next[key] = memo.days.includes(tomorrow) ? { ...memo, eve: [tomorrow] } : memo;
  return next;
}

export function withReminded(memory: Strikes, reminders: Telling[], tomorrow: string): Strikes {
  const next = { ...memory };
  for (const { key } of reminders) if (next[key]) next[key] = { ...next[key], eve: [...(next[key].eve ?? []), tomorrow] };
  return next;
}

export function without(memory: Strikes, gone: Telling[]): Strikes {
  const next = { ...memory };
  for (const { key } of gone) delete next[key];
  return next;
}

const WEEKDAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
const MAX_DAYS = 6;

const list = (items: string[]) => (items.length > 1 ? `${items.slice(0, -1).join(", ")} and ${items.at(-1)}` : items[0] ?? "");

/** Local dates in words, the month said once: "Thu 17 and Fri 18 Dec", "Thu 31 Dec, Mon 4 and
 * Tue 5 Jan". Past six days, "and 3 more". */
export function dayWords(keys: string[]): string {
  const all = [...new Set(keys)].sort();
  const shown = all.slice(0, MAX_DAYS);
  const months = new Map<string, string[]>();
  for (const key of shown) {
    const [y, m, d] = key.split("-").map(Number);
    const month = `${MONTHS[m - 1]} ${y}`;
    months.set(month, [...(months.get(month) ?? []), `${WEEKDAYS[new Date(Date.UTC(y, m - 1, d)).getUTCDay()]} ${d}`]);
  }
  const said = [...months].map(([month, days]) => `${list(days)} ${month.slice(0, 3)}`).join(", ");
  return all.length > shown.length ? `${said} and ${all.length - shown.length} more` : said;
}
