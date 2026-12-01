// What each notification says. Closures and delays are Time Sensitive, so they come
// through a Focus; minor delays, planned works and "it has ended" are ordinary, with a sound.

import type { Decision } from "./policy.ts";
import { dayWords, type Telling } from "./strikes.ts";
import type { Alert, Issue, Segment } from "./types.ts";

export interface Push {
  payload: Record<string, unknown>;
  priority: 5 | 10;
  collapseId: string;
  /** Seconds since 1970 after which APNs stops trying. */
  expiration: number;
}

const RELEVANCE = { closed: 1, delays: 0.8, minor: 0.4 } as const;
const MAX_BODY = 700;

export function issuesPush(alert: Alert, issues: Issue[], now: number): Push {
  const [first, ...rest] = issues;
  const urgent = issues.some((i) => i.severity !== "minor");
  const also = rest.length ? `\n\nAlso: ${rest.map((i) => i.title).join("; ")}.` : "";
  return {
    payload: {
      aps: {
        alert: { title: alert.name, subtitle: first.title, body: trim(first.detail || first.title, MAX_BODY - also.length) + also },
        sound: "default",
        "interruption-level": urgent ? "time-sensitive" : "active",
        "relevance-score": RELEVANCE[first.severity],
        "thread-id": alert.id,
      },
      alert: alert.id,
    },
    priority: 10,
    collapseId: alert.id,
    expiration: Math.floor(now / 1000) + 3 * 3600,
  };
}

/** A disruption told has ended, in the words it was told: "Minor delays on the Jubilee line have
 * cleared. Good service again." With others told still on, it says so instead. It has the
 * collapse ID of the notice it settles, which APNs documents as merging the two into one
 * notification, so Notification Centre shows how things stand now rather than trouble that is
 * over. Whether the merged one still sounds and shows a banner hasn't been seen on a phone. */
/** `quiet`: sent the way the server before this change sent "good service again": passive, with
 * no sound, at priority 5. For a notice that says something told goes on, and for a second ended
 * notice within half an hour; the notice on the phone still changes. */
export function clearPush(alert: Alert, decision: Extract<Decision, { kind: "clear" }>, now: number, quiet = false): Push {
  // State from before the words were kept: what was told isn't known, only whether all is well.
  const body = !decision.ended.length
    ? decision.all ? `Good service again on ${lineList(alert)}.` : `What you were told about on ${lineList(alert)} has cleared.`
    : [...sentences(alert, decision.ended, decision.still), ...(!decision.still.length && decision.all ? ["Good service again."] : [])].join(" ");
  return {
    payload: {
      aps: quiet
        ? { alert: { title: alert.name, body: trim(body, MAX_BODY) }, "interruption-level": "passive", "relevance-score": 0.2, "thread-id": alert.id }
        : { alert: { title: alert.name, body: trim(body, MAX_BODY) }, sound: "default", "interruption-level": "active", "relevance-score": 0.5, "thread-id": alert.id },
      alert: alert.id,
    },
    priority: quiet ? 5 : 10,
    collapseId: alert.id,
    expiration: Math.floor(now / 1000) + 3600,
  };
}

/** Whether an ended notice goes out quietly: when it says something told goes on, or another
 * that sounded went out less than half an hour ago. */
export function endsQuietly(decision: Extract<Decision, { kind: "clear" }>, lastLoud: number | undefined, now: number): boolean {
  // Within half an hour, counted to the minute (a run a few seconds late is still within it).
  return decision.still.length > 0 || (lastLoud !== undefined && now - lastLoud < 31 * 60_000);
}

/** What ended, then what goes on. Two told in the same words (two part suspensions on one line)
 * are told apart by number: "One of the part suspensions on the Jubilee line has ended. One continues." */
function sentences(alert: Alert, ended: string[], still: string[]): string[] {
  const count = (list: string[], title: string) => list.filter((t) => t === title).length;
  const out: string[] = [];
  for (const title of new Set(ended)) {
    const e = count(ended, title), s = count(still, title);
    out.push(s ? some(alert, title, e).ended : e > 1 ? some(alert, title, e, true).ended : words(alert, title).ended);
  }
  for (const title of new Set(still)) {
    const e = count(ended, title), s = count(still, title);
    out.push(e ? some(alert, title, s).still : words(alert, title).still);
  }
  return out;
}

/** Several told in the same words: `n` of them ended (or, for `still`, go on); `all` when every one ended. */
function some(alert: Alert, title: string, n: number, all = false): { ended: string; still: string } {
  for (const segment of alert.segments) {
    const prefix = `${segment.line.name}: `;
    if (!title.startsWith(prefix)) continue;
    const what = title.slice(prefix.length);
    const on = lineName(segment);
    if (/delays$|^issues reported$/.test(what)) {
      return all
        ? { ended: `${capital(what)} on ${on} have cleared.`, still: "" }
        : { ended: `${capital(what)} on part of ${on} have cleared.`, still: "They continue elsewhere on the line." };
    }
    const noun = what === "bus service" ? "replacement bus service" : NOUNS[what] ?? what;
    const nouns = plural(noun);
    const trains = what === "bus service" ? "; trains are running again." : ".";
    return {
      ended: all ? `The ${nouns} on ${on} have ended${trains}` : n === 1 ? `One of the ${nouns} on ${on} has ended.` : `${n} of the ${nouns} on ${on} have ended.`,
      still: n === 1 ? "One continues." : `${n} continue.`,
    };
  }
  return { ended: words(alert, title).ended, still: words(alert, title).still };
}

/** "part suspensions", "changes of frequency". */
const plural = (noun: string): string => (/ of /.test(noun) ? noun.replace(/^(\w+)/, (w: string) => plural(w)) : /s$/.test(noun) ? noun : `${noun}s`);

// TfL's words for a line's trouble, as things that end: "the part suspension".
const NOUNS: Record<string, string> = { suspended: "suspension", "part suspended": "part suspension", closed: "closure", "service closed": "closure", "part closed": "part closure", diverted: "diversion" };

/** How to say that something told has ended, or goes on, from the title it was told with
 * ("Jubilee line: minor delays", "Canary Wharf closed (Elizabeth line)"). */
export function words(alert: Alert, title: string): { ended: string; still: string } {
  for (const segment of alert.segments) {
    const prefix = `${segment.line.name}: `;
    if (!title.startsWith(prefix)) continue;
    const what = title.slice(prefix.length);
    const on = lineName(segment);
    if (/delays$|^issues reported$/.test(what)) return { ended: `${capital(what)} on ${on} have cleared.`, still: `${capital(what)} on ${on} continue.` };
    if (/^(?:no service|not running|no trains)$/.test(what)) return { ended: `${capital(on)} is running again.`, still: `${capital(on)} is still not running.` };
    // TfL's "Bus Service": buses run in place of trains.
    if (what === "bus service") return { ended: `The replacement bus service on ${on} has ended; trains are running again.`, still: `Replacement buses are still running on ${on}.` };
    const noun = NOUNS[what] ?? what;
    return { ended: `The ${noun} on ${on} has ended.`, still: `The ${noun} on ${on} continues.` };
  }
  const station = title.match(/^(.+?) (part closed|closed) \((.+)\)$/);
  if (station) {
    const [, name, how, line] = station;
    return how === "closed"
      ? { ended: `${name} has reopened (${line}).`, still: `${name} is still closed (${line}).` }
      : { ended: `${name} is no longer part closed (${line}).`, still: `${name} is still part closed (${line}).` };
  }
  return { ended: `Ended: ${title}.`, still: `Still on: ${title}.` };
}

const lineName = (s: Segment) => (s.mode === "national-rail" ? s.line.name : `the ${s.line.name}`);
const capital = (text: string) => text.charAt(0).toUpperCase() + text.slice(1);

export function plannedPush(alert: Alert, issues: Issue[], now: number): Push {
  const body = issues.map((i) => i.detail || i.title).join("\n\n");
  return {
    payload: {
      aps: {
        alert: {
          title: alert.name,
          subtitle: issues.length === 1 ? `Planned: ${issues[0].title.replace(/^.*?: /, "")} tomorrow` : `${issues.length} planned works tomorrow`,
          body: trim(body, MAX_BODY),
        },
        sound: "default",
        "interruption-level": "active",
        "relevance-score": 0.6,
        "thread-id": alert.id,
      },
      alert: alert.id,
    },
    priority: 10,
    collapseId: collapse(alert.id, "-planned"),
    expiration: Math.floor(now / 1000) + 12 * 3600,
  };
}

/** A strike to come, for the whole phone: one notice however many lines, dates and alerts it is
 * on. "planned" when first seen, listing every travel day it falls on; "tomorrow" the evening
 * before, for `days` (tomorrow). Laid out as every notice is, which is how both apps read one:
 * headed by the alerts it is for, then what and when, then TfL's words. Ordinary, with a sound:
 * weeks or hours ahead, never urgent to the minute. Filed under one of those alerts, as the apps
 * show a notice only for an alert they have, with a collapse ID of its own so it never replaces
 * that alert's live notice. */
export function strikePush(kind: "planned" | "tomorrow", strikes: Telling[], days: string[], now: number): Push {
  const text = [...new Set(strikes.map((s) => s.memo.text))].join("\n\n");
  const what = kind === "planned" ? `${strikeName(strikes)} planned: ${dayWords(days)}` : `${strikeName(strikes)} tomorrow, ${dayWords(days)}`;
  return strikeNotice(strikes, what, text, kind === "planned" ? "-strike" : "-strike-eve", now);
}

/** A strike told whose dates TfL has edited onto other travel days: the days it is on now, in
 * place of the first notice. */
export function strikeChangedPush(strikes: Telling[], now: number): Push {
  const days = strikes.flatMap((s) => s.memo.days);
  const text = [...new Set(strikes.map((s) => s.memo.text))].join("\n\n");
  return strikeNotice(strikes, `${strikeName(strikes)} dates changed: ${days.length ? dayWords(days) : "not on your travel days now"}`, text, "-strike", now);
}

/** A strike told that TfL no longer lists, before it started. */
export function strikeOffPush(strikes: Telling[], now: number): Push {
  const body = `TfL's feed no longer lists ${strikes.length > 1 ? "these strikes" : "this strike"}. It may have been called off or changed: check before you travel.`;
  return strikeNotice(strikes, `${strikeName(strikes)} no longer listed: ${dayWords(strikes.flatMap((s) => s.memo.days))}`, body, "-strike-off", now);
}

function strikeNotice(strikes: Telling[], subtitle: string, body: string, suffix: string, now: number): Push {
  const alert = strikes[0].memo.alert;
  const title = wordList([...new Set(strikes.flatMap((s) => s.names))]);
  return {
    payload: {
      aps: {
        alert: { title, subtitle, body: trim(body, MAX_BODY) },
        sound: "default",
        "interruption-level": "active",
        "relevance-score": 0.6,
        "thread-id": "strikes",
      },
      alert,
    },
    priority: 10,
    collapseId: collapse(alert, suffix),
    expiration: Math.floor(now / 1000) + 12 * 3600,
  };
}

/** "Tube strike" when they all are, else "Strike". */
function strikeName(strikes: Telling[]): string {
  const names = new Set(strikes.map((s) => s.memo.what));
  return names.size === 1 ? [...names][0] : "Strike";
}

const wordList = (items: string[]) => (items.length > 1 ? `${items.slice(0, -1).join(", ")} and ${items.at(-1)}` : items[0] ?? "your alerts");

/** An alert's ID with a suffix, within APNs' 64 bytes for a collapse ID (IDs are up to 64 characters
 * of ASCII; the app's are 36). */
export function collapse(id: string, suffix: string): string {
  return `${id.slice(0, 64 - suffix.length)}${suffix}`;
}

/** "the Elizabeth line and the Central line"; train operators go without "the". */
export function lineList(alert: Alert): string {
  const names = [...new Set(alert.segments.map(lineName))];
  return names.length > 1 ? `${names.slice(0, -1).join(", ")} and ${names.at(-1)}` : names[0] ?? "your lines";
}

function trim(text: string, max: number): string {
  return text.length <= max ? text : `${text.slice(0, max - 1).trimEnd()}…`;
}
