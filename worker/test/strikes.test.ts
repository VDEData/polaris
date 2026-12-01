// Strikes told ahead, against TfL's answer recorded on Tuesday 1 December 2026, when it listed
// Tube drivers' strikes for 17 to 18 and 19 to 20 December and 4 to 5 and 6 to 7 January
// (each from 12:00 to 11:59 the next day).

import assert from "node:assert/strict";
import { test } from "node:test";
import { runChecks, type Env } from "../src/checks.ts";
import { message } from "../src/fcm.ts";
import { strikeOffPush, strikePush } from "../src/push.ts";
import { dayWords, isStrikeAhead, listedStrikes, strikeKey, strikeLive, strikeStep, touched, withReminded, withTold, without, type StrikeLook, type Strikes } from "../src/strikes.ts";
import { answeredLines, lineStatusURL, parseLineStatuses, type LineStatus } from "../src/tfl.ts";
import type { Alert } from "../src/types.ts";
import { alert, fixture } from "./helpers.ts";

const RECORDED = fixture("tfl-line-status-strikes.json");
const at = (text: string) => Date.parse(text);
const HOUR = 3600_000;

const line = (id: string, name: string, mode = "tube") => ({ line: { id, name }, mode, stations: [] });
/** Tuesday to Friday on the Jubilee line, mornings and evenings. */
const commute = alert([line("jubilee", "Jubilee line")], { id: "commute", name: "Commute", days: [2, 3, 4, 5], windows: [{ start: 450, end: 570 }, { start: 1020, end: 1140 }] });
const weekend = alert([line("northern", "Northern line")], { id: "weekend", name: "Weekend", days: [6, 7] });

const DEC_17 = strikeKey(at("2026-12-17T12:00:00Z"), at("2026-12-18T11:59:00Z"));
const DEC_19 = strikeKey(at("2026-12-19T12:00:00Z"), at("2026-12-20T11:59:00Z"));
const JAN_4 = strikeKey(at("2027-01-04T12:00:00Z"), at("2027-01-05T11:59:00Z"));

function look(alerts: Alert[], now: number, json: unknown = RECORDED): StrikeLook {
  const statuses = parseLineStatuses(json);
  return { alerts, timeZone: "Europe/London", listed: listedStrikes(statuses, now), answered: answeredLines(json), live: strikeLive(statuses) };
}

/** TfL's answer with the strike notices taken out, the lines still in it. */
const withoutStrikes = (keep: (reason: string) => boolean = () => false) =>
  RECORDED.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.filter((s: any) => !/STRIKE/.test(s.reason ?? "") || keep(s.reason)) }));

/** December's strikes only, as the feed would be with January's not yet announced. */
const DECEMBER = withoutStrikes((reason) => /December/.test(reason));

function status(reason: string, extra: Partial<LineStatus> = {}): LineStatus {
  return { lineId: "jubilee", lineName: "Jubilee", severity: 0, summary: "Special Service", reason, planned: false, category: "Information", periods: [{ from: at("2026-12-17T12:00:00Z"), to: at("2026-12-18T11:59:00Z") }], stops: [], ...extra };
}

test("TfL's strike notice is read as a strike to come; other notices are not", () => {
  const now = at("2026-12-01T19:00:00Z");
  const recorded = parseLineStatuses(RECORDED);
  const strikes = recorded.filter((s) => isStrikeAhead(s, now));
  assert.equal(strikes.length, 12, "four notices on each of the three Tube lines recorded");
  assert.ok(strikes.every((s) => s.severity === 0 && s.category === "Information" && s.reason.startsWith("TUBE STRIKE:")));
  // The rest of the recording: planned works, the Waterloo & City line's hours, minor delays.
  assert.ok(recorded.filter((s) => !strikes.includes(s)).every((s) => !/strike action/i.test(s.reason)));
  assert.ok(recorded.some((s) => s.category === "Information" && !isStrikeAhead(s, now)), "the Waterloo & City line's hours are information too");

  assert.ok(isStrikeAhead(status("Industrial action by station staff is planned on Thursday 17 December."), now));
  assert.ok(isStrikeAhead(status("DLR STRIKE: no service is expected on Thursday 17 December."), now));
  // The word alone is something else.
  assert.ok(!isStrikeAhead(status("Jubilee Line: Minor delays due to an earlier bridge strike at Kilburn."), now));
  assert.ok(!isStrikeAhead(status("Severe delays after a lightning strike damaged signalling equipment."), now));
  // A train operator's status in TfL's feed is a link and nothing more.
  assert.ok(!isStrikeAhead(status("https://www.nationalrail.co.uk/service-disruptions/example-20261201/"), now));
  // On the day, the live status is today's news, told by the live checks.
  assert.ok(!isStrikeAhead(status("Jubilee Line: No service on the entire line due to strike action.", { severity: 2, summary: "Suspended", category: "RealTime" }), now));
  // Planned works that mention someone else's strike, and a notice with no category, are not
  // how TfL announces one; nor is a heading about a bridge.
  assert.ok(!isStrikeAhead(status("No service between A and B. Tickets are accepted on local buses, which may be busier owing to strike action on other operators.", { severity: 5, summary: "Part Closure", planned: true, category: "PlannedWork" }), now));
  assert.ok(!isStrikeAhead(status("TUBE STRIKE: strike action is planned.", { category: undefined }), now));
  assert.ok(!isStrikeAhead(status("BRIDGE STRIKE: trains will run at reduced speed near Kilburn while repairs are made."), now));
  // Once it has started it is no longer ahead.
  assert.ok(!isStrikeAhead(status("TUBE STRIKE: strike action from 12:00 Thursday 17."), at("2026-12-17T12:30:00Z")));
});

test("strikes are listed by their dates, with the lines each is on", () => {
  const listed = listedStrikes(parseLineStatuses(RECORDED), at("2026-12-01T19:00:00Z"));
  assert.deepEqual(listed.map((l) => l.key), [DEC_17, DEC_19, JAN_4, strikeKey(at("2027-01-06T12:00:00Z"), at("2027-01-07T11:59:00Z"))]);
  assert.deepEqual(listed[0].lines, ["jubilee", "northern", "waterloo-city"]);
  assert.match(listed[0].text, /^TUBE STRIKE: Some London Underground Tube drivers are planning to take strike action from 12:00 Thursday 17 until 11:59 Friday 18 December\./);
  assert.deepEqual([...answeredLines(RECORDED)].sort(), ["dlr", "elizabeth", "jubilee", "northern", "waterloo-city"]);
});

test("a strike counts on any travel day it touches, whatever the hour", () => {
  const now = at("2026-12-01T19:00:00Z");
  const strike = { from: at("2026-12-17T12:00:00Z"), to: at("2026-12-18T11:59:00Z"), lines: ["jubilee"] };
  assert.deepEqual(touched([commute], strike, now, "Europe/London").days, ["2026-12-17", "2026-12-18"]);
  // Thursday mornings only: the strike starts at noon, and the day still counts.
  const mornings = { ...commute, days: [4], windows: [{ start: 450, end: 570 }] };
  assert.deepEqual(touched([mornings], strike, now, "Europe/London").days, ["2026-12-17"]);
  // Not a day you travel, not your line, and a train operator's line TfL says nothing about.
  assert.deepEqual(touched([{ ...commute, days: [1, 2, 3] }], strike, now, "Europe/London").days, []);
  assert.deepEqual(touched([alert([line("dlr", "DLR", "dlr")])], strike, now, "Europe/London").days, []);
  assert.deepEqual(touched([alert([line("jubilee", "Jubilee", "national-rail")])], strike, now, "Europe/London").days, []);
  // More than four weeks off: not yet.
  assert.deepEqual(touched([commute], { ...strike, from: at("2027-01-04T12:00:00Z"), to: at("2027-01-05T11:59:00Z") }, now, "Europe/London").days, []);
  assert.deepEqual(touched([commute], { ...strike, from: at("2027-01-04T12:00:00Z"), to: at("2027-01-05T11:59:00Z") }, at("2026-12-08T19:00:00Z"), "Europe/London").days, ["2027-01-05"]);
});

test("first seen: told once, in the evening, and not again the next day or when TfL rewords it", () => {
  const evening = at("2026-12-01T19:04:00Z");
  // In the afternoon nothing is told yet.
  assert.deepEqual(strikeStep({}, look([commute], at("2026-12-01T15:00:00Z")), at("2026-12-01T15:00:00Z")).fresh, []);
  const first = strikeStep({}, look([commute], evening), evening);
  // Thursday 17 and Friday 18; the weekend strike is on no travel day, January's is too far off.
  assert.deepEqual(first.fresh.map((f) => f.key), [DEC_17]);
  assert.deepEqual(first.fresh[0].memo.days, ["2026-12-17", "2026-12-18"]);
  assert.deepEqual(first.fresh[0].names, ["Commute"]);
  assert.equal(first.fresh[0].memo.what, "Tube strike");
  assert.deepEqual(first.memory, {}, "not remembered until the notice has gone");

  const told = withTold(first.memory, first.fresh, "2026-12-02");
  const next = at("2026-12-02T19:04:00Z");
  const second = strikeStep(told, look([commute], next), next);
  assert.deepEqual([second.fresh, second.reminders, second.gone], [[], [], []]);

  const reworded = RECORDED.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.map((s: any) => ({ ...s, reason: (s.reason ?? "").replace("Some London Underground Tube drivers are planning to take strike action", "UPDATE: Tube drivers will take strike action") })) }));
  const third = strikeStep(told, look([commute], next, reworded), next);
  assert.deepEqual([third.fresh, third.gone], [[], []]);
  assert.match(third.memory[DEC_17].text, /^TUBE STRIKE: UPDATE/, "the latest words are kept for the reminder");
});

test("the evening before each travel day, from memory once TfL has taken the notice down", () => {
  let memory: Strikes = withTold({}, strikeStep({}, look([commute], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  // Wednesday afternoon (an hourly look): no reminder before the evening.
  assert.deepEqual(strikeStep(memory, look([commute], at("2026-12-16T15:00:00Z")), at("2026-12-16T15:00:00Z")).reminders, []);
  const wednesday = at("2026-12-16T19:04:00Z");
  const eve = strikeStep(memory, look([commute], wednesday), wednesday);
  assert.deepEqual(eve.reminders.map((r) => r.key), [DEC_17]);
  memory = withReminded(eve.memory, eve.reminders, "2026-12-17");
  assert.deepEqual(strikeStep(memory, look([commute], wednesday + HOUR), wednesday + HOUR).reminders, [], "once");

  // Thursday evening: the strike has started and its notice is gone from the feed. Friday's
  // reminder still goes, and the strike is not taken as called off.
  const thursday = at("2026-12-17T19:04:00Z");
  const after = strikeStep(memory, look([commute], thursday, withoutStrikes()), thursday);
  assert.deepEqual(after.reminders.map((r) => r.key), [DEC_17]);
  assert.deepEqual(after.gone, []);
  assert.equal(after.memory[DEC_17].missing, undefined);
  memory = withReminded(after.memory, after.reminders, "2026-12-18");
  // Once it has ended it is forgotten.
  assert.deepEqual(strikeStep(memory, look([commute], at("2026-12-18T19:04:00Z"), withoutStrikes()), at("2026-12-18T19:04:00Z")).memory, {});
});

test("a strike first seen the evening before is told once, not twice", () => {
  const wednesday = at("2026-12-16T19:04:00Z");
  const first = strikeStep({}, look([commute], wednesday, DECEMBER), wednesday);
  assert.deepEqual([first.fresh.map((f) => f.key), first.reminders], [[DEC_17], []]);
  const memory = withTold(first.memory, first.fresh, "2026-12-17");
  assert.deepEqual(memory[DEC_17].eve, ["2026-12-17"]);
  assert.deepEqual(strikeStep(memory, look([commute], wednesday + HOUR, DECEMBER), wednesday + HOUR).reminders, []);
});

test("no longer listed: told on a later look, before the start, and never on a failed or partial answer", () => {
  const told = withTold({}, strikeStep({}, look([commute], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  const noon = at("2026-12-10T12:00:00Z");
  // First look without it: noted, not told.
  const first = strikeStep(told, look([commute], noon, withoutStrikes()), noon);
  assert.deepEqual(first.gone, []);
  assert.equal(first.memory[DEC_17].missing, noon);
  // Two minutes later (a retry of the same look): still not told.
  assert.deepEqual(strikeStep(first.memory, look([commute], noon + 120_000, withoutStrikes()), noon + 120_000).gone, []);
  // An hour later it is still not listed. It was the only strike told, and everything going
  // at once is also what a fault in the feed looks like: one look more.
  assert.deepEqual(strikeStep(first.memory, look([commute], noon + HOUR, withoutStrikes()), noon + HOUR).gone, []);
  const second = strikeStep(first.memory, look([commute], noon + 2 * HOUR, withoutStrikes()), noon + 2 * HOUR);
  assert.deepEqual(second.gone.map((g) => g.key), [DEC_17]);
  assert.deepEqual(without(second.memory, second.gone), {});
  // Back in the answer an hour later instead: the miss is forgotten.
  const back = strikeStep(first.memory, look([commute], noon + HOUR), noon + HOUR);
  assert.deepEqual(back.gone, []);
  assert.equal(back.memory[DEC_17].missing, undefined);

  // The Jubilee line left out of TfL's answer says nothing either way.
  const partial = RECORDED.filter((l: any) => l.id !== "jubilee");
  const unknown = strikeStep(told, look([commute], noon, partial), noon);
  assert.deepEqual([unknown.gone, unknown.memory[DEC_17].missing], [[], undefined]);
  const partialAfter = withoutStrikes().filter((l: any) => l.id !== "jubilee");
  const stands = strikeStep(first.memory, look([commute], noon + HOUR, partialAfter), noon + HOUR);
  assert.deepEqual([stands.gone, stands.memory[DEC_17].missing], [[], noon], "a miss already noted stands, and is not told on a partial answer");

  // One strike of two gone, the other still listed: the feed is answering, so the next look is enough.
  const both = withTold({}, strikeStep({}, look([commute, weekend], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  assert.deepEqual(Object.keys(both), [DEC_17, DEC_19]);
  const weekendOnly = withoutStrikes((reason) => /Saturday 19/.test(reason));
  const one = strikeStep(both, look([commute, weekend], noon, weekendOnly), noon);
  assert.deepEqual(strikeStep(one.memory, look([commute, weekend], noon + HOUR, weekendOnly), noon + HOUR).gone.map((g) => g.key), [DEC_17]);

  // At night it waits for the morning.
  const night = at("2026-12-10T23:30:00Z");
  const noted = strikeStep(told, look([commute], night - 3 * HOUR, withoutStrikes()), night - 3 * HOUR);
  assert.deepEqual(strikeStep(noted.memory, look([commute], night, withoutStrikes()), night).gone, []);
  assert.equal(strikeStep(noted.memory, look([commute], at("2026-12-11T06:30:00Z"), withoutStrikes()), at("2026-12-11T06:30:00Z")).gone.length, 1);
});

test("a notice taken down as the strike begins is not a call-off, and Friday's reminder still goes", () => {
  let memory: Strikes = withTold({}, strikeStep({}, look([commute], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  memory = withReminded(memory, [{ key: DEC_17, memo: memory[DEC_17], names: [] }], "2026-12-17");
  // Thursday 11:00, an hour before the start: the notice is already down, and the Jubilee line
  // shows live strike trouble. Not a miss.
  const eleven = at("2026-12-17T11:00:00Z");
  const live = withoutStrikes().map((l: any) => l.id !== "jubilee" ? l : { ...l, lineStatuses: [{ statusSeverity: 2, statusSeverityDescription: "Suspended", reason: "Jubilee Line: No service on the entire line due to strike action.", validityPeriods: [], disruption: { category: "RealTime" } }] });
  const early = strikeStep(memory, look([commute], eleven, live), eleven);
  assert.deepEqual([early.gone, early.fresh, early.memory[DEC_17].missing], [[], [], undefined]);

  // With no live trouble yet, the miss is noted at 11:00; by 12:30 the strike has started, so
  // it is dropped untold, and the evening's reminder for Friday goes.
  const noted = strikeStep(memory, look([commute], eleven, withoutStrikes()), eleven);
  assert.equal(noted.memory[DEC_17].missing, eleven);
  const started = strikeStep(noted.memory, look([commute], at("2026-12-17T12:30:00Z"), withoutStrikes()), at("2026-12-17T12:30:00Z"));
  assert.deepEqual([started.gone, started.memory[DEC_17].missing], [[], undefined]);
  const evening = strikeStep(started.memory, look([commute], at("2026-12-17T19:04:00Z"), live), at("2026-12-17T19:04:00Z"));
  assert.deepEqual([evening.reminders.map((r) => r.key), evening.fresh, evening.gone], [[DEC_17], [], []]);
});

test("times edited on the same days: the same strike, said nothing about", () => {
  let memory = withTold({}, strikeStep({}, look([commute], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  // "until 11:59 Friday" becomes 13:00, and the start moves an hour.
  const edited = DECEMBER.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.map((s: any) => /Thursday 17/.test(s.reason ?? "") ? { ...s, reason: s.reason.replace("12:00 Thursday 17 until 11:59", "13:00 Thursday 17 until 13:00"), validityPeriods: [{ fromDate: "2026-12-17T13:00:00Z", toDate: "2026-12-18T13:00:00Z" }] } : s) }));
  const key = strikeKey(at("2026-12-17T13:00:00Z"), at("2026-12-18T13:00:00Z"));
  for (const when of ["2026-12-10T12:00:00Z", "2026-12-10T13:00:00Z", "2026-12-10T19:04:00Z", "2026-12-11T19:04:00Z"]) {
    const step = strikeStep(memory, look([commute], at(when), edited), at(when));
    assert.deepEqual([step.fresh, step.reminders, step.gone], [[], [], []], when);
    memory = step.memory;
  }
  assert.deepEqual(Object.keys(memory), [key], "remembered under its new dates");
  assert.deepEqual([memory[key].told, memory[key].from, memory[key].missing], [at("2026-12-01T19:04:00Z"), at("2026-12-17T13:00:00Z"), undefined]);
  assert.match(memory[key].text, /13:00 Thursday 17 until 13:00/);
  // The reminder goes as before.
  const eve = strikeStep(memory, look([commute], at("2026-12-16T19:04:00Z"), edited), at("2026-12-16T19:04:00Z"));
  assert.deepEqual(eve.reminders.map((r) => r.key), [key]);
});

test("new dates are a new strike; one a changed alert no longer travels on is dropped quietly", () => {
  const told = withTold({}, strikeStep({}, look([commute], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  const evening = at("2026-12-03T19:04:00Z");
  // Moved from 17 to 18 December to 22 to 23 December.
  const moved = RECORDED.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.map((s: any) => /Thursday 17/.test(s.reason ?? "") ? { ...s, validityPeriods: [{ fromDate: "2026-12-22T12:00:00Z", toDate: "2026-12-23T11:59:00Z" }] } : s) }));
  const step = strikeStep(told, look([commute], evening, moved), evening);
  assert.deepEqual(step.fresh.map((f) => f.memo.days), [["2026-12-22", "2026-12-23"]]);
  assert.equal(step.memory[DEC_17].missing, evening, "and the old dates are on their way to being told as no longer listed");

  const mondays = { ...commute, days: [1] };
  const edited = strikeStep(told, look([mondays], evening), evening);
  assert.deepEqual([edited.memory, edited.gone], [{}, []]);
});

test("dates in words", () => {
  assert.equal(dayWords(["2026-12-17"]), "Thu 17 Dec");
  assert.equal(dayWords(["2026-12-18", "2026-12-17"]), "Thu 17 and Fri 18 Dec");
  assert.equal(dayWords(["2026-12-17", "2026-12-18", "2026-12-19"]), "Thu 17, Fri 18 and Sat 19 Dec");
  assert.equal(dayWords(["2026-12-31", "2027-01-04", "2027-01-05"]), "Thu 31 Dec, Mon 4 and Tue 5 Jan");
  assert.equal(dayWords(["2026-12-01", "2026-12-02", "2026-12-03", "2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07", "2026-12-08"]), "Tue 1, Wed 2, Thu 3, Fri 4, Sat 5 and Sun 6 Dec and 2 more");
});

test("what the notices say, on iPhone and Android", () => {
  const evening = at("2026-12-01T19:04:00Z");
  const { fresh } = strikeStep({}, look([commute, weekend], evening), evening);
  assert.equal(fresh.length, 2);
  const days = [...new Set(fresh.flatMap((f) => f.memo.days))];
  const push = strikePush("planned", fresh, days, evening);
  const aps = push.payload.aps as any;
  // Headed by the alerts it is for, as every notice is; then what and when; then TfL's words.
  assert.equal(aps.alert.title, "Commute and Weekend");
  assert.equal(aps.alert.subtitle, "Tube strike planned: Thu 17, Fri 18, Sat 19 and Sun 20 Dec");
  assert.match(aps.alert.body, /^TUBE STRIKE: Some London Underground Tube drivers are planning to take strike action from 12:00 Thursday 17 .*\n\nTUBE STRIKE: .* from 12:00 Saturday 19 /s);
  assert.ok(aps.alert.body.length <= 700);
  // Ordinary, with a sound: never Time Sensitive.
  assert.equal(aps["interruption-level"], "active");
  assert.equal(aps.sound, "default");
  // Filed under an alert the phone has, with a collapse ID of its own.
  assert.equal(push.payload.alert, "commute");
  assert.equal(push.collapseId, "commute-strike");

  const reminder = strikePush("tomorrow", [fresh[0]], ["2026-12-17"], evening);
  assert.deepEqual([(reminder.payload.aps as any).alert.title, (reminder.payload.aps as any).alert.subtitle], ["Commute", "Tube strike tomorrow, Thu 17 Dec"]);
  assert.match((reminder.payload.aps as any).alert.body, /^TUBE STRIKE:/);
  assert.equal(reminder.collapseId, "commute-strike-eve");

  const off = strikeOffPush([fresh[0]], evening);
  assert.deepEqual((off.payload.aps as any).alert, { title: "Commute", subtitle: "Tube strike no longer listed: Thu 17 and Fri 18 Dec", body: "TfL's feed no longer lists this strike. It may have been called off or changed: check before you travel." });

  // Android draws the same words, on its ordinary channel.
  const android = message("fid", push, evening).data as Record<string, string>;
  assert.deepEqual([android.title, android.subtitle, android.level, android.alert, android.tag], ["Commute and Weekend", "Tube strike planned: Thu 17, Fri 18, Sat 19 and Sun 20 Dec", "normal", "commute", "commute-strike"]);

  // A strike on one line that isn't the Tube is named for it.
  const dlr = alert([line("dlr", "DLR", "dlr")], { id: "dlr", name: "To the airport" });
  const made = [{ id: "dlr", name: "DLR", lineStatuses: [{ statusSeverity: 0, statusSeverityDescription: "Special Service", reason: "DLR STRIKE: Strike action is planned on Thursday 17 December.", validityPeriods: [{ fromDate: "2026-12-17T00:00:00Z", toDate: "2026-12-17T23:59:00Z" }], disruption: { category: "Information" } }] }];
  const one = strikeStep({}, look([dlr], evening, made), evening).fresh;
  assert.equal((strikePush("planned", one, one[0].memo.days, evening).payload.aps as any).alert.subtitle, "DLR strike planned: Thu 17 Dec");
});

// The cron, end to end: D1 and TfL made up, APNs answering 200.

async function server(alerts: Alert[], timeZone = "Europe/London") {
  const state = {};
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"])) as CryptoKeyPair;
  const key = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey)).toString("base64");
  const row = { token: "cd".repeat(32), environment: "sandbox", time_zone: timeZone, alerts: JSON.stringify(alerts), state: JSON.stringify({ alerts: {}, planned: {}, ...state }) };
  const db = {
    prepare(sql: string) {
      let args: unknown[] = [];
      const statement = {
        bind(...values: unknown[]) { args = values; return statement; },
        async all() { return { results: [{ ...row }] }; },
        async first() { return null; },
        async run() {
          if (sql.startsWith("UPDATE devices SET state")) row.state = args[0] as string;
          return {};
        },
      };
      return statement;
    },
  };
  const env = { DB: db, APNS_KEY: key, APNS_KEY_ID: "KEY123", APNS_TEAM_ID: "TEAM123456", APNS_TOPIC: "com.example.polaris" } as unknown as Env;
  /** `fails`: the look ahead for strikes alone. `plannedFails`: tomorrow's planned works alone. `down`: everything. */
  const tfl = { ahead: RECORDED as unknown, fails: false, plannedFails: false, down: false };
  /** What APNs answers, and how many pushes it has been asked to take. */
  const apns = { status: 200, asked: 0 };
  const asked: string[] = [];
  const pushes: any[] = [];
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    if (url.includes("push.apple.com")) {
      apns.asked++;
      if (apns.status !== 200) return new Response(JSON.stringify({ reason: "ServiceUnavailable" }), { status: apns.status });
      pushes.push(JSON.parse(String(init?.body)));
      return new Response("", { status: 200 });
    }
    asked.push(url);
    if (tfl.down) return new Response("", { status: 503 });
    if (tfl.plannedFails && url.includes("/to/") && url.includes("detail=true")) return new Response("", { status: 500 });
    if (url.includes("/StopPoint/")) return Response.json([]);
    if (url.includes("/to/") && !url.includes("detail=true")) return tfl.fails ? new Response("", { status: 500 }) : Response.json(tfl.ahead);
    // Live statuses and tomorrow's planned works: nothing wrong.
    if (url.includes("/Line/")) return Response.json([]);
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  return { env, tfl, apns, asked, pushes, state: () => JSON.parse(row.state) };
}

const strikeAsks = (asked: string[]) => asked.filter((u) => u.includes("/to/") && !u.includes("detail=true"));

test("cron: one notice for the phone on the first evening, from one small request over whole days", async () => {
  const s = await server([commute, weekend]);
  const evening = at("2026-12-01T19:04:00Z");
  assert.equal((await runChecks(s.env, evening)).sent, 1);
  // Six weeks of strikes on three lines and two alerts: one notice.
  assert.equal(s.pushes.length, 1);
  assert.equal(s.pushes[0].aps.alert.title, "Commute and Weekend");
  assert.equal(s.pushes[0].aps.alert.subtitle, "Tube strike planned: Thu 17, Fri 18, Sat 19 and Sun 20 Dec");
  assert.deepEqual(strikeAsks(s.asked), ["https://api.tfl.gov.uk/Line/jubilee,northern/Status/2026-12-01T00:00:00/to/2026-12-31T00:00:00"]);
  assert.equal(strikeAsks(s.asked)[0], lineStatusURL(["northern", "jubilee"], { from: at("2026-12-01T00:00:00Z"), to: at("2026-12-31T00:00:00Z") }, false));
  assert.equal(s.state().strikesOn, "2026-12-01");
  assert.deepEqual(Object.keys(s.state().strikes), [DEC_17, DEC_19]);

  // Not again that evening, nor the next, nor at other times of day.
  s.asked.length = 0;
  await runChecks(s.env, evening + 120_000);
  await runChecks(s.env, at("2026-12-02T12:00:00Z"));
  assert.deepEqual(strikeAsks(s.asked), []);
  await runChecks(s.env, at("2026-12-02T19:04:00Z"));
  assert.equal(strikeAsks(s.asked).length, 1);
  assert.equal(s.pushes.length, 1);
});

test("cron: TfL failing leaves the look owed and takes nothing as called off", async () => {
  const s = await server([commute]);
  s.tfl.fails = true;
  const evening = at("2026-12-01T19:04:00Z");
  await runChecks(s.env, evening);
  assert.equal(s.pushes.length, 0);
  assert.equal(s.state().strikesOn, undefined);
  // Not asked again every two minutes while TfL is down: a quarter of an hour apart.
  await runChecks(s.env, evening + 120_000);
  await runChecks(s.env, evening + 10 * 60_000);
  assert.equal(strikeAsks(s.asked).length, 1);
  await runChecks(s.env, evening + 15 * 60_000);
  assert.equal(strikeAsks(s.asked).length, 2);
  s.tfl.fails = false;
  await runChecks(s.env, evening + 20 * 60_000);
  assert.equal(strikeAsks(s.asked).length, 2, "still waiting");
  await runChecks(s.env, evening + 30 * 60_000);
  assert.equal(s.pushes.length, 1);
  assert.deepEqual([s.state().strikesOn, s.state().strikesTried], ["2026-12-01", undefined]);
  // Told; then TfL fails on a later look: nothing changes.
  s.tfl.fails = true;
  await runChecks(s.env, at("2026-12-02T19:04:00Z"));
  assert.equal(s.pushes.length, 1);
  assert.equal(s.state().strikes[DEC_17].missing, undefined);
});

test("cron: hourly within two days of a strike told, the reminder, and a late call-off", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  // Two weeks off: no look outside the evening.
  s.asked.length = 0;
  await runChecks(s.env, at("2026-12-10T10:00:00Z"));
  assert.deepEqual(strikeAsks(s.asked), []);
  // Within 48 hours of its start: every hour, not every run.
  await runChecks(s.env, at("2026-12-15T14:00:00Z"));
  await runChecks(s.env, at("2026-12-15T14:02:00Z"));
  await runChecks(s.env, at("2026-12-15T14:30:00Z"));
  assert.equal(strikeAsks(s.asked).length, 1);
  await runChecks(s.env, at("2026-12-15T15:00:00Z"));
  assert.equal(strikeAsks(s.asked).length, 2);
  assert.equal(s.pushes.length, 1, "nothing new to say");

  // Wednesday evening: the reminder.
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.title, s.pushes[1].aps.alert.subtitle], [2, "Commute", "Tube strike tomorrow, Thu 17 Dec"]);

  // Called off overnight: TfL stops listing it. Noted at the first look; the only strike told,
  // so told at the third.
  s.tfl.ahead = withoutStrikes();
  await runChecks(s.env, at("2026-12-17T07:00:00Z"));
  await runChecks(s.env, at("2026-12-17T08:00:00Z"));
  assert.equal(s.pushes.length, 2);
  await runChecks(s.env, at("2026-12-17T09:00:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[2].aps.alert.title, s.pushes[2].aps.alert.subtitle], [3, "Commute", "Tube strike no longer listed: Thu 17 and Fri 18 Dec"]);
  assert.equal(s.state().strikes, undefined);
});

test("cron: a train operator's line alone is never asked about", async () => {
  const s = await server([alert([line("southeastern", "Southeastern", "national-rail")], { id: "rail", name: "Rail" })]);
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.deepEqual(strikeAsks(s.asked), []);
  assert.equal(s.pushes.length, 0);
});

test("cron: a push that fails is tried again, sent once, and remembered once", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  const evening = at("2026-12-01T19:04:00Z");
  s.apns.status = 503;
  assert.equal((await runChecks(s.env, evening)).sent, 0);
  assert.deepEqual([s.apns.asked, s.pushes.length, s.state().strikes, s.state().strikesOn], [1, 0, undefined, undefined], "nothing is remembered as told while the push is owed");
  assert.equal(s.state().retries["strike:new"], 1);
  s.apns.status = 200;
  assert.equal((await runChecks(s.env, evening + 120_000)).sent, 1);
  assert.deepEqual([s.apns.asked, s.pushes.length, Object.keys(s.state().strikes), s.state().strikesOn, s.state().retries], [2, 1, [DEC_17], "2026-12-01", undefined]);
  // Settled: no more that evening or the next.
  await runChecks(s.env, evening + 240_000);
  await runChecks(s.env, at("2026-12-02T19:04:00Z"));
  assert.deepEqual([s.apns.asked, s.pushes.length], [2, 1]);
});

test("cron: TfL down altogether on the evening before: the reminder still goes, once, from memory", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  await runChecks(s.env, at("2026-12-15T19:04:00Z"));
  assert.equal(s.pushes.length, 1);
  // Every request to TfL fails: station notices, line statuses, planned works, the strike look.
  s.tfl.down = true;
  const wednesday = at("2026-12-16T19:04:00Z");
  assert.equal((await runChecks(s.env, wednesday)).sent, 1);
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Thu 17 Dec"]);
  assert.deepEqual([s.state().strikesOn, s.state().strikes[DEC_17].missing, s.state().strikes[DEC_17].eve], ["2026-12-15", undefined, ["2026-12-17"]], "the look itself is still owed, and nothing is taken as called off");
  // Still down for the rest of the evening: not repeated.
  for (let minutes = 2; minutes <= 60; minutes += 2) await runChecks(s.env, wednesday + minutes * 60_000);
  assert.equal(s.pushes.length, 2);
  // The same on Thursday evening for Friday, the strike under way and TfL still down.
  await runChecks(s.env, at("2026-12-17T19:04:00Z"));
  await runChecks(s.env, at("2026-12-17T19:06:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[2].aps.alert.subtitle], [3, "Tube strike tomorrow, Fri 18 Dec"]);
});

test("cron: planned works failing doesn't cost the strike look or the reminder; the strike look failing doesn't cost the reminder", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  s.tfl.plannedFails = true;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.state().strikesOn, s.state().plannedOn], [1, "2026-12-01", undefined]);
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Thu 17 Dec"]);

  const other = await server([commute]);
  other.tfl.ahead = DECEMBER;
  await runChecks(other.env, at("2026-12-01T19:04:00Z"));
  other.tfl.fails = true;
  await runChecks(other.env, at("2026-12-16T19:04:00Z"));
  await runChecks(other.env, at("2026-12-16T19:20:00Z"));
  assert.deepEqual([other.pushes.length, other.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Thu 17 Dec"]);
});

test("cron: a push owed a retry keeps its count through a look TfL fails to answer", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  const evening = at("2026-12-01T19:04:00Z");
  s.apns.status = 503;
  await runChecks(s.env, evening);
  assert.equal(s.state().retries["strike:new"], 1);
  s.tfl.fails = true;
  await runChecks(s.env, evening + 120_000);
  assert.equal(s.state().retries["strike:new"], 1, "not started again from nothing");
});

test("cron: TfL edits a strike's times: nothing is said, and the reminder goes as before", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  s.tfl.ahead = DECEMBER.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.map((x: any) => /Thursday 17/.test(x.reason ?? "") ? { ...x, validityPeriods: [{ fromDate: "2026-12-17T12:00:00Z", toDate: "2026-12-18T13:00:00Z" }] } : x) }));
  // Hourly through the day before, as the strike is within two days.
  for (let hour = 8; hour <= 18; hour++) await runChecks(s.env, at(`2026-12-16T${String(hour).padStart(2, "0")}:00:00Z`));
  assert.equal(s.pushes.length, 1, "no call-off, no second first notice");
  assert.deepEqual(Object.keys(s.state().strikes), [strikeKey(at("2026-12-17T12:00:00Z"), at("2026-12-18T13:00:00Z"))]);
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Thu 17 Dec"]);
});

test("cron: a phone in another time zone is told at its own 7 pm, for its own days", async () => {
  // Auckland is 13 hours ahead in December: the strike runs from 01:00 Friday 18 to 00:59
  // Saturday 19 there, so for Tuesday to Friday it is Friday alone.
  const s = await server([commute], "Pacific/Auckland");
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T05:00:00Z")); // 6 pm there
  assert.equal(strikeAsks(s.asked).length, 0);
  await runChecks(s.env, at("2026-12-01T06:04:00Z")); // 7:04 pm
  assert.deepEqual([s.pushes.length, s.pushes[0].aps.alert.subtitle, s.state().strikesOn], [1, "Tube strike planned: Fri 18 Dec", "2026-12-01"]);
  // The reminder on Thursday evening there, which is Thursday morning in London.
  await runChecks(s.env, at("2026-12-16T06:04:00Z"));
  assert.equal(s.pushes.length, 1);
  await runChecks(s.env, at("2026-12-17T06:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Fri 18 Dec"]);
});

test("cron: days either side of midnight and of the clocks going forward", async () => {
  // The clocks go forward in London on Sunday 28 March 2027. A made-up strike from 12:00
  // Saturday 27 to 23:30 UTC on Sunday 28, which is 00:30 on Monday 29 in London.
  const strike = (to: string) => [{ id: "jubilee", name: "Jubilee", lineStatuses: [{ statusSeverity: 0, statusSeverityDescription: "Special Service", reason: "TUBE STRIKE: strike action is planned this weekend.", validityPeriods: [{ fromDate: "2027-03-27T12:00:00Z", toDate: to }], disruption: { category: "Information" } }] }];
  const mondays = { ...commute, id: "mondays", name: "Mondays", days: [1] };
  const evening = at("2027-03-20T19:04:00Z");

  const late = await server([mondays]);
  late.tfl.ahead = strike("2027-03-28T23:30:00Z");
  await runChecks(late.env, evening);
  assert.deepEqual([late.pushes.length, late.pushes[0]?.aps.alert.subtitle], [1, "Tube strike planned: Mon 29 Mar"]);
  // Sunday evening, summer time now: 19:04 in London is 18:04 UTC. The reminder goes then, not an hour late.
  await runChecks(late.env, at("2027-03-28T17:30:00Z"));
  assert.equal(late.pushes.length, 1, "6:30 pm in London");
  await runChecks(late.env, at("2027-03-28T18:04:00Z"));
  assert.deepEqual([late.pushes.length, late.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Mon 29 Mar"]);

  // Ending at 23:00 UTC, which is midnight in London exactly: Monday isn't touched.
  const midnight = await server([mondays]);
  midnight.tfl.ahead = strike("2027-03-28T23:00:00Z");
  await runChecks(midnight.env, evening);
  assert.equal(midnight.pushes.length, 0);
  // Sundays are: Saturday night's hour that never happens costs nothing.
  const sundays = await server([{ ...commute, id: "sundays", name: "Sundays", days: [7] }]);
  sundays.tfl.ahead = strike("2027-03-28T23:00:00Z");
  await runChecks(sundays.env, evening);
  assert.equal(sundays.pushes[0]?.aps.alert.subtitle, "Tube strike planned: Sun 28 Mar");
});

/** The recorded December feed with the Thursday 17 to Friday 18 strike's dates replaced by these. */
const redated = (...periods: [string, string][]) => DECEMBER.map((l: any) => ({
  ...l,
  lineStatuses: l.lineStatuses.flatMap((x: any) => /Thursday 17/.test(x.reason ?? "") ? periods.map(([fromDate, toDate], i) => ({ ...x, reason: `${x.reason}${i ? " (second notice)" : ""}`, validityPeriods: [{ fromDate, toDate }] })) : [x]),
}));

test("cron: a strike shifted by a day is told once as changed, with the days it is on now", async () => {
  // Every day of the week on the Jubilee line; only the 17 to 18 December strike is in the feed.
  const everyDay = { ...commute, days: [1, 2, 3, 4, 5, 6, 7] };
  const only = (feed: any[]) => feed.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.filter((x: any) => !/Saturday 19/.test(x.reason ?? "")) }));
  const s = await server([everyDay]);
  s.tfl.ahead = only(DECEMBER);
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.equal(s.pushes[0].aps.alert.subtitle, "Tube strike planned: Thu 17 and Fri 18 Dec");
  // Thursday to Friday becomes Friday to Saturday.
  s.tfl.ahead = only(redated(["2026-12-18T12:00:00Z", "2026-12-19T11:59:00Z"]));
  await runChecks(s.env, at("2026-12-05T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike dates changed: Fri 18 and Sat 19 Dec"]);
  assert.equal(s.pushes[1].aps["interruption-level"], "active");
  // Once: not the next evening, and no "no longer listed" for the old dates.
  await runChecks(s.env, at("2026-12-06T19:04:00Z"));
  await runChecks(s.env, at("2026-12-07T19:04:00Z"));
  assert.equal(s.pushes.length, 2);
  // Reminders follow the new days: none for Thursday, one each for Friday and Saturday.
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.equal(s.pushes.length, 2);
  await runChecks(s.env, at("2026-12-17T19:04:00Z"));
  await runChecks(s.env, at("2026-12-18T19:04:00Z"));
  assert.deepEqual(s.pushes.slice(2).map((p) => p.aps.alert.subtitle), ["Tube strike tomorrow, Fri 18 Dec", "Tube strike tomorrow, Sat 19 Dec"]);
});

test("cron: a strike shifted off every day you travel is told once, then forgotten", async () => {
  const thursdays = { ...commute, days: [4] };
  const s = await server([thursdays]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.equal(s.pushes[0].aps.alert.subtitle, "Tube strike planned: Thu 17 Dec");
  s.tfl.ahead = redated(["2026-12-18T00:30:00Z", "2026-12-19T11:59:00Z"]);
  await runChecks(s.env, at("2026-12-05T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike dates changed: not on your travel days now"]);
  assert.equal(s.state().strikes, undefined);
  await runChecks(s.env, at("2026-12-06T19:04:00Z"));
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.equal(s.pushes.length, 2);
});

test("cron: one strike split into two notices is still one strike", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  // Thursday noon to Friday 11:59 becomes Thursday afternoon and Friday morning, as two notices.
  s.tfl.ahead = redated(["2026-12-17T12:00:00Z", "2026-12-17T20:00:00Z"], ["2026-12-18T04:00:00Z", "2026-12-18T11:59:00Z"]);
  await runChecks(s.env, at("2026-12-05T19:04:00Z"));
  await runChecks(s.env, at("2026-12-06T19:04:00Z"));
  assert.equal(s.pushes.length, 1, "the same travel days: no second first notice, nothing about a change");
  assert.equal(Object.keys(s.state().strikes).length, 2);
  // One reminder for each day.
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  await runChecks(s.env, at("2026-12-17T19:04:00Z"));
  assert.deepEqual(s.pushes.slice(1).map((p) => p.aps.alert.subtitle), ["Tube strike tomorrow, Thu 17 Dec", "Tube strike tomorrow, Fri 18 Dec"]);

  // Split so that a new travel day is added (Wednesday evening as well): told once as changed.
  const wider = await server([commute]);
  wider.tfl.ahead = DECEMBER;
  await runChecks(wider.env, at("2026-12-01T19:04:00Z"));
  wider.tfl.ahead = redated(["2026-12-16T18:00:00Z", "2026-12-17T13:00:00Z"], ["2026-12-18T04:00:00Z", "2026-12-18T11:59:00Z"]);
  await runChecks(wider.env, at("2026-12-05T19:04:00Z"));
  await runChecks(wider.env, at("2026-12-06T19:04:00Z"));
  assert.deepEqual(wider.pushes.map((p) => p.aps.alert.subtitle), ["Tube strike planned: Thu 17 and Fri 18 Dec", "Tube strike dates changed: Wed 16, Thu 17 and Fri 18 Dec"]);
});

test("a strike that went missing overnight before an early start isn't reminded of for its second day", () => {
  // A made-up strike from 05:00 Thursday to 05:00 Saturday, told; TfL stops listing it at 23:00
  // on Wednesday, too late to say so, and it would have started before 6 am.
  const early = [{ id: "jubilee", name: "Jubilee", lineStatuses: [{ statusSeverity: 0, statusSeverityDescription: "Special Service", reason: "TUBE STRIKE: strike action from 05:00 Thursday 17 until 05:00 Saturday 19 December.", validityPeriods: [{ fromDate: "2026-12-17T05:00:00Z", toDate: "2026-12-19T05:00:00Z" }], disruption: { category: "Information" } }] }];
  const nothing = [{ id: "jubilee", name: "Jubilee", lineStatuses: [] }];
  const key = strikeKey(at("2026-12-17T05:00:00Z"), at("2026-12-19T05:00:00Z"));
  let memory = withTold({}, strikeStep({}, look([commute], at("2026-12-10T19:04:00Z"), early), at("2026-12-10T19:04:00Z")).fresh, "2026-12-11");
  memory = withReminded(memory, [{ key, memo: memory[key], names: [] }], "2026-12-17");
  for (const when of ["2026-12-16T23:00:00Z", "2026-12-17T00:00:00Z", "2026-12-17T01:00:00Z", "2026-12-17T04:00:00Z", "2026-12-17T06:00:00Z", "2026-12-17T12:00:00Z"]) {
    const step = strikeStep(memory, look([commute], at(when), nothing), at(when));
    assert.deepEqual([step.gone, step.reminders], [[], []], when);
    memory = step.memory;
  }
  assert.equal(memory[key].missing, at("2026-12-16T23:00:00Z"), "still doubted after its start");
  const evening = strikeStep(memory, look([commute], at("2026-12-17T19:04:00Z"), nothing), at("2026-12-17T19:04:00Z"));
  assert.deepEqual(evening.reminders, [], "no reminder for Friday");
  // Had TfL shown live strike trouble that day, it is on after all: Friday's reminder goes.
  const live = [{ id: "jubilee", name: "Jubilee", lineStatuses: [{ statusSeverity: 2, statusSeverityDescription: "Suspended", reason: "No service due to strike action.", validityPeriods: [], disruption: { category: "RealTime" } }] }];
  const on = strikeStep(memory, look([commute], at("2026-12-17T19:04:00Z"), live), at("2026-12-17T19:04:00Z"));
  assert.deepEqual(on.reminders.map((r) => r.key), [key]);
});
