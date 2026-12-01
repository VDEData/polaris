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

test("no longer listed: told on a second look, before the start, and never on a failed or partial answer", () => {
  const told = withTold({}, strikeStep({}, look([commute], at("2026-12-01T19:04:00Z")), at("2026-12-01T19:04:00Z")).fresh, "2026-12-02");
  const noon = at("2026-12-10T12:00:00Z");
  // First look without it: noted, not told.
  const first = strikeStep(told, look([commute], noon, withoutStrikes()), noon);
  assert.deepEqual(first.gone, []);
  assert.equal(first.memory[DEC_17].missing, noon);
  // Two minutes later (a retry of the same look): still not told.
  assert.deepEqual(strikeStep(first.memory, look([commute], noon + 120_000, withoutStrikes()), noon + 120_000).gone, []);
  // An hour later it is still not listed: told, then forgotten.
  const second = strikeStep(first.memory, look([commute], noon + HOUR, withoutStrikes()), noon + HOUR);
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

  // At night it waits for the morning.
  const night = at("2026-12-10T23:30:00Z");
  const noted = strikeStep(told, look([commute], night - HOUR, withoutStrikes()), night - HOUR);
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
  assert.deepEqual((off.payload.aps as any).alert, { title: "Commute", subtitle: "Tube strike no longer listed: Thu 17 and Fri 18 Dec", body: "TfL no longer lists this strike. It may have been called off: check before you travel." });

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

async function server(alerts: Alert[], state: Record<string, unknown> = {}) {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"])) as CryptoKeyPair;
  const key = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey)).toString("base64");
  const row = { token: "cd".repeat(32), environment: "sandbox", time_zone: "Europe/London", alerts: JSON.stringify(alerts), state: JSON.stringify({ alerts: {}, planned: {}, ...state }) };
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
  const tfl = { ahead: RECORDED as unknown, fails: false };
  const asked: string[] = [];
  const pushes: any[] = [];
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = String(input);
    if (url.includes("push.apple.com")) {
      pushes.push(JSON.parse(String(init?.body)));
      return new Response("", { status: 200 });
    }
    asked.push(url);
    if (url.includes("/StopPoint/")) return Response.json([]);
    if (url.includes("/to/") && !url.includes("detail=true")) return tfl.fails ? new Response("", { status: 500 }) : Response.json(tfl.ahead);
    // Live statuses and tomorrow's planned works: nothing wrong.
    if (url.includes("/Line/")) return Response.json([]);
    throw new Error(`unexpected fetch ${url}`);
  }) as typeof fetch;
  return { env, tfl, asked, pushes, state: () => JSON.parse(row.state) };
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
  s.tfl.fails = false;
  await runChecks(s.env, evening + 120_000);
  assert.equal(s.pushes.length, 1);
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

  // Called off overnight: TfL stops listing it. Noted at the first look, told at the next.
  s.tfl.ahead = withoutStrikes();
  await runChecks(s.env, at("2026-12-17T07:00:00Z"));
  assert.equal(s.pushes.length, 2);
  await runChecks(s.env, at("2026-12-17T08:00:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[2].aps.alert.title, s.pushes[2].aps.alert.subtitle], [3, "Commute", "Tube strike no longer listed: Thu 17 and Fri 18 Dec"]);
  assert.equal(s.state().strikes, undefined);
});

test("cron: a train operator's line alone is never asked about", async () => {
  const s = await server([alert([line("southeastern", "Southeastern", "national-rail")], { id: "rail", name: "Rail" })]);
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.deepEqual(strikeAsks(s.asked), []);
  assert.equal(s.pushes.length, 0);
});
