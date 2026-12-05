// Strikes announced ahead. TfL has no category for them: weeks before, each line the strike is
// on carries a notice in words ("TUBE STRIKE: … planning to take strike action from 12:00
// Thursday 17 until 11:59 Friday 18 December"), with the strike's dates, in its status for a
// span of dates and nowhere else. TfL takes the notice down when the strike starts; on the day
// the trouble comes as ordinary statuses, which the live checks tell.
//
// What a phone is told is kept as the travel days it has been told a strike falls on: nothing
// else. Each look works out the days a strike falls on now, from TfL's answer and the phone's
// alerts, and a notice is owed whenever those differ from the days told. Being worked out afresh
// each time, a notice held for the night, a push to retry or a look TfL failed to answer loses
// nothing; and since only the days matter, TfL editing a strike's hours, splitting one notice
// into two or merging two into one is no news unless the days change.

import { dateKey, instant, localTime } from "./schedule.ts";
import type { LineStatus } from "./tfl.ts";
import type { Alert } from "./types.ts";

const MINUTE = 60_000;
/** How far ahead a strike is told: on a travel day within this many days. */
export const STRIKE_DAYS_AHEAD = 28;
/** With a strike told starting this soon, or one TfL has stopped listing, the look is hourly. */
export const STRIKE_SOON = 48 * 60 * MINUTE;
export const STRIKE_RECHECK = 60 * MINUTE;
/** A day is told as no longer listed once a later look, this long after the first, agrees: the
 * next hourly look. When every day told has gone at once, which is also what a fault in TfL's
 * feed looks like, one look more. */
const CONFIRM_AFTER = 55 * MINUTE;
const CONFIRM_ALL_AFTER = 115 * MINUTE;
/** After a look TfL failed to answer, how long before the next try. */
export const STRIKE_RETRY = 15 * MINUTE;
/** News of a strike already told (other days, no longer listed) waits for the day: not between 10 pm and 6 am. */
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

/** The Underground's lines, by TfL's ids. */
export const TUBE_LINES = ["bakerloo", "central", "circle", "district", "hammersmith-city", "jubilee", "metropolitan", "northern", "piccadilly", "victoria", "waterloo-city"];
/** A day with strikes on at least this many of them (half), in whatever notices and at
 * whatever hours TfL lists them, is a wide one: it crowds every other TfL line too, so alerts
 * on those are told of it. A dispute on one line or two is not. */
const WIDE_FROM = Math.ceil(TUBE_LINES.length / 2);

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

/** One travel day the phone has been told a strike falls on. */
export interface StrikeDay {
  /** When the strike on that day starts (the earliest, if several). Once it has started TfL
   * takes its notice down, so the day going from the answer after this is not news. */
  from: number;
  lines: string[];
  /** "Tube strike", "DLR strike": how the notices name it. */
  what: string;
  /** TfL's words, for the reminder. */
  text: string;
  /** Told on the Tube's account: strikes on half its lines or more that day when it was told,
   * which every alert on a TfL line travelling that day is told of, whether or not one of the
   * phone's own lines (`lines`) is struck. The day then stays told while any Tube line lists
   * a strike on it, and the mark goes when none does. Absent on days told before that was
   * so, until the next look that finds them wide. */
  wide?: boolean;
  /** The evening before has been dealt with: reminded, or named in a notice sent that evening. */
  eve?: boolean;
  /** When TfL was first seen no longer listing a strike on it, before the start. */
  missing?: number;
  /** Missing on two looks, an hour apart, before the start. */
  doubted?: boolean;
}

/** The days told, by local date ("2026-12-17"). */
export type Strikes = Record<string, StrikeDay>;

/** TfL's own lines only: its feed says nothing of a train operator's strike. */
const struck = (alert: Alert, lines: string[]) => alert.segments.some((s) => s.mode !== "national-rail" && lines.includes(s.line.id));

/** Every TfL line on the phone's alerts. */
export function strikeLines(alerts: Alert[]): string[] {
  return [...new Set(alerts.flatMap((a) => a.segments.filter((s) => s.mode !== "national-rail").map((s) => s.line.id)))].sort();
}

/** The lines to ask TfL about: the phone's own, and the Tube's, to know a wide Tube strike. */
export function strikeAsk(alerts: Alert[]): string[] {
  return [...new Set([...strikeLines(alerts), ...TUBE_LINES])].sort();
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

const weekdayOf = (day: string) => {
  const [y, m, d] = day.split("-").map(Number);
  return new Date(Date.UTC(y, m - 1, d)).getUTCDay() || 7;
};
/** An alert on any TfL line: a wide Tube strike is its business too. */
const onTfL = (alert: Alert) => alert.segments.some((s) => s.mode !== "national-rail");

/** The alerts that travel on a local date with one of these lines. */
function travelling(alerts: Alert[], lines: string[], day: string): Alert[] {
  return alerts.filter((a) => a.days.includes(weekdayOf(day)) && struck(a, lines));
}

/** The alerts a day told is for: those travelling on a struck line, or, when none does and the
 * strike is a wide Tube one, every alert travelling on a TfL line that day. */
function concerned(alerts: Alert[], memo: Pick<StrikeDay, "lines" | "wide">, day: string): Alert[] {
  const own = travelling(alerts, memo.lines, day);
  return own.length || !memo.wide ? own : alerts.filter((a) => a.days.includes(weekdayOf(day)) && onTfL(a));
}

/** A day of a wide Tube strike on which none of the phone's own lines is struck. */
export const strikeNear = (alerts: Alert[], memo: Pick<StrikeDay, "lines" | "wide">, day: string) => !!memo.wide && !travelling(alerts, memo.lines, day).length;

/** "Tube strike" when every line is a Tube line, "DLR strike" for one line, else "Strike". */
function named(alerts: Alert[], lines: string[]): string {
  const segments = alerts.flatMap((a) => a.segments).filter((s) => s.mode !== "national-rail" && lines.includes(s.line.id));
  if (segments.length && segments.every((s) => s.mode === "tube")) return "Tube strike";
  const names = [...new Set(segments.map((s) => s.line.name))];
  return names.length === 1 ? `${names[0]} strike` : "Strike";
}

/** How far past the four weeks a strike's later days are still counted with its first. */
const STRIKE_RUNS = 7;

/** The travel days strikes fall on now, each with the phone's own lines struck that day.
 * - A day a strike touches on which an alert with one of its lines travels, whatever the hour
 *   (a strike from noon upsets the morning too).
 * - A wide day (strikes on half the Tube's lines or more that day) on which an alert on any
 *   TfL line travels. Such a day, once told (`told`), stays while any Tube line still lists a
 *   strike on it, whether or not one of the phone's own lines is among them: a strike down
 *   from six lines to five is still on, and is neither "no longer listed" nor, back at six,
 *   news again.
 * A strike counts once its first such day is within four weeks, and then all its days do, so
 * one straddling the edge is told whole. Two strikes on a day are one day.
 * `wide` on a day: it is told on the Tube's account, to every alert on a TfL line travelling
 * on it, and so it stays until no Tube line lists a strike that day. */
export function strikeDays(alerts: Alert[], listed: Listed[], now: number, timeZone: string, told: Strikes = {}): Strikes {
  const mine = strikeLines(alerts);
  const span = STRIKE_DAYS_AHEAD + STRIKE_RUNS;
  const calendar = Array.from({ length: span + 1 }, (_, offset) => dayAhead(now, timeZone, offset));
  const touches = (strike: Listed, day: (typeof calendar)[number]) => day.from < strike.to && day.to > strike.from;
  // Each day: the Tube lines struck on it, and whether that makes it one for every TfL alert.
  const tube = calendar.map((day) => new Set(listed.filter((s) => touches(s, day)).flatMap((s) => s.lines.filter((id) => TUBE_LINES.includes(id)))));
  const forAll = calendar.map((day, i) => {
    if (!alerts.some((a) => a.days.includes(day.weekday) && onTfL(a))) return false;
    return tube[i].size >= WIDE_FROM || (tube[i].size > 0 && !!told[day.key]?.wide);
  });

  const days: Strikes = {};
  for (const listing of listed) {
    // Of its lines, only the phone's own are kept: which of them are struck is what's told.
    const strike = { ...listing, lines: listing.lines.filter((id) => mine.includes(id)) };
    const onTube = listing.lines.some((id) => TUBE_LINES.includes(id));
    const found: string[] = [];
    for (const [offset, day] of calendar.entries()) {
      if (!touches(strike, day)) continue;
      const own = alerts.some((a) => a.days.includes(day.weekday) && struck(a, strike.lines));
      if (!own && !(onTube && forAll[offset])) continue;
      if (!found.length && offset > STRIKE_DAYS_AHEAD) break;
      found.push(day.key);
    }
    for (const key of found) {
      const seen = days[key];
      const wide = forAll[calendar.findIndex((day) => day.key === key)];
      days[key] = {
        from: Math.min(seen?.from ?? Infinity, strike.from),
        lines: [...new Set([...(seen?.lines ?? []), ...strike.lines])].sort(),
        what: "",
        text: seen && seen.text !== strike.text ? `${seen.text}\n\n${strike.text}` : strike.text,
        ...(wide ? { wide } : {}),
      };
    }
  }
  for (const [key, day] of Object.entries(days)) {
    // Named for the phone's own lines struck that day. With a wide Tube strike as well as a
    // strike on a line of its own that isn't the Tube's, "Strike": it is not the Tube's alone.
    const own = travelling(alerts, day.lines, key);
    const name = own.length ? named(own, day.lines) : "Tube strike";
    day.what = day.wide && name !== "Tube strike" ? "Strike" : name;
  }
  return days;
}

/** Days told that are over, or that no alert travels on any more (an alert changed or removed,
 * or no TfL line left on the phone): forgotten, with nothing said. Needs nothing from TfL. */
export function strikeTidy(told: Strikes, alerts: Alert[], timeZone: string, now: number): Strikes {
  const today = dayAhead(now, timeZone, 0).key;
  return Object.fromEntries(Object.entries(told).filter(([day, memo]) => day >= today && concerned(alerts, memo, day).length > 0));
}

/** One strike notice: what it is about, and the days told once it has gone. */
export interface StrikeNotice {
  /** "planned": days added. "changed": days added and others gone, in one look. "off": days
   * no longer listed. "tomorrow": the evening before. */
  kind: "planned" | "changed" | "off" | "tomorrow";
  /** The days it names: for "planned" and "changed" every day a strike falls on now, so the
   * notice stands on its own; for "off" the days no longer listed. */
  days: string[];
  /** For "off": the days told that stand. */
  still: string[];
  /** Of `days`, those of a wide Tube strike that is not on any of the phone's own lines. */
  near: string[];
  what: string;
  text: string;
  /** The alerts it is for; the first is the one it is filed under. */
  alerts: Alert[];
  /** The days told, once this has been delivered. */
  told: Strikes;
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

/** One look ahead that TfL answered. The days told come back tidied, with each day's doubt
 * (when it was first missed) kept up, and nothing marked as told: that is `notice.told`, taken
 * up only when the notice has gone. At most one notice:
 * - days added, none gone: "planned", naming every day a strike falls on now. The first time,
 *   in the evening; with days already told, by day.
 * - days added and others gone at once (a strike moved): "changed", naming every day now.
 * - days gone and none added: "off", naming them, once a later look agrees (one more when every
 *   day told has gone), by day, and only for a strike that hasn't started. A line missing from
 *   TfL's answer says nothing; nor does a notice taken down once its strike began, or while
 *   TfL reports live strike trouble on its lines.
 * `held`: a notice is owed that the hour doesn't allow, so another look is wanted soon. */
export function strikeLook(told: Strikes, look: StrikeLook, now: number): { told: Strikes; notice?: StrikeNotice; held: boolean } {
  const minutes = localTime(now, look.timeZone).minutes;
  const evening = minutes >= EVENING, daytime = minutes >= DAY_FROM && minutes < DAY_TO;
  const tomorrow = dayAhead(now, look.timeZone, 1).key;
  const before = strikeTidy(told, look.alerts, look.timeZone, now);
  const current = strikeDays(look.alerts, look.listed, now, look.timeZone, before);
  // With a Tube line left out of the answer, how wide a strike is isn't known: the mark stands.
  const tubeAnswered = TUBE_LINES.every((id) => look.answered.has(id));

  const next: Strikes = {};
  const missed: string[] = [];
  const mine = strikeLines(look.alerts);
  for (const [day, told] of Object.entries(before)) {
    // A line since taken off the phone's alerts is no longer asked about.
    const memo = { ...told, lines: told.lines.filter((id) => mine.includes(id)) };
    const { missing, doubted, ...plain } = memo;
    const listed = current[day];
    // The lines whose answer decides it: its own, or for a wide strike on none of them, the Tube's.
    const watch = strikeNear(look.alerts, memo, day) ? TUBE_LINES : memo.lines;
    const live = watch.some((id) => look.live?.has(id));
    if (listed) {
      // The mark goes when no Tube line lists a strike on the day any more (a strike on the
      // phone's own line, not the Tube's, may still keep the day).
      const { wide, ...rest } = plain;
      next[day] = { ...rest, ...listed, ...(listed.wide || (wide && !tubeAnswered) ? { wide: true } : {}) };
    }
    else if (live) next[day] = plain;
    // Started: its notice is down. One doubted beforehand stays doubted.
    else if (memo.from <= now) next[day] = doubted ? memo : plain;
    // A line left out of the answer: not known either way, and what was seen before stands.
    else if (!watch.every((id) => look.answered.has(id))) next[day] = memo;
    else {
      const since = missing ?? now;
      next[day] = { ...plain, missing: since, ...(doubted || now - since >= CONFIRM_AFTER ? { doubted: true } : {}) };
      missed.push(day);
    }
  }

  const added = Object.keys(current).filter((day) => !(day in before)).sort();
  const on = (days: string[], memo: (day: string) => StrikeDay) => [...new Set(days.flatMap((day) => concerned(look.alerts, memo(day), day)))];
  const near = (days: string[], memo: (day: string) => StrikeDay) => days.filter((day) => strikeNear(look.alerts, memo(day), day));
  const one = (values: string[]) => (new Set(values).size === 1 ? values[0] : "Strike");

  if (added.length) {
    // Every day a strike falls on now: TfL's, and days of a strike under way.
    const after: Strikes = {};
    for (const [day, memo] of Object.entries(next)) if (!missed.includes(day)) after[day] = memo;
    for (const day of added) after[day] = current[day];
    const days = Object.keys(after).sort();
    // Sent in the evening, it stands for tomorrow's reminder too.
    if (evening && after[tomorrow]) after[tomorrow] = { ...after[tomorrow], eve: true };
    const allowed = Object.keys(before).length ? daytime : evening;
    if (!allowed) return { told: next, held: Object.keys(before).length > 0 };
    return {
      told: next,
      held: false,
      notice: {
        kind: missed.length ? "changed" : "planned",
        days,
        still: [],
        what: one(days.map((day) => after[day].what)),
        text: [...new Set(days.flatMap((day) => after[day].text.split("\n\n")))].join("\n\n"),
        near: near(days, (day) => after[day]),
        alerts: on(days, (day) => after[day]),
        told: after,
      },
    };
  }

  if (missed.length) {
    const ahead = Object.keys(next).filter((day) => next[day].from > now);
    const wait = ahead.every((day) => next[day].missing !== undefined) ? CONFIRM_ALL_AFTER : CONFIRM_AFTER;
    const gone = missed.filter((day) => now - next[day].missing! >= wait).sort();
    if (gone.length && daytime) {
      const after = Object.fromEntries(Object.entries(next).filter(([day]) => !gone.includes(day)));
      return {
        told: next,
        held: false,
        notice: {
          kind: "off",
          days: gone,
          still: Object.keys(after).filter((day) => after[day].missing === undefined).sort(),
          what: one(gone.map((day) => next[day].what)),
          text: "",
          near: [],
          alerts: on(gone, (day) => next[day]),
          told: after,
        },
      };
    }
    return { told: next, held: gone.length > 0 };
  }
  return { told: next, held: false };
}

/** 7 pm, as for planned works (`PLANNED_CHECK_AT`). */
const EVENING = 19 * 60;

/** The evening before: a strike told on a day you travel tomorrow, not yet reminded of. From
 * the days told alone, with nothing asked of TfL: by the evening of a strike's first day its
 * notice is down, and TfL being out of reach is no reason to say nothing. Not for a day TfL
 * has stopped listing. */
export function strikeReminder(told: Strikes, alerts: Alert[], timeZone: string, now: number): StrikeNotice | undefined {
  if (localTime(now, timeZone).minutes < EVENING) return undefined;
  const tomorrow = dayAhead(now, timeZone, 1).key;
  const memo = told[tomorrow];
  if (!memo || memo.eve || memo.missing !== undefined) return undefined;
  const on = concerned(alerts, memo, tomorrow);
  if (!on.length) return undefined;
  return { kind: "tomorrow", days: [tomorrow], still: [], near: strikeNear(alerts, memo, tomorrow) ? [tomorrow] : [], what: memo.what, text: memo.text, alerts: on, told: { ...told, [tomorrow]: { ...memo, eve: true } } };
}

/** Whether a look is due for days already told: a strike starts soon, or TfL has stopped listing one. */
export function strikeSoon(told: Strikes | undefined, now: number): boolean {
  return Object.values(told ?? {}).some((m) => m.missing !== undefined || (m.from > now && m.from - now <= STRIKE_SOON));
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
