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
  /** Missing on two looks, an hour apart, before its start. */
  doubted?: boolean;
  /** Its dates were edited onto other travel days, and that hasn't been told yet. */
  changed?: boolean;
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
 * dropped, TfL's latest dates, words and lines kept), with nothing yet marked as told:
 * `withTold`, `withChanged` and `without` do that once each notice has gone.
 * - `fresh`: strikes not told yet, on a travel day within four weeks. Evenings only.
 * - `changed`: a strike told whose dates TfL has edited so that it falls on other travel days
 *   than the ones told. One notice, with the days it is on now. Daytime only.
 * - `gone`: strikes told that TfL no longer lists, before their start, on a second look (a
 *   third when every strike told has gone at once). Daytime only. A line missing from TfL's
 *   answer says nothing; nor does a notice taken down once a strike began, or while TfL reports
 *   live strike trouble on its lines.
 * - `reminders`: what `strikeReminders` makes of the tidied memory.
 * One strike told is whatever TfL lists now under its dates or under dates that overlap them, on
 * a line of its own: edited hours, a shift of a day, a split into two notices. None of those is a
 * new strike, and with the same travel days nothing is said. */
export function strikeStep(memory: Strikes, look: StrikeLook, now: number): { memory: Strikes; fresh: Telling[]; reminders: Telling[]; changed: Telling[]; gone: Telling[] } {
  const local = localTime(now, look.timeZone);
  const evening = local.minutes >= EVENING, daytime = local.minutes >= DAY_FROM && local.minutes < DAY_TO;
  const today = dayAhead(now, look.timeZone, 0).key;
  const next: Strikes = {};
  const fresh: Telling[] = [], changed: Telling[] = [], gone: Telling[] = [];
  const telling = (key: string, memo: StrikeMemo, alerts: Alert[]): Telling => ({ key, memo, names: [...new Set(alerts.map((a) => a.name))] });

  // A told strike as TfL lists it now: under the dates told, and under any others, on a line of
  // its own, that overlap them or fall on one of the travel days told (a shift from Thursday
  // noon to Friday noon onto Friday noon to Saturday noon doesn't overlap, and is no new strike).
  const sameDays = (l: Listed, old: StrikeMemo) => touched(look.alerts, l, now, look.timeZone).days.some((d) => old.days.includes(d));
  const partsOf = (key: string, old: StrikeMemo) => [
    ...look.listed.filter((l) => l.key === key),
    ...look.listed.filter((l) => l.key !== key && !(l.key in memory) && l.lines.some((id) => old.lines.includes(id)) && ((l.from < old.to && l.to > old.from) || sameDays(l, old))),
  ];
  const ahead = Object.entries(memory).filter(([, old]) => old.from > now);
  const confirmAfter = ahead.length > 0 && ahead.every(([key, old]) => !partsOf(key, old).length) ? CONFIRM_ALL_AFTER : CONFIRM_AFTER;

  for (const [told, old] of Object.entries(memory)) {
    if (old.to <= now) continue;
    const { missing: _, changed: __, doubted: ___, ...kept } = old;
    const parts = partsOf(told, old).filter((l) => !(l.key in next));
    if (parts.length) {
      // TfL's lines for each now, and any of ours its answer left out.
      const placed = parts.map((l) => {
        const lines = [...new Set([...l.lines, ...old.lines.filter((id) => !look.answered.has(id))])].sort();
        return { l, lines, on: touched(look.alerts, { from: l.from, to: l.to, lines }, now, look.timeZone) };
      });
      const days = [...new Set(placed.flatMap((p) => p.on.days))].sort();
      const edited = !(parts.length === 1 && parts[0].key === told);
      // Days already past have simply happened: only the days still to come are compared.
      const differs = edited && days.join() !== old.days.filter((d) => d >= today).join();
      const flag = old.changed || differs;
      const on = placed.filter((p) => p.on.days.length);
      const text = [...new Set(parts.map((l) => l.text))].join("\n\n");
      if (!on.length) {
        // Moved off every day you travel: said once, then forgotten (`withChanged`).
        const alert = look.alerts.find((a) => a.id === old.alert);
        if (!flag || !alert) continue;
        const { l, lines } = placed[0];
        next[l.key] = { ...kept, from: l.from, to: l.to, lines, text: l.text, days: [], changed: true };
        if (daytime) changed.push(telling(l.key, { ...next[l.key], text }, [alert]));
        continue;
      }
      on.forEach(({ l, lines, on: where }, i) => {
        next[l.key] = { ...kept, from: l.from, to: l.to, lines, text: l.text, days: where.days, alert: where.alerts[0].id, what: named(where.alerts, lines), ...(flag && i === 0 ? { changed: true } : {}) };
      });
      if (flag && daytime) changed.push(telling(on[0].l.key, { ...next[on[0].l.key], days, text }, on.flatMap((p) => p.on.alerts)));
      continue;
    }

    const on = touched(look.alerts, old, now, look.timeZone);
    if (!on.days.length) continue;
    const memo: StrikeMemo = { ...kept, days: on.days, alert: on.alerts[0].id, what: named(on.alerts, old.lines) };
    const live = old.lines.some((id) => look.live?.has(id));
    if (old.from > now && !live && old.lines.every((id) => look.answered.has(id))) {
      memo.missing = old.missing ?? now;
      // Missing on a second look, an hour on.
      if (old.doubted || now - memo.missing >= CONFIRM_AFTER) memo.doubted = true;
      if (now - memo.missing >= confirmAfter && daytime) gone.push(telling(told, memo, on.alerts));
    } else if (old.from > now && !live && old.missing !== undefined) {
      // Not known either way this time (a line left out of the answer): the first miss stands.
      memo.missing = old.missing;
      if (old.doubted) memo.doubted = true;
    } else if (old.from <= now && !live && old.missing !== undefined && old.doubted) {
      // Started, having been missing on two looks beforehand (and never told so, at night
      // say): it stays doubted, so there is no reminder for its later days. A notice missing
      // on one look only, as the strike began, was just TfL taking it down at the start.
      memo.missing = old.missing;
      memo.doubted = true;
    }
    next[told] = memo;
  }

  if (evening) {
    for (const listed of look.listed) {
      if (listed.key in next) continue;
      const on = touched(look.alerts, listed, now, look.timeZone);
      if (!on.days.length) continue;
      fresh.push(telling(listed.key, { from: listed.from, to: listed.to, lines: listed.lines, text: listed.text, what: named(on.alerts, listed.lines), alert: on.alerts[0].id, told: now, days: on.days }, on.alerts));
    }
  }
  return { memory: next, fresh, reminders: strikeReminders(next, look.alerts, look.timeZone, now), changed, gone };
}

/** The evening before: strikes told that fall on a day you travel tomorrow, not yet reminded
 * of. From memory alone, with nothing asked of TfL: by the evening of a strike's first day its
 * notice is down, and TfL being out of reach is no reason to say nothing. Not for a strike
 * TfL has stopped listing. */
export function strikeReminders(memory: Strikes, alerts: Alert[], timeZone: string, now: number): Telling[] {
  if (localTime(now, timeZone).minutes < EVENING) return [];
  const tomorrow = dayAhead(now, timeZone, 1).key;
  return Object.entries(memory).flatMap(([key, memo]): Telling[] => {
    if (memo.to <= now || memo.missing !== undefined || memo.eve?.includes(tomorrow)) return [];
    const on = touched(alerts, memo, now, timeZone);
    return on.days.includes(tomorrow) ? [{ key, memo, names: [...new Set(on.alerts.map((a) => a.name))] }] : [];
  });
}

/** 7 pm, as for planned works (`PLANNED_CHECK_AT`). */
const EVENING = 19 * 60;

/** Whether a look is due for strikes already told: one starts soon, TfL has stopped listing one, or a change of dates is still to tell. */
export function strikeSoon(memory: Strikes | undefined, now: number): boolean {
  return Object.values(memory ?? {}).some((m) => m.missing !== undefined || m.changed || (m.from > now && m.from - now <= STRIKE_SOON));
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

/** The change of dates has been told; a strike now on none of your days is forgotten. */
export function withChanged(memory: Strikes, changed: Telling[]): Strikes {
  const next = { ...memory };
  for (const { key } of changed) {
    if (!next[key]) continue;
    const { changed: _, ...rest } = next[key];
    if (rest.days.length) next[key] = rest;
    else delete next[key];
  }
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
