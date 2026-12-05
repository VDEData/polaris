// Strikes told ahead, against TfL's answer recorded on Tuesday 1 December 2026, when it listed
// Tube drivers' strikes for 17 to 18 and 19 to 20 December and 4 to 5 and 6 to 7 January
// (each from 12:00 to 11:59 the next day).

import assert from "node:assert/strict";
import { test } from "node:test";
import { runChecks, type Env } from "../src/checks.ts";
import { message } from "../src/fcm.ts";
import { strikePush } from "../src/push.ts";
import { dayWords, isStrikeAhead, listedStrikes, strikeDays, strikeKey, strikeLook, strikeReminder, TUBE_LINES, type StrikeNotice } from "../src/strikes.ts";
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
const everyDay = { ...commute, days: [1, 2, 3, 4, 5, 6, 7] };
const days = (json: unknown, alerts: Alert[], now: number, timeZone = "Europe/London") => Object.keys(strikeDays(alerts, listedStrikes(parseLineStatuses(json), now), now, timeZone));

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


/** One made-up Tube strike notice on the Jubilee line. */
const made = (fromDate: string, toDate: string, reason = "TUBE STRIKE: strike action is planned.") =>
  [{ id: "jubilee", name: "Jubilee", lineStatuses: [{ statusSeverity: 0, statusSeverityDescription: "Special Service", reason, validityPeriods: [{ fromDate, toDate }], disruption: { category: "Information" } }] }];
const NOTHING = [{ id: "jubilee", name: "Jubilee", lineStatuses: [] }];
const SUSPENDED = [{ id: "jubilee", name: "Jubilee", lineStatuses: [{ statusSeverity: 2, statusSeverityDescription: "Suspended", reason: "Jubilee Line: No service on the entire line due to strike action.", validityPeriods: [], disruption: { category: "RealTime" } }] }];
/** The recorded December feed with the Thursday 17 to Friday 18 strike's dates replaced by these. */
const redated = (...periods: [string, string][]) => DECEMBER.map((l: any) => ({
  ...l,
  lineStatuses: l.lineStatuses.flatMap((x: any) => /Thursday 17/.test(x.reason ?? "") ? periods.map(([fromDate, toDate], i) => ({ ...x, reason: `${x.reason}${i ? " (second notice)" : ""}`, validityPeriods: [{ fromDate, toDate }] })) : [x]),
}));
/** The 17 to 18 December strike alone. */
const only17 = (feed: any[]) => feed.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.filter((x: any) => !/Saturday 19/.test(x.reason ?? "")) }));

test("a strike counts on any travel day it touches, whatever the hour, within four weeks", () => {
  const now = at("2026-12-01T19:00:00Z");
  assert.deepEqual(days(only17(DECEMBER), [commute], now), ["2026-12-17", "2026-12-18"]);
  // Thursday mornings only: the strike starts at noon, and the day still counts.
  assert.deepEqual(days(only17(DECEMBER), [{ ...commute, days: [4], windows: [{ start: 450, end: 570 }] }], now), ["2026-12-17"]);
  // Not a day you travel, not your line, and a train operator's line TfL says nothing about.
  assert.deepEqual(days(only17(DECEMBER), [{ ...commute, days: [1, 2, 3] }], now), []);
  assert.deepEqual(days(only17(DECEMBER), [alert([line("dlr", "DLR", "dlr")])], now), []);
  assert.deepEqual(days(only17(DECEMBER), [alert([line("jubilee", "Jubilee", "national-rail")])], now), []);
  // January's are more than four weeks off on the 1st, and within them a week later.
  assert.deepEqual(days(RECORDED, [commute], now), ["2026-12-17", "2026-12-18"]);
  assert.deepEqual(days(RECORDED, [commute], at("2026-12-08T19:00:00Z")), ["2026-12-17", "2026-12-18", "2027-01-05"]);
  // Two strikes on one day are one day, starting when the first does.
  const two = strikeDays([everyDay], listedStrikes(parseLineStatuses(redated(["2026-12-17T12:00:00Z", "2026-12-18T11:59:00Z"], ["2026-12-18T06:00:00Z", "2026-12-18T20:00:00Z"])), now), now, "Europe/London");
  assert.deepEqual([Object.keys(two).slice(0, 2), two["2026-12-18"].from], [["2026-12-17", "2026-12-18"], at("2026-12-17T12:00:00Z")]);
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
  const alerts = [commute, weekend];
  const first = strikeLook({}, { alerts, timeZone: "Europe/London", listed: listedStrikes(parseLineStatuses(DECEMBER), evening), answered: answeredLines(DECEMBER) }, evening).notice!;
  const push = strikePush(first, evening);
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

  const reminder = strikePush(strikeReminder(first.told, alerts, "Europe/London", at("2026-12-16T19:04:00Z"))!, evening);
  assert.deepEqual([(reminder.payload.aps as any).alert.title, (reminder.payload.aps as any).alert.subtitle], ["Commute", "Tube strike tomorrow, Thu 17 Dec"]);
  assert.match((reminder.payload.aps as any).alert.body, /^TUBE STRIKE:/);
  assert.equal(reminder.collapseId, "commute-strike-eve");

  const base: StrikeNotice = { ...first, alerts: [commute], days: ["2026-12-17", "2026-12-18"], still: [] };
  assert.deepEqual((strikePush({ ...base, kind: "off" }, evening).payload.aps as any).alert, { title: "Commute", subtitle: "Tube strike no longer listed: Thu 17 and Fri 18 Dec", body: "TfL's feed no longer lists a strike on these days. It may have been called off or changed: check before you travel." });
  assert.match((strikePush({ ...base, kind: "off", days: ["2026-12-17"], still: ["2026-12-19"] }, evening).payload.aps as any).alert.body, /on this day\. It may have been called off or changed: check before you travel\. Still listed: Sat 19 Dec\.$/);
  assert.equal((strikePush({ ...base, kind: "changed" }, evening).payload.aps as any).alert.subtitle, "Tube strike dates changed: Thu 17 and Fri 18 Dec");

  // Android draws the same words, on its ordinary channel.
  const android = message("fid", push, evening).data as Record<string, string>;
  assert.deepEqual([android.title, android.subtitle, android.level, android.alert, android.tag], ["Commute and Weekend", "Tube strike planned: Thu 17, Fri 18, Sat 19 and Sun 20 Dec", "normal", "commute", "commute-strike"]);

  // A strike on one line that isn't the Tube is named for it.
  const dlr = alert([line("dlr", "DLR", "dlr")], { id: "dlr", name: "To the airport" });
  const feed = [{ id: "dlr", name: "DLR", lineStatuses: [{ statusSeverity: 0, statusSeverityDescription: "Special Service", reason: "DLR STRIKE: Strike action is planned on Thursday 17 December.", validityPeriods: [{ fromDate: "2026-12-17T00:00:00Z", toDate: "2026-12-17T23:59:00Z" }], disruption: { category: "Information" } }] }];
  const one = strikeLook({}, { alerts: [dlr], timeZone: "Europe/London", listed: listedStrikes(parseLineStatuses(feed), evening), answered: answeredLines(feed) }, evening).notice!;
  assert.equal((strikePush(one, evening).payload.aps as any).alert.subtitle, "DLR strike planned: Thu 17 Dec");
});

// The cron, end to end: D1 and TfL made up, APNs answering as told.

async function server(alerts: Alert[], timeZone = "Europe/London") {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"])) as CryptoKeyPair;
  const key = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey)).toString("base64");
  const row = { token: "cd".repeat(32), environment: "sandbox", time_zone: timeZone, alerts: JSON.stringify(alerts), state: JSON.stringify({ alerts: {}, planned: {} }) };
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
  const s = {
    env, tfl, apns, asked, pushes,
    state: () => JSON.parse(row.state),
    /** The days told. */
    told: () => Object.keys(JSON.parse(row.state).strikes ?? {}),
    /** State as an earlier server left it. */
    seed: (state: Record<string, unknown>) => void (row.state = JSON.stringify({ alerts: {}, planned: {}, ...state })),
    /** The user changes their alerts. */
    setAlerts: (next: Alert[]) => void (row.alerts = JSON.stringify(next)),
    said: () => pushes.map((p) => p.aps.alert.subtitle as string),
    /** A run of the cron at each of these times. */
    async at(...times: string[]) { for (const time of times) await runChecks(env, at(time)); },
    /** A run every `step` minutes from one time to another, inclusive. */
    async every(step: number, from: string, to: string) { for (let now = at(from); now <= at(to); now += step * 60_000) await runChecks(env, now); },
  };
  return s;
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
  // The phone's lines and every Tube line, in one request.
  assert.deepEqual(strikeAsks(s.asked), ["https://api.tfl.gov.uk/Line/bakerloo,central,circle,district,hammersmith-city,jubilee,metropolitan,northern,piccadilly,victoria,waterloo-city/Status/2026-12-01T00:00:00/to/2027-01-07T00:00:00"]);
  assert.equal(strikeAsks(s.asked)[0], lineStatusURL(TUBE_LINES, { from: at("2026-12-01T00:00:00Z"), to: at("2027-01-07T00:00:00Z") }, false));
  assert.equal(s.state().strikesOn, "2026-12-01");
  assert.deepEqual(s.told(), ["2026-12-17", "2026-12-18", "2026-12-19", "2026-12-20"]);

  // Not again that evening, nor the next, nor at other times of day.
  s.asked.length = 0;
  await s.at("2026-12-01T19:06:00Z", "2026-12-02T12:00:00Z");
  assert.deepEqual(strikeAsks(s.asked), []);
  await s.at("2026-12-02T19:04:00Z");
  assert.equal(strikeAsks(s.asked).length, 1);
  assert.equal(s.pushes.length, 1);
});

test("cron: not told again when TfL rewords the notice", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await s.at("2026-12-01T19:04:00Z");
  s.tfl.ahead = DECEMBER.map((l: any) => ({ ...l, lineStatuses: l.lineStatuses.map((x: any) => ({ ...x, reason: (x.reason ?? "").replace("Some London Underground Tube drivers are planning to take strike action", "UPDATE: Tube drivers will take strike action") })) }));
  await s.at("2026-12-02T19:04:00Z", "2026-12-03T19:04:00Z");
  assert.equal(s.pushes.length, 1);
  assert.match(s.state().strikes["2026-12-17"].text, /^TUBE STRIKE: UPDATE/, "the latest words are kept for the reminder");
});

test("cron: a strike first seen the evening before is told once, not twice", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await s.every(2, "2026-12-16T19:04:00Z", "2026-12-16T20:30:00Z");
  assert.deepEqual([s.said(), s.apns.asked], [["Tube strike planned: Thu 17 and Fri 18 Dec"], 1]);
});

test("cron: a later strike coming within four weeks is told with every day now affected", async () => {
  const s = await server([commute]);
  await s.at("2026-12-01T19:04:00Z", "2026-12-07T19:04:00Z");
  assert.deepEqual(s.said(), ["Tube strike planned: Thu 17 and Fri 18 Dec"]);
  // 5 January is four weeks from the 8th; 6 and 7 January belong to another strike, a day later.
  await s.at("2026-12-08T19:04:00Z");
  assert.equal(s.said()[1], "Tube strike planned: Thu 17 and Fri 18 Dec, Tue 5 Jan");
  await s.at("2026-12-09T19:04:00Z", "2026-12-10T19:04:00Z");
  assert.deepEqual(s.said().slice(2), ["Tube strike planned: Thu 17 and Fri 18 Dec, Tue 5, Wed 6 and Thu 7 Jan"]);
});

test("cron: a two-day strike straddling the four weeks is told once, whole", async () => {
  const s = await server([commute]);
  s.tfl.ahead = made("2026-12-29T12:00:00Z", "2026-12-30T11:59:00Z");
  await s.at("2026-11-30T19:04:00Z");
  assert.deepEqual(s.said(), [], "its first day is 29 days off");
  await s.at("2026-12-01T19:04:00Z", "2026-12-02T19:04:00Z", "2026-12-03T19:04:00Z");
  assert.deepEqual(s.said(), ["Tube strike planned: Tue 29 and Wed 30 Dec"]);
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
  const before = JSON.stringify(s.state().strikes);
  await runChecks(s.env, at("2026-12-02T19:04:00Z"));
  assert.equal(s.pushes.length, 1);
  assert.equal(JSON.stringify(s.state().strikes), before);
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
  await s.at("2026-12-15T14:00:00Z", "2026-12-15T14:02:00Z", "2026-12-15T14:30:00Z");
  assert.equal(strikeAsks(s.asked).length, 1);
  await runChecks(s.env, at("2026-12-15T15:00:00Z"));
  assert.equal(strikeAsks(s.asked).length, 2);
  assert.equal(s.pushes.length, 1, "nothing new to say");

  // Wednesday evening: the reminder.
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.title, s.pushes[1].aps.alert.subtitle], [2, "Commute", "Tube strike tomorrow, Thu 17 Dec"]);

  // Called off overnight: TfL stops listing it. Noted at the first look; every day told has
  // gone, so told at the third.
  s.tfl.ahead = withoutStrikes();
  await s.at("2026-12-17T07:00:00Z", "2026-12-17T08:00:00Z");
  assert.equal(s.pushes.length, 2);
  await runChecks(s.env, at("2026-12-17T09:00:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[2].aps.alert.title, s.pushes[2].aps.alert.subtitle], [3, "Commute", "Tube strike no longer listed: Thu 17 and Fri 18 Dec"]);
  assert.equal(s.state().strikes, undefined);
});

test("cron: one of two strikes no longer listed: told on the second look, with the days that stand", async () => {
  const s = await server([commute, weekend]);
  s.tfl.ahead = DECEMBER;
  await s.at("2026-12-01T19:04:00Z");
  s.tfl.ahead = withoutStrikes((reason) => /Saturday 19/.test(reason));
  await s.at("2026-12-10T19:04:00Z", "2026-12-10T19:06:00Z", "2026-12-10T19:40:00Z");
  assert.equal(s.pushes.length, 1, "noted, not told: a retry of the same look doesn't count as a second");
  await s.at("2026-12-10T20:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike no longer listed: Thu 17 and Fri 18 Dec"]);
  assert.equal(s.pushes[1].aps.alert.title, "Commute");
  assert.match(s.pushes[1].aps.alert.body, /Still listed: Sat 19 and Sun 20 Dec\.$/);
  assert.deepEqual(s.told(), ["2026-12-19", "2026-12-20"]);
});

test("cron: no longer listed is never told on a partial answer, is forgotten if the strike comes back, and waits for the morning", async () => {
  // The Jubilee line left out of TfL's answer says nothing either way.
  const partial = await server([commute]);
  partial.tfl.ahead = DECEMBER;
  await partial.at("2026-12-01T19:04:00Z");
  partial.tfl.ahead = withoutStrikes().filter((l: any) => l.id !== "jubilee");
  await partial.every(60, "2026-12-15T13:04:00Z", "2026-12-15T18:04:00Z");
  assert.deepEqual([partial.pushes.length, partial.state().strikes["2026-12-17"].missing], [1, undefined]);

  // Missed on one look, back on the next.
  const back = await server([commute]);
  back.tfl.ahead = DECEMBER;
  await back.at("2026-12-01T19:04:00Z");
  back.tfl.ahead = withoutStrikes();
  await back.at("2026-12-15T13:04:00Z");
  assert.equal(back.state().strikes["2026-12-17"].missing, at("2026-12-15T13:04:00Z"));
  back.tfl.ahead = DECEMBER;
  await back.every(60, "2026-12-15T14:04:00Z", "2026-12-15T18:04:00Z");
  assert.deepEqual([back.pushes.length, back.state().strikes["2026-12-17"].missing], [1, undefined]);

  // Gone from 8 pm: agreed on by 10 pm, which is too late to say so. Told at 6 am.
  const night = await server([commute]);
  night.tfl.ahead = DECEMBER;
  await night.at("2026-12-01T19:04:00Z");
  await night.every(60, "2026-12-15T13:04:00Z", "2026-12-15T19:04:00Z");
  night.tfl.ahead = withoutStrikes();
  await night.every(60, "2026-12-15T20:04:00Z", "2026-12-16T05:04:00Z");
  assert.equal(night.pushes.length, 1);
  await night.at("2026-12-16T06:04:00Z");
  assert.deepEqual(night.said().slice(1), ["Tube strike no longer listed: Thu 17 and Fri 18 Dec"]);
});

test("cron: a notice taken down as the strike begins is not a call-off, and Friday's reminder still goes", async () => {
  // Thursday 11:00, an hour before the start: the notice is already down, and the Jubilee line
  // shows live strike trouble. Not a miss.
  const live = await server([commute]);
  live.tfl.ahead = DECEMBER;
  await live.at("2026-12-01T19:04:00Z", "2026-12-16T19:04:00Z");
  live.tfl.ahead = SUSPENDED;
  await live.at("2026-12-17T11:00:00Z");
  assert.equal(live.state().strikes["2026-12-17"].missing, undefined);
  await live.every(60, "2026-12-17T12:00:00Z", "2026-12-17T19:00:00Z");
  await live.at("2026-12-17T19:04:00Z");
  assert.deepEqual(live.said(), ["Tube strike planned: Thu 17 and Fri 18 Dec", "Tube strike tomorrow, Thu 17 Dec", "Tube strike tomorrow, Fri 18 Dec"]);

  // With no live trouble yet, the miss is noted at 11:00; by 12:00 the strike has started, so
  // it is dropped untold, and the evening's reminder for Friday goes.
  const quiet = await server([commute]);
  quiet.tfl.ahead = DECEMBER;
  await quiet.at("2026-12-01T19:04:00Z", "2026-12-16T19:04:00Z");
  quiet.tfl.ahead = NOTHING;
  await quiet.at("2026-12-17T11:00:00Z");
  assert.equal(quiet.state().strikes["2026-12-18"].missing, at("2026-12-17T11:00:00Z"));
  await quiet.every(60, "2026-12-17T12:00:00Z", "2026-12-17T19:00:00Z");
  assert.equal(quiet.state().strikes["2026-12-18"].missing, undefined);
  await quiet.at("2026-12-17T19:04:00Z");
  assert.deepEqual(quiet.said().slice(1), ["Tube strike tomorrow, Thu 17 Dec", "Tube strike tomorrow, Fri 18 Dec"]);
});

test("cron: a strike that went missing overnight before an early start isn't reminded of for its second day", async () => {
  // A made-up strike from 05:00 Thursday to 05:00 Saturday, told; TfL stops listing it at 23:00
  // on Wednesday, too late to say so, and it would have started before 6 am.
  const early = made("2026-12-17T05:00:00Z", "2026-12-19T05:00:00Z");
  const run = async (thursday: unknown) => {
    const s = await server([commute]);
    s.tfl.ahead = early;
    await s.at("2026-12-10T19:04:00Z", "2026-12-16T19:04:00Z");
    s.tfl.ahead = NOTHING;
    await s.every(60, "2026-12-16T23:04:00Z", "2026-12-17T12:04:00Z");
    assert.deepEqual(s.said(), ["Tube strike planned: Thu 17 and Fri 18 Dec", "Tube strike tomorrow, Thu 17 Dec"]);
    assert.equal(s.state().strikes["2026-12-18"].missing, at("2026-12-16T23:04:00Z"), "still doubted after its start");
    s.tfl.ahead = thursday;
    await s.every(60, "2026-12-17T13:04:00Z", "2026-12-17T19:04:00Z");
    await s.at("2026-12-17T19:06:00Z");
    return s.said().slice(2);
  };
  assert.deepEqual(await run(NOTHING), [], "no reminder for Friday");
  // Had TfL shown live strike trouble that day, it is on after all: Friday's reminder goes.
  assert.deepEqual(await run(SUSPENDED), ["Tube strike tomorrow, Fri 18 Dec"]);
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
  assert.equal(s.state().retries.strike, 1);
  s.apns.status = 200;
  assert.equal((await runChecks(s.env, evening + 120_000)).sent, 1);
  assert.deepEqual([s.apns.asked, s.pushes.length, s.told(), s.state().strikesOn, s.state().retries], [2, 1, ["2026-12-17", "2026-12-18"], "2026-12-01", undefined]);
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
  assert.deepEqual([s.state().strikesOn, s.state().strikes["2026-12-17"].missing, s.state().strikes["2026-12-17"].eve], ["2026-12-15", undefined, true], "the look itself is still owed, and nothing is taken as called off");
  // Still down for the rest of the evening: not repeated.
  for (let minutes = 2; minutes <= 60; minutes += 2) await runChecks(s.env, wednesday + minutes * 60_000);
  assert.equal(s.pushes.length, 2);
  // The same on Thursday evening for Friday, the strike under way and TfL still down.
  await s.at("2026-12-17T19:04:00Z", "2026-12-17T19:06:00Z");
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
  await other.at("2026-12-16T19:04:00Z", "2026-12-16T19:20:00Z");
  assert.deepEqual([other.pushes.length, other.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Thu 17 Dec"]);
});

test("cron: a push owed a retry keeps its count through a look TfL fails to answer", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  const evening = at("2026-12-01T19:04:00Z");
  s.apns.status = 503;
  await runChecks(s.env, evening);
  assert.equal(s.state().retries.strike, 1);
  s.tfl.fails = true;
  await runChecks(s.env, evening + 120_000);
  assert.equal(s.state().retries.strike, 1, "not started again from nothing");
});

test("cron: TfL edits a strike's times, the days the same: nothing is said, and the reminder goes as before", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  s.tfl.ahead = redated(["2026-12-17T13:00:00Z", "2026-12-18T13:00:00Z"]);
  // Evenings, then hourly through the day before, as the strike is within two days.
  await s.at("2026-12-10T19:04:00Z", "2026-12-11T19:04:00Z");
  await s.every(60, "2026-12-16T08:00:00Z", "2026-12-16T18:00:00Z");
  assert.equal(s.pushes.length, 1, "no call-off, no second first notice");
  assert.deepEqual([s.told(), s.state().strikes["2026-12-17"].from], [["2026-12-17", "2026-12-18"], at("2026-12-17T13:00:00Z")]);
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Thu 17 Dec"]);
});

test("cron: a time edit says nothing after the user has changed the alert's days, either", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await s.at("2026-12-01T19:04:00Z");
  // Fridays dropped from the alert: Friday is forgotten, with nothing said, before any look.
  s.setAlerts([{ ...commute, days: [2, 3, 4] }]);
  await s.at("2026-12-02T12:00:00Z");
  assert.deepEqual(s.told(), ["2026-12-17"]);
  s.tfl.ahead = redated(["2026-12-17T13:00:00Z", "2026-12-18T13:00:00Z"]);
  await s.at("2026-12-02T19:04:00Z", "2026-12-03T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.told()], [1, ["2026-12-17"]]);
  // Mondays only: nothing left to tell, and no "no longer listed" for what the user took away.
  s.setAlerts([{ ...commute, days: [1] }]);
  await s.at("2026-12-04T19:04:00Z", "2026-12-05T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.state().strikes], [1, undefined]);
});

test("cron: days told are forgotten once past, and for a phone with no TfL line left", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await s.at("2026-12-01T19:04:00Z");
  s.setAlerts([alert([line("southeastern", "Southeastern", "national-rail")], { id: "rail", name: "Rail" })]);
  s.asked.length = 0;
  await s.at("2026-12-02T12:00:00Z");
  assert.deepEqual([s.state().strikes, strikeAsks(s.asked)], [undefined, []], "tidied with no look for strikes");

  const past = await server([commute]);
  past.tfl.ahead = DECEMBER;
  await past.at("2026-12-01T19:04:00Z");
  past.tfl.down = true;
  await past.at("2026-12-18T12:00:00Z");
  assert.deepEqual(past.told(), ["2026-12-18"]);
  await past.at("2026-12-19T00:10:00Z");
  assert.equal(past.state().strikes, undefined);
});

test("cron: a phone in another time zone is told at its own 7 pm, for its own days", async () => {
  // Auckland is 13 hours ahead in December: the strike runs from 01:00 Friday 18 to 00:59
  // Saturday 19 there, so for Tuesday to Friday it is Friday alone.
  const s = await server([commute], "Pacific/Auckland");
  s.tfl.ahead = only17(DECEMBER);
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
  const mondays = { ...commute, id: "mondays", name: "Mondays", days: [1] };
  const evening = at("2027-03-20T19:04:00Z");

  const late = await server([mondays]);
  late.tfl.ahead = made("2027-03-27T12:00:00Z", "2027-03-28T23:30:00Z");
  await runChecks(late.env, evening);
  assert.deepEqual([late.pushes.length, late.pushes[0]?.aps.alert.subtitle], [1, "Tube strike planned: Mon 29 Mar"]);
  // Sunday evening, summer time now: 19:04 in London is 18:04 UTC. The reminder goes then, not an hour late.
  await runChecks(late.env, at("2027-03-28T17:30:00Z"));
  assert.equal(late.pushes.length, 1, "6:30 pm in London");
  await runChecks(late.env, at("2027-03-28T18:04:00Z"));
  assert.deepEqual([late.pushes.length, late.pushes[1].aps.alert.subtitle], [2, "Tube strike tomorrow, Mon 29 Mar"]);

  // Ending at 23:00 UTC, which is midnight in London exactly: Monday isn't touched.
  const midnight = await server([mondays]);
  midnight.tfl.ahead = made("2027-03-27T12:00:00Z", "2027-03-28T23:00:00Z");
  await runChecks(midnight.env, evening);
  assert.equal(midnight.pushes.length, 0);
  // Sundays are: Saturday night's hour that never happens costs nothing.
  const sundays = await server([{ ...commute, id: "sundays", name: "Sundays", days: [7] }]);
  sundays.tfl.ahead = made("2027-03-27T12:00:00Z", "2027-03-28T23:00:00Z");
  await runChecks(sundays.env, evening);
  assert.equal(sundays.pushes[0]?.aps.alert.subtitle, "Tube strike planned: Sun 28 Mar");
});

test("cron: a strike shifted by a day is told once as changed, with every day it is on now", async () => {
  const s = await server([everyDay]);
  s.tfl.ahead = only17(DECEMBER);
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.equal(s.pushes[0].aps.alert.subtitle, "Tube strike planned: Thu 17 and Fri 18 Dec");
  // Thursday noon to Friday 11:59 becomes Friday noon to Saturday 11:59: no hour in common.
  s.tfl.ahead = only17(redated(["2026-12-18T12:00:00Z", "2026-12-19T11:59:00Z"]));
  await runChecks(s.env, at("2026-12-05T19:04:00Z"));
  assert.deepEqual([s.pushes.length, s.pushes[1].aps.alert.subtitle], [2, "Tube strike dates changed: Fri 18 and Sat 19 Dec"]);
  assert.equal(s.pushes[1].aps["interruption-level"], "active");
  // Once: not the next evening, and no "no longer listed" for the old dates.
  await s.at("2026-12-06T19:04:00Z", "2026-12-07T19:04:00Z");
  assert.equal(s.pushes.length, 2);
  // Reminders follow the new days: none for Thursday, one each for Friday and Saturday.
  await runChecks(s.env, at("2026-12-16T19:04:00Z"));
  assert.equal(s.pushes.length, 2);
  await s.at("2026-12-17T19:04:00Z", "2026-12-18T19:04:00Z");
  assert.deepEqual(s.said().slice(2), ["Tube strike tomorrow, Fri 18 Dec", "Tube strike tomorrow, Sat 19 Dec"]);
});

test("cron: a strike moved to other days altogether is one notice, not two", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await s.at("2026-12-01T19:04:00Z");
  s.tfl.ahead = redated(["2026-12-22T12:00:00Z", "2026-12-23T11:59:00Z"]);
  await s.at("2026-12-03T19:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike dates changed: Tue 22 and Wed 23 Dec"]);
  await s.every(60, "2026-12-03T20:04:00Z", "2026-12-04T21:04:00Z");
  assert.deepEqual([s.pushes.length, s.told()], [2, ["2026-12-22", "2026-12-23"]]);
});

test("cron: a strike shifted off every day you travel is told as no longer listed on those days", async () => {
  const s = await server([{ ...commute, days: [4] }]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  assert.equal(s.pushes[0].aps.alert.subtitle, "Tube strike planned: Thu 17 Dec");
  s.tfl.ahead = redated(["2026-12-18T00:30:00Z", "2026-12-19T11:59:00Z"]);
  await s.at("2026-12-05T19:04:00Z", "2026-12-05T20:04:00Z");
  assert.equal(s.pushes.length, 1);
  await s.at("2026-12-05T21:04:00Z");
  assert.deepEqual([s.said().slice(1), s.state().strikes], [["Tube strike no longer listed: Thu 17 Dec"], undefined]);
  await s.at("2026-12-06T19:04:00Z", "2026-12-16T19:04:00Z");
  assert.equal(s.pushes.length, 2);
});

test("cron: one strike split into two notices, or two merged into one, is no news while the days are the same", async () => {
  const s = await server([commute]);
  s.tfl.ahead = DECEMBER;
  await runChecks(s.env, at("2026-12-01T19:04:00Z"));
  // Thursday noon to Friday 11:59 becomes Thursday afternoon and Friday morning, as two notices.
  s.tfl.ahead = redated(["2026-12-17T12:00:00Z", "2026-12-17T20:00:00Z"], ["2026-12-18T04:00:00Z", "2026-12-18T11:59:00Z"]);
  await s.at("2026-12-05T19:04:00Z", "2026-12-06T19:04:00Z");
  assert.equal(s.pushes.length, 1, "the same travel days: no second first notice, nothing about a change");
  // One reminder for each day.
  await s.at("2026-12-16T19:04:00Z", "2026-12-17T19:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike tomorrow, Thu 17 Dec", "Tube strike tomorrow, Fri 18 Dec"]);

  // Two strikes told, Thursday to Friday and Saturday to Sunday, merged into one notice.
  const merged = await server([everyDay]);
  merged.tfl.ahead = DECEMBER;
  await merged.at("2026-12-01T19:04:00Z");
  assert.deepEqual(merged.said(), ["Tube strike planned: Thu 17, Fri 18, Sat 19 and Sun 20 Dec"]);
  merged.tfl.ahead = only17(redated(["2026-12-17T12:00:00Z", "2026-12-20T11:59:00Z"]));
  await merged.at("2026-12-05T19:04:00Z");
  await merged.every(60, "2026-12-05T20:04:00Z", "2026-12-06T21:04:00Z");
  assert.deepEqual([merged.pushes.length, merged.told()], [1, ["2026-12-17", "2026-12-18", "2026-12-19", "2026-12-20"]]);

  // Split so that a travel day is added (Wednesday evening as well): one notice, with every day.
  const wider = await server([commute]);
  wider.tfl.ahead = DECEMBER;
  await runChecks(wider.env, at("2026-12-01T19:04:00Z"));
  wider.tfl.ahead = redated(["2026-12-16T18:00:00Z", "2026-12-17T13:00:00Z"], ["2026-12-18T04:00:00Z", "2026-12-18T11:59:00Z"]);
  await wider.at("2026-12-05T19:04:00Z", "2026-12-06T19:04:00Z");
  assert.deepEqual(wider.said(), ["Tube strike planned: Thu 17 and Fri 18 Dec", "Tube strike planned: Wed 16, Thu 17 and Fri 18 Dec"]);
});

test("cron: a change found at 11 pm is told after 6 am", async () => {
  const s = await server([everyDay]);
  s.tfl.ahead = only17(DECEMBER);
  await s.at("2026-12-01T19:04:00Z");
  // TfL out of reach all evening; when it answers at 23:04 the strike has moved a day.
  s.tfl.fails = true;
  await s.every(16, "2026-12-05T19:04:00Z", "2026-12-05T22:48:00Z");
  s.tfl.fails = false;
  s.tfl.ahead = only17(redated(["2026-12-18T12:00:00Z", "2026-12-19T11:59:00Z"]));
  await s.at("2026-12-05T23:04:00Z");
  assert.deepEqual([s.pushes.length, s.told(), s.state().strikesOwed], [1, ["2026-12-17", "2026-12-18"], true], "held: nothing told, nothing taken as told");
  // The strike is twelve days off, so only the held notice keeps the looks coming.
  await s.every(60, "2026-12-06T00:04:00Z", "2026-12-06T05:04:00Z");
  assert.equal(s.pushes.length, 1);
  await s.at("2026-12-06T06:04:00Z");
  assert.deepEqual([s.said().slice(1), s.told(), s.state().strikesOwed], [["Tube strike dates changed: Fri 18 and Sat 19 Dec"], ["2026-12-18", "2026-12-19"], undefined]);
  await s.every(60, "2026-12-06T07:04:00Z", "2026-12-06T19:04:00Z");
  assert.equal(s.pushes.length, 2);
});

test("cron: a change whose push fails, then a look TfL fails to answer, is still told once, with every day", async () => {
  const s = await server([everyDay]);
  s.tfl.ahead = only17(DECEMBER);
  await s.at("2026-12-01T19:04:00Z");
  s.tfl.ahead = only17(redated(["2026-12-18T12:00:00Z", "2026-12-19T11:59:00Z"]));
  s.apns.status = 503;
  await s.at("2026-12-05T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.told()], [1, ["2026-12-17", "2026-12-18"]], "not taken as told while the push is owed");
  s.apns.status = 200;
  s.tfl.fails = true;
  await s.at("2026-12-05T19:06:00Z", "2026-12-05T19:08:00Z");
  assert.deepEqual([s.pushes.length, s.told()], [1, ["2026-12-17", "2026-12-18"]], "a failed look changes nothing");
  s.tfl.fails = false;
  await s.every(2, "2026-12-05T19:10:00Z", "2026-12-05T20:10:00Z");
  assert.deepEqual([s.said().slice(1), s.told()], [["Tube strike dates changed: Fri 18 and Sat 19 Dec"], ["2026-12-18", "2026-12-19"]]);
});

test("cron: at most one strike notice a run, and no reminder after a notice that names tomorrow", async () => {
  // Wednesday evening: a notice and the reminder for Thursday are both due.
  const s = await server([commute, weekend]);
  s.tfl.ahead = DECEMBER;
  await s.at("2026-12-01T19:04:00Z");
  await s.every(60, "2026-12-15T13:04:00Z", "2026-12-16T17:04:00Z");
  // The weekend strike goes from the feed at 17:30: noted at 18:04, agreed at 19:04.
  s.tfl.ahead = only17(DECEMBER);
  await s.at("2026-12-16T18:04:00Z");
  assert.equal(s.apns.asked, 1);
  await s.at("2026-12-16T19:04:00Z");
  assert.deepEqual([s.apns.asked, s.said().slice(1)], [2, ["Tube strike no longer listed: Sat 19 and Sun 20 Dec"]], "one notice in the run");
  assert.match(s.pushes[1].aps.alert.body, /Still listed: Thu 17 and Fri 18 Dec\.$/);
  // The reminder follows on the next run, once.
  await s.every(2, "2026-12-16T19:06:00Z", "2026-12-16T19:30:00Z");
  assert.deepEqual([s.apns.asked, s.said().slice(2)], [3, ["Tube strike tomorrow, Thu 17 Dec"]]);

  // A notice that itself names tomorrow stands for the reminder.
  const named = await server([commute]);
  named.tfl.ahead = only17(DECEMBER);
  await named.at("2026-12-01T19:04:00Z");
  await named.every(60, "2026-12-15T13:04:00Z", "2026-12-16T18:04:00Z");
  named.tfl.ahead = [...only17(DECEMBER).filter((l: any) => l.id !== "jubilee"), { ...only17(DECEMBER).find((l: any) => l.id === "jubilee"), lineStatuses: [...only17(DECEMBER).find((l: any) => l.id === "jubilee").lineStatuses, ...made("2026-12-22T12:00:00Z", "2026-12-22T20:00:00Z")[0].lineStatuses] }];
  await named.every(2, "2026-12-16T19:04:00Z", "2026-12-16T20:30:00Z");
  assert.deepEqual([named.apns.asked, named.said().slice(1)], [2, ["Tube strike planned: Thu 17, Fri 18 and Tue 22 Dec"]]);
});

// A wide Tube strike, told to alerts on other TfL lines too.

/** A feed as TfL answers the look: every Tube line with the Jubilee line's recorded notices
 * (`keep` says which), and the Elizabeth line and the DLR as recorded, with none. */
const tube = (keep: (reason: string) => boolean = () => true, lines: string[] = TUBE_LINES) => {
  const jubilee = RECORDED.find((l: any) => l.id === "jubilee");
  const notices = jubilee.lineStatuses.filter((x: any) => /STRIKE/.test(x.reason ?? "") && keep(x.reason));
  return [
    ...TUBE_LINES.map((id) => ({ ...jubilee, id, name: id, lineStatuses: lines.includes(id) ? notices : [] })),
    ...RECORDED.filter((l: any) => l.id === "elizabeth" || l.id === "dlr"),
  ];
};
const december = (reason: string) => /December/.test(reason);
const thursday17 = (reason: string) => /Thursday 17/.test(reason);
/** Monday to Thursday on the Elizabeth line. */
const elizabeth = alert([line("elizabeth", "Elizabeth line", "elizabeth-line")], { id: "elizabeth", name: "To work", days: [1, 2, 3, 4], windows: [{ start: 450, end: 570 }, { start: 1020, end: 1140 }] });

test("a day with strikes on half the Tube's lines or more is a wide one", () => {
  const now = at("2026-12-04T19:00:00Z");
  const wide = (lines: string[]) => days(tube(thursday17, lines), [elizabeth], now).length > 0;
  assert.deepEqual([wide(TUBE_LINES), wide(TUBE_LINES.slice(0, 6)), wide(TUBE_LINES.slice(0, 5)), wide(["jubilee"])], [true, true, false, false]);
  // Counted by the day, not by the notice: four lines out from noon and four from 2 pm are eight lines that day.
  const staggered = tube(thursday17, TUBE_LINES.slice(0, 8)).map((l: any, i: number) => (i < 4 || i >= 8 ? l : { ...l, lineStatuses: l.lineStatuses.map((x: any) => ({ ...x, validityPeriods: [{ fromDate: "2026-12-17T14:00:00Z", toDate: "2026-12-18T13:00:00Z" }] })) }));
  assert.equal(listedStrikes(parseLineStatuses(staggered), now).length, 2, "two notices, of four lines each");
  assert.deepEqual(days(staggered, [elizabeth], now), ["2026-12-17"]);
  // On days an alert on any TfL line travels, and on no others; not for a train operator's line.
  assert.deepEqual(days(tube(december), [elizabeth], now), ["2026-12-17"]);
  assert.deepEqual(days(tube(december), [alert([line("dlr", "DLR", "dlr")], { days: [6] })], now), ["2026-12-19"]);
  assert.deepEqual(days(tube(december), [alert([line("southeastern", "Southeastern", "national-rail")])], now), []);
  assert.deepEqual(days(tube(december, ["jubilee", "northern"]), [elizabeth], now), []);
});

test("cron: an Elizabeth line alert is told of a wide Tube strike, as not on its line", async () => {
  const s = await server([elizabeth]);
  s.tfl.ahead = tube();
  await s.at("2026-12-04T19:04:00Z");
  assert.match(strikeAsks(s.asked)[0], /\/Line\/bakerloo,central,circle,district,elizabeth,hammersmith-city,jubilee,metropolitan,northern,piccadilly,victoria,waterloo-city\/Status\//);
  assert.equal(strikeAsks(s.asked).length, 1, "one request");
  // Thursday 17 alone: Friday, Saturday and Sunday aren't days it travels.
  assert.deepEqual([s.pushes[0].aps.alert.title, s.said()], ["To work", ["Tube strike planned: Thu 17 Dec"]]);
  assert.match(s.pushes[0].aps.alert.body, /^Not on your line, but expect it to be busier\.\n\nTUBE STRIKE: Some London Underground Tube drivers are planning to take strike action from 12:00 Thursday 17 /);
  assert.deepEqual([s.pushes[0].alert, s.pushes[0].aps["interruption-level"]], ["elizabeth", "active"]);
  // January's strikes as each comes within four weeks, with every day now affected.
  await s.at("2026-12-05T19:04:00Z", "2026-12-06T19:04:00Z");
  assert.equal(s.pushes.length, 1);
  await s.at("2026-12-07T19:04:00Z", "2026-12-08T19:04:00Z", "2026-12-09T19:04:00Z", "2026-12-10T19:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike planned: Thu 17 Dec, Mon 4 and Tue 5 Jan", "Tube strike planned: Thu 17 Dec, Mon 4, Tue 5, Wed 6 and Thu 7 Jan"]);
  assert.match(s.pushes[2].aps.alert.body, /^Not on your line, but expect it to be busier\.\n\n/);
  // The evening before, the same way; and from memory once the strike is under way.
  await s.every(60, "2026-12-15T12:04:00Z", "2026-12-16T19:04:00Z");
  assert.deepEqual(s.said().slice(3), ["Tube strike tomorrow, Thu 17 Dec"]);
  assert.match(s.pushes[3].aps.alert.body, /^Not on your line, but expect it to be busier\.\n\nTUBE STRIKE:/);
  await s.every(60, "2026-12-16T20:04:00Z", "2026-12-18T19:04:00Z");
  assert.equal(s.pushes.length, 4, "nothing for Friday, which it doesn't travel");
});

test("cron: a strike on a line or two of the Tube is not told to an alert on another line", async () => {
  const s = await server([elizabeth]);
  s.tfl.ahead = tube(december, ["jubilee", "northern", "waterloo-city"]);
  await s.at("2026-12-04T19:04:00Z", "2026-12-05T19:04:00Z", "2026-12-16T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.state().strikes], [0, undefined]);
  // Five lines of eleven is still short of half.
  s.tfl.ahead = tube(december, TUBE_LINES.slice(0, 5));
  await s.at("2026-12-06T19:04:00Z");
  assert.equal(s.pushes.length, 0);
});

test("cron: a phone with its own line struck on some days and not on others is told once, saying which", async () => {
  const outings = alert([line("elizabeth", "Elizabeth line", "elizabeth-line")], { id: "outings", name: "Outings", days: [6, 7] });
  const s = await server([commute, outings]);
  s.tfl.ahead = tube(december);
  await s.at("2026-12-04T19:04:00Z");
  assert.deepEqual([s.apns.asked, s.pushes[0].aps.alert.title, s.said()], [1, "Commute and Outings", ["Tube strike planned: Thu 17, Fri 18, Sat 19 and Sun 20 Dec"]]);
  assert.match(s.pushes[0].aps.alert.body, /^Not on your line on Sat 19 and Sun 20 Dec, but expect it to be busier\.\n\nTUBE STRIKE: /);
  // The Jubilee line's own days keep the wording they had.
  await s.every(60, "2026-12-15T12:04:00Z", "2026-12-16T19:04:00Z");
  assert.deepEqual([s.said().slice(1), s.pushes[1].aps.alert.title], [["Tube strike tomorrow, Thu 17 Dec"], "Commute"]);
  assert.match(s.pushes[1].aps.alert.body, /^TUBE STRIKE: /);
  await s.every(60, "2026-12-16T20:04:00Z", "2026-12-18T19:04:00Z");
  assert.deepEqual([s.said().slice(2), s.pushes[3].aps.alert.title], [["Tube strike tomorrow, Fri 18 Dec", "Tube strike tomorrow, Sat 19 Dec"], "Outings"]);
  assert.match(s.pushes[2].aps.alert.body, /^TUBE STRIKE: /);
  assert.match(s.pushes[3].aps.alert.body, /^Not on your line, but expect it to be busier\.\n\nTUBE STRIKE: /);

  // Both alerts travelling on a day the Jubilee line is struck: that day is on your line.
  const both = await server([commute, { ...elizabeth, days: [4] }]);
  both.tfl.ahead = tube(thursday17);
  await both.at("2026-12-04T19:04:00Z");
  assert.deepEqual([both.said(), both.pushes[0].aps.alert.title], [["Tube strike planned: Thu 17 and Fri 18 Dec"], "Commute"]);
  assert.match(both.pushes[0].aps.alert.body, /^TUBE STRIKE: /);
});

test("cron: a wide strike no longer listed is told so to an alert on another line, on a later look", async () => {
  const s = await server([elizabeth]);
  s.tfl.ahead = tube(december);
  await s.at("2026-12-04T19:04:00Z");
  s.tfl.ahead = tube(() => false);
  await s.at("2026-12-10T19:04:00Z", "2026-12-10T20:04:00Z");
  assert.equal(s.pushes.length, 1, "the only day told: a third look");
  await s.at("2026-12-10T21:04:00Z");
  assert.deepEqual([s.said().slice(1), s.pushes[1].aps.alert.title, s.state().strikes], [["Tube strike no longer listed: Thu 17 Dec"], "To work", undefined]);
  assert.match(s.pushes[1].aps.alert.body, /^TfL's feed no longer lists a strike on this day\./);
});

test("cron: a Tube line missing from TfL's answer says nothing about a wide strike", async () => {
  // Gone from the feed, with one Tube line left out of the answer: not known either way.
  const gone = await server([elizabeth]);
  gone.tfl.ahead = tube(december);
  await gone.at("2026-12-04T19:04:00Z");
  gone.tfl.ahead = tube(() => false).filter((l: any) => l.id !== "victoria");
  await gone.every(60, "2026-12-15T12:04:00Z", "2026-12-16T18:04:00Z");
  assert.deepEqual([gone.pushes.length, gone.state().strikes["2026-12-17"].missing], [1, undefined]);
  await gone.at("2026-12-16T19:04:00Z");
  assert.deepEqual(gone.said().slice(1), ["Tube strike tomorrow, Thu 17 Dec"]);

  // Half the Tube left out, the notice still on the rest: too few lines to call it wide, and
  // no reason to think it off.
  const half = await server([elizabeth]);
  half.tfl.ahead = tube(december);
  await half.at("2026-12-04T19:04:00Z");
  half.tfl.ahead = tube(december).filter((l: any) => !TUBE_LINES.slice(0, 7).includes(l.id));
  await half.every(60, "2026-12-15T12:04:00Z", "2026-12-16T18:04:00Z");
  assert.deepEqual([half.pushes.length, half.told(), half.state().strikes["2026-12-17"].missing], [1, ["2026-12-17"], undefined]);

  // A wide strike not yet told is not told from an answer too thin to show it is wide; it is
  // once the answer is whole.
  const late = await server([elizabeth]);
  late.tfl.ahead = tube(december).filter((l: any) => !TUBE_LINES.slice(0, 7).includes(l.id));
  await late.at("2026-12-04T19:04:00Z");
  assert.equal(late.pushes.length, 0);
  late.tfl.ahead = tube(december);
  await late.at("2026-12-05T19:04:00Z");
  assert.deepEqual(late.said(), ["Tube strike planned: Thu 17 Dec"]);
});

test("cron: days told before strikes were told this widely are read as they are, and not told again", async () => {
  // State as the earlier server stored it: no mark of a wide strike on a day.
  const text = "TUBE STRIKE: Some London Underground Tube drivers are planning to take strike action from 12:00 Thursday 17 until 11:59 Friday 18 December.";
  const stored = (day: string) => ({ [day]: { from: at("2026-12-17T12:00:00Z"), lines: ["jubilee"], what: "Tube strike", text } });
  const s = await server([commute]);
  s.seed({ strikes: { ...stored("2026-12-17"), ...stored("2026-12-18") }, strikesOn: "2026-12-03", strikesAt: at("2026-12-03T19:04:00Z") });
  s.tfl.ahead = tube(december);
  await s.at("2026-12-04T19:04:00Z", "2026-12-05T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.told(), s.state().strikes["2026-12-17"].lines], [0, ["2026-12-17", "2026-12-18"], ["jubilee"]]);
  // Reminded as before, in the words for a strike on its own line.
  await s.every(60, "2026-12-15T12:04:00Z", "2026-12-16T19:04:00Z");
  assert.deepEqual(s.said(), ["Tube strike tomorrow, Thu 17 Dec"]);
  assert.match(s.pushes[0].aps.alert.body, /^TUBE STRIKE: /);

  // With an alert on another line as well, the days that adds are told, once, with all of them.
  const more = await server([commute, alert([line("dlr", "DLR", "dlr")], { id: "dlr", name: "Weekend", days: [6] })]);
  more.seed({ strikes: { ...stored("2026-12-17"), ...stored("2026-12-18") }, strikesOn: "2026-12-03", strikesAt: at("2026-12-03T19:04:00Z") });
  more.tfl.ahead = tube(december);
  await more.at("2026-12-04T19:04:00Z", "2026-12-05T19:04:00Z");
  assert.deepEqual(more.said(), ["Tube strike planned: Thu 17, Fri 18 and Sat 19 Dec"]);
  assert.match(more.pushes[0].aps.alert.body, /^Not on your line on Sat 19 Dec, but expect it to be busier\.\n\n/);
});

test("cron: taking your Tube alert away leaves a wide strike told for the alert that still travels that day", async () => {
  const thursdays = { ...elizabeth, days: [4] };
  const s = await server([commute, thursdays]);
  s.tfl.ahead = tube(thursday17);
  await s.at("2026-12-04T19:04:00Z");
  assert.deepEqual(s.told(), ["2026-12-17", "2026-12-18"]);
  s.setAlerts([thursdays]);
  await s.at("2026-12-05T12:00:00Z", "2026-12-05T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.told()], [1, ["2026-12-17"]], "Friday forgotten, Thursday kept, nothing said");
  await s.every(60, "2026-12-15T12:04:00Z", "2026-12-16T19:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike tomorrow, Thu 17 Dec"]);
  assert.match(s.pushes[1].aps.alert.body, /^Not on your line, but expect it to be busier\./);
});

test("cron: a wide strike down to five Tube lines is still on: nothing is said, and the reminder goes", async () => {
  const s = await server([elizabeth]);
  s.tfl.ahead = tube(december, TUBE_LINES.slice(0, 6));
  await s.at("2026-12-04T19:04:00Z");
  assert.deepEqual(s.said(), ["Tube strike planned: Thu 17 Dec"]);
  // Six lines to five, every Tube line still in the answer.
  s.tfl.ahead = tube(december, TUBE_LINES.slice(0, 5));
  await s.at("2026-12-05T19:04:00Z", "2026-12-06T19:04:00Z");
  await s.every(60, "2026-12-15T12:04:00Z", "2026-12-16T18:04:00Z");
  assert.deepEqual([s.pushes.length, s.told(), s.state().strikes["2026-12-17"].missing], [1, ["2026-12-17"], undefined]);
  await s.at("2026-12-16T19:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike tomorrow, Thu 17 Dec"]);
  assert.match(s.pushes[1].aps.alert.body, /^Not on your line, but expect it to be busier\./);
});

test("cron: six lines, five, six again: told once", async () => {
  const s = await server([elizabeth]);
  const six = tube(december, TUBE_LINES.slice(0, 6)), five = tube(december, TUBE_LINES.slice(0, 5)), one = tube(december, ["victoria"]);
  s.tfl.ahead = six;
  await s.at("2026-12-04T19:04:00Z");
  for (const [day, feed] of [["05", five], ["06", six], ["07", one], ["08", six], ["09", five]] as const) {
    s.tfl.ahead = feed;
    await s.every(60, `2026-12-${day}T19:04:00Z`, `2026-12-${day}T22:04:00Z`);
  }
  assert.deepEqual([s.said(), s.told()], [["Tube strike planned: Thu 17 Dec"], ["2026-12-17"]]);
});

test("cron: six lines to none: no longer listed, on a later look", async () => {
  const s = await server([elizabeth]);
  s.tfl.ahead = tube(december, TUBE_LINES.slice(0, 6));
  await s.at("2026-12-04T19:04:00Z");
  s.tfl.ahead = tube(() => false);
  await s.at("2026-12-10T19:04:00Z", "2026-12-10T20:04:00Z");
  assert.equal(s.pushes.length, 1);
  await s.at("2026-12-10T21:04:00Z");
  assert.deepEqual([s.said().slice(1), s.state().strikes], [["Tube strike no longer listed: Thu 17 Dec"], undefined]);
});

test("cron: a wide strike told stays told while any Tube line lists it, your own line among them or not", async () => {
  // A Jubilee line alert, Tuesday to Friday, and an Elizabeth line alert on Thursdays.
  const thursdays = { ...elizabeth, days: [4] };
  const six = tube(thursday17, TUBE_LINES.slice(0, 6)), five = tube(thursday17, TUBE_LINES.slice(0, 5));
  assert.ok(TUBE_LINES.slice(0, 6).includes("jubilee") && !TUBE_LINES.slice(0, 5).includes("jubilee"));
  const s = await server([commute, thursdays]);
  s.tfl.ahead = six;
  await s.at("2026-12-04T19:04:00Z");
  assert.deepEqual([s.said(), s.told(), s.state().strikes["2026-12-17"].lines], [["Tube strike planned: Thu 17 and Fri 18 Dec"], ["2026-12-17", "2026-12-18"], ["jubilee"]]);
  // TfL takes the Jubilee line off the strike: five lines are still out, and both alerts still travel.
  s.tfl.ahead = five;
  await s.every(60, "2026-12-05T19:04:00Z", "2026-12-05T22:04:00Z");
  await s.every(60, "2026-12-06T06:04:00Z", "2026-12-06T10:04:00Z");
  assert.deepEqual([s.pushes.length, s.told(), s.state().strikes["2026-12-17"].lines, s.state().strikes["2026-12-17"].missing], [1, ["2026-12-17", "2026-12-18"], [], undefined]);
  // And back on.
  s.tfl.ahead = six;
  await s.every(60, "2026-12-06T19:04:00Z", "2026-12-06T22:04:00Z");
  assert.deepEqual([s.pushes.length, s.state().strikes["2026-12-17"].lines], [1, ["jubilee"]]);
  // No Tube line lists it any more: one notice, on the third look.
  s.tfl.ahead = tube(() => false);
  await s.at("2026-12-07T19:04:00Z", "2026-12-07T20:04:00Z");
  assert.equal(s.pushes.length, 1);
  await s.every(60, "2026-12-07T21:04:00Z", "2026-12-08T21:04:00Z");
  assert.deepEqual([s.said().slice(1), s.pushes[1].aps.alert.title, s.state().strikes], [["Tube strike no longer listed: Thu 17 and Fri 18 Dec"], "Commute", undefined]);
});

test("cron: a wide strike narrowed to a few lines, then your Tube alert removed: the day stays for the alert that still travels", async () => {
  const thursdays = { ...elizabeth, days: [4] };
  const s = await server([commute, thursdays]);
  s.tfl.ahead = tube(thursday17);
  await s.at("2026-12-04T19:04:00Z");
  assert.deepEqual([s.told(), s.state().strikes["2026-12-17"].wide], [["2026-12-17", "2026-12-18"], true]);
  // Down to three lines, the Jubilee line among them.
  s.tfl.ahead = tube(thursday17, ["jubilee", "northern", "waterloo-city"]);
  await s.at("2026-12-05T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.told(), s.state().strikes["2026-12-17"].wide, s.state().strikes["2026-12-17"].lines], [1, ["2026-12-17", "2026-12-18"], true, ["jubilee"]]);
  // The Jubilee line alert removed: Friday, which only it travelled, is forgotten; Thursday
  // stays for the Elizabeth line alert, in the words for a strike not on its line.
  s.setAlerts([thursdays]);
  await s.at("2026-12-06T12:00:00Z", "2026-12-06T19:04:00Z");
  assert.deepEqual([s.pushes.length, s.told()], [1, ["2026-12-17"]]);
  await s.every(60, "2026-12-15T12:04:00Z", "2026-12-16T19:04:00Z");
  assert.deepEqual(s.said().slice(1), ["Tube strike tomorrow, Thu 17 Dec"]);
  assert.match(s.pushes[1].aps.alert.body, /^Not on your line, but expect it to be busier\./);

  // The mark goes when no Tube line lists a strike that day, though the phone's own line still does.
  const own = { statusSeverity: 0, statusSeverityDescription: "Special Service", reason: "ELIZABETH LINE STRIKE: Strike action is planned on Thursday 17 December.", validityPeriods: [{ fromDate: "2026-12-17T00:00:00Z", toDate: "2026-12-17T23:59:00Z" }], disruption: { category: "Information" } };
  const withOwn = (feed: any[]) => feed.map((l: any) => (l.id === "elizabeth" ? { ...l, lineStatuses: [...l.lineStatuses, own] } : l));
  const mark = await server([thursdays]);
  mark.tfl.ahead = withOwn(tube(thursday17));
  await mark.at("2026-12-04T19:04:00Z");
  assert.deepEqual([mark.said(), mark.state().strikes["2026-12-17"].wide], [["Strike planned: Thu 17 Dec"], true]);
  mark.tfl.ahead = withOwn(tube(() => false));
  await mark.at("2026-12-05T19:04:00Z");
  assert.deepEqual([mark.pushes.length, mark.told(), mark.state().strikes["2026-12-17"].wide, mark.state().strikes["2026-12-17"].what], [1, ["2026-12-17"], undefined, "Elizabeth line strike"]);
});

test("cron: a wide Tube strike and a strike on your own line that isn't the Tube's, on one day: a strike, not the Tube's alone", async () => {
  const s = await server([elizabeth]);
  const own = { statusSeverity: 0, statusSeverityDescription: "Special Service", reason: "ELIZABETH LINE STRIKE: Strike action is planned on Thursday 17 December. No service is expected.", validityPeriods: [{ fromDate: "2026-12-17T00:00:00Z", toDate: "2026-12-17T23:59:00Z" }], disruption: { category: "Information" } };
  s.tfl.ahead = tube(thursday17).map((l: any) => (l.id === "elizabeth" ? { ...l, lineStatuses: [...l.lineStatuses, own] } : l));
  await s.at("2026-12-04T19:04:00Z");
  assert.deepEqual(s.said(), ["Strike planned: Thu 17 Dec"]);
  assert.doesNotMatch(s.pushes[0].aps.alert.body, /Not on your line/);
  assert.match(s.pushes[0].aps.alert.body, /ELIZABETH LINE STRIKE: /);
  assert.match(s.pushes[0].aps.alert.body, /TUBE STRIKE: /);
  // The Elizabeth line's strike alone is named for it.
  const alone = await server([elizabeth]);
  alone.tfl.ahead = tube(() => false).map((l: any) => (l.id === "elizabeth" ? { ...l, lineStatuses: [...l.lineStatuses, own] } : l));
  await alone.at("2026-12-04T19:04:00Z");
  assert.deepEqual(alone.said(), ["Elizabeth line strike planned: Thu 17 Dec"]);
});
